// SPDX-License-Identifier: MIT
import { createHash, randomInt, randomUUID } from "node:crypto";
import { readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fail } from "./bots.mjs";

const personal = /^[a-z0-9][a-z0-9._-]{0,63}@(?:126\.com|163\.com|yeah\.net)$/;
const uuid = /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/;
const loginWindow = 5 * 60_000;
const sessionLifetime = 8 * 60 * 60_000;
const actions = new Map([
  ["list", []], ["default", ["accountId"]], ["logout", ["accountId"]], ["remove", ["accountId"]],
  ["login", ["email", "publicWebSearchEnabled", "webNetworkMode"]],
  ["verify", ["loginId", "publicWebSearchEnabled", "webNetworkMode"]], ["cancel", ["loginId"]],
]);
const invalid = () => fail(400, "invalid_mail_account_request");
const changed = () => fail(409, "mail_account_changed");

function validate(input) {
  const fields = actions.get(input?.action);
  if (!fields) invalid();
  const keys = new Set(["workspaceId", "action", ...fields]);
  if (input.action !== "list") keys.add("revision");
  if (Object.keys(input).length !== keys.size || Object.keys(input).some(key => !keys.has(key))) invalid();
  if (keys.has("revision") && (!Number.isSafeInteger(input.revision) || input.revision < 1)) invalid();
  if (fields.includes("webNetworkMode") && (input.webNetworkMode !== "follow" || input.publicWebSearchEnabled !== true)) invalid();
  if (fields.includes("email") && (typeof input.email !== "string" || !personal.test(input.email.toLowerCase()))) invalid();
  for (const key of ["accountId", "loginId"])
    if (fields.includes(key) && (typeof input[key] !== "string" || !uuid.test(input[key]))) invalid();
}

// Preferences survive a restart. A browser session, pending login or approval never does.
function preferences(directory, workspaceId) {
  const file = directory && join(directory, "mail-" + createHash("sha256").update(workspaceId).digest("hex") + ".json");
  const accounts = new Map();
  const prefs = { accounts, save() {
    if (!file) return;
    const next = file + "." + randomUUID();
    try {
      writeFileSync(next, JSON.stringify({ accounts: [...accounts.values()], defaultId: prefs.defaultId }),
        { mode: 0o600, flag: "wx" });
      renameSync(next, file);
    } catch (error) {
      if (error.code !== "EEXIST") {
        try { unlinkSync(next); } catch { /* No temporary preference file was created. */ }
      }
      fail(503, "mail_accounts_unavailable");
    }
  } };
  if (!file) return prefs;
  let saved;
  try { saved = JSON.parse(readFileSync(file, "utf8")); }
  catch (error) { if (error.code === "ENOENT") return prefs; fail(503, "mail_accounts_unavailable"); }
  const addresses = new Set();
  if (!Array.isArray(saved?.accounts)) fail(503, "mail_accounts_unavailable");
  for (const { id, email } of saved.accounts) {
    if (typeof id !== "string" || !uuid.test(id) || typeof email !== "string" || !personal.test(email) ||
        accounts.has(id) || addresses.has(email)) fail(503, "mail_accounts_unavailable");
    addresses.add(email);
    accounts.set(id, { id, email });
  }
  if (accounts.has(saved.defaultId)) prefs.defaultId = saved.defaultId;
  return prefs;
}

export function createChatMailAccounts({ browser, workspace, directory }) {
  const sessions = new Map();
  const closing = new Set();
  let owner, prefs, login, timer, closed = false;
  let revision = randomInt(1, 2 ** 47);
  let grants = new AbortController();

  function ownsWorkspace() {
    try { return !closed && owner === workspace(); }
    catch { return false; }
  }

  const supported = () => browser.supportsChatMail === true && browser.supportsMailAccounts === true;

  function save() {
    try { prefs.save(); }
    catch (error) { reset(); throw error; }
  }

  function invalidate() {
    revision++;
    const old = grants;
    grants = new AbortController();
    old.abort();
  }

  function retire(entry) {
    if (!entry) return;
    if (login === entry) login = undefined;
    if (sessions.get(entry.accountId) === entry) sessions.delete(entry.accountId);
    entry.controller.abort();
    const task = Promise.resolve().then(() => browser.closeMailAccount(entry.scope)).catch(() => {});
    closing.add(task);
    task.finally(() => closing.delete(task));
    return task;
  }

  function reset() {
    clearTimeout(timer);
    retire(login);
    for (const entry of sessions.values()) retire(entry);
    owner = prefs = undefined;
    invalidate();
  }

  function refresh() {
    clearTimeout(timer);
    if (closed) return;
    if (owner && !ownsWorkspace()) return reset();
    const enabled = supported();
    let stale = false;
    if (login && (!enabled || Date.now() >= login.expiresAt)) { retire(login); stale = true; }
    for (const entry of sessions.values()) {
      if (!enabled || Date.now() >= entry.expiresAt || !browser.hasMailAccount(entry.scope)) {
        retire(entry);
        stale = true;
      }
    }
    if (stale) invalidate();
    if (login || sessions.size) {
      const next = Math.min(login?.expiresAt ?? Infinity, ...[...sessions.values()].map(s => s.expiresAt));
      timer = setTimeout(refresh, Math.min(1000, Math.max(1, next - Date.now())));
      timer.unref();
    }
  }

  function snapshot(workspaceId) {
    refresh();
    if (workspaceId !== workspace() || closed) fail(409, "workspace_changed");
    if (!prefs) {
      prefs = preferences(directory, workspaceId);
      owner = workspaceId;
    }
    return { workspaceId, revision, defaultId: prefs.defaultId,
      accounts: [...prefs.accounts.values()].map(a => ({ ...a, expiresAt: sessions.get(a.id)?.expiresAt ?? 0 })),
      ...(login && { login: { id: login.id, email: login.email, expiresAt: login.expiresAt } }) };
  }

  async function handoff(entry, verify, signal) {
    if (entry.busy) fail(409, "mail_login_busy");
    entry.busy = true;
    const allowed = () => login === entry && ownsWorkspace() && supported() && !signal.aborted && Date.now() < entry.expiresAt;
    let failure = "mail_login_failed";
    const input = { ...entry.scope, email: entry.email, expiresAt: entry.expiresAt, allowed,
      reportFailure(reason) {
        if (verify && allowed() && ["identity", "not_inbox", "not_retained"].includes(reason))
          failure = "mail_login_" + reason;
      },
      signal: AbortSignal.any([signal, entry.controller.signal]) };
    let ok = false;
    try {
      ok = await (verify ? browser.verifyMailAccount(input) : browser.signInMailAccount(input));
    } catch { /* Never surface a browser error or its page contents to the client. */ }
    entry.busy = false;
    if (ok !== true || !allowed() || (verify && !browser.hasMailAccount(entry.scope))) {
      if (login === entry) { retire(entry); invalidate(); }
      if (verify) fail(409, failure);
      fail(503, "mail_login_unavailable");
    }
    if (verify) {
      login = undefined;
      entry.expiresAt = Date.now() + sessionLifetime;
      sessions.set(entry.accountId, entry);
      prefs.accounts.set(entry.accountId, { id: entry.accountId, email: entry.email });
      invalidate();
      save();
    }
  }

  async function manage(input, signal) {
    validate(input);
    const { action, workspaceId, accountId } = input;
    const state = snapshot(workspaceId);
    if (action === "list") return state;
    if (input.revision !== revision) changed();
    if (action === "login") {
      if (login) fail(409, "mail_login_busy");
      const email = input.email.toLowerCase();
      const existing = state.accounts.find(a => a.email === email);
      const id = existing?.id ?? randomUUID();
      const previous = retire(sessions.get(id));
      const entry = login = { id: randomUUID(), email, accountId: id, controller: new AbortController(),
        scope: { workspaceId, accountId: id, sessionId: randomUUID() }, expiresAt: Date.now() + loginWindow };
      invalidate();
      refresh();
      await previous;
      if (login !== entry) changed();
      await handoff(entry, false, signal);
    } else if (action === "verify" || action === "cancel") {
      if (input.loginId !== login?.id) changed();
      if (action === "verify") await handoff(login, true, signal);
      else { const done = retire(login); invalidate(); await done; }
    } else {
      if (!prefs.accounts.has(accountId)) changed();
      if (action === "default") {
        if (!sessions.has(accountId)) fail(409, "mail_account_unavailable");
        prefs.defaultId = accountId;
      } else {
        retire(sessions.get(accountId));
        if (login?.accountId === accountId) retire(login);
        if (action === "remove") {
          prefs.accounts.delete(accountId);
          if (prefs.defaultId === accountId) delete prefs.defaultId;
        }
      }
      invalidate();
      save();
      await Promise.all(closing);
    }
    return snapshot(workspaceId);
  }

  function resolve(turn, sender) {
    const state = snapshot(turn.workspaceId);
    if (state.revision !== turn.chatMailRevision) return;
    const id = turn.chatMailAccountId;
    const account = sender ? state.accounts.find(a => a.email === sender) :
      prefs.accounts.get(id ?? state.defaultId);
    if (!account || (id && account.id !== id)) return;
    const entry = sessions.get(account.id);
    if (!entry) return;
    const signal = grants.signal;
    const current = () => !signal.aborted && ownsWorkspace() && supported() && Date.now() < entry.expiresAt &&
      sessions.get(account.id) === entry && browser.hasMailAccount(entry.scope);
    return { channel: "webmail", from: account.email, accountId: account.id, sessionId: entry.scope.sessionId,
      revision, expiresAt: entry.expiresAt, current, signal };
  }

  return { manage, resolve, revoke: reset, revision() { refresh(); return revision; },
    async close() { closed = true; reset(); await Promise.all(closing); } };
}
