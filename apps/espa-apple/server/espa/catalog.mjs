// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Models ESPA can chat with: the LUMI models the local model manager prepared, plus model downloads and trials.
import { createHash, createHmac } from "node:crypto";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { gzipSync } from "node:zlib";
import { fail } from "./bots.mjs";
import { contextBaseline } from "./text-tools.mjs";

export const MANAGER_ORIGIN = "http://127.0.0.1:8767";
export const managedModelID = /^dapa\/[a-z0-9][a-z0-9._-]{0,63}$/;
const verifiedFormats = new Set(["LUMI", "Strata", "GGUF", "FTW", "SafeTensors"]);

export function createCatalog({ supportDir, fetchImpl = fetch, origin = MANAGER_ORIGIN }) {
  const managerToken = () => readFileSync(join(supportDir, "local-model-manager/token"), "utf8").trim();
  const trialToken = () => readFileSync(join(supportDir, "local-model-manager/frontier-token"), "utf8").trim();
  const scoped = (scope) => ({ Authorization: "Bearer " + createHmac("sha256", managerToken()).update(scope).digest("hex") });

  async function cards() {
    for (const scope of ["dapa-lumi-mac-chat-v1", "dapa-lumi-inference-v1"]) {
      const response = await fetchImpl(origin + "/lumi/v1/models", { redirect: "error", headers: scoped(scope),
        signal: AbortSignal.timeout(3500) });
      if (response.status === 401 && scope === "dapa-lumi-mac-chat-v1") { await response.body?.cancel(); continue; }
      if (!response.ok) throw new Error("model_source_unavailable");
      const { data } = await response.json();
      return Array.isArray(data) ? data : [];
    }
    return [];
  }

  async function inventory() {
    let data = [];
    try { data = await cards(); } catch { data = []; }
    const models = data.filter((m) => m?.owned_by === "LUMI" && typeof m.id === "string" && managedModelID.test(m.id)).map((m) => {
      const verified = verifiedFormats.has(m.weight_format) || m.backend === "strata-metal";
      let availability = m.availability === "loaded" ? "loaded" : "prepared";
      if (!verified) availability = "format-unverified";
      else if (m.availability === "runtime-unavailable") availability = "runtime-unavailable";
      const context = [m.context_length, m.max_model_len].filter((v) => Number.isSafeInteger(v) && v >= 512 && v <= 1_048_576);
      return {
        id: "lumi-managed:" + m.id, rawID: m.id,
        name: typeof m.display_name === "string" && m.display_name.trim() && m.display_name.length <= 100 ? m.display_name : m.id,
        engine: "LUMI", device: "mac", location: "local", source: "lumi",
        weightFormat: verified ? m.weight_format || "LUMI" : undefined, availability,
        imageLimit: verified && m.vision === true ? 1 : 0,
        contextWindow: context.length ? Math.min(...context) : undefined,
        // The system prompt and tool descriptions as last measured for this model (tokens), for the App's ring.
        contextBaseline: contextBaseline(m.id),
      };
    });
    const ready = (m) => m.availability === "loaded" || m.availability === "prepared";
    return { ready: models.filter(ready), unavailable: models.filter((m) => !ready(m)) };
  }

  async function managed(path, body, signal, scope, workspaceId) {
    let response;
    try {
      response = await fetchImpl(origin + "/v1/lumi/" + path, {
        method: body ? "POST" : "GET", redirect: "error",
        headers: { Authorization: "Bearer " + (scope === "model_trial" ? trialToken() : managerToken()),
          "Content-Type": "application/json", ...(workspaceId ? { "X-DAPA-Trial-Workspace": workspaceId } : {}) },
        body: body ? JSON.stringify(body) : undefined,
        signal: AbortSignal.any([signal, AbortSignal.timeout(5000)]),
      });
    } catch { fail(503, scope + "_service_offline"); }
    if (response.status === 404) {
      if (scope === "model_trial" && path !== "trials") fail(404, "model_trial_unavailable");
      fail(503, scope + "_service_offline");
    }
    if (!response.ok) fail(response.status === 409 ? 409 : 400, scope + "_rejected");
    const chunks = [];
    let bytes = 0;
    for await (const chunk of response.body) {
      bytes += chunk.length;
      if (bytes > 64 * 1024) fail(502, "invalid_" + scope + "_response");
      chunks.push(chunk);
    }
    try { return JSON.parse(Buffer.concat(chunks)); } catch { fail(502, "invalid_" + scope + "_response"); }
  }

  return { inventory, download: (p, b, s) => managed(p, b, s, "model_download"),
    trial: (p, b, s, w) => managed(p, b, s, "model_trial", w), managerToken };
}

export function catalogModel({ id, name, engine, device, imageLimit, location, source, weightFormat, availability, contextWindow,
  contextBaseline }) {
  return { id, name, engine, device, imageLimit, location, source, weightFormat, availability, contextWindow,
    ...(contextBaseline ? { contextBaseline: { system: contextBaseline.system, tools: contextBaseline.tools,
      estimated: contextBaseline.estimated } } : {}) };
}

export function reply(res, status, body) {
  const data = JSON.stringify(body);
  res.writeHead(status, { "Content-Type": "application/json", "Cache-Control": "no-store", "Content-Length": Buffer.byteLength(data) });
  res.end(data);
}

export function replyCatalog(req, res, catalog) {
  const data = Buffer.from(JSON.stringify(catalog));
  const etag = 'W/"' + createHash("sha256").update(data).digest("hex") + '"';
  const headers = { "Content-Type": "application/json", "Cache-Control": "no-store", ETag: etag, Vary: "Accept-Encoding" };
  if (req.headers["if-none-match"] === etag) { res.writeHead(304, headers); return res.end(); }
  const gzip = /\bgzip\b/i.test(req.headers["accept-encoding"] ?? "") && data.length >= 2048 ? gzipSync(data) : null;
  const body = gzip && gzip.length < data.length ? gzip : data;
  if (body === gzip) headers["Content-Encoding"] = "gzip";
  res.writeHead(200, { ...headers, "Content-Length": body.length });
  return res.end(body);
}

export async function readJSON(req, limit) {
  if ((req.headers["content-type"] ?? "").split(";")[0] !== "application/json") fail(415, "json_required");
  const chunks = [];
  let length = 0;
  for await (const chunk of req) {
    length += chunk.length;
    if (length > limit) fail(413, "request_too_large");
    chunks.push(chunk);
  }
  try { return JSON.parse(Buffer.concat(chunks)); } catch { fail(400, "invalid_json"); }
}
