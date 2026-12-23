// SPDX-License-Identifier: MIT
import { createHash, randomUUID } from "node:crypto";
import { readFileSync, renameSync, writeFileSync, unlinkSync } from "node:fs";
import { fail } from "../bots.mjs";
import { openLocalMCP, toolIDs } from "./mcp.mjs";

const web = ["web_search", "web_fetch", "find_in_page"];
const builtins = [...web, "browser", "project", "mail_send", "wechat_send", "meeting_schedule", "mac_reminder_create", "robot"];
const mcpTools = toolIDs.map(name => "mcp." + name);
const ids = [...builtins, "skill", ...mcpTools, "workbench", "routines"];
const profiles = {
  standard: "",
  concise: "Answer briefly in the user's language. Lead with the result.",
  verify: "Check the answer before responding. For arithmetic show one verifiable equation and the final answer.",
};
const choices = id => id === "skill" || mcpTools.includes(id) ? ["ask", "allow", "deny"] :
  web.includes(id) ? ["inherit", "ask", "deny"] : ["inherit", "deny"];
const toolKey = id => id.startsWith("browser_") ? "browser" : id.startsWith("robot_") ? "robot" : id;
const validID = id => typeof id === "string" && /^[a-z][a-z0-9_-]{0,39}$/.test(id);
const validText = text => typeof text === "string" && text.trim().length > 0 && text.length <= 2048 &&
  !/[\u0000-\u0008\u000b-\u001f\u007f\u202a-\u202e\u2066-\u2069]/u.test(text);
const digest = value => createHash("sha256").update(JSON.stringify(value)).digest("hex");
function exact(input, ...fields) {
  const names = ["workspaceId", "action", ...fields];
  if (names.length !== Object.keys(input).length || names.some(key => !Object.hasOwn(input, key))) fail(400, "invalid_agent_request");
}
function load(file, workspaceId) {
  let data;
  try { data = JSON.parse(readFileSync(file, "utf8")); }
  catch (error) {
    if (error.code !== "ENOENT") throw error;
    return { version: 1, workspaceId, profile: "standard", registered: false,
      rules: Object.fromEntries(ids.map(id => [id, choices(id)[0]])),
      skills: [{ id: "verify", text: "复核题目中的数字和单位，列出一个可验证的算式，最后给出简短结论。", enabled: true, version: 1 }] };
  }
  if (data.version === 1 && data.rules) {
    const legacyRevoked = [...builtins, "skill", ...mcpTools].every(key => data.rules[key] === "deny");
    const initial = legacyRevoked ? "deny" : "inherit";
    data.rules = { workbench: initial, routines: initial, ...data.rules };
  }
  if (data.version !== 1 || data.workspaceId !== workspaceId || typeof data.registered !== "boolean" ||
      !Object.hasOwn(profiles, data.profile) || !ids.every(id => choices(id).includes(data.rules?.[id])) ||
      !Array.isArray(data.skills) || data.skills.length > 32 || !data.skills.every(skill =>
        validID(skill.id) && validText(skill.text) && (skill.previous === undefined || validText(skill.previous)) &&
        typeof skill.enabled === "boolean" && Number.isSafeInteger(skill.version) && skill.version > 0))
    throw new Error("invalid_agent_configuration");
  return data;
}

function withoutConnectionGrants(config) {
  const rules = { ...config.rules };
  for (const id of mcpTools) if (rules[id] === "allow") rules[id] = "ask";
  return { ...config, rules };
}

export function createAgentControl(file, currentWorkspace, { approvalMs = 120000 } = {}) {
  const workspaceId = currentWorkspace();
  let config = withoutConnectionGrants(load(file, workspaceId));
  let revision = randomUUID(), connection, connecting, closed = false;
  const leases = new Set(), waiting = new Map(), history = [];

  function check(id) {
    if (closed || id !== workspaceId || currentWorkspace() !== workspaceId) fail(409, "workspace_changed");
  }
  function log(operation, status, runId) {
    history.unshift({ id: randomUUID(), at: new Date().toISOString(), operation, status, runId });
    history.splice(40);
  }
  function invalidate(affected) {
    revision = randomUUID();
    // Retire queued grants too. Re-enabling a rule never revives an old request.
    for (const lease of leases) {
      if (lease.pending || lease.approved || affected(lease)) lease.abort();
    }
  }
  function disconnect() {
    const old = connection;
    connection = undefined;
    old?.close();
  }
  function state(id) {
    check(id);
    return {
      version: 1, workspaceId, revision, profile: config.profile,
      skills: config.skills.map(({ previous, ...s }) => ({ ...s, canRollback: previous !== undefined })),
      rules: ids.map(id => ({ id, effect: config.rules[id],
        choices: mcpTools.includes(id) && !connection ? ["ask", "deny"] : choices(id) })),
      registered: config.registered, connected: !!connection, tools: connection?.tools ?? [],
      pending: Array.from(waiting.values(), x => x.card), history: [...history],
    };
  }
  async function manage(input) {
    if (!input || typeof input !== "object" || Array.isArray(input)) fail(400, "invalid_agent_request");
    check(input.workspaceId);
    const { action, id, effect, text } = input;
    if (action === "state") { exact(input); return state(workspaceId); }
    if (input.revision !== revision) fail(409, "agent_revision_stale");
    if (action === "decide") {
      exact(input, "revision", "id", "runId", "conversationId", "digest", "allow");
      const entry = waiting.get(id);
      if (!entry || entry.card.runId !== input.runId || entry.card.conversationId !== input.conversationId ||
          entry.card.digest !== input.digest || entry.card.revision !== revision || typeof input.allow !== "boolean" ||
          Date.now() >= entry.card.expiresAt) fail(409, "agent_approval_expired");
      entry.finish(input.allow);
      return state(workspaceId);
    }
    const next = structuredClone(config);
    const index = next.skills.findIndex(skill => skill.id === id);
    const skill = next.skills[index];
    let affected = () => false;
    switch (action) {
      case "profile":
        exact(input, "revision", "id");
        if (!validID(id) || !Object.hasOwn(profiles, id)) fail(400, "invalid_profile");
        next.profile = id;
        break;
      case "rule":
        exact(input, "revision", "id", "effect");
        if (!ids.includes(id) || !choices(id).includes(effect)) fail(400, "invalid_rule");
        if (effect === "allow" && mcpTools.includes(id) && !connection) fail(409, "invalid_connection_state");
        next.rules[id] = effect;
        affected = lease => lease.keys.has(id);
        break;
      case "saveSkill":
        exact(input, "revision", "id", "text");
        if (!validID(id) || !validText(text) || (!skill && next.skills.length >= 32)) fail(400, "invalid_skill");
        next.skills[index < 0 ? next.skills.length : index] = {
          id, text: text.trim(), enabled: false, version: (skill?.version ?? 0) + 1, previous: skill?.text,
        };
        affected = lease => lease.keys.has("skill." + id);
        break;
      case "enableSkill":
      case "disableSkill":
      case "removeSkill":
      case "rollbackSkill":
        exact(input, "revision", "id");
        if (!skill) fail(404, "unknown_skill");
        if (action === "removeSkill") next.skills.splice(index, 1);
        else if (action === "rollbackSkill") {
          if (!skill.previous) fail(409, "no_previous_version");
          [skill.text, skill.previous] = [skill.previous, skill.text];
          skill.version++;
          skill.enabled = false;
        } else skill.enabled = action === "enableSkill";
        affected = lease => lease.keys.has("skill." + id);
        break;
      case "register":
      case "remove":
      case "disconnect":
        exact(input, "revision");
        if (action === "register" ? next.registered : !next.registered) fail(409, "invalid_connection_state");
        next.registered = action !== "remove";
        for (const name of mcpTools) if (next.rules[name] === "allow") next.rules[name] = "ask";
        affected = lease => lease.mcp;
        break;
      case "connect": {
        exact(input, "revision");
        if (!config.registered || connecting || connection) fail(409, "invalid_connection_state");
        const peer = openLocalMCP(() => {
          if (connection !== peer) return;
          connection = undefined;
          config = withoutConnectionGrants(config);
          invalidate(lease => lease.mcp);
          log("mcp", "disconnected");
        });
        connecting = peer;
        try {
          await peer.start();
          check(input.workspaceId);
          if (revision !== input.revision || !peer.tools.length) fail(409, "agent_revision_stale");
          connection = peer;
          invalidate(lease => lease.mcp);
          log("mcp", "connected");
          return state(workspaceId);
        } catch (error) {
          peer.close();
          if (error.status === 409) throw error;
          fail(503, "mcp_not_ready");
        } finally { connecting = undefined; }
      }
      case "revokeAll":
        exact(input, "revision");
        for (const key of ids) next.rules[key] = "deny";
        affected = () => true;
        break;
      default: fail(400, "invalid_agent_action");
    }
    const tmp = file + "." + randomUUID();
    try {
      writeFileSync(tmp, JSON.stringify(withoutConnectionGrants(next)), { flag: "wx", mode: 0o600, flush: true });
      renameSync(tmp, file);
    } catch {
      try { unlinkSync(tmp); } catch {}
      fail(503, "agent_save_failed");
    }
    config = next;
    if (["disconnect", "remove", "revokeAll"].includes(action)) disconnect();
    invalidate(affected);
    log(action === "rule" ? id : action, effect ?? "saved");
    return state(workspaceId);
  }

  function request(lease, owner, operation, preview, version) {
    const id = randomUUID(), expiresAt = Date.now() + approvalMs;
    const card = { id, ...owner, operation, preview, version, revision, expiresAt };
    card.digest = digest(card);
    lease.pending = true;
    return new Promise(resolve => {
      const timer = setTimeout(() => finish(false), approvalMs);
      function abort() { finish(false); }
      function finish(allow) {
        if (!waiting.delete(id)) return;
        clearTimeout(timer);
        lease.signal.removeEventListener("abort", abort);
        lease.pending = false;
        lease.approved = allow;
        resolve(allow);
      }
      waiting.set(id, { card, finish });
      lease.signal.addEventListener("abort", abort, { once: true });
      if (lease.signal.aborted) abort();
    });
  }

  function bind(turn, options) {
    check(turn.workspaceId);
    const controller = new AbortController();
    const signal = AbortSignal.any([options.signal, controller.signal]);
    const captured = config;
    const peer = connection;
    const keys = new Set();
    if (turn.coding) keys.add("project");
    if (turn.publicWebSearchEnabled) for (const id of builtins) keys.add(id);
    if (turn.localActions?.includes("chat-app")) keys.add("mac_reminder_create");
    const lease = { keys, signal, abort() { controller.abort(); } };
    leases.add(lease);
    function rule(id) { return captured.rules[toolKey(id)] ?? "inherit"; }
    function current() {
      signal.throwIfAborted();
      check(turn.workspaceId);
    }
    async function prepare(command, emit) {
      current();
      const owner = { workspaceId, conversationId: turn.conversationId, runId: options.runId, requestId: turn.requestId };
      const { kind, id, input } = command;
      const operation = kind + "." + id;
      const skill = kind === "skill" ? captured.skills.find(item => item.id === id) : undefined;
      const key = skill ? "skill" : operation;
      keys.add(key);
      keys.add(operation);
      lease.mcp = kind === "mcp";
      const step = status => {
        log(operation, status, owner.runId);
        emit({ type: "agentStep", ...owner, name: operation, status });
      };
      if (captured !== config || (kind === "skill" ? !skill?.enabled :
          !peer || peer !== connection || !peer.tools.includes(id)) || rule(key) === "deny") {
        step("denied");
        return { error: "agent_access_denied" };
      }
      let args;
      if (kind === "mcp") {
        try { args = JSON.parse(input); } catch {}
        if (!args || typeof args !== "object" || Array.isArray(args)) {
          step("failed");
          return { error: "invalid_mcp_arguments" };
        }
      }
      controller.signal.addEventListener("abort", () => {
        if (!options.signal.aborted) step("revoked");
      }, { once: true });
      if (rule(key) !== "allow" || turn.approvalMode === "ask") {
        const agreed = request(lease, owner, operation, skill?.text ?? JSON.stringify(args, null, 2), skill?.version);
        step("awaiting_approval");
        const allowed = await agreed;
        current();
        if (!allowed) { step("denied"); return { error: "agent_declined" }; }
      }
      current();
      lease.approved = true;
      step("running");
      try {
        const value = skill?.text ?? await peer.call(id, args, signal);
        current();
        step("done");
        return skill ? { instructions: value } : { output: value };
      } catch {
        current();
        step("failed");
        return { error: "mcp_request_failed" };
      }
    }
    return { signal, prepare, rule, profile: profiles[captured.profile],
      revoked: () => controller.signal.aborted, release: () => leases.delete(lease) };
  }
  function close() {
    closed = true;
    connecting?.close();
    disconnect();
    invalidate(() => true);
  }
  function permits(id) {
    return !closed && currentWorkspace() === workspaceId && Object.hasOwn(config.rules, id) && config.rules[id] !== "deny";
  }
  return { state, manage, bind, close, permits };
}
