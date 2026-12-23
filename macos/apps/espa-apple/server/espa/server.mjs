// SPDX-License-Identifier: MIT
// ESPA server: one process on 127.0.0.1:39771 with OpenCode as the core.
// - Every chat turn runs as an OpenCode session (chat.mjs) with ESPA's tools: espa-web (search, page reading) and
//   espa-browser (Chromium GUI control with user takeover for logins).
// - The development host keeps messaging polling disabled and only exposes the catalog without an engine.
// Replaces the v1 Native Host and the v2 gateway (archived as tag espa-v1-v2-final-20261205).
import http from "node:http";
import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import { accessSync, constants, existsSync, mkdirSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, isAbsolute, join } from "node:path";
import { pathToFileURL } from "node:url";
import { botProfileStore, effectiveRoster, effectiveSections, fail, manageBot, manageSections } from "../../macos/agent/bots.mjs";
import { MANAGER_ORIGIN } from "../../macos/lumi/transport.mjs";
import { createCatalog, managedModelID } from "../../macos/lumi/catalog.mjs";
import { packageInstaller } from "../../macos/lumi/package-installer.mjs";
import { bundledPackageOptions } from "../../macos/lumi/package-catalog.mjs";
import { catalogHandler } from "./api/catalog.mjs";
import { identifier, uuid } from "./api/identity.mjs";
import { handleRuns } from "./api/runs.mjs";
import { executionCenter } from "../../macos/agent/extensions/execution.mjs";
import { createAgentControl } from "../../macos/agent/extensions/control.mjs";
import { handleModelDownloads } from "./api/model-downloads.mjs";
export { CAPABILITIES } from "./api/catalog.mjs";
import { readJSON, reply } from "./api/http.mjs";
import { assertBusiness, assertPublic, localModel } from "../../macos/agent/privacy-masking.mjs";
import { validWorkspaceMode } from "../../macos/agent/modes/index.mjs";
import { createChat, validTurn } from "../../macos/agent/chat.mjs";
import { validOperationRequest, validMailAccountRequest, validTaskRequest } from "../../macos/agent/chat-mail.mjs";
import { createChatMailAccounts } from "../../macos/agent/chat-mail-accounts.mjs";
import { createRobotConnections } from "../../macos/agent/robot-connections.mjs";
import { dispatchRobotTask, robotLabels } from "../../macos/agent/robot-tasks.mjs";
import { createServiceAccounts } from "../../macos/agent/service-accounts.mjs";
import { createMailSubmission } from "../../macos/agent/mail-submission.mjs";
import { serviceProviders } from "../../macos/agent/service-providers.mjs";
import { createChatRuns } from "../../macos/agent/chat-runs.mjs";
import { chatApprovalVersion, projectApprovalVersion } from "../../macos/agent/chat-approval.mjs";
import { chatCallIdentity, createToolReceiptStore } from "../../macos/agent/tool-receipts.mjs";
import { createChatToolBoundary } from "../../macos/agent/chat-tools.mjs";
import { openChatWeb } from "../../macos/agent/chat-web.mjs";
import { systemNetwork } from "../../macos/agent/web-proxy.mjs";
import { createMacWorkbench, workbenchEffect, workbenchOutcome } from "./api/workbench.mjs";
import { operationResponse, operationScope } from "./api/operation-response.mjs";
import { BROWSER_TOOLS, createAgentBrowser, sharedBrowserKey } from "../../macos/tools/agent-browser.mjs";
import { changeStore } from "../../macos/tools/changes.mjs";
import { createResourceReader } from "../../macos/tools/resources.mjs";
import { OpenCodeHarness, sessionStore } from "../../macos/agent/harness.mjs";
import { createHistorySelector } from "../../macos/agent/history-checkpoint.mjs";
import { createExcerptSelector, createTopicJudge } from "../../macos/agent/topic.mjs";
import { createWebSummary } from "../../macos/agent/chat-summary.mjs";
import { helperPath } from "../../macos/tools/wechat.mjs";
import { callTool as runWebTool, isChatWebTool } from "../../macos/tools/web-tools.mjs";
import { searchSources } from "../../macos/tools/web/search.mjs";
import { relayCompletion, RUNTIME_PATH } from "../../macos/lumi/runtime.mjs";
import { TEXT_TOOLS_PATH, createTextToolHandler } from "../../macos/lumi/text-tools.mjs";

const prefix = "/__dapa/native/v1/";
const INTERNAL_BROWSER = "/__espa/internal/browser";
const hash = (value) => createHash("sha256").update(value).digest();
// Manual Chromium panel input, validated exactly as the v1 Native Host did.
const manualBrowserActions = {
  preview: [[], ["tabId"]],
  navigate: [["url"], ["tabId"]],
  newTab: [[], ["url"]],
  selectTab: [["tabId"], []],
  closeTab: [["tabId"], []],
  back: [[], ["tabId"]],
  forward: [[], ["tabId"]],
  reload: [[], ["tabId"]],
  click: [["tabId", "frameId", "x", "y"], []],
  type: [["tabId", "frameId", "text"], []],
  key: [["tabId", "frameId", "key"], []],
  scroll: [["tabId", "frameId", "delta"], ["x", "y"]],
  frame: [[], ["tabId", "after"]],
  resize: [["width", "height"], ["tabId"]],
  move: [["tabId", "frameId", "x", "y"], []],
  down: [["tabId", "frameId", "x", "y"], []],
  up: [["tabId", "frameId", "x", "y"], []],
  show: [[], ["tabId"]],
  close: [[], []],
};

const strictIdentifier = (value) => typeof value === "string" && /^[A-Za-z0-9_-]{1,256}$/.test(value);
function validateManualBrowser(input) {
  if (typeof input.action !== "string" || !Object.hasOwn(manualBrowserActions, input.action))
    fail(400, "invalid_workbench_request");
  const [required, optional] = manualBrowserActions[input.action];
  const keys = Object.keys(input).filter((key) => key !== "action" && key !== "surface");
  if (!required.every((key) => Object.hasOwn(input, key)) ||
      keys.some((key) => !required.includes(key) && !optional.includes(key)) ||
      (Object.hasOwn(input, "surface") && input.surface !== true) ||
      (["frame", "resize", "move", "down", "up"].includes(input.action) && input.surface !== true)) fail(400, "invalid_workbench_request");
  if (["tabId", "frameId"].some((key) => Object.hasOwn(input, key) && !strictIdentifier(input[key])) ||
      (Object.hasOwn(input, "url") && (typeof input.url !== "string" || !input.url ||
        Buffer.byteLength(input.url) > 2048 || /\p{Cc}/u.test(input.url))) ||
      (Object.hasOwn(input, "text") && (typeof input.text !== "string" ||
        Buffer.byteLength(input.text) > 2048 || /[\p{Cc}\p{Bidi_Control}]/u.test(input.text))) ||
      (Object.hasOwn(input, "key") && !strictIdentifier(input.key) &&
        !(input.surface && ["Shift+Tab", "Meta+A", "Control+A"].includes(input.key))) ||
      (Object.hasOwn(input, "after") && (!Number.isSafeInteger(input.after) || input.after < 0)) ||
      (input.action === "resize" && (!Number.isSafeInteger(input.width) || !Number.isSafeInteger(input.height) ||
        input.width < 320 || input.width > 1440 || input.height < 240 || input.height > 1000)) ||
      ["x", "y", "delta"].some((key) => Object.hasOwn(input, key) && !Number.isFinite(input[key])) ||
      (input.action === "scroll" && Object.hasOwn(input, "x") !== Object.hasOwn(input, "y")))
    fail(400, "invalid_workbench_request");
}

export function createServer({ nativeLaunchId, agentControl, agentReady, token, internalToken, roster, profiles, catalog, chat, browser, engine, humanSessions,
  resources = async () => ({ state: "unavailable" }), weixin = null, textTools = null, runsFile = ":memory:", receiptStore,
  web = runWebTool, webOptions, webSessionFactory, evidencePolicy, resolveWebProxy = process.platform === "darwin" ? systemNetwork : null,
  macWorkbench = null, installing = () => false, reserveMail, allowParallelSearch = true }) {
  const expected = hash("Bearer " + token);
  const expectedInternal = hash(internalToken);
  const manualScopes = new Map();
  const receipts = receiptStore ?? createToolReceiptStore(runsFile === ":memory:" ? ":memory:" : join(dirname(runsFile), "tool-receipts.sqlite"));
  // The isolated trial supplies its own adapter, including its source selection and evidence handling.
  const openWeb = web !== runWebTool && !webSessionFactory ? null :
    (owner, checkWorkspace, proxy, parallel, multiSource) =>
      openChatWeb(owner, webOptions, webSessionFactory, checkWorkspace, proxy, parallel, multiSource);
  // Ordinary streaming has its own provider list and never inherits /runs parallel consent.
  const openStream = openWeb && ((owner, check, project) => {
    if (owner.botId && !project) return openWeb(owner, check);
    const { first, fallback } = searchSources(webOptions ?? {});
    const sites = [...first, ...fallback].filter(id => id !== "baidu");
    return openChatWeb(owner, { ...webOptions, first: sites.slice(0, 1), fallback: sites.slice(1) }, webSessionFactory, check);
  });
  const fourSources = !!openWeb && webOptions?.first === undefined && webOptions?.fallback === undefined;
  const chatWebPolicy = fourSources && typeof resolveWebProxy === "function";
  const parallelSearch = chatWebPolicy && allowParallelSearch === true;
  const chatOperations = () => chatWebPolicy && chat && browser?.supportsChatMail === true ? ["mail_send"] : [];
  const mailAccounts = chatOperations().length && browser.supportsMailAccounts === true ?
    createChatMailAccounts({ browser, workspace: () => roster().workspaceId,
      directory: runsFile === ":memory:" ? null : dirname(runsFile) }) : null;
  const supportsAccounts = () => !!mailAccounts && browser.supportsMailAccounts === true && chatOperations().includes("mail_send");
  const robots = createRobotConnections({ workspace: () => roster().workspaceId,
    directory: runsFile === ":memory:" ? null : dirname(runsFile) });
  function robotGrant(turn, localServices) {
    if (!permits("robot") || !localServices || turn.coding || turn.chatOperations || turn.chatApprovalVersion !== 1 ||
        !turn.approvalMode || !turn.publicWebSearchEnabled || !Array.isArray(turn.localActions) ||
        !turn.localActions.includes("chat-app") || !turn.localActions.includes("robot")) return null;
    return robots.snapshot(turn.workspaceId, turn.botId);
  }
  const serviceAccounts = createServiceAccounts({ workspace: () => roster().workspaceId,
    directory: runsFile === ":memory:" ? null : dirname(runsFile), providers: serviceProviders });
  const inferenceAvailable = () => typeof catalog.inference?.complete === "function" && typeof catalog.inferenceToken === "function";
  const supportsSMTP = () => chatWebPolicy && !!chat && inferenceAvailable() && serviceAccounts.available();
  const smtp = createMailSubmission({ accounts: serviceAccounts, available: supportsSMTP, network: resolveWebProxy, reserveMail });
  const center = agentControl && executionCenter({ control: agentControl, receipts, robots, mailAccounts, serviceAccounts,
    smtp, macWorkbench, humanSessions, engine, supportsSMTP, supportsAccounts, chat });
  const permits = key => !agentControl || agentControl.permits(key);
  macWorkbench?.setReceiptStore?.(receipts);
  const dispatchChatTool = createChatToolBoundary(receipts, browser?.restoreMeeting);
  const tasks = {
    evidencePolicy,
    available: turn => turn?.chatMailChannel === "smtp" ? supportsSMTP() : supportsAccounts() && inferenceAvailable(),
    complete: (body, signal, observer) => catalog.inference.complete(body, catalog.inferenceToken(), signal, observer),
    read(active, operation, args, callId) {
      if (!active.durableRun || active.taskOnly || active.botId || active.projectKey || !active.webSession ||
          !["web_search", "web_fetch"].includes(operation) || !active.admission.allows(operation))
        throw new Error("read_unavailable");
      const invoke = () => active.webSession.call(active, operation, args, callId, active.signal);
      return active.webSession.track(dispatchChatTool(active, operation, args, callId, invoke, active.signal));
    },
    dispatch(active, { operation, callId, signal }, args) {
      if (!active.taskOnly || !active.admission.allows(operation)) throw new Error("task_unavailable");
      const read = operation === "web_search" || operation === "web_fetch";
      if (!read && operation !== "mail_send") throw new Error("invalid_task_operation");
      const invoke = () => {
        if (read) return active.webSession.call(active, operation, args, callId, signal);
        if (active.chatMail?.channel === "smtp") return smtp.send(active, args, signal);
        if (active.chatMail?.channel !== "webmail") throw new Error("invalid_mail_channel");
        return browser.call(operation, args, signal, active.engineSessionId);
      };
      const call = dispatchChatTool(active, operation, args, callId, invoke, signal);
      return read ? active.webSession.track(call) : call;
    },
  };
  let runs;

  const bots = () => {
    const workspace = roster();
    const local = profiles.read(workspace.workspaceId);
    const sections = effectiveSections(workspace, local);
    return { workspace, local, sections, roster: effectiveRoster(workspace, local, sections) };
  };

  let readyWorkspace;
  const handleCatalog = catalogHandler({ nativeLaunchId, agentControl, bots, roster, catalog, macWorkbench, agentReady, browserEngine: engine, fourSources, chatWebPolicy,
    parallelSearch, chatOperations, chat, robots, serviceAccounts, tasks, supportsSMTP, supportsAccounts, mailAccounts });

  function validateChat(turn, ordinary = false, local = false) {
    if (!validTurn(turn) || !validWorkspaceMode(turn, local)) fail(400, "invalid_turn");
    if ([turn, ...turn.messages].some(item => Object.keys(item).some(key =>
      /^(serviceAccount|credential|authorizationCode|password|smtp)/i.test(key)))) fail(400, "invalid_turn");
    if (turn.chatApprovalVersion !== undefined && turn.chatApprovalVersion !== chatApprovalVersion)
      fail(400, "invalid_chat_approval_version");
    if (turn.chatApprovalVersion !== undefined && turn.coding != null) fail(400, "invalid_chat_approval_scope");
    if (turn.workspaceApprovalVersion !== undefined) fail(400, "invalid_workspace_approval_scope");
    if (turn.projectApprovalVersion !== undefined) {
      if (turn.projectApprovalVersion !== projectApprovalVersion) fail(400, "invalid_project_approval_version");
      const project = turn.coding;
      if (!local || !turn.approvalMode || !project || typeof project !== "object" || Array.isArray(project) ||
          Object.keys(project).some(key => !["mode", "directory"].includes(key)) ||
          (project.mode !== undefined && !["build", "plan"].includes(project.mode)) ||
          (project.directory != null && typeof project.directory !== "string") ||
          (!project.mode && !project.directory)) fail(400, "invalid_project_approval_scope");
      if (!chat?.supportsProjectApproval) fail(409, "project_approval_unavailable");
    }
    if (turn.publicWebSearchEnabled !== undefined && typeof turn.publicWebSearchEnabled !== "boolean") fail(400, "invalid_web_search_setting");
    if (turn.webCitationVersion !== undefined && (turn.webCitationVersion !== 1 || !ordinary ||
        turn.workspaceMode !== "chat" || turn.publicWebSearchEnabled !== true)) fail(400, "invalid_web_citation_version");
    if (turn.webPageIcons !== undefined && (turn.webPageIcons !== true || turn.webCitationVersion !== 1 ||
        turn.webNetworkMode !== "follow" || turn.approvalMode !== "auto")) fail(400, "invalid_web_page_icons");
    if (turn.webNetworkMode !== undefined && (!ordinary || !chatWebPolicy || turn.publicWebSearchEnabled !== true ||
        turn.webNetworkMode !== "follow")) fail(400, "invalid_web_network_mode");
    if (turn.webParallelSearch !== undefined && (!parallelSearch || turn.webParallelSearch !== true || turn.webNetworkMode !== "follow"))
      fail(400, "invalid_parallel_search");
    if (turn.webMultiSourceSearch !== undefined && (turn.webMultiSourceSearch !== true ||
        turn.webNetworkMode !== "follow" || !["chat", "epsa"].includes(turn.workspaceMode) ||
        turn.botId != null || turn.coding != null)) fail(400, "invalid_multi_source_search");
    if (turn.chatOperations !== undefined && (!ordinary || !validOperationRequest(turn, chatOperations())))
      fail(400, "invalid_chat_operations");
    const native = turn.chatMailChannel === "smtp";
    if ((turn.chatTaskVersion !== undefined || turn.chatTaskOperations !== undefined || turn.chatTaskSourcesVersion !== undefined) &&
        (!ordinary || !tasks.available(turn) || !validTaskRequest(turn, native ? ["mail_send"] : chatOperations())))
      fail(400, "invalid_chat_task");
    if (!validMailAccountRequest(turn, ordinary && (native ? supportsSMTP() : supportsAccounts())))
      fail(400, "invalid_mail_account_request");
    const { workspace, roster: list } = bots();
    if (turn.workspaceId !== workspace.workspaceId) fail(409, "workspace_changed");
    const bot = turn.botId ? list.find((b) => b.id === turn.botId) : null;
    if (turn.botId && !bot) fail(404, "unknown_bot");
    if (bot?.archived) fail(409, "bot_archived");
    if (!turn.modelId.startsWith("lumi-managed:") || !managedModelID.test(turn.modelId.slice("lumi-managed:".length)))
      fail(409, "model_unavailable");
  }

  async function workbench(req, res, request, pairedDevice, signal, lookup) {
    const workspace = roster();
    if (request.workspaceId !== workspace.workspaceId) fail(409, "workspace_changed");
    if (request.operation !== "browser.manual") {
      const effect = workbenchEffect(request.operation, request.input);
      if (!macWorkbench || !effect) fail(409, "native_operation_unavailable");
      if (pairedDevice) fail(403, "mac_only");
      if (request.operation === "task.start" && ((request.input?.webMultiSourceSearch && !chatWebPolicy) ||
          (request.input?.webParallelSearch && !parallelSearch))) fail(400, "invalid_workbench_request");
      const context = { device: "local-mac", signal, conversationId: req.headers["x-espa-conversation-id"]?.toLowerCase() };
      await macWorkbench.authorize(request, context);
      const spec = { ...operationScope(req, request.workspaceId, request.botId, context.device),
        operation: request.operation, effect, args: request.input };
      if (lookup) {
        if (!req.headers["x-espa-call-id"]) fail(400, "invalid_tool_receipt_scope");
        const receipt = receipts.getMatching(spec);
        if (!receipt || receipt.operation !== request.operation) fail(404, "tool_receipt_not_found");
        return reply(res, 200, { receipt });
      }
      spec.review = macWorkbench.review?.(request);
      return operationResponse(res, receipts, spec, () => macWorkbench.dispatch(request, context),
        { classify: result => workbenchOutcome(request.operation, result) });
    }
    if (lookup) fail(404, "tool_receipt_not_found");
    const input = request.input;
    if (!input || typeof input !== "object" || Array.isArray(input)) fail(400, "invalid_workbench_request");
    validateManualBrowser(input);
    if (input.action !== "close" && !permits("browser")) fail(403, "agent_access_denied");
    if (!engine) fail(503, "native_browser_unavailable");
    const scope = sharedBrowserKey(workspace.workspaceId, null, null, pairedDevice ?? "local-mac");
    // The takeover panel of a chat ("chat-<uuid>") shows the agent's own Chromium tab.
    if (humanSessions.has(request.botId)) {
      const panel = humanSessions.get(request.botId);
      if (panel.conversationId && req.headers["x-espa-conversation-id"]?.toLowerCase() !== panel.conversationId.toLowerCase())
        fail(403, "browser_conversation_mismatch");
      if (pairedDevice || (panel.workspaceId ?? panel) !== workspace.workspaceId || input.surface !== true ||
          (panel.allowed && !panel.allowed()))
        fail(403, "native_browser_panel_requires_mac");
      // Panel input is logged by kind and outcome only (never typed text), to see why a click did not land.
      const logged = !["frame", "preview", "resize"].includes(input.action);
      try {
        const result = await engine.manual(request.botId, input, signal,
          { runId: request.botId, owner: request.botId, sharedWorkspace: panel.key ?? scope, chat: panel.chat,
            allowed: () => permits("browser") && humanSessions.get(request.botId) === panel && (!panel.allowed || panel.allowed()) });
        if (logged) console.log(`[espa][panel] ${input.action} ok`);
        return reply(res, 200, { result });
      } catch (error) {
        if (logged || input.action === "frame") console.log(`[espa][panel] ${input.action} failed`);
        throw error;
      }
    }
    if (request.botId !== "native-browser") fail(400, "invalid_workbench_request");
    const device = pairedDevice ?? "local-mac";
    if (input.action === "close") manualScopes.delete(device); else manualScopes.set(device, scope);
    return reply(res, 200, { result: await engine.manual(scope, input, signal, { sharedWorkspace: scope, allowed: () => input.action === "close" || permits("browser") }) });
  }

  // Health checks run before the installer commits. Defer external work until then.
  let retry;
  function activate() {
    if (installing()) return false;
    if (agentReady === false) return true;
    if (!runs) {
      runs = createChatRuns(runsFile, chat, openWeb, chatWebPolicy ? resolveWebProxy : null, chatOperations,
        (turn, sender) => turn.chatMailChannel === "smtp" ? smtp.resolve(turn, sender) :
          supportsAccounts() ? mailAccounts.resolve(turn, sender) : undefined, tasks);
      macWorkbench?.start();
      weixin?.start?.();
    }
    return true;
  }
  let admissions = 0;
  if (catalog?.packages) catalog.packages.busy = () => admissions > 0 || runs?.busy || chat?.currentTurn?.() || chat?.currentWebTurn?.();
  const server = http.createServer(async (req, res) => {
    const abort = new AbortController();
    res.once("close", () => { if (!res.writableFinished) abort.abort(); });
    const signal = abort.signal;
    try {
      if (req.headers.origin) return reply(res, 401, { error: "host_auth_required" });
      if (agentReady === false && catalog?.setupOnly && !req.url?.startsWith(prefix))
        return reply(res, 503, { error: "espa2_agent_disabled" });
      if (!activate() && !(req.method === "GET" && req.url === prefix + "local-catalog"))
        return reply(res, 503, { error: "release_pending" });
      if (req.url === RUNTIME_PATH + "/chat/completions" && req.method === "POST") {
        const authorization = String(req.headers.authorization ?? "");
        if (!catalog.inferenceToken || !timingSafeEqual(hash(authorization), hash("Bearer " + catalog.inferenceToken())))
          return reply(res, 401, { error: "inference_auth_required" });
        const active = chat.currentWebTurn?.();
        const body = await readJSON(req, 8 * 1024 * 1024);
        const observer = active?.observeInference?.(body?.model);
        return await relayCompletion(body, res, { baseURL: catalog.inference.baseURL, authorization, signal, observer,
          prepareModel: active?.prepareModel ?? localModel });
      }
      // OpenCode reaches LUMI's frontier runners through the text tool translator (its own LUMI key).
      if (req.url === TEXT_TOOLS_PATH && req.method === "POST" && textTools) {
        // The runner queue may outlive the originating turn. An unbound request gets no raw diagnostics.
        const active = chat.currentWebTurn?.();
        return await textTools(req, res, { privateRun: active?.durableRun !== false || !!active.botChat,
          observeInference: active?.observeInference, prepareModel: active?.prepareModel ?? localModel,
          prefix: active?.prefix });
      }
      // Both Mac MCP servers use this authenticated callback.
      if (req.url === INTERNAL_BROWSER) {
        if (req.method !== "POST" || !timingSafeEqual(expectedInternal, hash(String(req.headers["x-espa-internal"] ?? ""))))
          return reply(res, 401, { error: "internal_auth_required" });
        const input = await readJSON(req, 64 * 1024);
        const { tool, sessionId, callId: callbackId, args = {}, step } = input ?? {};
        if (input?.projectTool === true) {
          const gate = chat.currentTurn()?.projectApproval;
          if (!gate) return reply(res, 403, { allowed: false });
          return reply(res, 200, await gate.authorize(input, signal));
        }
        const isWeb = isChatWebTool(tool);
        const robot = robotLabels.has(tool);
        const active = isWeb ? chat.currentWebTurn() : chat.currentTurn();
        if (!active || active.taskOnly || (!isWeb && !robot && !BROWSER_TOOLS.includes(tool))) {
          return reply(res, 200, { isError: true, text: active ? "未知的浏览器工具。" : "工具只能在 ESPA 的对话中使用。" });
        }
        if (sessionId !== active.engineSessionId) {
          return reply(res, 200, { isError: true, text: "这个工具请求不属于当前对话轮次。" });
        }
        if (!callbackId) return reply(res, 200, { isError: true, text: "缺少本次工具调用标识。" });
        const { callId, engine: binding } = step || active.requiresEngineStep || active.projectKey ?
          chatCallIdentity(sessionId, step, callbackId) : { callId: callbackId };
        const toolSignal = AbortSignal.any([signal, active.signal, ...(robot && active.robots ? [active.robots.signal] : [])]);
        const invoke = () => {
          if (robot) return dispatchRobotTask(active, tool, args, callId, toolSignal);
          if (!isWeb) return browser.call(tool, args, toolSignal, sessionId);
          if (!active.webSession) {
            if (active.projectKey || (openWeb && (active.durableRun || active.botChat))) return { isError: true, text: "本轮没有已授权的联网会话。" };
            return web(tool, args, { signal: toolSignal, assertPublic: active.privacy?.assertPublic ?? assertPublic });
          }
          return active.webSession.call(active, tool, args, callId, toolSignal);
        };
        const task = dispatchChatTool(active, tool, args, callId, invoke, toolSignal, binding);
        const result = await (isWeb && active.webSession ? active.webSession.track(task) : task);
        return reply(res, 200, result);
      }
      if (!timingSafeEqual(expected, hash(req.headers.authorization ?? ""))) return reply(res, 401, { error: "host_auth_required" });
      const pairedDevice = req.headers["x-dapa-native-workbench-device"];
      const paired = pairedDevice !== undefined;
      const localServices = !paired && ["127.0.0.1", "::1", "::ffff:127.0.0.1"].includes(req.socket.remoteAddress);
      if (paired && !uuid.test(pairedDevice)) fail(400, "invalid_paired_device");
      const path = req.url?.startsWith(prefix) ? req.url.slice(prefix.length) : null;
      if (req.method === "GET" && ["catalog", "local-catalog"].includes(path) && !(agentReady === false && paired))
        return await handleCatalog(req, res, { path, paired, localServices });
      if (path === "model-downloads" && catalog?.packages) {
        if (!localServices) fail(403, "model_download_requires_mac");
        return await handleModelDownloads(req, res, { paired, catalog, roster, signal });
      }
      if (catalog?.packages && req.method === "POST" &&
          (["chat", "local-chat", "runs"].includes(path) || path?.startsWith("workbench"))) {
        if (catalog.packages.blocked) fail(409, "model_busy");
        admissions++;
        res.once("close", () => admissions--);
      }
      const setupReceipt = catalog?.setupOnly && localServices && path === "client-ready" && nativeLaunchId;
      if (agentReady === false && !setupReceipt) return reply(res, 503, { error: "espa2_agent_disabled" });
      if (path === null) return reply(res, 404, { error: "not_found" });

      if (path === "client-ready" && nativeLaunchId) {
        if (!localServices) fail(403, "mac_only");
        if (req.method === "POST") {
          const body = await readJSON(req, 1024);
          if (body?.launchId !== nativeLaunchId || body.workspaceId !== roster().workspaceId)
            fail(409, "wrong_launch");
          readyWorkspace = body.workspaceId;
        } else if (req.method !== "GET") fail(405, "method_not_allowed");
        const workspaceId = roster().workspaceId;
        return reply(res, 200, { ready: readyWorkspace === workspaceId, workspaceId, launchId: nativeLaunchId });
      }

      if (path === "agent-control" && agentControl) {
        if (!localServices) fail(403, "mac_only");
        if (req.method !== "POST") fail(405, "method_not_allowed");
        return reply(res, 200, await center.manage(await readJSON(req, 16 * 1024)));
      }
      if (path === "robot-connections") {
        if (!localServices) fail(403, "mac_only");
        if (req.method !== "POST") fail(405, "method_not_allowed");
        const input = await readJSON(req, 128 * 1024);
        if (input?.action === "enable" && !permits("robot")) fail(403, "agent_access_denied");
        return reply(res, 200, robots.manage(input));
      }
      if (path === "service-accounts") {
        if (!localServices) fail(403, "mac_only");
        if (req.method !== "POST") fail(405, "method_not_allowed");
        const input = await readJSON(req, 2048);
        const snapshot = serviceAccounts.manage(input);
        if (input.action !== "list") smtp.invalidate();
        return reply(res, 200, snapshot);
      }
      if (path === "smtp-verification" || path === "mail-submission") {
        if (!localServices) fail(403, "mac_only");
        if (req.method !== "POST") fail(405, "method_not_allowed");
        const input = await readJSON(req, path === "smtp-verification" ? 2048 : 384 * 1024);
        if (!permits("mail_send") && (path === "smtp-verification" || input.action !== "complete"))
          fail(403, "agent_access_denied");
        const result = path === "smtp-verification" ? await smtp.verify(input, signal) : await smtp.respond(input, signal);
        return reply(res, 200, result);
      }
      if (path === "chat-mail-accounts") {
        if (paired) fail(403, "mac_only");
        if (req.method !== "POST") fail(405, "method_not_allowed");
        const input = await readJSON(req, 2048);
        if (!permits("mail_send") && !["list", "cancel", "logout", "remove"].includes(input?.action))
          fail(403, "agent_access_denied");
        if (!mailAccounts || (!supportsAccounts() && !["list", "cancel", "logout", "remove"].includes(input?.action)))
          fail(503, "mail_accounts_unavailable");
        return reply(res, 200, await mailAccounts.manage(input, signal));
      }
      if (path === "runs" || path.startsWith("runs?") || path.startsWith("runs/"))
        return await handleRuns(req, res, { path, paired, signal, localServices, roster, runs, validateChat,
          robotGrant, receipts, browser });
      if ((path === "chat" || path === "local-chat") && req.method === "POST") {
        if (path === "local-chat" && paired) fail(403, "model_requires_mac");
        const turn = await readJSON(req, 40 * 1024 * 1024);
        validateChat(turn, false, path === "local-chat");
        return await chat.chat(req, res, turn, { paired, device: pairedDevice, local: path === "local-chat", openWeb: openStream, receipts,
          robots: robotGrant(turn, localServices && path === "local-chat") });
      }
      if (path === "local-action-result" && req.method === "POST") {
        if (paired) fail(403, "mac_only");
        const input = await readJSON(req, 384 * 1024);
        const id = typeof input?.id === "string" ? input.id.toLowerCase() : "";
        const nativeMail = input?.operation === "mail_send" && input.output !== "declined" &&
          chat.lookupProposal?.(input.runId, id)?.channel === "smtp";
        if (!chat.resolveProposal(id, input?.requestId, input?.output, input)) fail(409, "mac_action_expired");
        if (nativeMail) await smtp.ready(id);
        return reply(res, 200, { ok: true });
      }
      if ((path === "coding/changes" || path === "coding/revert") && req.method === "POST") {
        if (paired) fail(403, "mac_only");
        if (!permits("project")) fail(403, "agent_access_denied");
        const [status, value] = await chat.coding(path, await readJSON(req, 16 * 1024));
        return reply(res, status, value);
      }
      if (path === "resources" && req.method === "GET") return reply(res, 200, await resources());
      if ((path === "bot-profile" || path === "paired-bot-profile") && req.method === "POST") {
        const input = await readJSON(req, 512 * 1024);
        const pairedEditor = path === "paired-bot-profile";
        if (paired && !pairedEditor) fail(403, "mac_only");
        if (pairedEditor && !["read", "create", "update"].includes(input?.action)) fail(403, "bot_editor_action_not_allowed");
        const workspace = roster();
        if (workspace.workspaceId !== input?.workspaceId) fail(409, "workspace_changed");
        if (!["read", "create", "update", "duplicate", "archive", "restore"].includes(input.action)) fail(400, "invalid_bot_profile");
        const requested = input?.profile?.defaultModelId;
        const models = ["create", "update"].includes(input?.action) && identifier(requested) ? (await catalog.inventory()).ready : [];
        return await operationResponse(res, receipts, { ...operationScope(req, workspace.workspaceId, input.botId, pairedDevice ?? "local-mac"),
          operation: "bot." + input.action, effect: input.action === "read" ? "read" : "write", args: input },
          () => {
            const previous = input.action === "update" && bots().roster.find(b => b.id === input.botId);
            const result = manageBot(input, roster(), profiles, pairedEditor, new Set(models.map(({ id }) => id)));
            if (input.action === "archive" || (previous && bots().roster.find(b => b.id === input.botId)
                ?.disabledBuiltinTools?.some(name => !previous.disabledBuiltinTools?.includes(name)))) {
              chat.revokeBot(workspace.workspaceId, input.botId);
              macWorkbench?.revokeBot?.(workspace.workspaceId, input.botId);
            }
            if (macWorkbench && !paired) result.bot.workbenchLinked = true;
            return result;
          }, { flat: true });
      }
      if (path === "bot-sections" && req.method === "POST") {
        if (paired) fail(403, "mac_only");
        const input = await readJSON(req, 4096), workspace = roster();
        if (input?.workspaceId !== workspace.workspaceId) fail(409, "workspace_changed");
        if (!["create","remove","move","rename","reorder"].includes(input.action)) fail(400, "invalid_bot_section");
        return await operationResponse(res, receipts, { ...operationScope(req, workspace.workspaceId, input.botId, "local-mac"),
          operation: "section." + input.action, effect: "write", args: input },
          () => manageSections(input, workspace, profiles), { flat: true });
      }
      if (path === "model-downloads")
        return await handleModelDownloads(req, res, { paired, catalog, roster, signal });
      if (path.startsWith("weixin/")) {
        if (!weixin) fail(404, "not_found");
        if (paired) fail(403, "weixin_requires_mac");
        if (path === "weixin/status" && req.method === "GET") return reply(res, 200, await weixin.statusPayload());
        if (req.method !== "POST") fail(405, "method_not_allowed");
        if (path === "weixin/login") { await weixin.startLogin(); return reply(res, 200, await weixin.statusPayload()); }
        if (path === "weixin/logout") { weixin.logout(); return reply(res, 200, await weixin.statusPayload()); }
        if (path === "weixin/config") { weixin.updateConfig(await readJSON(req, 8192)); return reply(res, 200, await weixin.statusPayload()); }
        return reply(res, 404, { error: "not_found" });
      }
      if ((path === "workbench" || path === "workbench/receipt") && req.method === "POST") {
        const request = await readJSON(req, 24 * 1024 * 1024);
        if (!request || !identifier(request.workspaceId) || !identifier(request.botId) || typeof request.operation !== "string")
          fail(400, "invalid_workbench_request");
        return await workbench(req, res, request, pairedDevice, signal, path === "workbench/receipt");
      }
      if ((path === "workbench-device-revoked" || path === "workbench-control-disconnected") && req.method === "POST") {
        if (paired) fail(403, "mac_only");
        const input = await readJSON(req, 1024);
        if (!uuid.test(input?.deviceId ?? "")) fail(400, "invalid_paired_device");
        if (path === "workbench-device-revoked") chat.revokeDevice(input.deviceId);
        await macWorkbench?.revoke(input.deviceId, path === "workbench-control-disconnected" ? input.leaseId : undefined);
        if (path === "workbench-device-revoked") {
          weixin?.revokePhone?.(input.deviceId);
          const manual = manualScopes.get(input.deviceId);
          if (manual) {
            manualScopes.delete(input.deviceId);
            await engine?.release?.(manual);
          }
        }
        return reply(res, 200, { ok: true });
      }
      return reply(res, 404, { error: "not_found" });
    } catch (error) {
      if (res.destroyed) return;
      const status = error.status ?? 503;
      const code = error.status ? error.message : "mac_host_unavailable";
      if (!error.status) {
        const route = req.url === TEXT_TOOLS_PATH ? "text-tools" : req.url === INTERNAL_BROWSER ? "tool-callback" :
          req.url?.startsWith(prefix + "runs") ? "runs" : null;
        if (route) console.error(new Date().toISOString(), "[espa] request failed:", route);
        else console.error(new Date().toISOString(), "[espa] request failed");
      }
      if (res.headersSent) { if (!res.writableEnded) res.end(JSON.stringify({ type: "error", error: code }) + "\n"); }
      else reply(res, status, { error: code });
    }
  });
  server.once("listening", function start() {
    if (!activate()) retry = setTimeout(start, 500);
  });
  server.resourcesClosed = new Promise(resolve => server.once("close", resolve)).then(async () => {
    clearTimeout(retry);
    smtp.invalidate();
    agentControl?.close();
    robots.close();
    await mailAccounts?.close();
    await runs?.close();
    try { await macWorkbench?.close(); }
    finally { if (!receiptStore) receipts.close(); }
  });
  return server;
}

async function chromiumEngine(profileRoot) {
  const executablePath = process.env.DAPA_NATIVE_CHROMIUM_EXECUTABLE;
  const playwrightEntry = process.env.DAPA_NATIVE_PLAYWRIGHT_ENTRY;
  try {
    if (!isAbsolute(executablePath ?? "") || !isAbsolute(playwrightEntry ?? "")) throw new Error("not configured");
    accessSync(executablePath, constants.X_OK);
    accessSync(playwrightEntry, constants.R_OK);
    const { createChromiumBrowser, macLoopbackHTTPProxy } = await import("../../macos/tools/chromium-browser.mjs");
    return createChromiumBrowser({ assertPublic, executablePath, loadPlaywright: () => import(pathToFileURL(playwrightEntry).href),
      profileRoot, upstreamProxy: macLoopbackHTTPProxy, resolveMailNetwork: systemNetwork });
  } catch (error) {
    console.error("[espa] Chromium runtime unavailable");
    return null;
  }
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  const log = (...parts) => console.log(new Date().toISOString(), "[espa]", ...parts);
  const support = dirname(homedir());
  if (process.env.ESPA2_PROFILE !== "mac-dev" || !support.endsWith("/ESPA2-Dev") ||
      homedir() !== join(support, "home")) throw new Error("Start via ./espa2 start");
  const agentReady = process.env.ESPA2_AGENT === "1";
  const data = join(support, "NativeHost");
  const home = join(support, "Host");
  const port = 39771;
  mkdirSync(home, { recursive: true, mode: 0o700 });
  const token = readFileSync(join(data, "token"), "utf8").trim();
  if (!/^espa2_host_[0-9a-f]{64}$/.test(token)) throw new Error("Invalid ESPA2 host token");
  const internalToken = randomBytes(32).toString("hex");
  const roster = () => JSON.parse(readFileSync(join(data, "roster.json"), "utf8"));
  const profiles = botProfileStore(join(data, "profiles"));
  const managerOrigin = MANAGER_ORIGIN;
  const catalog = createCatalog({ supportDir: support, origin: managerOrigin });
  try {
    catalog.packageOptions = bundledPackageOptions();
  } catch {
    log("LUMI package catalog unavailable. Skipping package previews.");
  }
  if (process.env.ESPA2_MODEL_SETUP === "1") {
    if (agentReady) throw new Error("Model setup cannot run with an active agent");
    catalog.setupOnly = true;
    catalog.inventory = async () => ({ ready: [], unavailable: [] });
    delete catalog.download;
  }
  if (process.env.ESPA2_PACKAGE_FD) {
    await packageInstaller(Number(process.env.ESPA2_PACKAGE_FD), catalog);
    delete process.env.ESPA2_PACKAGE_FD;
  }
  const engine = agentReady && process.env.DAPA_NATIVE_PLAYWRIGHT_ENTRY ? await chromiumEngine(join(data, "browser-profile")) : null;
  const humanSessions = new Map();

  const harness = new OpenCodeHarness({
    binary: join(home, "engine", "espa-agent"),
    stateDir: join(home, "opencode"), port: 39790,
    getInferenceToken: catalog.inferenceToken,
    modelClient: { ...catalog.inference, baseURL: `http://127.0.0.1:${port}${RUNTIME_PATH}` },
    mcp: { internalURL: `http://127.0.0.1:${port}${INTERNAL_BROWSER}`, internalToken },
    textToolsURL: `http://127.0.0.1:${port}${TEXT_TOOLS_PATH.replace(/\/chat\/completions$/, "")}`,
  });
  harness.on("crash", async (info) => {
    log("opencode exited - restarting");
    await new Promise((resolve) => setTimeout(resolve, 1000));
    harness.start().catch((error) => log("opencode restart failed"));
  });
  if (agentReady) await harness.start(catalog.packages && !catalog.packages.ready ? [] : undefined);

  const botProfile = (workspaceId, botId) => {
    if (!botId) return null;
    try {
      const workspace = roster();
      if (workspace.workspaceId !== workspaceId) return null;
      return effectiveRoster(workspace, profiles.read(workspaceId)).find((b) => b.id === botId) ?? null;
    } catch { return null; }
  };
  const agentControl = agentReady ? createAgentControl(join(home, "agent-control.json"), () => roster().workspaceId) : null;
  const chat = createChat({ agentControl, harness, store: sessionStore(join(home, "sessions.json")), bot: botProfile,
    workspaceActive: (id) => roster().workspaceId === id,
    workspaceRoot: join(home, "opencode", "workspaces"), changes: changeStore(join(home, "changes")),
    models: async () => {
      const snapshot = await catalog.inventory();
      if (snapshot.error) fail(503, snapshot.error);
      const ready = snapshot.ready.map(m => ({ ...m, runtimeAPI: snapshot.runtimeAPI }));
      return ready.concat(snapshot.rejected ?? []);
    },
    selectExcerpts: createExcerptSelector({ modelClient: catalog.inference, token: catalog.inferenceToken }),
    selectHistory: createHistorySelector({ modelClient: catalog.inference, token: catalog.inferenceToken }),
    summarizeWeb: createWebSummary({ modelClient: catalog.inference, token: catalog.inferenceToken }),
    relatedTo: createTopicJudge({ modelClient: catalog.inference, token: catalog.inferenceToken }) });
  const browser = createAgentBrowser({ engine, currentTurn: chat.currentTurn, humanSessions, assertPublic, assertBusiness,
    wechatApp: helperPath(home) });
  const macWorkbench = agentReady ? createMacWorkbench({ agentControl, dataDir: data, roster, profiles, engine, managerOrigin, managerToken: catalog.managerToken }) : null;
  const server = createServer({ agentControl, agentReady, token, internalToken, roster, profiles, catalog, chat, browser, engine, humanSessions, macWorkbench,
    nativeLaunchId: process.env.ESPA2_NATIVE_LAUNCH_ID,
    installing: () => existsSync(join(support, ".releases", "pending.json")),
    resources: createResourceReader({ tokenReader: async () => null }), runsFile: join(home, "chat-runs.sqlite"),
    textTools: createTextToolHandler({
      onWebOmitted: (original, shown) => chat.currentWebTurn()?.webOmitted?.(original, shown),
      upstream: catalog.inference.baseURL + "/chat/completions",
      authorize: (header) => {
        try { return header === "Bearer " + catalog.inferenceToken(); } catch { return false; }
      },
      contextFor: (id) => harness.contexts?.[id] ?? 32768,
      log: (line) => log("[text-tools]", line),
    }) });
  server.listen(port, "127.0.0.1", () => log("listening on 127.0.0.1:" + port));

  const shutdown = async () => {
    server.close();
    server.closeAllConnections();
    await Promise.resolve(engine?.close?.()).catch(() => {});
    await harness.stop();
    await server.resourcesClosed;
    process.exit(0);
  };
  process.on("SIGTERM", shutdown);
  process.on("SIGINT", shutdown);
}
