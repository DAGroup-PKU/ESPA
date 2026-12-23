// SPDX-License-Identifier: MIT
// ESPA agent harness: runs a dedicated, isolated OpenCode 2 server and exposes a small client for it.
// OpenCode owns the agent loop (tool scheduling, retries, compaction, permissions); ESPA keeps its UI.
import { spawn } from "node:child_process";
import { EventEmitter } from "node:events";
import { randomBytes } from "node:crypto";
import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { projectTools } from "./project-approval.mjs";
import { runnerHistoryWindow } from "../lumi/text-tools.mjs";
import { robotTools } from "../tools/robot-schemas.mjs";
import { BROWSER_TOOLS } from "../tools/agent-browser.mjs";
import { chatWebTools } from "../tools/web-tools.mjs";
import { openCodeModel, openCodeProviders } from "../lumi/opencode.mjs";
import { createInferenceClient, inferenceTokenFromFile, MANAGER_ORIGIN } from "../lumi/transport.mjs";
export { LUMI_PREFIX, openCodeModel } from "../lumi/opencode.mjs";
export { inferenceToken } from "../lumi/transport.mjs";

// Each session adds only the tools admitted by the Mac Agent.
// Built-in web tools bypass ESPA's transport and the engine's question tool has no ESPA UI.
export const PERMISSION_POLICY = Object.freeze({
  "*": "deny",
  webfetch: "deny",
  websearch: "deny",
  question: "deny",
});

export const WEB_TOOLS_SERVER = "espa-web";
export const BROWSER_TOOLS_SERVER = "espa-browser";
const here = dirname(fileURLToPath(import.meta.url));

export function mcpConfig({ node = process.execPath, internalURL = "", internalToken = "" } = {}) {
  const env = { HOME: process.env.HOME ?? "", PATH: "/usr/bin:/bin:/usr/sbin:/sbin" };
  return {
    // Tools appear to the model directly (small local models call them far more reliably than via Code Mode).
    [WEB_TOOLS_SERVER]: { type: "local", command: [node, join(here, "../tools/web.mjs")], enabled: true, codemode: false,
      // A confirmation can use five minutes before the separately bounded search starts.
      timeout: 345_000, environment: { ...env, ESPA_INTERNAL_URL: internalURL, ESPA_INTERNAL_TOKEN: internalToken } },
    // Handoffs wait for the user, so this server's calls may take minutes.
    [BROWSER_TOOLS_SERVER]: { type: "local", command: [node, join(here, "../tools/browser-tools.mjs")], enabled: true, codemode: false,
      timeout: 330_000, environment: { ...env, ESPA_INTERNAL_URL: internalURL, ESPA_INTERNAL_TOKEN: internalToken } },
  };
}

export function buildConfig(lumiModels, tokenFile, mcp = mcpConfig(), textToolsURL = null, baseURL = MANAGER_ORIGIN + "/lumi/v1") {
  const plugin = join(here, "chat-steps");
  const tools = [...chatWebTools.map(({ name }) => WEB_TOOLS_SERVER + "_" + name),
    ...[...BROWSER_TOOLS, ...robotTools].map(name => BROWSER_TOOLS_SERVER + "_" + name)];
  const { ESPA_INTERNAL_URL: url, ESPA_INTERNAL_TOKEN: token } = mcp[WEB_TOOLS_SERVER]?.environment ?? {};
  const bind = !!url;
  return {
    $schema: "https://opencode.ai/config.json",
    ...openCodeProviders(lumiModels, tokenFile, textToolsURL, baseURL),
    compaction: { auto: true, background: false, buffer: "25%" },
    permission: { ...PERMISSION_POLICY, ...(bind && { "plugin.use": { [plugin]: "allow" } }) },
    ...(bind && { plugins: [{ package: plugin, options: { tools, projectTools, url, token } }] }),
    mcp,
    snapshots: false,
  };
}

export class OpenCodeHarness extends EventEmitter {
  constructor({ binary, stateDir, port = 39790, managerTokenFile, fetchImpl = fetch, mcp = {}, textToolsURL = null,
    modelClient = createInferenceClient({ fetchImpl }), getInferenceToken = () => inferenceTokenFromFile(managerTokenFile) } = {}) {
    super();
    this.setMaxListeners(0);
    this.binary = binary;
    this.stateDir = stateDir;
    this.port = port;
    this.origin = "http://127.0.0.1:" + port;
    this.getInferenceToken = getInferenceToken;
    this.fetch = fetchImpl;
    this.modelClient = modelClient;
    this.mcp = mcp;
    this.textToolsURL = textToolsURL;
    this.password = randomBytes(24).toString("hex");
    this.child = null;
    this.stopped = false;
  }

  get auth() { return "Basic " + Buffer.from("opencode:" + this.password).toString("base64"); }

  async start(discoveredModels) {
    mkdirSync(this.stateDir, { recursive: true, mode: 0o700 });
    const token = this.getInferenceToken();
    const tokenFile = join(this.stateDir, "lumi-inference-token");
    writeFileSync(tokenFile, token, { mode: 0o600 });
    // A new Mac has no models yet, and the model manager may still be starting: run with what is there now;
    // ensureModel() reloads the list when a chat asks for a model prepared later.
    const models = discoveredModels ?? await this.modelClient.models(token).catch(() => {
      console.error("[espa] LUMI model catalog unavailable");
      return [];
    });
    this.contexts = Object.fromEntries(models.filter((r) => typeof r?.id === "string")
      .map((r) => [r.id, runnerHistoryWindow(r, 8192)]));
    const config = buildConfig(models, tokenFile, mcpConfig(this.mcp), this.textToolsURL, this.modelClient.baseURL);
    this.config = config;
    const xdg = (name) => join(this.stateDir, "xdg", name);
    const env = {
      HOME: process.env.HOME, TMPDIR: process.env.TMPDIR, CFFIXED_USER_HOME: process.env.HOME, PATH: "/usr/bin:/bin:/usr/sbin:/sbin",
      XDG_DATA_HOME: xdg("data"), XDG_STATE_HOME: xdg("state"), XDG_CACHE_HOME: xdg("cache"), XDG_CONFIG_HOME: xdg("config"),
      OPENCODE_CONFIG_CONTENT: JSON.stringify(config),
      OPENCODE_SERVER_PASSWORD: this.password,
      OPENCODE_DISABLE_FREE_MODELS: "1", OPENCODE_DISABLE_MODELS_FETCH: "1", OPENCODE_DISABLE_AUTOUPDATE: "1",
      OPENCODE_DISABLE_CLAUDE_CODE: "1", OPENCODE_DISABLE_PROJECT_CONFIG: "1",
    };
    const workspaces = join(this.stateDir, "workspaces");
    mkdirSync(workspaces, { recursive: true, mode: 0o700 });
    this.child = spawn(this.binary, ["serve", "--hostname", "127.0.0.1", "--port", String(this.port)], {
      cwd: workspaces, env, stdio: ["ignore", "inherit", "inherit"],
    });
    this.child.once("exit", (code, signal) => {
      this.child = null;
      if (!this.stopped) this.emit("crash", { code, signal });
    });
    const deadline = Date.now() + 60_000;
    while (Date.now() < deadline) {
      try {
        const r = await this.fetch(this.origin + "/api/info", { headers: { Authorization: this.auth }, signal: AbortSignal.timeout(2000) });
        if (r.ok) { this.listen(); return; }
      } catch { /* starting */ }
      await new Promise((resolve) => setTimeout(resolve, 300));
    }
    throw new Error("opencode_start_timeout");
  }

  async api(method, path, body, signal) {
    // Opening a new project can take longer than ordinary session requests.
    const timeout = method === "POST" && path === "/api/session" ? 300_000 : 60_000;
    const deadline = AbortSignal.timeout(timeout);
    const response = await this.fetch(this.origin + path, {
      method,
      headers: { Authorization: this.auth, ...(body === undefined ? {} : { "Content-Type": "application/json" }) },
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: signal ? AbortSignal.any([signal, deadline]) : deadline,
    });
    const text = await response.text();
    if (!response.ok) {
      const error = new Error("opencode_" + response.status + ": " + text.slice(0, 300));
      error.status = response.status;
      throw error;
    }
    return text ? JSON.parse(text) : null;
  }

  // One global event stream, re-emitted per session id ("session:<id>") and for permissions.
  listen() {
    if (this.stopped) return;
    const controller = new AbortController();
    this.eventAbort = controller;
    (async () => {
      try {
        const response = await this.fetch(this.origin + "/api/event", {
          headers: { Authorization: this.auth, Accept: "text/event-stream" }, signal: controller.signal,
        });
        const decoder = new TextDecoder();
        let buffer = "";
        for await (const chunk of response.body) {
          buffer += decoder.decode(chunk, { stream: true });
          let index;
          while ((index = buffer.indexOf("\n")) >= 0) {
            const line = buffer.slice(0, index).replace(/\r$/, "");
            buffer = buffer.slice(index + 1);
            if (!line.startsWith("data:")) continue;
            let event;
            try { event = JSON.parse(line.slice(5)); } catch { continue; }
            const sessionID = event?.data?.sessionID;
            if (typeof sessionID === "string") this.emit("session:" + sessionID, event);
          }
        }
      } catch { /* reconnect below */ }
      if (!this.stopped) setTimeout(() => this.listen(), 500);
    })();
  }

  /** True when the engine knows `id` (an OpenCode LUMI model key), restarting it once with a fresh model list if not. */
  get supportsProjectApproval() {
    return this.config?.plugins?.some(p => p.options?.projectTools === projectTools) === true;
  }

  /** OpenCode's { providerID, id } for an ESPA model id, from the running configuration. */
  modelRef(espaModelId) {
    const ref = openCodeModel(espaModelId);
    if (ref && this.config?.providers?.lumitext?.models?.[ref.id]) return { providerID: "lumitext", id: ref.id };
    return ref;
  }

  known(id) { return Boolean(this.config?.providers?.lumi?.models?.[id] || this.config?.providers?.lumitext?.models?.[id]); }

  async ensureModel(id, capacity) {
    // Only refresh when the catalog changes. Individual turns can use smaller windows.
    const current = () => this.known(id) && (!capacity || this.contexts?.["dapa/" + id] === capacity);
    if (current()) return true;
    this.reloading ??= (async () => {
      try {
        const token = this.getInferenceToken();
        const fresh = await this.modelClient.models(token);
        if (!fresh.some(row => row?.id === "dapa/" + id && (!capacity || runnerHistoryWindow(row) === capacity))) return;
        console.log("[espa] LUMI model or capacity changed, reloading the engine");
        await this.stop();
        this.stopped = false;
        await this.start(fresh);
      } finally { this.reloading = null; }
    })();
    await this.reloading;
    return current();
  }

  async stop() {
    this.stopped = true;
    this.eventAbort?.abort();
    if (this.child) {
      const child = this.child;
      child.kill("SIGTERM");
      await new Promise((resolve) => { child.once("exit", resolve); setTimeout(resolve, 5000); });
    }
  }
}

export { sessionStore } from "./chat-sessions.mjs";
