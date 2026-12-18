// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Unified ESPA Web API Client
// Mode 1 ("host"):   Talks to ESPA Cross-Platform Host Backend (/__dapa/native/v1/*)
// Mode 2 ("direct"): Connects directly to any local OpenAI-compatible compute port (/v1/*)

const NATIVE_PREFIX = "/__dapa/native/v1/";

export function managedHost(settings) {
  return settings.connectionMode === "host" && (!settings.hostUrl || normalizeBase(settings.hostUrl) === location.origin);
}

function normalizeBase(url) {
  return String(url || "").trim().replace(/\/+$/, "");
}

function authHeaders(token, extra = {}) {
  const headers = { ...extra };
  if (token) headers["Authorization"] = `Bearer ${token}`;
  return headers;
}

export function utf8Bytes(str) {
  return new TextEncoder().encode(String(str || "")).length;
}

export class EspaApiClient {
  constructor(getConfig) {
    this.getConfig = getConfig;
  }

  get config() {
    return this.getConfig();
  }

  hostUrl(path) {
    if (managedHost(this.config)) return "/api/" + path;
    const base = normalizeBase(this.config.hostUrl);
    return `${base}${NATIVE_PREFIX}${path}`;
  }

  async requestHost(path, { method = "GET", body, signal } = {}) {
    const headers = authHeaders(this.config.hostToken, body ? { "Content-Type": "application/json" } : {});
    if (managedHost(this.config)) headers["x-espa-client"] = "workspace";
    const res = await fetch(this.hostUrl(path), {
      method,
      headers,
      body: body ? JSON.stringify(body) : undefined,
      signal,
    });
    const text = await res.text();
    let json = null;
    try { json = text ? JSON.parse(text) : {}; } catch { /* non-json */ }
    if (!res.ok) {
      const code = json?.error || `HTTP ${res.status}`;
      const err = new Error(code);
      err.status = res.status;
      err.payload = json;
      throw err;
    }
    return json;
  }

  async fetchCatalog(signal) {
    if (this.config.connectionMode === "direct") {
      return this.fetchDirectCatalog(signal);
    }
    if (managedHost(this.config)) {
      return this.requestHost("local-catalog", { signal });
    }
    return this.requestHost("local-catalog", { signal }).catch(() =>
      this.requestHost("catalog", { signal })
    );
  }

  async fetchDirectCatalog(signal) {
    const base = normalizeBase(this.config.directBaseUrl || "http://127.0.0.1:8080/v1");
    const res = await fetch(`${base}/models`, {
      headers: authHeaders(this.config.directApiKey),
      signal,
    });
    if (!res.ok) throw new Error(`算力端口响应失败 (${res.status})`);
    const data = await res.json();
    const list = Array.isArray(data?.data) ? data.data : [];
    const models = list.map((m) => ({
      id: m.id,
      name: m.id,
      engine: m.owned_by || "openai-compatible",
      providerName: base,
      providerKey: "direct",
      endpointUrl: base,
      format: m.weight_format || "OpenAI-Compatible",
      quantFormat: m.quant_format,
      tools: true,
      vision: Boolean(m.vision || /vl|vision|qwen36|muse/i.test(m.id)),
      availability: "ready",
    }));
    return {
      workspaceId: "direct-local",
      platform: "direct",
      hostName: base,
      bots: [],
      sections: [],
      models,
      unavailableModels: [],
      tools: ["datetime", "calculator"],
      hostResources: false,
      botManagement: false,
      nativeBrowser: false,
    };
  }

  async fetchResources(signal) {
    if (this.config.connectionMode === "direct") {
      return { state: "unavailable", at: null, metrics: [], thermal: null, hostPlatform: "direct" };
    }
    return this.requestHost("resources", { signal });
  }

  async fetchProviders(signal) {
    if (this.config.connectionMode === "direct") {
      return {
        providers: [
          {
            id: "direct-port",
            name: "直连算力端口",
            kind: "openai-compatible",
            url: this.config.directBaseUrl || "http://127.0.0.1:8080/v1",
            enabled: true,
            status: "ready",
          },
        ],
      };
    }
    return this.requestHost("providers", { signal });
  }

  async saveProvider(action, provider) {
    return this.requestHost("providers", { method: "POST", body: { action, provider } });
  }

  async probeProvider(provider) {
    return this.requestHost("providers", { method: "POST", body: { action: "probe", provider } });
  }

  async manageBot(payload) {
    return this.requestHost("bot-profile", { method: "POST", body: payload });
  }

  async manageSections(payload) {
    return this.requestHost("bot-sections", { method: "POST", body: payload });
  }

  async runModelTrial(workspaceId, modelId, prompt) {
    if (managedHost(this.config)) {
      let output = "", thinking = "";
      const start = performance.now();
      await this.streamChat({ workspaceId, modelId, requestId: crypto.randomUUID(), conversationId: crypto.randomUUID(),
        messages: [{ role: "user", content: prompt }], localActions: [], systemPrompt: "", maxTokens: 128 },
        { onDelta: text => { output += text; }, onThinkingDelta: text => { thinking += text; } });
      return { status: "ready", output: output || thinking, latencyMs: Math.round(performance.now() - start) };
    }
    const id = "trial-" + crypto.randomUUID().slice(0, 12);
    return this.requestHost("model-trials", {
      method: "POST",
      body: { workspaceId, action: "run", id, modelId, prompt },
    });
  }

  async workbench(workspaceId, botId, operation, input = {}) {
    return this.requestHost("workbench", {
      method: "POST",
      body: { workspaceId, botId, operation, input },
    });
  }

  async updateMemoryBudget(percent) {
    return this.requestHost("memory-budget", {
      method: "POST",
      body: { percent },
    }).catch(() => ({ percent }));
  }

  /**
   * Stream chat turn from either ESPA Host NDJSON endpoint or Direct OpenAI SSE endpoint.
   * Calls callbacks: onStart, onDelta, onThinkingDelta, onTool, onDone, onBytes
   */
  async streamChat(turn, callbacks = {}, signal) {
    if (this.config.connectionMode === "direct") {
      return this.streamDirectOpenAI(turn, callbacks, signal);
    }
    return this.streamHostNDJSON(turn, callbacks, signal);
  }

  async streamHostNDJSON(turn, cb, signal) {
    const local = managedHost(this.config);
    if (local) {
      const messages = turn.messages.map(({ role, content, images, files }) => {
        const message = { role, content, ...(files?.length && {files}) };
        if (!images?.length) return message;
        if (!images.every(image => image.startsWith("data:image/jpeg;base64,"))) throw new Error("需要 JPEG 图片");
        return { ...message, jpegImages: images.map(image => image.slice("data:image/jpeg;base64,".length)) };
      });
      turn = { ...turn, messages, workspaceTools: Boolean(turn.localActions?.includes("text-tools")),
        temperature: 0, localActions: [] };
    }
    const payload = JSON.stringify(turn);
    const sentBytes = utf8Bytes(payload);
    let receivedBytes = 0;
    cb.onBytes?.({ sentBytes, receivedBytes });

    const endpoint = !local && turn.botId ? "chat" : "local-chat";
    const res = await fetch(this.hostUrl(endpoint), {
      method: "POST",
      headers: authHeaders(this.config.hostToken, { "Content-Type": "application/json", ...(local && { "x-espa-client": "workspace" }) }),
      body: payload,
      signal,
    });

    if (!res.ok) {
      const errText = await res.text().catch(() => "");
      let code = `HTTP ${res.status}`;
      try { code = JSON.parse(errText)?.error || code; } catch { /* ignore */ }
      throw new Error(code);
    }

    const reader = res.body.getReader();
    const decoder = new TextDecoder();
    let buffer = "";

    let completed = false;
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      receivedBytes += value.byteLength;
      cb.onBytes?.({ sentBytes, receivedBytes });
      buffer += decoder.decode(value, { stream: true });
      const lines = buffer.split("\n");
      buffer = lines.pop() ?? "";
      for (const raw of lines) {
        const trimmed = raw.trim();
        if (!trimmed) continue;
        let event;
        try { event = JSON.parse(trimmed); } catch { continue; }
        if (event.type === "start") cb.onStart?.(event);
        else if (event.type === "delta" && event.text) cb.onDelta?.(event.text);
        else if (["thinking","reasoning"].includes(event.type) && event.text) cb.onThinkingDelta?.(event.text);
        else if (local && event.type === "activity") cb.onActivity?.(event);
        else if (event.type === "tool") cb.onTool?.(event);
        else if (local && event.type === "toolTraffic") cb.onToolTraffic?.(event);
        else if (local && event.type === "localAction" && ["chat-browser", "chat-meeting", "chat-calendar","chat-mail","chat-desktop"].includes(event.proposal?.kind)) cb.onSearchReview?.(event);
        else if (local && event.type === "sources") cb.onSources?.(event);
        else if (event.type === "done") { completed = true; cb.onDone?.(event); }
        else if (event.type === "error") throw new Error(event.error || "stream_error");
      }
    }
    if (!completed) throw new Error("stream_interrupted");
  }

  async streamDirectOpenAI(turn, cb, signal) {
    const base = normalizeBase(this.config.directBaseUrl || "http://127.0.0.1:8080/v1");
    const messages = turn.messages.map((m) => {
      if (m.images?.length) {
        return {
          role: m.role,
          content: [
            { type: "text", text: m.content || "" },
            ...m.images.map((img) => ({ type: "image_url", image_url: { url: img } })),
          ],
        };
      }
      return { role: m.role, content: m.content };
    });

    if (turn.systemPrompt) {
      messages.unshift({ role: "system", content: turn.systemPrompt });
    }

    const body = JSON.stringify({
      model: turn.modelId,
      messages,
      stream: true,
      temperature: turn.temperature ?? 0.7,
      max_tokens: turn.maxTokens ?? 2048,
    });

    const sentBytes = utf8Bytes(body);
    let receivedBytes = 0;
    cb.onBytes?.({ sentBytes, receivedBytes });
    cb.onStart?.({
      requestId: turn.requestId,
      modelId: turn.modelId,
      engine: "openai-compatible",
      device: "local-port",
      location: base,
    });

    const res = await fetch(`${base}/chat/completions`, {
      method: "POST",
      headers: authHeaders(this.config.directApiKey, { "Content-Type": "application/json" }),
      body,
      signal,
    });

    if (!res.ok) {
      const errText = await res.text().catch(() => "");
      throw new Error(`本地算力端口错误 (${res.status}): ${errText.slice(0, 160)}`);
    }

    const reader = res.body.getReader();
    const decoder = new TextDecoder();
    let buffer = "";

    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      receivedBytes += value.byteLength;
      cb.onBytes?.({ sentBytes, receivedBytes });
      buffer += decoder.decode(value, { stream: true });
      const lines = buffer.split("\n");
      buffer = lines.pop() ?? "";
      for (const line of lines) {
        const trimmed = line.trim();
        if (!trimmed.startsWith("data:")) continue;
        const data = trimmed.slice(5).trim();
        if (data === "[DONE]") {
          cb.onDone?.({ finishReason: "stop", device: "local-port" });
          return;
        }
        let chunk;
        try { chunk = JSON.parse(data); } catch { continue; }
        const delta = chunk?.choices?.[0]?.delta;
        const reasoning = delta?.reasoning_content || delta?.reasoning;
        if (typeof reasoning === "string" && reasoning) cb.onThinkingDelta?.(reasoning);
        if (delta?.content) cb.onDelta?.(delta.content);
        if (chunk?.choices?.[0]?.finish_reason) {
          cb.onDone?.({ finishReason: chunk.choices[0].finish_reason, device: "local-port" });
        }
      }
    }
  }
}
