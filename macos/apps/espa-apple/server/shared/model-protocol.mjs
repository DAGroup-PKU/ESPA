// SPDX-License-Identifier: MIT
// Shared LUMI model inventory and streaming wire protocol used by both Mac host generations.
import { createHmac } from "node:crypto";

export const managedModelID = /^dapa\/[a-z0-9][a-z0-9._-]{0,63}$/;
export const legacyLumiId = "qwen36-35b";

function fail(status, code) {
  throw Object.assign(new Error(code), { status });
}

async function modelCards(provider, macChat) {
  const response = await fetch(provider.url + "/v1/models", {
    redirect: "error",
    headers: (macChat && provider.macChatHeaders ? provider.macChatHeaders : provider.headers)?.(),
    signal: AbortSignal.timeout(3500),
  });
  if (macChat && provider.macChatHeaders && response.status === 401) {
    await response.body?.cancel();
    return modelCards(provider, false);
  }
  if (!response.ok) throw new Error("model_source_unavailable");
  return response.json();
}

function modelTurnLimits(row) {
  const limits = [row?.max_input_bytes, row?.max_messages, row?.max_output_tokens, row?.max_context_tokens];
  if (!limits.every((value) => Number.isSafeInteger(value) && value > 0) || limits[0] > 262_144 || limits[1] > 128
      || limits[2] > 32768 || limits[3] > 1_048_576 || limits[2] >= limits[3]) return undefined;
  const [maxInputBytes, maxMessages, maxOutputTokens, maxContextTokens] = limits;
  return { maxInputBytes, maxMessages, maxOutputTokens, maxContextTokens,
    ...(row.auto_output === true && { autoOutput: true }) };
}
function modelContextWindow(row) {
  const values = [row?.context_length, row?.max_model_len].filter(value =>
    Number.isSafeInteger(value) && value >= 512 && value <= 1_048_576);
  return values.length ? Math.min(...values) : undefined;
}
async function listModels(provider, legacyWorkbench, ordinaryMacChat) {
  if (provider.key !== "lumi" && provider.key !== "lumi-managed") return [];
  const before = provider.key === "lumi"
    ? await provider.attestLegacy?.() : null;
  const { data } = await modelCards(provider, true);
  if (!Array.isArray(data)) return [];
  const managed = provider.key === "lumi-managed";
  const legacyCard = (model) => model?.owned_by === "LUMI" && model.id === legacyLumiId &&
    !Object.hasOwn(model, "weight_format");
  const after = before && data.filter((model) => model?.id === legacyLumiId).length === 1 &&
    data.some(legacyCard) ? await provider.attestLegacy() : null;
  const attested = after && before.identity === after.identity && before.vision === after.vision;
  const verifiedFormats = new Set(["LUMI", "Strata", "GGUF", "FTW", "SafeTensors"]);
  return data.filter((model) => model?.owned_by === "LUMI" && typeof model.id === "string" &&
    model.id.length > 0 && model.id.length <= 200 && (!managed || managedModelID.test(model.id)))
    .flatMap((model) => {
      const legacyVision = attested && before.vision && legacyCard(model) && model.vision !== false;
      const ordinaryMacChatOnly = model.ordinary_mac_chat_only === true;
      const verified = verifiedFormats.has(model.weight_format) || legacyVision || (legacyWorkbench && attested && legacyCard(model)) || model.backend === "strata-metal";
      const turnLimits = modelTurnLimits(model.turn_limits);
      let availability = !managed || model.availability === "loaded" ? "loaded" : "prepared";
      if (!verified) availability = "format-unverified";
      else if (model.availability === "runtime-unavailable") availability = "runtime-unavailable";
      return [{
        id: model.id,
        name: typeof model.display_name === "string" && model.display_name.trim() && model.display_name.length <= 100
          ? model.display_name : model.id,
        tools: !!provider.tools && model.capabilities?.tools !== false,
        imageLimit: (legacyVision || (verified && model.vision === true)) ? 1 : 0,
        legacyVision: Boolean(legacyVision),
        ...(ordinaryMacChatOnly ? { ordinaryMacChatOnly } : {}),
        ...(turnLimits ? { turnLimits } : {}),
        contextWindow: modelContextWindow(model),
        ...(model.text_tool_json === true ? { textToolJSON: true } : {}),
        ...(verified ? { weightFormat: model.weight_format || "LUMI" } : {}),
        availability,
      }];
    });
}
async function listNativeTaskModels(provider) {
  const url = URL.parse(provider.url);
  if (provider.key !== "lumi-managed" || !provider.macTaskHeaders || url?.protocol !== "http:" ||
      !["127.0.0.1", "[::1]"].includes(url.hostname)) return [];
  const response = await fetch(provider.url + "/v1/models", {
    redirect: "error", headers: provider.macTaskHeaders(), signal: AbortSignal.timeout(3500),
  });
  if (!response.ok) { await response.body?.cancel(); return []; }
  const { data } = await response.json();
  if (!Array.isArray(data)) return [];
  const verifiedFormats = new Set(["LUMI", "Strata", "GGUF", "FTW", "SafeTensors"]);
  return data.flatMap((row) => {
    const turnLimits = modelTurnLimits(row?.turn_limits);
    const names = row?.native_task_tool_names;
    const isTaskCapable = row?.native_task_tools === true || row?.capabilities?.bot === true;
    if (row?.owned_by !== "LUMI" || !isTaskCapable || !verifiedFormats.has(row?.weight_format) ||
        typeof row.id !== "string" || !managedModelID.test(row.id) ||
        !["loaded", "prepared"].includes(row.availability)) return [];
    const validNames = Array.isArray(names) && names.length > 0 && names.length <= 32
      && names.every((name) => typeof name === "string" && /^[a-z_][a-z0-9_]{0,63}$/.test(name))
      ? [...new Set(names)] : undefined;
    return [{ id: row.id, name: typeof row.display_name === "string" && row.display_name.trim() && row.display_name.length <= 100
      ? row.display_name : row.id, tools: row?.capabilities?.tools !== false, ...(validNames ? { nativeTaskTools: validNames } : {}),
      ...(turnLimits ? { turnLimits } : {}),
      contextWindow: modelContextWindow(row),
      imageLimit: row?.vision === true ? 1 : 0, legacyVision: false, weightFormat: row.weight_format || "LUMI", availability: row.availability }];
  });
}

export async function inventory(providers, { legacyWorkbench = false, ordinaryMacChat = false, nativeWorkspace = false } = {}) {
  const rows = await Promise.allSettled(
    providers.map(async (provider) => {
      const [standard, task] = await Promise.all([
        listModels(provider, legacyWorkbench, ordinaryMacChat).catch(() => []),
        nativeWorkspace ? listNativeTaskModels(provider).catch(() => []) : [],
      ]);
      const byId = new Map([...standard, ...task].map((model) => [model.id, model]));
      return [...byId.values()].map((m) => ({
        id: provider.key + ":" + m.id,
        name: m.name,
        engine: provider.engine,
        device: "mac",
        location: "local",
        source: "lumi",
        weightFormat: m.weightFormat,
        availability: m.availability,
        provider,
        rawID: m.id,
        tools: m.tools,
        imageLimit: m.imageLimit,
        legacyVision: m.legacyVision,
        ordinaryMacChatOnly: m.ordinaryMacChatOnly,
        textToolJSON: m.textToolJSON,
        nativeTaskTools: m.nativeTaskTools,
        turnLimits: m.turnLimits,
        contextWindow: m.contextWindow,
      }));
    }),
  );
  const models = rows.flatMap((r) => (r.status === "fulfilled" ? r.value : []));
  models.sort((left, right) => Number(left.legacyVision) - Number(right.legacyVision));
  const ready = (model) => model.availability === "loaded" || model.availability === "prepared";
  return { ready: models.filter(ready), unavailable: models.filter((model) => !ready(model)) };
}
async function* eventLines(body) {
  const decoder = new TextDecoder();
  let tail = "";
  for await (const chunk of body) {
    const lines = (tail + decoder.decode(chunk, { stream: true })).split("\n");
    tail = lines.pop();
    if (tail.length > 1024 * 1024) fail(502, "invalid_model_frame");
    for (const line of lines) yield line.trimEnd();
  }
  tail += decoder.decode();
  if (tail) yield tail.trimEnd();
}
const macChatErrors = new Set(["invalid_request", "context_limit", "memory_headroom", "runtime_failed", "runtime_timeout",
  "cancelled", "model_busy", "model_unavailable"]);

function createThinkSplitter() {
  let inThink = false;
  let buf = "";
  const holdLen = (tag) => {
    const maxLen = Math.min(buf.length, tag.length - 1);
    for (let n = maxLen; n > 0; n--) {
      if (buf.endsWith(tag.slice(0, n))) return n;
    }
    return 0;
  };
  return {
    feed(piece) {
      if (!piece) return [];
      buf += piece;
      const out = [];
      while (buf.length) {
        if (inThink) {
          const idx = buf.indexOf("</think>");
          if (idx !== -1) {
            if (idx > 0) out.push(["reasoning", buf.slice(0, idx)]);
            buf = buf.slice(idx + 8);
            inThink = false;
            continue;
          }
          const emitLen = buf.length - holdLen("</think>");
          if (emitLen > 0) {
            out.push(["reasoning", buf.slice(0, emitLen)]);
            buf = buf.slice(emitLen);
          }
          break;
        } else {
          const idx = buf.indexOf("<think>");
          if (idx !== -1) {
            if (idx > 0) out.push(["delta", buf.slice(0, idx)]);
            buf = buf.slice(idx + 7);
            inThink = true;
            continue;
          }
          const emitLen = buf.length - holdLen("<think>");
          if (emitLen > 0) {
            out.push(["delta", buf.slice(0, emitLen)]);
            buf = buf.slice(emitLen);
          }
          break;
        }
      }
      return out;
    },
    flush() {
      if (!buf) return [];
      const out = [[inThink ? "reasoning" : "delta", buf]];
      buf = "";
      return out;
    },
  };
}

// The decode rate of one model response comes from the runtime's own token count. Text this host
// relays or adds (sources, banners, tool replies) is never counted as generated tokens.
export function generationMeasurement(usage, tokenFrames, firstAt, lastAt) {
  const tokens = usage?.completion_tokens;
  if (!Number.isInteger(tokens) || tokens < 0) return null;
  let seconds = null;
  if (tokens > 1) {
    const reported = usage.decode_seconds;
    if (reported !== undefined) seconds = Number.isFinite(reported) && reported > 0 ? reported : null;
    // Without a runtime timing, frame arrival only stands for decode steps when every token was its own frame.
    else if (tokenFrames === tokens && lastAt > firstAt) seconds = (lastAt - firstAt) / 1000;
  }
  return { tokens, seconds };
}

// Sums the model responses of one chat turn. A single unmeasured response withholds the totals.
export function createGenerationTally() {
  let tokens = 0, steps = 0, seconds = 0, measured = false, complete = true, timed = true;
  return {
    add(measurement) {
      if (!measurement) { complete = false; return; }
      measured = true;
      tokens += measurement.tokens;
      if (measurement.tokens < 2) return;
      if (measurement.seconds === null) timed = false;
      else { steps += measurement.tokens - 1; seconds += measurement.seconds; }
    },
    frame() {
      if (!measured || !complete) return undefined;
      return { outputTokens: tokens, ...(timed && steps > 0 && seconds > 0 ? { decodeTokensPerSecond: steps / seconds } : {}) };
    },
  };
}

export async function inference(model, messages, tools, signal, emit, start, heartbeat, definitions, transfer, jsonReply = false, options = {}) {
  const constrained = model.ordinaryMacChatOnly || Boolean(model.nativeTaskTools);
  const headers = model.nativeTaskTools ? model.provider.macTaskHeaders :
    model.ordinaryMacChatOnly && model.provider.macChatHeaders ? model.provider.macChatHeaders : model.provider.headers;
  const maxAllowed = model.turnLimits?.maxOutputTokens;
  const maxTokens = options.maxTokens !== undefined
    ? (maxAllowed ? Math.min(options.maxTokens, maxAllowed) : options.maxTokens)
    : model.turnLimits?.autoOutput ? undefined : maxAllowed;
  const contextCap = model.turnLimits?.maxContextTokens ?? model.contextWindow;
  const contextLength = options.contextLength === undefined ? undefined
    : Math.min(options.contextLength, contextCap ?? options.contextLength);
  const post = {
    model: model.rawID,
    messages,
    stream: true,
    ...(maxTokens !== undefined ? { max_tokens: maxTokens } : {}),
    ...(options.temperature !== undefined ? { temperature: options.temperature } : {}),
    ...(options.topP !== undefined ? { top_p: options.topP } : {}),
    ...(options.topK !== undefined ? { top_k: options.topK } : {}),
    ...(options.repetitionPenalty !== undefined ? { repeat_penalty: options.repetitionPenalty } : {}),
    ...(contextLength !== undefined ? { context_length: contextLength } : {}),
    ...(options.thinkingEnabled !== undefined ? { enable_thinking: options.thinkingEnabled } : {}),
  };
  if (jsonReply) post.response_format = { type: "json_object" };
  if (tools.length)
    post.tools = tools.map((name) => ({ type: "function", function: { name, ...definitions[name] } }));
  const body = JSON.stringify(post);
  if (transfer) transfer.sentBytes += Buffer.byteLength(body);
  const response = await fetch(model.provider.url + "/v1/chat/completions", {
    method: "POST",
    redirect: "error",
    headers: { ...headers?.(), "Content-Type": "application/json" },
    body,
    signal,
  });
  if (!response.ok) {
    const body = await response.json().catch(() => null);
    if (macChatErrors.has(body?.error?.code)) fail(response.status, body.error.code);
    if (response.status === 413) fail(413, "context_limit");
    if (response.status === 409) fail(409, "model_busy");
    fail(502, "mac_runtime_rejected");
  }
  let reason,
    seen = false,
    completed = false,
    content = "",
    usage,
    tokenFrames = 0,
    firstTokenAt,
    lastTokenAt;
  const splitter = createThinkSplitter();
  const calls = new Map();
  for await (const line of eventLines(response.body)) {
    if (constrained && line === ": keepalive") heartbeat();
    if (!line.startsWith("data:")) continue;
    const data = line.slice(5).trim();
    if (!data) continue;
    if (data === "[DONE]") { completed = true; break; }
    if (transfer) transfer.receivedBytes += Buffer.byteLength(line) + 1;
    const frame = JSON.parse(data);
    if (frame.error) fail(502, constrained && macChatErrors.has(frame.error.code)
      ? frame.error.code : "mac_runtime_failed");
    if (frame.model !== model.rawID) fail(502, "runtime_model_mismatch");
    if (frame.usage) usage = frame.usage;
    const choice = frame.choices?.[0];
    if (!choice) continue;
    if (!seen) {
      start();
      seen = true;
    }
    if (choice.finish_reason) reason = choice.finish_reason;
    const delta = choice.delta ?? {};
    if (delta.reasoning_content || delta.content || delta.tool_calls?.length) {
      lastTokenAt = performance.now();
      firstTokenAt ??= lastTokenAt;
      tokenFrames++;
    }
    if (delta.reasoning_content) {
      emit({ type: "reasoning", text: delta.reasoning_content });
    }
    if (delta.content) {
      for (const [kind, chunk] of splitter.feed(delta.content)) {
        if (kind === "reasoning") {
          emit({ type: "reasoning", text: chunk });
        } else {
          content += chunk;
          emit({ type: "delta", text: chunk });
        }
      }
    }
    for (const part of delta.tool_calls ?? []) {
      const item = calls.get(part.index ?? 0) ?? {
        id: "",
        type: "function",
        function: { name: "", arguments: "" },
      };
      if (part.id) item.id = part.id;
      item.function.name += part.function?.name ?? "";
      item.function.arguments += part.function?.arguments ?? "";
      calls.set(part.index ?? 0, item);
    }
  }
  for (const [kind, chunk] of splitter.flush()) {
    if (kind === "reasoning") emit({ type: "reasoning", text: chunk });
    else {
      content += chunk;
      emit({ type: "delta", text: chunk });
    }
  }
  if (!seen || !reason || ((transfer || constrained) && !completed)) fail(502, "runtime_stream_interrupted");
  return { reason, content, calls: [...calls.values()],
    generation: generationMeasurement(usage, tokenFrames, firstTokenAt, lastTokenAt) };
}
export function localManagerOrigin(origin) {
  const location = new URL(origin);
  if (location.protocol !== "http:" || !["127.0.0.1", "[::1]"].includes(location.hostname) ||
      location.username || location.password || location.origin !== origin) throw new Error("invalid_local_manager");
  return location.origin;
}

export function scopedToken(managerToken, scope) {
  return createHmac("sha256", managerToken).update(scope).digest("hex");
}

export function createManagedTaskDriver(managerToken, origin) {
  const headers = scope => () => ({
    Authorization: "Bearer " + scopedToken(managerToken(), scope),
  });
  const provider = { engine: "LUMI", key: "lumi-managed", url: localManagerOrigin(origin) + "/lumi", tools: true,
    headers: headers("dapa-lumi-inference-v1"), macTaskHeaders: headers("dapa-lumi-mac-task-v1") };
  const noop = () => {};
  return {
    models: async () => (await inventory([provider], { nativeWorkspace: true })).ready,
    async infer(model, messages, tools, signal, transfer) {
      if (model.provider !== provider) fail(409, "lumi_workbench_model_unavailable");
      const result = await inference(model, messages, Object.keys(tools), signal, noop, noop, noop, tools, transfer);
      transfer.confirmedDevice = "mac";
      transfer.confirmedEngine = model.engine;
      return result;
    },
  };
}
