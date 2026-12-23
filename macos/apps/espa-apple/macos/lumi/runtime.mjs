// SPDX-License-Identifier: MIT
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { setTimeout as wait } from "node:timers/promises";
import { managedModelID } from "../../server/shared/model-protocol.mjs";

const MAX_FRAME_BYTES = 8 * 1024 * 1024;
export const RUNTIME_PATH = "/__espa/runtime/v1";
const errors = new Set([
  "context_limit", "invalid_request", "memory_headroom", "runtime_failed", "memory_limit", "model_busy",
  "model_unavailable", "model_mismatch", "model_queue_timeout", "source_changed", "weight_verification_failed",
  "runtime_not_installed", "runtime_incompatible", "model_load_failed", "model_load_timeout",
  "runtime_stopping", "runtime_unauthorized", "runtime_interrupted", "runtime_offline", "runtime_timeout",
]);

export function runtimeCode(status, code) {
  if (status === 401 || status === 403) return "runtime_unauthorized";
  if (errors.has(code)) return code;
  if (status === 413) return "context_limit";
  if (status === 404) return "model_unavailable";
  return "runtime_failed";
}

export function progressFrame(value) {
  const { phase, position, completed, total } = value ?? {};
  if (phase === "queued" && Number.isInteger(position) && position > 0 && position <= 8) return { phase, position };
  if (phase === "verifying" && Number.isSafeInteger(completed) && Number.isSafeInteger(total) &&
      completed >= 0 && total > 0 && completed <= total)
    return { phase, completedBytes: completed, totalBytes: total };
  if (["checking", "unloading", "loading", "prefill", "generating"].includes(phase)) return { phase };
  return null;
}

// Each inference gets its own random lookup ID. Never infer ownership from the global model or queue.
async function observe(base, headers, observer, signal, fetchImpl) {
  let previous, failures = 0;
  while (!signal.aborted) {
    let stage;
    try {
      const response = await fetchImpl(base + "/runtime/" + headers["X-ESPA-Inference-ID"], {
        headers: { Authorization: headers.Authorization }, redirect: "error",
        signal: AbortSignal.any([signal, AbortSignal.timeout(1600)]),
      });
      if (response.ok) stage = progressFrame(await response.json());
      else await response.body?.cancel();
    } catch { /* A missed sample must not cancel generation. */ }
    if (stage) failures = 0;
    else if (++failures >= 4) stage = { phase: "unavailable" };
    const key = JSON.stringify(stage);
    if (stage && !signal.aborted && key !== previous) {
      previous = key;
      observer.progress(stage);
    }
    await wait(400, undefined, { signal });
  }
}

export async function observedFetch(url, options, observer, fetchImpl = fetch, firstFrame) {
  if (!observer) return fetchImpl(url, options);
  const stop = new AbortController();
  const signal = AbortSignal.any([options.signal, observer.signal]);
  const headers = { ...options.headers };
  if (observer.version === 1) headers["X-ESPA-Inference-ID"] = randomUUID();
  const request = fetchImpl(url, { ...options, signal, headers, redirect: "error" });
  if (observer.version === 1) {
    const base = url.slice(0, -"/chat/completions".length);
    observe(base, headers, observer, AbortSignal.any([signal, firstFrame ?? stop.signal]), fetchImpl).catch(() => {});
  } else if (!signal.aborted) {
    observer.progress({ phase: "unavailable" });
  }
  try {
    return await request;
  } finally {
    stop.abort();
  }
}

function plainCompletion(body, binding) {
  if (!binding || !Array.isArray(body.messages) || body.functions || body.function_call) return body;
  if (body.tools && (!Array.isArray(body.tools) || !body.tools.every(tool =>
    tool?.type === "function" && binding.tools.includes(tool.function?.name)))) return body;
  if (body.tool_choice && !["auto", "none"].includes(body.tool_choice)) return body;
  const prompt = binding.text;
  const [system, ...turns] = body.messages;
  if (system?.role !== "system" || typeof system.content !== "string") return body;
  if (!binding.web && (turns.at(-1)?.role !== "user" ||
      !turns.every(m => (m?.role === "user" || m?.role === "assistant") && typeof m.content === "string" &&
        Object.keys(m).every(k => k === "role" || k === "content" || (m.role === "assistant" && k === "reasoning_content"))))) return body;

  // Only unwrap the known OpenCode envelope carrying this exact turn's ESPA entry.
  const marker = '<context key="espa">';
  const envelope = system.content.trimEnd();
  const start = envelope.indexOf(marker);
  if (start < 0 || start !== envelope.indexOf("<context ") || start !== envelope.lastIndexOf("<context ") ||
      !envelope.endsWith("</context>")) return body;
  const header = envelope.slice(0, start).trimEnd();
  if (!header.startsWith("You are an AI agent ") || !header.includes("\n# Harness\n") || !header.endsWith("</env>"))
    return body;
  try {
    const entry = JSON.parse(envelope.slice(start + marker.length, -"</context>".length));
    if (entry?.text !== prompt || Object.keys(entry).length !== 1) return body;
  } catch { return body; }

  // A session fork inserts a synthetic user message between the previous answer and the next question.
  const history = turns.filter((m, i) => !(m.role === "user" && turns[i - 1]?.role === "assistant" &&
    turns[i + 1]?.role === "user" && typeof m.content === "string" && m.content.startsWith("<fork-notice>\nThis conversation is a fork of another ") &&
    m.content.endsWith("\n</fork-notice>")));
  return { ...body, messages: [{ ...system, content: prompt }, ...history] };
}

export function relayCompletion(body, res, options) {
  if (options.prepareModel) body = options.prepareModel(body);
  const context = options.observer?.context;
  const send = () => forwardCompletion(body, res, options);
  return context ? context.enqueue(send, body?.messages, AbortSignal.any([options.signal, options.observer.signal])) : send();
}

async function forwardCompletion(body, res, { baseURL, authorization, signal, observer, inspectModel, prepareModel, fetchImpl = fetch }) {
  let receiving = false;
  // An SSE comment can arrive while weights are still loading. Keep polling the
  // precise inference ID until the first data frame, failure or cancellation.
  const firstFrame = new AbortController();
  function checkFrame(payload) {
    firstFrame.abort();
    const frame = JSON.parse(payload);
    if (!frame || Array.isArray(frame) || typeof frame !== "object") return "runtime_interrupted";
    if (frame.error) return runtimeCode(502, frame.error.code);
    if ("model" in frame && frame.model !== body.model) return "model_mismatch";
    return observer?.context?.observe(frame);
  }
  function failure(code) {
    if (signal.aborted || observer?.signal.aborted || res.destroyed) return;
    if (!observer?.failureCode) observer?.failure(code);
    // Return a non-retryable error to the engine. Retrying here would enqueue a second inference.
    if (!res.headersSent) {
      res.writeHead(400, { "Content-Type": "application/json", "Cache-Control": "no-store" });
      res.end(JSON.stringify({ error: { code, message: code } }));
    } else {
      res.end("data: " + JSON.stringify({ error: { code, message: code } }) + "\n\n");
    }
  }
  // An absent observer is an untracked client. A null observer is a rejected turn binding.
  if (observer === null) return failure("model_mismatch");
  if (typeof body?.model !== "string" || !managedModelID.test(body.model)) return failure("invalid_request");
  // The engine may retry a disconnected HTTP call while the original chat turn is still alive.
  if (observer?.failureCode) return failure(observer.failureCode);
  const disconnected = () => {
    if (observer && !observer.signal.aborted) observer.failure("runtime_interrupted");
  };
  if (observer?.signal.aborted) return;
  if (signal.aborted) return disconnected();
  signal.addEventListener("abort", disconnected, { once: true });
  try {
    inspectModel?.(body);
    const request = plainCompletion(body, observer?.plainChat);
    const context = observer?.context;
    let rebuilt = context ? await context.rebuild(request, observer.review, observer.show) : request;
    if (prepareModel && rebuilt !== body) rebuilt = prepareModel(rebuilt);
    if (signal.aborted || observer?.signal.aborted) return;
    let fitted = context ? context.fit(rebuilt, observer.omit) : request;
    if (!fitted) return failure("context_limit");
    let upstream;
    for (let attempt = 0; ; attempt++) {
      if (signal.aborted || observer?.signal.aborted) return;
      if (observer?.failureCode) return failure(observer.failureCode);
      if (fitted !== body) inspectModel?.(fitted);
      const wire = prepareModel ? prepareModel(fitted, true) : fitted;
      upstream = await observedFetch(baseURL + "/chat/completions", {
        method: "POST", signal, redirect: "error",
        headers: { Authorization: authorization, "Content-Type": "application/json" }, body: JSON.stringify(wire),
      }, observer, fetchImpl, firstFrame.signal);
      if (upstream.ok) break;
      const error = await upstream.json().catch(() => null);
      const code = runtimeCode(upstream.status, error?.error?.code);
      if (signal.aborted || observer?.signal.aborted) return;
      // A tokenizer can reject the estimate. Only retry a strictly shorter
      // inference before the first output. Never re-submit a turn or tool.
      if (attempt || code !== "context_limit" || !context || context.compacting) return failure(code);
      const smaller = context.fit(rebuilt, observer.omit, undefined, true);
      if (!smaller || JSON.stringify(smaller.messages).length >= JSON.stringify(fitted.messages).length)
        return failure(code);
      fitted = smaller;
    }
    receiving = true;
    const stream = body.stream === true;
    const headers = { "Content-Type": stream ? "text/event-stream" : "application/json", "Cache-Control": "no-store" };
    const decoder = new TextDecoder("utf-8", { fatal: true });
    let pending = "", size = 0, completed = false;
    for await (const bytes of upstream.body) {
      pending += decoder.decode(bytes, { stream: true });
      if (!stream) {
        size += bytes.byteLength;
        if (size > MAX_FRAME_BYTES) return failure("runtime_interrupted");
        continue;
      }
      // Validate a whole data line before sending any part of it to OpenCode.
      const lines = pending.split("\n");
      pending = lines.pop();
      if (pending.length > MAX_FRAME_BYTES) return failure("runtime_interrupted");
      for (const line of lines) {
        if (Buffer.byteLength(line) > MAX_FRAME_BYTES || line.slice(0, -1).includes("\r"))
          return failure("runtime_interrupted");
        if (line.startsWith("data:")) {
          if (completed) return failure("runtime_interrupted");
          const payload = line.slice(5).trim();
          if (payload === "[DONE]") completed = true;
          else {
            const code = checkFrame(payload);
            if (code) return failure(code);
          }
        } else if (line.trim() && !line.startsWith(":")) return failure("runtime_interrupted");
        if (!res.headersSent) res.writeHead(200, headers);
        if (completed && !line.trim()) {
          // OpenCode can close once it reads the last event, before the manager finishes HTTP teardown.
          signal.removeEventListener("abort", disconnected);
          return res.end(line + "\n");
        }
        // A loading worker may only have connection heartbeats. Keep the
        // stream alive without treating comments as tokens or exposing details.
        const outgoing = line.startsWith(":") ? ": keepalive" : line;
        if (!res.write(outgoing + "\n")) await once(res, "drain", { signal });
      }
    }
    pending += decoder.decode();
    if (!stream) {
      const code = checkFrame(pending);
      if (code) return failure(code);
      res.writeHead(200, headers);
      return res.end(pending);
    }
    if (!completed || pending.trim()) return failure("runtime_interrupted");
    res.end();
  } catch (error) {
    const timeout = error?.name === "TimeoutError" || error?.cause?.code === "UND_ERR_HEADERS_TIMEOUT";
    failure(receiving ? "runtime_interrupted" : timeout ? "runtime_timeout" : "runtime_offline");
  } finally {
    firstFrame.abort();
    signal.removeEventListener("abort", disconnected);
  }
}
