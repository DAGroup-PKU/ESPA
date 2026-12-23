// SPDX-License-Identifier: MIT
import { fail } from "./bots.mjs";
import { chatToolCall } from "./chat-tools.mjs";
import { sameMacNetwork, validateProxy } from "./web-proxy.mjs";
import { sendNativeMail } from "../tools/mail.mjs";

const uuid = value => typeof value === "string" && /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(value);
const binding = ["workspaceId", "accountId", "revision", "verificationId"];
const identity = [...binding, "requestId", "runId", "callId", "id"];
const fields = ["from", "to", "subject", "body"];
const invalid = () => fail(400, "invalid_mail_submission");
const stale = () => fail(409, "mail_submission_unavailable");
const exact = (input, keys) => input && Object.keys(input).length === keys.length && keys.every(k => Object.hasOwn(input, k));
const same = (left, right, keys) => keys.every(k => left[k] === right[k]);

// Verification IDs describe native state. They cannot retrieve a credential or initiate an SMTP connection.
export function createMailSubmission({ accounts, available, network, now = Date.now, reserveMail }) {
  let verified;
  const used = new Set();
  const pending = new Map();
  const approvals = new Map();

  function invalidate() {
    if (!verified) return;
    const old = verified;
    verified = undefined;
    clearTimeout(old.timer);
    old.controller.abort();
  }

  function sender(input) {
    const state = accounts.manage({ action: "list", workspaceId: input.workspaceId });
    if (state.revision !== input.revision || state.defaults.mail_send !== input.accountId) return;
    return state.accounts.find(a => a.enabled && a.id === input.accountId &&
      ["netease", "qq", "gmail"].includes(a.provider) && a.operations.includes("mail_send"))?.identifier;
  }

  function current(entry) {
    if (!entry || entry !== verified || entry.controller.signal.aborted || now() >= entry.expiresAt) return false;
    try { return available() && sender(entry) === entry.from; } catch { return false; }
  }

  async function macRoute(signal) {
    try {
      const route = await network({ signal, smtp: true });
      if (!signal.aborted) return route === null ? null : validateProxy(route?.host, route?.port);
    } catch { /* Missing or ambiguous settings do not imply a direct route. */ }
  }

  async function recheckNetwork(signal) {
    const entry = verified;
    const route = await macRoute(signal);
    if (signal.aborted || !current(entry)) return false;
    if (sameMacNetwork(entry.route, route)) return true;
    invalidate();
    return false;
  }

  async function verify(input, signal) {
    const proxied = input?.smtpProxyVersion === 1;
    if (!exact(input, input?.revoke === true ? [...binding, "revoke"] : proxied ? [...binding, "smtpProxyVersion"] : binding) ||
        !uuid(input.accountId) || !uuid(input.verificationId) || !Number.isSafeInteger(input.revision)) invalid();
    if (input.revoke) {
      if (!verified || !same(verified, input, binding)) stale();
      invalidate();
      return { expiresAt: 0 };
    }
    if (!available()) stale();
    const route = await macRoute(signal);
    if (route === undefined || proxied !== (route !== null) || used.has(input.verificationId)) stale();
    const from = sender(input);
    if (!from) stale();
    invalidate();
    const lifetime = 30 * 60_000;
    const expiresAt = now() + lifetime;
    used.add(input.verificationId);
    const timer = setTimeout(invalidate, lifetime);
    timer.unref();
    verified = { ...input, route, from, expiresAt, timer, controller: new AbortController() };
    return { expiresAt };
  }

  function resolve(turn, explicit) {
    const entry = verified;
    if (!current(entry) || turn.workspaceId !== entry.workspaceId || turn.chatMailAccountId !== entry.accountId ||
        turn.chatMailRevision !== entry.revision || turn.chatMailVerificationId !== entry.verificationId ||
        (explicit && explicit !== entry.from)) return;
    const { accountId, from, revision, verificationId, expiresAt, controller } = entry;
    return { channel: "smtp", accountId, from, revision, verificationId, expiresAt,
      signal: controller.signal, current: () => current(entry),
      matchesNetwork(session) {
        if (!current(entry) || !session?.followsMacNetwork) return false;
        if (session.matchesMacNetwork?.(entry.route)) return true;
        invalidate();
        return false;
      },
    };
  }

  async function send(active, args, signal) {
    const account = active.chatMail;
    const call = chatToolCall();
    const lifetime = AbortSignal.any([signal, active.signal, account.signal]);
    const grant = active.getToolGrant();
    const onRoute = !lifetime.aborted && await recheckNetwork(lifetime);
    const allowed = () => onRoute && !lifetime.aborted && account.matchesNetwork(active.webSession) && grant();
    return sendNativeMail({ chatMail: account, allowed, confirm: active.confirm, inspect: active.inspectResult,
      step: active.step, approvalExpiresAt: active.approvalExpiresAt,
      approved(fields) {
        try { active.privacy.assertBusiness(fields); return allowed(); } catch { return false; }
      },
    }, args, (final, expiresAt) => submit(active, final, expiresAt, lifetime))
      .finally(() => approvals.get(call?.identity.approvalId)?.());
  }

  // Do not acknowledge a native approval ahead of the Agent's asynchronous source and privacy checks.
  function ready(id) {
    if (pending.has(id)) return;
    return new Promise(resolve => {
      function done() {
        clearTimeout(timer);
        approvals.delete(id);
        resolve();
      }
      const timer = setTimeout(done, 2000);
      timer.unref();
      approvals.set(id, done);
    });
  }

  // The app already owns the confirmed text. Match that text byte-for-byte before granting one native attempt.
  function submit(active, final, expiresAt, signal) {
    const call = chatToolCall();
    const account = active.chatMail;
    const id = call?.identity.approvalId;
    if (!id || !active.taskOnly || active.deviceId !== "local-mac" || account.channel !== "smtp" ||
        !account.matchesNetwork(active.webSession) || !call.selected || !same(call.selected, final, fields.slice(1)) ||
        account.from !== final.from || pending.has(id)) return "failed";
    const owner = { id, workspaceId: active.workspaceId, runId: active.runId, requestId: active.requestId,
      callId: call.identity.callId, accountId: account.accountId, verificationId: account.verificationId, revision: account.revision };
    const allowed = () => !signal.aborted && now() < expiresAt && account.current() && call.current();
    if (!allowed()) return "cancelled";
    return new Promise(resolve => {
      const entry = { owner, final, allowed, claimed: false, finish, reviewSources: active.reviewTaskSources };
      const stop = () => finish(entry.claimed ? "uncertain" : "cancelled");
      function finish(status) {
        if (!pending.delete(id)) return;
        clearTimeout(timer);
        signal.removeEventListener("abort", stop);
        resolve(status);
      }
      // A lost acknowledgement before claim cannot have sent anything. After claim never retry.
      let timer = setTimeout(stop, Math.min(10_000, expiresAt - now()));
      timer.unref();
      entry.arm = () => {
        clearTimeout(timer);
        timer = setTimeout(stop, Math.min(90_000, expiresAt - now()));
        timer.unref();
      };
      signal.addEventListener("abort", stop, { once: true });
      pending.set(id, entry);
      approvals.get(id)?.();
    });
  }

  async function respond(input, signal) {
    const action = input?.action;
    const keys = ["action", ...identity];
    if (action === "claim") keys.push(...fields);
    else if (action === "complete") {
      if (!["accepted", "failed", "cancelled", "uncertain"].includes(input.status)) invalid();
      keys.push("status");
    } else if (action !== "check") invalid();
    if (!exact(input, keys)) invalid();
    const entry = pending.get(input.id);
    if (!entry || !same(input, entry.owner, identity) || !entry.allowed()) stale();
    if (action === "complete") {
      if (!entry.claimed) stale();
      entry.finish(input.status);
    } else {
      if (entry.reviewSources && !await entry.reviewSources()) {
        if (pending.get(input.id) === entry) entry.finish(entry.claimed ? "uncertain" : "cancelled");
        stale();
      }
      if (!await recheckNetwork(signal) || pending.get(input.id) !== entry || !entry.allowed()) stale();
      if (action === "claim") {
        if (entry.claimed || !same(input, entry.final, fields)) stale();
        // A restricted host may impose a stricter, durable one-shot limit. Never yield between checks and claim.
        if (reserveMail !== undefined) {
          let reserved = false;
          try { reserved = reserveMail(entry.final) === true; } catch { /* Storage failure denies the attempt. */ }
          if (!reserved || !entry.allowed()) {
            entry.finish("cancelled");
            stale();
          }
        }
        entry.claimed = true;
        entry.arm();
      } else if (!entry.claimed) stale();
    }
    return { ok: true };
  }

  return { resolve, verify, invalidate, send, ready, respond };
}
