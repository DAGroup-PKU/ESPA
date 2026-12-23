// SPDX-License-Identifier: MIT
import { createHash, randomInt, randomUUID } from "node:crypto";
import { lstatSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { isDeepStrictEqual } from "node:util";
import { validateRobotConfig } from "../tools/robot-api.mjs";
import { fail } from "./bots.mjs";

const limit = 16;
const uuid = value => typeof value === "string" && /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(value);
const validWorkspace = value => typeof value === "string" && /^[a-zA-Z0-9._:-]{1,128}$/.test(value);
const exact = (value, keys) => value && typeof value === "object" && !Array.isArray(value) &&
  Object.keys(value).length === keys.length && keys.every(key => Object.hasOwn(value, key));
const nameKey = item => item.name.normalize("NFKC").toLowerCase();
const unavailable = () => fail(503, "robot_connections_unavailable");
const changed = () => fail(409, "robot_connection_changed");
const invalid = () => fail(400, "invalid_robot_request");

function validate(input) {
  if (!validWorkspace(input?.workspaceId)) invalid();
  const keys = ["workspaceId", "action"];
  if (input.action !== "list") {
    if (!Number.isSafeInteger(input.revision) || input.revision < 1) invalid();
    keys.push("revision");
    if (input.action === "save") keys.push("config");
    else if (!["enable", "disable", "remove"].includes(input.action)) invalid();
    if (input.action !== "save" || Object.hasOwn(input, "id")) {
      if (!uuid(input.id)) invalid();
      keys.push("id");
    }
    if (input.action === "enable" && Object.hasOwn(input, "credential")) keys.push("credential");
  }
  if (!exact(input, keys)) invalid();
}

function settings(config) {
  const reject = () => fail(400, "invalid_robot_config");
  if (!exact(config, ["name", "baseUrl", "auth", "capabilities", "enabled", "allowPrivate", "allowBots"]) ||
      config.enabled !== false || typeof config.allowBots !== "boolean" ||
      !exact(config.auth, config.auth?.type === "header" ? ["type", "name"] : ["type"]) ||
      !Array.isArray(config.capabilities) || !config.capabilities.every(item => exact(item, ["id", "description"]))) reject();
  try { return { ...validateRobotConfig(config), allowBots: config.allowBots }; }
  catch { reject(); }
}

function preferences(directory) {
  const memory = new Map();
  const path = key => join(directory, "robots-" + key + ".json");
  return {
    read(key) {
      if (!directory) return memory.get(key) ?? [];
      const file = path(key);
      try {
        const stat = lstatSync(file);
        if (!stat.isFile() || stat.nlink !== 1 || (stat.mode & 0o077) || stat.size > 3 * 1024 * 1024) unavailable();
        const saved = JSON.parse(readFileSync(file, "utf8"));
        if (!exact(saved, ["version", "key", "connections"]) || saved.version !== 1 || saved.key !== key ||
            !Array.isArray(saved.connections) || saved.connections.length > limit) unavailable();
        const ids = new Set(), names = new Set();
        for (const { id, ...config } of saved.connections) {
          if (!uuid(id) || ids.has(id) || !isDeepStrictEqual(config, settings(config)) || names.has(nameKey(config))) unavailable();
          ids.add(id);
          names.add(nameKey(config));
        }
        return saved.connections;
      } catch (error) {
        if (error.code === "ENOENT") return [];
        unavailable();
      }
    },
    save(key, connections) {
      if (!directory) return memory.set(key, connections);
      const file = path(key), temporary = file + "." + randomUUID();
      try {
        writeFileSync(temporary, JSON.stringify({ version: 1, key, connections }), { flag: "wx", mode: 0o600 });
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

export function createRobotConnections({ workspace, directory }) {
  const store = preferences(directory);
  // Even an unauthenticated connection needs a fresh grant after restart or workspace change.
  const grants = new Map();
  let owner, key, connections, revision, closed = false;
  let controller = new AbortController();

  function invalidate() {
    const old = controller;
    controller = new AbortController();
    old.abort();
  }

  function available() {
    let active;
    try { if (!closed) active = workspace(); } catch { /* Revoke access if the workspace is unavailable. */ }
    if (!validWorkspace(active)) active = undefined;
    if (owner !== active) {
      grants.clear();
      connections = undefined;
      owner = active;
      key = owner && createHash("sha256").update(owner).digest("hex");
      revision = randomInt(1, 2 ** 47);
      invalidate();
    }
    return !!owner;
  }

  function view(items) {
    return structuredClone(items.map(item => ({ ...item, enabled: grants.has(item.id) })));
  }

  function manage(input) {
    validate(input);
    if (!available() || input.workspaceId !== owner) fail(409, "workspace_changed");
    connections ??= store.read(key);
    const { action, id, credential } = input;
    if (action !== "list") {
      if (input.revision !== revision) changed();
      const index = connections.findIndex(item => item.id === id);
      if (id && index < 0) changed();
      if (action === "enable") {
        if (grants.has(id)) changed();
        const none = connections[index].auth.type === "none";
        if (none ? credential !== undefined : typeof credential !== "string" || !/^[\x21-\x7e]{1,4096}$/.test(credential))
          fail(400, "invalid_robot_credential");
        grants.set(id, credential);
      } else if (action === "disable") {
        if (!grants.delete(id)) changed();
      } else {
        if (grants.has(id)) changed();
        const next = connections.slice();
        if (action === "remove") next.splice(index, 1);
        else {
          const config = settings(input.config);
          if (next.some(item => item.id !== id && nameKey(item) === nameKey(config))) fail(409, "robot_connection_exists");
          if (!id && next.length >= limit) fail(409, "robot_connection_limit");
          next[id ? index : next.length] = { id: id ?? randomUUID(), ...config };
        }
        store.save(key, next);
        connections = next;
      }
      revision++;
      invalidate();
    }
    return { workspaceId: owner, revision, connections: view(connections) };
  }

  function snapshot(workspaceId, botId) {
    if (!grants.size || !available() || workspaceId !== owner) return null;
    const allowed = connections.filter(item => grants.has(item.id) && (botId == null || item.allowBots));
    if (!allowed.length) return null;
    const { signal } = controller;
    const current = () => !signal.aborted && available() && owner === workspaceId;
    return {
      connections: view(allowed), current, signal,
      credential: id => current() && allowed.some(item => item.id === id) ? grants.get(id) : undefined,
    };
  }

  function revoke() {
    if (!available()) return;
    grants.clear();
    revision++;
    invalidate();
  }

  return { available, manage, snapshot, revoke, close() { closed = true; available(); } };
}
