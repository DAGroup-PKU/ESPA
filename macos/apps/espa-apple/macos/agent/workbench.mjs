// SPDX-License-Identifier: MIT
import { checkWorkbench, permitsTask } from "./extensions/execution.mjs";
import { join } from "node:path";
import { createHash } from "node:crypto";
import { workspaceApprovalVersion } from "./chat-approval.mjs";
import { assertBusiness } from "./privacy-masking.mjs";
import { disabledBotTools } from "./tool-admission.mjs";
import { createPrivacyReview } from "./privacy-review.mjs";
import { createToolReceiptStore } from "./tool-receipts.mjs";
import { createWorkspaceTaskPolicy, meetingScheduleOutcome } from "./workspace-task-policy.mjs";
import { mailSendOutcome } from "./mail-receipt.mjs";
import { effectiveRoster, fail, linkedWorkbenchBotId } from "./bots.mjs";
import { basicTools, basicResult } from "../tools/basic.mjs";
import { createWorkspaceBridge, handleWorkspaceData, nativeAppTool, readImportedRoutines, searchWorkspaceWeb,
  validateWorkbenchRequest, workspaceMemoryPrompt } from "../tools/workspace.mjs";
import { createLocalWorkspace } from "../../server/shared/local-workspace.mjs";
import { createLocalRoutines } from "../../server/shared/local-routines.mjs";
import { Cron } from "../../server/shared/vendor/croner.mjs";

const local = "local-mac";
const reads = new Set([
  "automation.status", "task.models", "task.modelOptions", "task.receipt", "task.status", "task.artifact", "task.browserPreview",
  "memory.list", "memory.budget", "scratchpad.list", "routines.list", "routines.history",
  "computer.status", "computer.browserPreview", "computer.files", "computer.readFile", "computer.downloadFile",
  "account.mailAccounts", "account.mailRecent", "account.mailScheduled", "account.meetingStatus",
]);
const writes = new Set([
  "automation.set", "task.attachModel", "task.start", "task.cancel", "task.answer",
  "task.browserTakeover", "task.browserRelease", "task.browserAction", "task.browserEmbedded",
  "memory.update", "scratchpad.create", "scratchpad.update", "scratchpad.remove",
  "routines.create", "routines.update", "routines.testRun", "routines.remove",
  "computer.uploadFile", "computer.connect", "computer.disconnect", "computer.boot", "computer.stop",
  "computer.takeover", "computer.heartbeat", "computer.release", "computer.screenUrl", "computer.terminalUrl",
  "account.mailSchedule", "account.mailCancel", "account.mailSend", "account.meetingAuthorize", "account.meetingSchedule", "account.openApp",
]);
const remoteOperations = new Set(["computer.status", "computer.browserPreview", "computer.boot", "computer.stop",
  "computer.screenUrl", "computer.takeover", "computer.heartbeat", "computer.release", "computer.terminalUrl"]);
const modelOperations = new Set(["task.models", "task.modelOptions", "task.start", "task.attachModel", "routines.testRun"]);
const metadata = new Set(["task.models", "task.modelOptions", "computer.status"]);
const capabilities = Object.freeze({ localTaskEngine: true, nativeWorkbenchLink: false, macDailyApps: true,
  scheduledMail: true, workbenchComputer: true, workbenchWebSearchTool: true });

const businessOperations = new Map([
  ["account.mailSend", "mac_mail_send"], ["account.mailSchedule", "mac_mail_send"],
  ["account.meetingSchedule", "tencent_meeting_schedule"],
]);

function validateTaskStart(request) {
  const { approvalMode, workspaceApprovalVersion: version, webMultiSourceSearch, webParallelSearch, ...input } = request.input;
  if ((webMultiSourceSearch !== undefined && (webMultiSourceSearch !== true || input.publicWebSearchEnabled !== true ||
      input.attachments?.length)) || (webParallelSearch !== undefined && (webParallelSearch !== true || !webMultiSourceSearch)))
    fail(400, "invalid_workbench_request");
  if (version !== workspaceApprovalVersion || !["ask", "auto"].includes(approvalMode))
    fail(400, "invalid_workbench_request");
  validateWorkbenchRequest({ ...request, input });
}

// Only the Mac runner understands edits. Keep the shared workbench validator strict for v1.
function validateAnswer(request) {
  const { fields, ...input } = request.input;
  validateWorkbenchRequest({ ...request, input });
  if (input.decision !== "allow" || !fields || Array.isArray(fields) || typeof fields !== "object")
    fail(400, "invalid_workbench_request");
  validateWorkbenchRequest({ ...request, operation: "account.mailSend", input: fields });
}

function permitsBusiness(bot, operation, input) {
  const name = businessOperations.get(operation);
  if (!name) return true;
  if (disabledBotTools(bot).includes(name)) return false;
  try {
    assertBusiness(operation === "account.meetingSchedule" ? { subject: input.subject } :
      { sender: input.sender, recipient: input.recipient, subject: input.subject, body: input.body });
    return true;
  } catch { return false; }
}

export function workbenchEffect(operation, input) {
  if (operation === "task.browserEmbedded" && ["preview", "frame"].includes(input?.action)) return "read";
  if (reads.has(operation)) return "read";
  if (writes.has(operation)) return "write";
}

export function workbenchOutcome(operation, result) {
  if (operation === "account.mailSend") return mailSendOutcome(result);
  const status = result?.status;
  if (["uncertain", "interrupted", "created_unverified"].includes(status)) return "uncertain";
  if (["blocked", "failed", "refused", "authorization_required", "not_found"].includes(status)) return "failed";
  if (["cancelled", "stopped"].includes(status)) return "cancelled";
  if (operation === "account.meetingSchedule") return meetingScheduleOutcome(status);
  if (operation === "account.meetingAuthorize") {
    if (status === "authorized") return "succeeded";
    return status === "waiting" ? "accepted" : "uncertain";
  }
  if (operation === "account.openApp") return status === "opened" ? "succeeded" : "uncertain";
  if (["scheduled", "submitted", "queued", "running", "waiting_input", "waiting"].includes(status) ||
      (["task.start", "task.receipt", "routines.testRun"].includes(operation) && result?.runId) ||
      operation === "task.cancel" && result?.ok) return "accepted";
  return "succeeded";
}

export function createWorkbenchAgent({ agentControl, dataDir, roster, profiles, engine, modelDriver, bridgeOptions = {},
  runAppTool = nativeAppTool, searchWeb = searchWorkspaceWeb, workspaceWeb, intervalMs = 10_000, log = console.error }) {
  const permits = key => !agentControl || agentControl.permits(key);
  let generation = 0;
  const bridge = createWorkspaceBridge(dataDir, bridgeOptions);
  let receipts, ownedReceipts;
  const receiptStore = () => receipts ?? (ownedReceipts ??= createToolReceiptStore(join(dataDir, "workbench-tool-receipts.sqlite")));
  function review(request) {
    if (request.operation.startsWith("account.")) return createPrivacyReview().tool(request.input);
  }
  async function recordDelivery(request, send) {
    const { workspaceId, botId, input: args } = request;
    const key = createHash("sha256").update(JSON.stringify([workspaceId, botId, local, args.nonce])).digest("hex");
    const spec = { workspaceId, botId, deviceId: local, runId: "scheduled-mail-" + key, callId: "delivery-" + args.nonce.toLowerCase(),
      operation: "account.mailSend", effect: "write", args, review: review(request) };
    return receiptStore().execute(spec, async () => {
      const access = botAccess(workspaceId, botId);
      if (!permits("workbench") || !permits("mail_send") || !access?.grants.macApps || !permitsBusiness(access.bot, request.operation, args)) return { status: "cancelled" };
      const result = await send();
      return { status: mailSendOutcome(result), result };
    });
  }
  const tasks = createLocalWorkspace({ directory: join(dataDir, "workspaces"),
    taskChanged: agentControl && ((workspaceId, run, routine) => receipts?.taskChanged(workspaceId, run, routine)),
    basicTools, basicResult, infer: modelDriver.infer,
    routines: createLocalRoutines({ Cron, imported: readImportedRoutines }), workspaceData: handleWorkspaceData,
    memoryPrompt: workspaceMemoryPrompt, browserAdapter: engine, runAppTool, searchWeb,
    eligibleRoutine: routine => routine.owner === local && permits("workbench") && permits("routines"),
    taskPolicy: createWorkspaceTaskPolicy({ botAccess, receiptStore, workspaceWeb, agentControl }) });
  let remote, timer, ticking, closed = false;
  const bots = workspace => effectiveRoster(workspace, profiles.read(workspace.workspaceId));
  function currentBot(workspaceId, botId) {
    const workspace = roster();
    if (workspace.workspaceId !== workspaceId) fail(409, "workspace_changed");
    const bot = bots(workspace).find(row => row.id === botId && !row.archived);
    if (!bot) fail(404, "workbench_bot_unavailable");
    return bot;
  }
  function botAccess(workspaceId, botId) {
    if (closed) return;
    let bot;
    try { bot = currentBot(workspaceId, botId); } catch { return; }
    return { bot, grants: bridge.permissionsFor(workspaceId, local) };
  }
  function allowed(workspaceId, botId) {
    return botAccess(workspaceId, botId)?.grants ?? {};
  }
  function dockerTarget(workspaceId, bot) {
    if (bot.workbenchLinked !== true) return null;
    if (!bot.workbenchBotId) return roster().imported === true &&
      roster().bots.some(original => original.id === bot.id) ? bot.id : null;
    if (/^[A-Za-z0-9_-]{1,256}$/.test(bot.workbenchBotId) &&
        (bot.workbenchLinkKind === "existing" || bot.workbenchBotId === linkedWorkbenchBotId(workspaceId, bot.id)))
      return bot.workbenchBotId;
    return null;
  }
  function authorize(request, { device = local, signal } = {}) {
    if (closed) fail(503, "workbench_unavailable");
    if (device !== local) fail(403, "mac_only");
    signal?.throwIfAborted();
    const operation = request?.operation;
    if (!workbenchEffect(operation)) fail(409, "native_operation_unavailable");
    if (["computer.connect", "computer.disconnect"].includes(operation)) {
      validateWorkbenchRequest({ ...request, operation: "computer.status" });
    } else if (operation === "task.start" && (request.input?.approvalMode !== undefined ||
        request.input?.workspaceApprovalVersion !== undefined)) {
      validateTaskStart(request);
    } else if (operation === "task.answer" && request.input?.fields !== undefined) {
      validateAnswer(request);
    } else validateWorkbenchRequest(request);
    checkWorkbench(agentControl, request);
    const { workspaceId, botId, input } = request;
    if (roster().workspaceId !== workspaceId) fail(409, "workspace_changed");
    if (operation.startsWith("automation.")) return;
    const bot = currentBot(workspaceId, botId);
    const grants = bridge.permissionsFor(workspaceId, local);
    if (operation.startsWith("account.")) {
      if (!grants.macApps) fail(403, "automation_permission_required");
      if (!permitsBusiness(bot, operation, input)) fail(403, "business_fields_blocked");
    } else if (!metadata.has(operation) && operation !== "computer.disconnect" && !grants.workspace) {
      fail(403, "automation_permission_required");
    }
    if (input.phoneModel !== undefined || typeof input.modelId === "string" && input.modelId.startsWith("phone:"))
      fail(409, "native_operation_unavailable");
    return bot;
  }
  async function disconnect() {
    if (!remote) return;
    remote.controller.abort();
    remote = null;
    await bridge.revokeDevice(local);
  }
  function validConnection(connection) {
    const { workspaceId, botId, target } = connection;
    return allowed(workspaceId, botId).workspace === true && dockerTarget(workspaceId, currentBot(workspaceId, botId)) === target;
  }
  function verifyAfter(request, context) {
    try { authorize(request, context); }
    catch (error) { if (workbenchEffect(request.operation, request.input) === "write") error.outcomeUnknown = true; throw error; }
  }
  async function computer(request, bot, signal) {
    const { workspaceId, botId, operation } = request;
    const target = dockerTarget(workspaceId, bot);
    if (remote && (remote.workspaceId !== workspaceId || !validConnection(remote))) await disconnect();
    const same = remote && remote.workspaceId === workspaceId && remote.botId === botId && remote.target === target;
    if (operation === "computer.disconnect") {
      if (same) await disconnect();
      return { ok: true, connectedDocker: false };
    }
    if (operation === "computer.connect") {
      if (!target) fail(409, "workbench_bot_not_linked");
      if (remote && !same) fail(409, "native_control_in_use");
      if (!remote) remote = { workspaceId, botId, target, controller: new AbortController(), ready: false };
    } else if (!same || !remote.ready) {
      if (operation === "computer.status") return { kind: "mac", state: "running", screenAvailable: false, terminalAvailable: false,
        nativeControlsAvailable: false, connectedDocker: false, canConnectDocker: Boolean(target) };
      if (operation === "computer.browserPreview") return { state: "unavailable" };
      fail(409, "docker_computer_unavailable");
    }
    const connection = remote;
    const scope = signal ? AbortSignal.any([signal, connection.controller.signal]) : connection.controller.signal;
    const probe = operation === "computer.connect";
    try {
      const result = await bridge({ ...request, botId: target, operation: probe ? "computer.status" : operation }, local, scope);
      if (scope.aborted || remote !== connection || !validConnection(connection)) fail(409, "native_control_changed");
      if (probe && (result?.kind !== "docker" || result.nativeControlsAvailable !== true)) fail(409, "docker_computer_unavailable");
      if (probe && (result.nativeControlClaimVersion !== 1 || result.nativeControlHeartbeat !== true)) fail(409, "workbench_upgrade_required");
      if (probe) connection.ready = true;
      if (probe || operation === "computer.status") return { ...result, connectedDocker: true, canConnectDocker: true };
      return result;
    } catch (error) {
      if (workbenchEffect(operation, request.input) === "write" && (scope.aborted || error.message === "native_control_changed"))
        error.outcomeUnknown = true;
      if (probe && remote === connection) await disconnect();
      throw error;
    }
  }
  // A grant that disappeared while the model list was loading must stay withdrawn for this task.
  const resolving = new Set();
  function revokeBot(workspaceId, botId) {
    for (const entry of resolving)
      if (entry.workspaceId === workspaceId && entry.botId === botId) entry.grants.workspace = false;
    tasks.revokeBot(workspaceId, botId);
  }
  async function dispatch(request, context = {}) {
    const submitted = generation;
    const authorized = authorize(request, context);
    const { workspaceId, botId, operation, input } = request;
    const bot = operation === "task.start" ? structuredClone(authorized) : authorized;
    const { signal } = context;
    if (operation.startsWith("automation.") || operation.startsWith("account.")) {
      const result = await bridge(request, local, signal);
      if (operation === "automation.set" && !input.allowed) {
        for (const entry of resolving)
          if (entry.workspaceId === workspaceId) entry.grants[input.scope] = false;
        tasks.recheckGrants(workspaceId, input.scope);
      }
      if (operation === "automation.set" && input.scope === "workspace" && !input.allowed) {
        if (agentControl) withdraw(workspaceId, "workbench");
        await tasks.revokeDevice(local);
        await disconnect();
      }
      verifyAfter(request, context);
      return result;
    }
    if (remoteOperations.has(operation) || operation === "computer.connect" || operation === "computer.disconnect")
      return computer(request, bot, signal);
    const pending = operation === "task.start" && { workspaceId, botId, grants: { ...allowed(workspaceId, botId) } };
    const permits = scope => (!pending || pending.grants[scope] === true) && allowed(workspaceId, botId)[scope] === true;
    if (pending) resolving.add(pending);
    let models;
    try {
      models = modelOperations.has(operation) || input.lumiModelId ? await modelDriver.models() : [];
    } finally {
      if (pending) resolving.delete(pending);
    }
    authorize(request, context);
    if (submitted !== generation && modelOperations.has(operation)) fail(409, "agent_revision_stale");
    const result = await tasks(request, local, models, bot, permits, signal, context.conversationId);
    verifyAfter(request, context);
    return result;
  }
  async function tick() {
    if (closed || ticking) return ticking;
    ticking = (async () => {
      const workspace = roster();
      if (!permits("workbench")) return;
      const epoch = generation;
      const eligible = row => row.device === local && permits("mail_send") && generation === epoch;
      await bridge.sendDueMail(workspace.workspaceId,
        (_device, botId) => allowed(workspace.workspaceId, botId).macApps === true, eligible, recordDelivery);
      if (closed || roster().workspaceId !== workspace.workspaceId) return;
      if (!permits("routines") || generation !== epoch) return;
      await tasks.schedule(workspace.workspaceId, bots(workspace).filter(bot => !bot.archived),
        modelDriver.models, (id, device, botId) => device === local && epoch === generation && permits("routines") && permits("workbench") ? allowed(id, botId) : {});
    })();
    try { return await ticking; } finally { ticking = null; }
  }
  async function revoke(device, leaseId) {
    if (device !== local) return;
    if (leaseId !== undefined) return bridge.revokeDevice(local, leaseId);
    for (const entry of resolving) entry.grants.workspace = false;
    await tasks.revokeDevice(local);
    await disconnect();
  }
  function withdraw(workspaceId, key) {
    if (!["all", "workbench", "routines", "browser", "web_search", "web_fetch", "mail_send",
          "meeting_schedule", "mac_reminder_create"].includes(key)) return;
    generation++;
    const all = key === "all" || key === "workbench";
    if (all || key === "routines") {
      for (const item of tasks.running(workspaceId, local))
        tasks.stop(workspaceId, local, item.id, !all);
    } else {
      tasks.withdrawTools(workspaceId, local, name => !permitsTask(agentControl, name));
    }
    // Restoring a channel must never resubmit work the user withdrew.
    if (all || key === "mail_send") bridge.blockDeviceMail(local, workspaceId);
    const workspace = roster();
    if ((all || key === "routines") && workspace.workspaceId === workspaceId)
      tasks.pauseRoutines(workspaceId, bots(workspace), local);
  }
  return { authorize, dispatch, capabilities, tick, revoke, revokeBot, review, withdraw,
    running: workspaceId => tasks.running(workspaceId, local),
    stop: (workspaceId, id) => tasks.stop(workspaceId, local, id),
    setReceiptStore(store) { receipts = store; },
    start() { if (!closed && !timer) timer = setInterval(() => tick().catch(() =>
      log("[espa] workbench scheduler failed")), intervalMs).unref(); },
    async close() {
      closed = true;
      clearInterval(timer);
      try { await revoke(local); await ticking; } finally { ownedReceipts?.close(); }
    },
  };
}
