// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// ESPA server: one process on 127.0.0.1:8771 with OpenCode as the core.
// - Every chat turn runs as an OpenCode session (chat.mjs) with ESPA's tools: espa-web (search, page reading) and
//   espa-browser (Chromium GUI control with user takeover for logins).
// - Bots, catalog, resources, model downloads/trials and WeChat iLink are served here directly.
// Replaces the v1 Native Host and the v2 gateway (archived as tag espa-v1-v2-final-20261205).
import http from "node:http";
import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import { accessSync, constants, mkdirSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { isAbsolute, join } from "node:path";
import { pathToFileURL } from "node:url";
import { availableTools, botProfileStore, effectiveRoster, effectiveSections, fail, manageBot, manageSections, rosterEntry } from "./bots.mjs";
import { catalogModel, createCatalog, managedModelID, readJSON, reply, replyCatalog } from "./catalog.mjs";
import { createChat, validTurn } from "./chat.mjs";
import { createAgentBrowser, googleBrowserKey, googleSignInFor, isGoogleSignInURL, sharedBrowserKey } from "./agent-browser.mjs";
import { changeStore } from "./changes.mjs";
import { createResourceReader } from "./resources.mjs";
import { OpenCodeHarness, inferenceToken, sessionStore } from "./harness.mjs";
import { createTopicJudge } from "./topic.mjs";
import { createWeixinIlinkService, weixinAPNsSender } from "./weixin-ilink.mjs";
import { helperPath } from "./wechat.mjs";
import { MEASURE_PREFIX, TEXT_TOOLS_PATH, createMeasuredProxy, createTextToolHandler, persistContexts } from "./text-tools.mjs";

const prefix = "/__dapa/native/v1/";
const INTERNAL_BROWSER = "/__espa/internal/browser";
const PANEL_USER_ACTIONS = new Set(["preview", "navigate", "newTab", "selectTab", "back", "forward", "reload", "click", "key", "show"]);
const hash = (value) => createHash("sha256").update(value).digest();
const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/;
const identifier = (v) => typeof v === "string" && v.length > 0 && v.length <= 256 && !/[\x00-\x1f]/.test(v);

// Catalog flags the ESPA app reads. Features that moved to OpenCode are announced; the Bot task workbench,
// routines and phone inference come back in the next step of the rewrite, so they are off here.
export const CAPABILITIES = Object.freeze({
  nativeWorkbench: true, hostResources: true, macLocalActions: true, macBrowserOpening: false,
  macChatBrowserTools: true, macChatAgentTools: true, macDailyApps: false, macChatBrowserPreview: false,
  modelDownloads: true, modelFolderImports: true, modelTrials: true,
  localTaskEngine: false, nativePhoneInference: false, nativePhoneWorkSelections: false, nativeBrowser: true,
  nativeWebSearch: false, nativeWorkbenchLink: false,
  botManagement: true, pairedBotEditor: true, botAvatarPhotos: true, botDefaultModel: true, botLifecycle: true,
  botSections: true, botReordering: true, codingAgent: true, agentEngine: "opencode", approvalModes: true,
});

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

export function createServer({ token, internalToken, roster, profiles, catalog, chat, browser, engine, humanSessions,
  resources = async () => ({ state: "unavailable" }), weixin = null, textTools = null, measured = null }) {
  const expected = hash("Bearer " + token);
  const expectedInternal = hash(internalToken);
  const manualScopes = new Map();

  const bots = () => {
    const workspace = roster();
    const local = profiles.read(workspace.workspaceId);
    const sections = effectiveSections(workspace, local);
    return { workspace, local, sections, roster: effectiveRoster(workspace, local, sections) };
  };

  async function buildCatalog() {
    const { workspace, sections, roster: list } = bots();
    const models = await catalog.inventory();
    return { workspaceId: workspace.workspaceId, bots: list.map((b) => rosterEntry(b)), models: models.ready.map(catalogModel),
      unavailableModels: models.unavailable.map(catalogModel), sections, tools: availableTools, ...CAPABILITIES };
  }

  async function workbench(req, res, request, pairedDevice, signal) {
    const workspace = roster();
    if (request.workspaceId !== workspace.workspaceId) fail(409, "workspace_changed");
    if (request.operation !== "browser.manual") fail(409, "native_operation_unavailable");
    const input = request.input;
    if (!input || typeof input !== "object" || Array.isArray(input)) fail(400, "invalid_workbench_request");
    validateManualBrowser(input);
    if (!engine) fail(503, "native_browser_unavailable");
    const scope = sharedBrowserKey(workspace.workspaceId);
    // The takeover panel of a chat ("chat-<uuid>") shows the agent's own Chromium tab.
    if (humanSessions.has(request.botId)) {
      if (pairedDevice || humanSessions.get(request.botId) !== workspace.workspaceId || input.surface !== true)
        fail(403, "native_browser_panel_requires_mac");
      // Panel input is logged by kind and outcome only (never typed text), to see why a click did not land.
      const logged = !["frame", "preview", "resize"].includes(input.action);
      try {
        const result = await engine.manual(request.botId, input, signal,
          { runId: request.botId, owner: request.botId, sharedWorkspace: scope });
        if (logged) console.log(`[espa][panel] ${input.action} ok`);
        return reply(res, 200, { result });
      } catch (error) {
        if (logged || input.action === "frame") console.log(`[espa][panel] ${input.action} failed: ${error?.code ?? error?.message ?? error}`);
        throw error;
      }
    }
    if (request.botId !== "native-browser") fail(400, "invalid_workbench_request");
    const device = pairedDevice ?? "local-mac";
    if (input.action === "close") manualScopes.delete(device); else manualScopes.set(device, scope);
    const result = await engine.manual(scope, input, signal, { sharedWorkspace: scope });
    // Google refuses sign-in in the panel's automated Chromium ("This browser or app may not be secure"). Open a normal
    // Chromium window on the Gmail profile instead; mail_send then finds Gmail signed in.
    // Only on the person's own actions (never on frame polling), so an open window is never closed mid sign-in.
    if (!pairedDevice && engine.signInWindow && PANEL_USER_ACTIONS.has(input.action) && isGoogleSignInURL(result?.page?.url)) {
      const key = googleBrowserKey(workspace.workspaceId);
      const open = engine.openSignInWindow?.(key);
      if (open) open.focus();
      else {
        console.log("[espa][panel] google sign-in page: opening sign-in window");
        void engine.signInWindow(key, googleSignInFor(result.page.url))
          .catch((error) => console.log(`[espa][panel] google sign-in window failed: ${error?.message ?? error}`));
      }
    }
    return reply(res, 200, { result });
  }

  return http.createServer(async (req, res) => {
    const abort = new AbortController();
    res.once("close", () => { if (!res.writableFinished) abort.abort(); });
    const signal = abort.signal;
    try {
      if (req.headers.origin) return reply(res, 401, { error: "host_auth_required" });
      // OpenCode reaches LUMI's frontier runners through the text tool translator (its own LUMI key).
      if (req.url === TEXT_TOOLS_PATH && req.method === "POST" && textTools) return await textTools(req, res);
      // OpenCode's ordinary LUMI models: forwarded unchanged to the model manager, each prompt measured for the ring.
      if (req.url.startsWith(MEASURE_PREFIX) && measured) return await measured(req, res);
      // OpenCode's espa-browser tools call back here with their own secret.
      if (req.url === INTERNAL_BROWSER) {
        if (req.method !== "POST" || !timingSafeEqual(expectedInternal, hash(String(req.headers["x-espa-internal"] ?? ""))))
          return reply(res, 401, { error: "internal_auth_required" });
        const input = await readJSON(req, 64 * 1024);
        return reply(res, 200, await browser.call(input?.tool, input?.args ?? {}, signal));
      }
      if (!timingSafeEqual(expected, hash(req.headers.authorization ?? ""))) return reply(res, 401, { error: "host_auth_required" });
      const pairedDevice = req.headers["x-dapa-native-workbench-device"];
      const paired = pairedDevice !== undefined;
      if (paired && !uuid.test(pairedDevice)) fail(400, "invalid_paired_device");
      const path = req.url?.startsWith(prefix) ? req.url.slice(prefix.length) : null;
      if (path === null) return reply(res, 404, { error: "not_found" });

      if ((path === "catalog" || path === "local-catalog") && req.method === "GET") {
        if (path === "local-catalog" && paired) fail(403, "model_requires_mac");
        const value = await buildCatalog();
        if (path !== "local-catalog") delete value.codingAgent;
        return replyCatalog(req, res, value);
      }
      if ((path === "chat" || path === "local-chat") && req.method === "POST") {
        if (path === "local-chat" && paired) fail(403, "model_requires_mac");
        const turn = await readJSON(req, 40 * 1024 * 1024);
        if (!validTurn(turn)) fail(400, "invalid_turn");
        const { workspace, roster: list } = bots();
        if (turn.workspaceId !== workspace.workspaceId) fail(409, "workspace_changed");
        const bot = turn.botId ? list.find((b) => b.id === turn.botId) : null;
        if (turn.botId && !bot) fail(404, "unknown_bot");
        if (bot?.archived) fail(409, "bot_archived");
        if (!turn.modelId.startsWith("lumi-managed:") || !managedModelID.test(turn.modelId.slice("lumi-managed:".length)))
          fail(409, "model_unavailable");
        return await chat.chat(req, res, turn, { paired, local: path === "local-chat" });
      }
      if (path === "local-action-result" && req.method === "POST") {
        const input = await readJSON(req, 384 * 1024);
        const id = typeof input?.id === "string" ? input.id.toLowerCase() : "";
        if (!chat.resolveProposal(id, input?.requestId, input?.output)) fail(409, "mac_action_expired");
        return reply(res, 200, { ok: true });
      }
      if ((path === "coding/changes" || path === "coding/revert") && req.method === "POST") {
        if (paired) fail(403, "mac_only");
        const [status, value] = await chat.coding(path, await readJSON(req, 16 * 1024));
        return reply(res, status, value);
      }
      if (path === "resources" && req.method === "GET") return reply(res, 200, await resources());
      if ((path === "bot-profile" || path === "paired-bot-profile") && req.method === "POST") {
        const input = await readJSON(req, 512 * 1024);
        const pairedEditor = path === "paired-bot-profile";
        if (pairedEditor && !["read", "create", "update"].includes(input?.action)) fail(403, "bot_editor_action_not_allowed");
        const requested = input?.profile?.defaultModelId;
        const models = ["create", "update"].includes(input?.action) && identifier(requested) ? (await catalog.inventory()).ready : [];
        return reply(res, 200, manageBot(input, roster(), profiles, pairedEditor, new Set(models.map(({ id }) => id))));
      }
      if (path === "bot-sections" && req.method === "POST") return reply(res, 200, manageSections(await readJSON(req, 4096), roster(), profiles));
      if (path === "model-downloads" || path === "model-trials") {
        if (req.method !== "POST") fail(405, "method_not_allowed");
        if (paired) fail(403, path === "model-downloads" ? "model_download_requires_mac" : "model_trial_requires_mac");
        const input = await readJSON(req, 8192);
        const workspaceId = roster().workspaceId;
        if (input?.workspaceId !== workspaceId) fail(409, "workspace_changed");
        const keys = Object.keys(input).sort().join(",");
        if (path === "model-downloads") {
          if (input.action === "catalog" && keys === "action,workspaceId") return reply(res, 200, await catalog.download("catalog", undefined, signal));
          if (input.action === "download" && keys === "action,modelId,workspaceId" && managedModelID.test(input.modelId ?? ""))
            return reply(res, 200, await catalog.download("download", { model: input.modelId }, signal));
          if (input.action === "import" && keys === "action,path,workspaceId" && typeof input.path === "string" && isAbsolute(input.path) &&
              Buffer.byteLength(input.path) <= 4096 && !/[\u0000-\u001f\u007f]/u.test(input.path))
            return reply(res, 200, await catalog.download("import", { path: input.path }, signal));
          fail(400, "invalid_model_download_request");
        }
        const validID = typeof input.id === "string" && uuid.test(input.id);
        if (input.action === "catalog" && keys === "action,workspaceId") return reply(res, 200, await catalog.trial("trials", undefined, signal, workspaceId));
        if (input.action === "run" && keys === "action,id,modelId,prompt,workspaceId" && validID && managedModelID.test(input.modelId ?? "") &&
            typeof input.prompt === "string" && input.prompt.trim() && Buffer.byteLength(input.prompt) <= 200)
          return reply(res, 200, await catalog.trial("trials/run", { id: input.id, modelId: input.modelId, prompt: input.prompt }, signal, workspaceId));
        if (["status", "cancel"].includes(input.action) && keys === "action,id,workspaceId" && validID)
          return reply(res, 200, await catalog.trial("trials/" + input.id + (input.action === "cancel" ? "/cancel" : ""),
            input.action === "cancel" ? {} : undefined, signal, workspaceId));
        fail(400, "invalid_model_trial_request");
      }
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
      if (path === "workbench" && req.method === "POST") {
        const request = await readJSON(req, 1024 * 1024);
        if (!request || !identifier(request.workspaceId) || !identifier(request.botId) || typeof request.operation !== "string")
          fail(400, "invalid_workbench_request");
        return await workbench(req, res, request, pairedDevice, signal);
      }
      if ((path === "workbench-device-revoked" || path === "workbench-control-disconnected") && req.method === "POST") {
        const input = await readJSON(req, 1024);
        if (!uuid.test(input?.deviceId ?? "")) fail(400, "invalid_paired_device");
        if (path === "workbench-device-revoked") {
          weixin?.revokePhone?.(input.deviceId);
          if (manualScopes.has(input.deviceId)) manualScopes.delete(input.deviceId);
        }
        return reply(res, 200, { ok: true });
      }
      return reply(res, 404, { error: "not_found" });
    } catch (error) {
      if (res.destroyed) return;
      const status = error.status ?? 503;
      const code = error.status ? error.message : "mac_host_unavailable";
      if (!error.status) console.error(new Date().toISOString(), "[espa] request failed:", req.url, String(error?.message ?? error).slice(0, 300));
      if (res.headersSent) { if (!res.writableEnded) res.end(JSON.stringify({ type: "error", error: code }) + "\n"); }
      else reply(res, status, { error: code });
    }
  });
}

async function chromiumEngine(profileRoot) {
  const executablePath = process.env.DAPA_NATIVE_CHROMIUM_EXECUTABLE;
  const playwrightEntry = process.env.DAPA_NATIVE_PLAYWRIGHT_ENTRY;
  try {
    if (!isAbsolute(executablePath ?? "") || !isAbsolute(playwrightEntry ?? "")) throw new Error("not configured");
    accessSync(executablePath, constants.X_OK);
    accessSync(playwrightEntry, constants.R_OK);
    const { createChromiumBrowser, macLoopbackHTTPProxy } = await import("./chromium-browser.mjs");
    return createChromiumBrowser({ executablePath, loadPlaywright: () => import(pathToFileURL(playwrightEntry).href),
      profileRoot, upstreamProxy: macLoopbackHTTPProxy });
  } catch (error) {
    console.error("[espa] Chromium runtime unavailable:", error.message);
    return null;
  }
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  const log = (...parts) => console.log(new Date().toISOString(), "[espa]", ...parts);
  const support = join(homedir(), "Library", "Application Support", "DAPA");
  const data = join(support, "NativeHost");          // bots, token, WeChat state, browser logins (kept from v1)
  const home = join(support, "ESPA-new");             // this server: engine, OpenCode state, sessions, changes
  const port = Number(process.env.ESPA_PORT ?? 8771);
  mkdirSync(home, { recursive: true, mode: 0o700 });
  const token = readFileSync(join(data, "token"), "utf8").trim();
  const internalToken = randomBytes(32).toString("hex");
  const roster = () => JSON.parse(readFileSync(join(data, "roster.json"), "utf8"));
  const profiles = botProfileStore(join(data, "profiles"));
  const catalog = createCatalog({ supportDir: support });
  const engine = await chromiumEngine(join(data, "browser-profile"));
  const humanSessions = new Map();

  const harness = new OpenCodeHarness({
    binary: process.env.ESPA_ENGINE ?? join(home, "engine", "espa-agent"),
    stateDir: join(home, "opencode"), port: Number(process.env.ESPA_OPENCODE_PORT ?? 18790),
    managerTokenFile: join(support, "local-model-manager", "token"),
    mcp: { internalURL: `http://127.0.0.1:${port}${INTERNAL_BROWSER}`, internalToken },
    textToolsURL: `http://127.0.0.1:${port}${TEXT_TOOLS_PATH.replace(/\/chat\/completions$/, "")}`,
    lumiURL: `http://127.0.0.1:${port}${MEASURE_PREFIX.replace(/\/$/, "")}`,
  });
  persistContexts(join(home, "context-reports.json"));
  harness.on("crash", async (info) => {
    log("opencode exited", JSON.stringify(info), "- restarting");
    await new Promise((resolve) => setTimeout(resolve, 1000));
    harness.start().catch((error) => log("opencode restart failed", error.message));
  });
  await harness.start();
  log("opencode ready, models:", Object.keys(harness.config.providers.lumi.models).join(", "));

  const botProfile = (workspaceId, botId) => {
    if (!botId) return null;
    try {
      const workspace = roster();
      if (workspace.workspaceId !== workspaceId) return null;
      return effectiveRoster(workspace, profiles.read(workspaceId)).find((b) => b.id === botId) ?? null;
    } catch { return null; }
  };
  const chat = createChat({ harness, store: sessionStore(join(home, "sessions.json")), bot: botProfile,
    workspaceRoot: join(home, "opencode", "workspaces"), changes: changeStore(join(home, "changes")),
    models: async () => (await catalog.inventory()).ready,
    relatedTo: createTopicJudge({ token: () => inferenceToken(catalog.managerToken()) }) });
  const browser = createAgentBrowser({ engine, currentTurn: chat.currentTurn, humanSessions, diagnosticsDir: join(home, "diagnostics"),
    wechatApp: helperPath(home) });
  // ESPA_DISABLE_WEIXIN: side-by-side test runs must not poll WeChat next to the live service (double replies).
  const weixin = process.env.ESPA_DISABLE_WEIXIN ? null : createWeixinIlinkService({ stateDir: data, hostPort: port, token, notifyPhone: weixinAPNsSender(),
    getCatalog: async () => {
      const workspace = roster();
      const local = profiles.read(workspace.workspaceId);
      const bots = effectiveRoster(workspace, local, effectiveSections(workspace, local)).map((b) => rosterEntry(b));
      return { workspaceId: workspace.workspaceId, bots, models: (await catalog.inventory()).ready.map(catalogModel) };
    } });
  const server = createServer({ token, internalToken, roster, profiles, catalog, chat, browser, engine, humanSessions,
    resources: createResourceReader(), weixin,
    textTools: createTextToolHandler({
      authorize: (header) => {
        try { return header === "Bearer " + inferenceToken(catalog.managerToken()); } catch { return false; }
      },
      contextFor: (id) => harness.contexts?.[id] ?? 32768,
      log: (line) => log("[text-tools]", line),
    }),
    measured: createMeasuredProxy({ contextFor: (id) => harness.contexts?.[id] ?? 32768 }) });
  server.listen(port, "127.0.0.1", () => { log("listening on 127.0.0.1:" + port); weixin?.start(); });

  const shutdown = async () => {
    server.close();
    weixin?.close();
    await Promise.resolve(engine?.close?.()).catch(() => {});
    await harness.stop();
    process.exit(0);
  };
  process.on("SIGTERM", shutdown);
  process.on("SIGINT", shutdown);
}
