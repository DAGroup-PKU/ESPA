// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import { localManagerOrigin, scopedToken } from "../../server/shared/model-protocol.mjs";
import { observedFetch, runtimeCode } from "./runtime.mjs";
export { scopedToken };

export const MANAGER_ORIGIN = "http://127.0.0.1:39767";

export function inferenceToken(managerToken) {
  return scopedToken(managerToken, "dapa-lumi-inference-v1");
}

export function inferenceTokenFromFile(file) {
  return inferenceToken(readFileSync(file, "utf8").trim());
}

class InferenceError extends Error {
  constructor(code) {
    super(code);
    this.code = code;
  }
}

const maxLineLength = 256 * 1024;

function check(ok, code = "runtime_interrupted") {
  if (!ok) throw new InferenceError(code);
}

// LUMI sends one JSON frame per data line. Never expose a partial plan, reasoning or tool call.
async function readTextCompletion(response, model, signal, progress) {
  const stream = response.body.pipeThrough(new TextDecoderStream("utf-8", { fatal: true }), { signal });
  let pending = "", content = "", id, stopped = false, done = false, usage;
  for await (const chunk of stream) {
    const lines = (pending + chunk).split("\n");
    pending = lines.pop();
    check(pending.length <= maxLineLength);
    for (const line of lines) {
      check(line.length <= maxLineLength && !line.slice(0, -1).includes("\r"));
      if (!line.trim() || line.startsWith(":")) continue;
      check(!done && line.startsWith("data:"));
      const payload = line.slice(5).trim();
      if (payload === "[DONE]") {
        check(stopped);
        done = true;
        continue;
      }
      const frame = JSON.parse(payload);
      if ("error" in frame) throw new InferenceError(runtimeCode(502, frame.error?.code));
      id ??= frame.id;
      check(frame.model === model && typeof id === "string" && id && frame.id === id, "model_mismatch");
      check(Array.isArray(frame.choices));
      // The Python worker reports usage with stop. The Apple runner may emit it separately.
      if (frame.usage) usage = frame.usage;
      if (!frame.choices.length && stopped && frame.usage) continue;
      check(!stopped && frame.choices.length === 1);
      const [{ index, delta, finish_reason: finish }] = frame.choices;
      check(index === 0 && delta && typeof delta === "object" && !Array.isArray(delta) &&
        (delta.role == null || delta.role === "assistant") && delta.tool_calls == null && delta.function_call == null &&
        (delta.content == null || typeof delta.content === "string") &&
        (delta.reasoning_content == null || typeof delta.reasoning_content === "string"));
      check(finish !== "length", "output_limit");
      check(finish == null || finish === "stop");
      stopped = finish === "stop";
      if (delta.content || delta.reasoning_content) progress();
      content += delta.content ?? "";
      check(content.length <= 24_000, "output_limit");
    }
  }
  check(done && !pending.trim() && content.trim());
  const message = { role: "assistant", content };
  return { model, choices: [{ index: 0, message, finish_reason: "stop" }], usage };
}

async function streamCompletion(url, options, model, observer, fetchImpl) {
  const clock = new AbortController();
  const signal = AbortSignal.any([options.signal, clock.signal].filter(Boolean));
  const limit = (ms, code) => setTimeout(() => clock.abort(new InferenceError(code)), ms);
  const deadline = limit(30 * 60_000, "runtime_timeout");
  let idle = limit(300_000, "first_token_timeout");
  let receiving = false, generating = false;
  function progress() {
    clearTimeout(idle);
    idle = limit(90_000, "generation_idle_timeout");
    if (!generating) observer?.progress({ phase: "generating" });
    generating = true;
  }
  try {
    signal.throwIfAborted();
    const response = await observedFetch(url, { ...options, signal }, observer, fetchImpl);
    if (!response.ok) {
      const body = await response.json().catch(() => null);
      throw new InferenceError(runtimeCode(response.status, body?.error?.code));
    }
    receiving = true;
    const result = await readTextCompletion(response, model, signal, progress);
    signal.throwIfAborted();
    return result;
  } catch (error) {
    signal.throwIfAborted();
    if (error instanceof InferenceError) throw error;
    if (error?.cause?.code === "UND_ERR_HEADERS_TIMEOUT" || error?.name === "TimeoutError")
      throw new InferenceError(generating ? "generation_idle_timeout" : "first_token_timeout");
    throw new InferenceError(receiving ? "runtime_interrupted" : "runtime_offline");
  } finally {
    clearTimeout(idle);
    clearTimeout(deadline);
  }
}

export function createInferenceClient({ origin = MANAGER_ORIGIN, fetchImpl = fetch } = {}) {
  const baseURL = localManagerOrigin(origin) + "/lumi/v1";
  return {
    baseURL,
    async models(token) {
      const response = await fetchImpl(baseURL + "/models", { redirect: "error",
        headers: { Authorization: "Bearer " + token }, signal: AbortSignal.timeout(20_000) });
      if (!response.ok) {
        await response.body?.cancel();
        throw new Error([401, 403].includes(response.status) ? "model_catalog_unauthorized" : "model_catalog_offline");
      }
      const data = (await response.json())?.data;
      if (!Array.isArray(data)) throw new Error("model_catalog_invalid");
      return data;
    },
    async complete(body, token, signal, observer) {
      const url = baseURL + "/chat/completions";
      const options = {
        method: "POST", redirect: "error", signal,
        headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
        body: JSON.stringify(body),
      };
      if (body.stream === true) return streamCompletion(url, options, body.model, observer, fetchImpl);
      const response = await fetchImpl(url, options);
      if (!response.ok) throw new Error("lumi_completion_" + response.status);
      return response.json();
    },
  };
}
