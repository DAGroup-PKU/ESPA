// SPDX-License-Identifier: MIT
// Models ESPA can chat with: the LUMI models the local model manager prepared, plus model downloads.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { createInferenceClient, inferenceToken, MANAGER_ORIGIN, scopedToken } from "./transport.mjs";
import { managedModelID } from "../../server/shared/model-protocol.mjs";
import { runnerHistoryWindow, runnerWindow } from "./text-tools.mjs";
export { MANAGER_ORIGIN, managedModelID };

function fail(status, code) {
  throw Object.assign(new Error(code), { status });
}

const preflightErrors = new Set(["source_changed", "memory_limit", "memory_headroom", "runtime_not_installed", "runtime_incompatible"]);
const sourceErrors = new Set([
  ...preflightErrors, "source_missing", "source_permission", "source_outside_roots", "source_format",
  "source_invalid", "source_mixed", "missing_config", "invalid_config", "missing_shard", "missing_index",
  "source_conflict", "request_conflict", "model_busy", "registry_write",
]);

async function managementPayload(response) {
  const chunks = [];
  let bytes = 0;
  for await (const chunk of response.body) {
    bytes += chunk.length;
    if (bytes > 64 * 1024) fail(502, "invalid_model_download_response");
    chunks.push(chunk);
  }
  return JSON.parse(Buffer.concat(chunks));
}

export function isNativeWeightFormat(format) {
  return format === "GGUF" || format === "SafeTensors";
}

// A verified local binding or an authenticated manager may report v1 memory.
function adaptiveMemory(records, data, rejections, packages) {
  const result = {};
  const positive = n => Number.isSafeInteger(n) && n > 0;
  for (const [id, info] of Object.entries(records ?? {})) {
    if (!managedModelID.test(id) || typeof info?.runner !== "string" ||
        !/^[a-z0-9][a-z0-9-]{0,63}$/.test(info.runner)) continue;
    const legacy = info.memoryAPI === undefined && info.runner === "qwen38-gsqrco";
    if (!legacy && info.memoryAPI !== 1) continue;
    const binding = packages?.binding?.(id);
    if (binding && (info.runner !== binding.runnerId ||
        (info.generationId !== undefined && info.generationId !== binding.generationId) ||
        (info.combinationId !== undefined && info.combinationId !== binding.combinationId))) continue;
    const model = data.find(row => row?.id === id);
    if (model ? (model.owned_by !== "LUMI" || !isNativeWeightFormat(model.weight_format) ||
        (legacy && model.weight_format !== "GGUF") ||
        model.context_control !== "request" || (model.runnerId && model.runnerId !== info.runner)) :
        !["memory_limit", "memory_headroom"].includes(rejections.get(id))) continue;
    const { minimumBytes, availableBytes, state, window, cacheBytes } = info;
    if (!positive(minimumBytes) || !Number.isSafeInteger(availableBytes) || availableBytes < 0) continue;
    const allocated = state === "resident" || state === "streaming";
    if (allocated && !model) continue;
    if (allocated ? (!positive(window) || window > (model?.runner_context_limit ?? 1_048_576) ||
        (state === "resident" ? cacheBytes !== 0 : !positive(cacheBytes))) :
        !["ready", "loading", "insufficient", "unknown"].includes(state)) continue;
    result["lumi-managed:" + id] = { minimumBytes, availableBytes, state, ...(allocated && { window, cacheBytes }) };
  }
  return result;
}

export function createCatalog({ supportDir, fetchImpl = fetch, origin = MANAGER_ORIGIN }) {
  const inference = createInferenceClient({ origin, fetchImpl });
  const managerToken = () => readFileSync(join(supportDir, "local-model-manager/token"), "utf8").trim();
  const scoped = (scope) => ({ Authorization: "Bearer " + scopedToken(managerToken(), scope) });

  let pending;
  let previous = [];

  const catalog = {};
  async function cards() {
    const signal = AbortSignal.timeout(3500);
    for (const scope of ["dapa-lumi-mac-chat-v1", "dapa-lumi-inference-v1"]) {
      const response = await fetchImpl(inference.baseURL + "/models", { redirect: "error", headers: scoped(scope),
        signal });
      if (!catalog.packages && response.status === 401 && scope === "dapa-lumi-mac-chat-v1") { await response.body?.cancel(); continue; }
      if (!response.ok) {
        await response.body?.cancel();
        fail(response.status, [401, 403].includes(response.status) ? "model_catalog_unauthorized" : "model_catalog_offline");
      }
      const { data, runtimeAPI, modelIssues, modelMemory } = (await response.json()) ?? {};
      if (!Array.isArray(data)) fail(502, "model_catalog_invalid");
      const rejections = new Map();
      if (runtimeAPI === 1 && modelIssues && typeof modelIssues === "object" && !Array.isArray(modelIssues)) {
        for (const [id, reason] of Object.entries(modelIssues)) {
          if (managedModelID.test(id) && preflightErrors.has(reason)) rejections.set(id, reason);
        }
      }
      if (catalog.packages && !catalog.packages.matches(data, rejections)) fail(502, "model_catalog_invalid");
      const memory = runtimeAPI === 1 && scope === "dapa-lumi-mac-chat-v1"
        ? adaptiveMemory(modelMemory, data, rejections, catalog.packages) : {};
      return { data, runtimeAPI, rejections, memory };
    }
    fail(401, "model_catalog_unauthorized");
  }

  function inventory() {
    pending ??= readInventory().finally(() => { pending = undefined; });
    return pending;
  }

  async function readInventory() {
    let data, runtimeAPI, rejections, memory;
    try { ({ data, runtimeAPI, rejections, memory } = await cards()); } catch (err) {
      const error = err.name === "TimeoutError" ? "model_catalog_timeout" :
        err instanceof SyntaxError ? "model_catalog_invalid" :
        ["model_catalog_invalid", "model_catalog_unauthorized"].includes(err.message) ? err.message : "model_catalog_offline";
      if (error === "model_catalog_unauthorized") previous = [];
      return { ready: [], unavailable: previous.map(m => ({ ...m, availability: "stale" })), error };
    }
    const models = data.filter((m) => m?.owned_by === "LUMI" && typeof m.id === "string" && managedModelID.test(m.id)
      && isNativeWeightFormat(m.weight_format)).map((m) => {
      const availability = ["loaded", "prepared"].includes(m.availability) ? m.availability : "runtime-unavailable";
      const installed = catalog.packages && m.combinationId &&
        catalog.packageOptions?.find(option => option.combinationId === m.combinationId);
      return {
        id: "lumi-managed:" + m.id, rawID: m.id,
        name: installed?.displayName ?? (typeof m.display_name === "string" && m.display_name.trim() &&
          m.display_name.length <= 100 ? m.display_name : m.id),
        engine: "LUMI", device: "mac", location: "local", source: "lumi",
        weightFormat: m.weight_format, availability,
        // Only this signed runner enforces a separate total-generation limit
        // after tokenizing the template. The public answer limit stays at 128.
        ...(installed?.runnerId === "muse-spark-nvfp4" &&
          ((installed.combinationId === "muse-spark-nvfp4-local-16" && installed.components.includes("lumi-muse-spark-nvfp4@0.1.12")) ||
           (installed.combinationId === "muse-spark-nvfp4-local-18" && installed.components.includes("lumi-muse-spark-nvfp4@0.1.14") &&
             m.context_control === "request") ||
           (installed.combinationId === "muse-spark-nvfp4-local-19" && installed.components.includes("lumi-muse-spark-nvfp4@0.1.15") &&
             m.context_control === "request")) &&
          m.supports_tools === false && m.max_output_tokens === 128 && { adaptiveCompletion: true }),
        ...(typeof m.precision === "string" && /^[A-Za-z0-9][A-Za-z0-9_./-]{0,23}$/.test(m.precision)
          && { precision: m.precision }),
        ...(typeof m.supports_tools === "boolean" && { supportsTools: m.supports_tools }),
        imageLimit: m.vision === true ? 1 : 0,
        contextWindow: runnerWindow(m),
        ...(m.runner_context_limit != null && { historyWindow: runnerHistoryWindow(m) }),
        ...(["request", "launch"].includes(m.context_control) && { contextControl: m.context_control }),
        ...(Number.isSafeInteger(m.max_output_tokens) && m.max_output_tokens > 0 && { maxOutputTokens: m.max_output_tokens }),
      };
    });
    const rejected = Array.from(rejections, ([id, rejection]) => ({ id: "lumi-managed:" + id, rejection }));
    previous = models;
    const ready = (m) => m.availability === "loaded" || m.availability === "prepared";
    return { ready: models.filter(ready), unavailable: models.filter((m) => !ready(m)),
      ...(rejected.length && { rejected }), ...(runtimeAPI === 1 && { runtimeAPI }),
      ...(Object.keys(memory).length && { modelMemory: memory }) };
  }

  async function managed(path, body, signal) {
    let response;
    try {
      response = await fetchImpl(origin + "/v1/lumi/" + path, {
        method: body ? "POST" : "GET", redirect: "error",
        headers: { Authorization: "Bearer " + managerToken(), "Content-Type": "application/json" },
        body: body ? JSON.stringify(body) : undefined,
        signal: AbortSignal.any([signal, AbortSignal.timeout(4000)]),
      });
    } catch (err) {
      if (err.name === "TimeoutError") fail(504, "model_download_timeout");
      fail(503, "model_download_service_offline");
    }
    if (response.ok) {
      try { return await managementPayload(response); } catch { fail(502, "invalid_model_download_response"); }
    }
    // Forward known source errors only. Manager messages may contain a local path.
    if (path.startsWith("sources/") && ![401, 403, 404].includes(response.status)) {
      const payload = await managementPayload(response).catch(() => null);
      if (sourceErrors.has(payload?.code)) fail(response.status, "model_download_" + payload.code);
    } else await response.body?.cancel();
    if (response.status === 404) {
      if (path.startsWith("sources/")) fail(409, "model_download_version");
      if (path.startsWith("jobs/")) fail(404, "model_download_expired");
      fail(503, "model_download_service_offline");
    }
    if ([401, 403].includes(response.status)) fail(response.status, "model_download_unauthorized");
    if (response.status >= 500) fail(503, "model_download_service_offline");
    if (response.status === 409) fail(409, path.startsWith("sources/") ? "model_download_conflict" : "model_download_busy");
    fail(400, "model_download_rejected");
  }

  return Object.assign(catalog, { inventory, inference, inferenceToken: () => inferenceToken(managerToken()),
    async download(p, b, s) {
      try {
        return await managed(p, b, s);
      } catch (error) {
        if (s.aborted || !b?.requestId || error.message !== "model_download_timeout") throw error;
        return managed(p, b, s);
      }
    },
    managerToken });
}

export function catalogModel({ id, name, engine, device, imageLimit, location, source, weightFormat, availability, contextWindow, precision }) {
  return { id, name, engine, device, imageLimit, location, source, weightFormat, availability, contextWindow,
    ...(precision && { precision }) };
}
