// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// ESPA agent harness: runs a dedicated, isolated OpenCode 2 server and exposes a small client for it.
// OpenCode owns the agent loop (tool scheduling, retries, compaction, permissions); ESPA keeps its UI.
import { spawn } from "node:child_process";
import { EventEmitter } from "node:events";
import { createHmac, randomBytes } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync, existsSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { isTextToolModel, realContext } from "./text-tools.mjs";

export const LUMI_PREFIX = "lumi-managed:";

// Everything runs by default. Shell commands and work outside the session folder are "ask" so that ESPA can show
// its own approval card when the user chose "每步确认"; in the default "自动执行" mode the chat layer answers every
// ask with "once" immediately. Web access goes only through ESPA's own MCP tools (espa-web, espa-browser): the
// engine's built-in web tools use foreign search APIs and an unguarded fetch, so they stay off. The engine's
// "question" tool has no ESPA UI and is off too.
export const PERMISSION_POLICY = Object.freeze({
  "*": "allow",
  shell: "ask",
  external_directory: "ask",
  doom_loop: "ask",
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
    [WEB_TOOLS_SERVER]: { type: "local", command: [node, join(here, "web-tools.mjs")], enabled: true, codemode: false,
      timeout: 45_000, environment: env },
    // Handoffs wait for the user, so this server's calls may take minutes.
    [BROWSER_TOOLS_SERVER]: { type: "local", command: [node, join(here, "browser-tools.mjs")], enabled: true, codemode: false,
      timeout: 330_000, environment: { ...env, ESPA_INTERNAL_URL: internalURL, ESPA_INTERNAL_TOKEN: internalToken } },
  };
}

export function inferenceToken(managerToken) {
  return createHmac("sha256", managerToken).update("dapa-lumi-inference-v1").digest("hex");
}

// ESPA "lumi-managed:dapa/qwen3.8-flash-next" <-> OpenCode { providerID: "lumi", id: "qwen3.8-flash-next" }
export function openCodeModel(espaModelId) {
  if (typeof espaModelId !== "string" || !espaModelId.startsWith(LUMI_PREFIX + "dapa/")) return null;
  const id = espaModelId.slice((LUMI_PREFIX + "dapa/").length);
  return /^[A-Za-z0-9._-]{1,128}$/.test(id) ? { providerID: "lumi", id } : null;
}

// textToolsURL: ESPA's translator for frontier runners (text-tools.mjs); those models get their own provider.
// Context, one source: every model's window is what the model manager reports (lumi /v1/models context_length, capped
// by RUNNER_CONTEXT where an engine is compiled for less). OpenCode gets that real window and compacts the history
// into a summary before it fills (COMPACTION); text-tools, the App's context ring and the reply reserve derive from
// the same number. Only windows too small for OpenCode's own prompt (GLM 4K/512) are widened for OpenCode, and the
// translator alone fits them.
const SMALL_WINDOW = 16384;
export const COMPACTION = {
  auto: true,
  // A local runner does one request at a time: a summary written in the background would hold it up.
  background: false,
  // Compact at 75% full, leaving room for the reply and the next tool result.
  buffer: "25%",
};

// lumiURL: where OpenCode reaches the ordinary LUMI models. ESPA passes its measuring proxy (text-tools.mjs
// MEASURE_PREFIX), which forwards unchanged and records what each prompt is made of for the App's context ring.
export function buildConfig(lumiModels, tokenFile, mcp = mcpConfig(), textToolsURL = null, lumiURL = "http://127.0.0.1:8767/lumi/v1") {
  const models = {};
  const textModels = {};
  for (const row of lumiModels) {
    if (typeof row?.id !== "string" || !row.id.startsWith("dapa/")) continue;
    const key = row.id.slice(5);
    if (!/^[A-Za-z0-9._-]{1,128}$/.test(key)) continue;
    // The runner's real limit, so OpenCode compacts the history before it overflows.
    const context = realContext(row.id, Number.isInteger(row.context_length) && row.context_length > 0 ? row.context_length : 8192);
    const text = Boolean(textToolsURL && isTextToolModel(row));
    // OpenCode measures its own, much longer harness prompt: with a real 4K/8K window it compacted at the first
    // message, costing a whole extra generation (~15 minutes on DeepSeek V4 Pro) before the reply even started.
    (text ? textModels : models)[key] = {
      modelID: row.id,
      name: row.display_name || key,
      capabilities: { tools: true, input: row.vision === true ? ["text", "image"] : ["text"], output: ["text"] },
      limit: { context: text && context < SMALL_WINDOW ? 4 * SMALL_WINDOW : context,
        output: Math.max(256, Math.min(32768, Math.floor(context / 4))) },
    };
  }
  const first = Object.keys(models)[0];
  const firstText = Object.keys(textModels)[0];
  return {
    $schema: "https://opencode.ai/config.json",
    ...(first ? { model: "lumi/" + first } : firstText ? { model: "lumitext/" + firstText } : {}),
    providers: {
      lumi: {
        name: "LUMI (ESPA local)",
        package: "@opencode/ai/providers/openai-compatible",
        settings: { baseURL: lumiURL, apiKey: "{file:" + tokenFile + "}" },
        models,
      },
      ...(Object.keys(textModels).length ? { lumitext: {
        name: "LUMI frontier (ESPA text tools)",
        package: "@opencode/ai/providers/openai-compatible",
        settings: { baseURL: textToolsURL, apiKey: "{file:" + tokenFile + "}" },
        models: textModels,
      } } : {}),
    },
    permission: { ...PERMISSION_POLICY },
    compaction: { ...COMPACTION },
    mcp,
    // File snapshots per turn: ESPA's change list and "undo this turn" are built on them.
    snapshots: true,
  };
}

export class OpenCodeHarness extends EventEmitter {
  constructor({ binary, stateDir, port = 8790, managerTokenFile, fetchImpl = fetch, mcp = {}, textToolsURL = null,
    lumiURL = "http://127.0.0.1:8767/lumi/v1" } = {}) {
    super();
    this.setMaxListeners(0);
    this.binary = binary;
    this.stateDir = stateDir;
    this.port = port;
    this.origin = "http://127.0.0.1:" + port;
    this.managerTokenFile = managerTokenFile;
    this.fetch = fetchImpl;
    this.mcp = mcp;
    this.textToolsURL = textToolsURL;
    this.lumiURL = lumiURL;
    this.password = randomBytes(24).toString("hex");
    this.child = null;
    this.stopped = false;
  }

  get auth() { return "Basic " + Buffer.from("opencode:" + this.password).toString("base64"); }

  async lumiModels(token) {
    const response = await this.fetch("http://127.0.0.1:8767/lumi/v1/models", {
      headers: { Authorization: "Bearer " + token }, signal: AbortSignal.timeout(20_000),
    });
    if (!response.ok) throw new Error("lumi_models_" + response.status);
    return (await response.json()).data ?? [];
  }

  async start() {
    mkdirSync(this.stateDir, { recursive: true, mode: 0o700 });
    const token = inferenceToken(readFileSync(this.managerTokenFile, "utf8").trim());
    const tokenFile = join(this.stateDir, "lumi-inference-token");
    writeFileSync(tokenFile, token, { mode: 0o600 });
    // A new Mac has no models yet, and the model manager may still be starting: run with what is there now;
    // ensureModel() reloads the list when a chat asks for a model prepared later.
    const models = await this.lumiModels(token).catch((error) => { console.error("[espa] LUMI models unavailable:", error.message); return []; });
    this.contexts = Object.fromEntries(models.filter((r) => typeof r?.id === "string")
      .map((r) => [r.id, realContext(r.id, Number.isInteger(r.context_length) ? r.context_length : 8192)]));
    const config = buildConfig(models, tokenFile, mcpConfig(this.mcp), this.textToolsURL, this.lumiURL);
    this.config = config;
    const xdg = (name) => join(this.stateDir, "xdg", name);
    const env = {
      HOME: process.env.HOME, PATH: "/usr/bin:/bin:/usr/sbin:/sbin",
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

  async api(method, path, body) {
    // Opening a session in a new project folder makes OpenCode snapshot the folder first; allow for it.
    const timeout = method === "POST" && path === "/api/session" ? 300_000 : 60_000;
    const response = await this.fetch(this.origin + path, {
      method,
      headers: { Authorization: this.auth, ...(body === undefined ? {} : { "Content-Type": "application/json" }) },
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: AbortSignal.timeout(timeout),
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
  /** OpenCode's { providerID, id } for an ESPA model id, from the running configuration. */
  modelRef(espaModelId) {
    const ref = openCodeModel(espaModelId);
    if (ref && this.config?.providers?.lumitext?.models?.[ref.id]) return { providerID: "lumitext", id: ref.id };
    return ref;
  }

  known(id) { return Boolean(this.config?.providers?.lumi?.models?.[id] || this.config?.providers?.lumitext?.models?.[id]); }

  async ensureModel(id) {
    if (this.known(id)) return true;
    this.reloading ??= (async () => {
      try {
        const token = inferenceToken(readFileSync(this.managerTokenFile, "utf8").trim());
        const fresh = await this.lumiModels(token).catch(() => []);
        if (!fresh.some((row) => row?.id === "dapa/" + id)) return;
        console.log("[espa] new LUMI model prepared, reloading the engine");
        await this.stop();
        this.stopped = false;
        await this.start();
      } finally { this.reloading = null; }
    })();
    await this.reloading;
    return this.known(id);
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

// Conversation -> OpenCode session, persisted so ESPA chats keep their OpenCode history across restarts.
export function sessionStore(file) {
  let data = {};
  try { if (existsSync(file)) data = JSON.parse(readFileSync(file, "utf8")); } catch { data = {}; }
  const save = () => writeFileSync(file, JSON.stringify(data), { mode: 0o600 });
  return {
    get: (conversationId) => data[conversationId],
    set(conversationId, value) { data[conversationId] = { ...data[conversationId], ...value }; save(); },
  };
}
