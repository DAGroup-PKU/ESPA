// SPDX-License-Identifier: MIT
import { createHash, randomInt, randomUUID } from "node:crypto";
import { lstatSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fail } from "./bots.mjs";

const id = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/;
const validWorkspace = value => typeof value === "string" && /^[a-zA-Z0-9._:-]{1,128}$/.test(value);
const limit = 32;
const exact = (value, keys) => value && typeof value === "object" && !Array.isArray(value) &&
  Object.keys(value).length === keys.length && keys.every(key => Object.hasOwn(value, key));
const unavailable = () => fail(503, "service_accounts_unavailable");
const changed = () => fail(409, "service_account_changed");
const invalid = () => fail(400, "invalid_service_account_request");

function validate(input) {
  const fields = ["workspaceId", "action"];
  if (!validWorkspace(input?.workspaceId)) invalid();
  if (input.action !== "list") {
    fields.push("revision");
    if (!Number.isSafeInteger(input.revision) || input.revision < 1) invalid();
    if (input.action === "add") {
      fields.push("provider", "identifier");
    } else {
      fields.push("accountId");
      if (!["enable", "disable", "remove", "default", "clearDefault"].includes(input.action) ||
          typeof input.accountId !== "string" || !id.test(input.accountId)) invalid();
    }
  }
  if (!exact(input, fields)) invalid();
}

function preferences(directory) {
  const memory = new Map();
  const path = key => join(directory, "services-" + key + ".json");
  return {
    read(key) {
      if (!directory) return memory.get(key);
      const file = path(key);
      try {
        const stat = lstatSync(file);
        if (!stat.isFile() || stat.nlink !== 1 || (stat.mode & 0o077) || stat.size > 65536) unavailable();
        return JSON.parse(readFileSync(file, "utf8"));
      } catch (error) {
        if (error.code === "ENOENT") return;
        unavailable();
      }
    },
    save(key, state) {
      if (!directory) return memory.set(key, state);
      const file = path(key), temporary = file + "." + randomUUID();
      try {
        writeFileSync(temporary, JSON.stringify(state), { flag: "wx", mode: 0o600 });
        renameSync(temporary, file);
      } catch (error) {
        if (error.code !== "EEXIST") {
          try { unlinkSync(temporary); } catch { /* No temporary file was created. */ }
        }
        unavailable();
      }
    },
  };
}

// Providers are installed by the host. A saved preference never grants an operation or proves a login.
export function createServiceAccounts({ workspace, directory, providers }) {
  const registry = new Map();
  for (const { provider, normalize, operations } of providers) {
    if (!/^[a-z][a-z0-9._-]{0,63}$/.test(provider) || registry.has(provider) || typeof normalize !== "function" ||
        !Array.isArray(operations) || !operations.length || new Set(operations).size !== operations.length ||
        operations.some(op => typeof op !== "string" || !/^[a-z][a-z0-9_]{0,63}$/.test(op))) unavailable();
    registry.set(provider, { normalize, operations: [...operations] });
  }
  const store = preferences(directory);
  let owner, key, state, revision;
  function observe() {
    const active = workspace();
    if (owner !== active) {
      owner = active;
      state = undefined;
      revision = randomInt(1, 2 ** 47);
    }
    return validWorkspace(owner);
  }

  function load() {
    key = createHash("sha256").update(owner).digest("hex");
    const saved = store.read(key);
    if (saved === undefined) return { version: 1, key, accounts: [], defaults: {} };
    if (!exact(saved, ["version", "key", "accounts", "defaults"]) || saved.version !== 1 || saved.key !== key ||
        !Array.isArray(saved.accounts) || saved.accounts.length > limit || !saved.defaults ||
        typeof saved.defaults !== "object" || Array.isArray(saved.defaults)) unavailable();
    const ids = new Set(), names = new Set();
    for (const item of saved.accounts) {
      if (!exact(item, ["id", "provider", "identifier", "enabled"]) || typeof item.id !== "string" ||
          !id.test(item.id) || ids.has(item.id) || typeof item.enabled !== "boolean" ||
          typeof item.identifier !== "string" || registry.get(item.provider)?.normalize(item.identifier) !== item.identifier)
        unavailable();
      const name = JSON.stringify([item.provider, item.identifier]);
      if (names.has(name)) unavailable();
      ids.add(item.id);
      names.add(name);
    }
    for (const [op, accountId] of Object.entries(saved.defaults)) {
      const account = saved.accounts.find(item => item.id === accountId && item.enabled);
      if (!account || !registry.get(account.provider).operations.includes(op)) unavailable();
    }
    return saved;
  }

  function snapshot() {
    return { workspaceId: owner, revision, defaults: { ...state.defaults },
      accounts: state.accounts.map(item => ({ ...item, operations: [...registry.get(item.provider).operations] })) };
  }

  function manage(input) {
    validate(input);
    if (!observe() || input.workspaceId !== owner) fail(409, "workspace_changed");
    state ??= load();
    if (input.action === "list") return snapshot();
    if (input.revision !== revision) changed();
    const next = structuredClone(state);
    if (input.action === "add") {
      const definition = registry.get(input.provider);
      const identifier = typeof input.identifier === "string" && definition?.normalize(input.identifier);
      if (!identifier) invalid();
      if (next.accounts.some(item => item.provider === input.provider && item.identifier === identifier))
        fail(409, "service_account_exists");
      if (next.accounts.length >= limit) fail(409, "service_account_limit");
      next.accounts.push({ id: randomUUID(), provider: input.provider, identifier, enabled: true });
    } else {
      const item = next.accounts.find(a => a.id === input.accountId);
      if (!item) changed();
      if (input.action === "remove") {
        if (item.enabled) changed();
        next.accounts.splice(next.accounts.indexOf(item), 1);
      } else if (input.action === "enable" || input.action === "disable") {
        const enable = input.action === "enable";
        if (item.enabled === enable) changed();
        item.enabled = enable;
        if (!enable) for (const [op, value] of Object.entries(next.defaults)) {
          if (value === item.id) delete next.defaults[op];
        }
      } else {
        // A v1 selection cannot implicitly set defaults for several different operations.
        const [operation, second] = registry.get(item.provider).operations;
        if (second || !item.enabled) changed();
        const select = input.action === "default";
        if ((next.defaults[operation] === item.id) === select) changed();
        if (select) next.defaults[operation] = item.id;
        else delete next.defaults[operation];
      }
    }
    store.save(key, next);
    state = next;
    revision++;
    return snapshot();
  }

  return { available: observe, manage };
}
