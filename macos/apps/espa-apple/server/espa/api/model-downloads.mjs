// SPDX-License-Identifier: MIT
import { randomUUID } from "node:crypto";
import { isAbsolute } from "node:path";
import { fail } from "../../../macos/agent/bots.mjs";
import { managedModelID } from "../../../macos/lumi/catalog.mjs";
import { uuid } from "./identity.mjs";
import { readJSON, reply } from "./http.mjs";

export function modelOperation(input) {
  const keys = Object.keys(input).sort().join(",");
  if (input.action === "catalog" && keys === "action,workspaceId") return { path: "catalog" };
  if (input.action === "job" && keys === "action,id,workspaceId" && typeof input.id === "string" &&
      /^[a-f0-9]{24}$/.test(input.id)) return { path: "jobs/" + input.id };

  // A v1 client can omit the id. Any transport retry must reuse the same manager request.
  const requestId = input.requestId === undefined ? randomUUID() : input.requestId;
  if (typeof requestId !== "string" || !uuid.test(requestId)) fail(400, "invalid_model_download_request");
  const fields = keys.replace(",requestId,", ",");
  if (input.action === "download" && fields === "action,modelId,workspaceId" &&
      typeof input.modelId === "string" && managedModelID.test(input.modelId))
    return { path: "sources/download", body: { model: input.modelId, requestId } };
  if (input.action === "import" && fields === "action,path,workspaceId" && typeof input.path === "string" &&
      isAbsolute(input.path) && Buffer.byteLength(input.path) <= 4096 && !/[\u0000-\u001f\u007f]/u.test(input.path))
    return { path: "sources/import", body: { path: input.path, requestId } };
  fail(400, "invalid_model_download_request");
}

export async function handleModelDownloads(req, res, { paired, catalog, roster, signal }) {
  if (req.method !== "POST") fail(405, "method_not_allowed");
  if (paired) fail(403, "model_download_requires_mac");
  const input = await readJSON(req, 8192);
  const workspaceId = roster().workspaceId;
  if (input?.workspaceId !== workspaceId) fail(409, "workspace_changed");
  if (catalog.packages?.localWeightsOnly && input.action === "download") fail(409, "local_weights_required");
  if (catalog.packages?.available && typeof input.action === "string" && input.action.startsWith("package")) {
    if (input.action === "packagePreview") {
      const item = catalog.packageOptions?.find(row => row.combinationId === input.combinationId);
      if (!item || !(item.localManifest === true ||
        (item.runnerId === "qwen36-affine" && item.format === "SafeTensors" && item.weightsId === "qwen36-mlx-affine-4bit") ||
        (item.runnerId === "qwen38-gsqrco" && item.format === "GGUF" && item.weightsId === "qwen38-gsq-rco-q2-0")
      )) fail(409, "package_incompatible");
      if ((item.localManifest || catalog.packages.localWeightsOnly) && input.scope === "weights")
        fail(409, "local_weights_required");
      if (input.scope !== "weights" && item.blockers.some(reason => reason !== "disk")) fail(409, "package_incompatible");
    }
    const result = await catalog.packages.request(input);
    if (roster().workspaceId !== workspaceId) fail(409, "workspace_changed");
    return reply(res, 200, result);
  }
  if (typeof catalog.download !== "function" || (catalog.packages && !catalog.packages.ready))
    fail(503, "model_download_service_offline");
  const { path, body } = modelOperation(input);
  const result = await catalog.download(path, body, signal);
  if (roster().workspaceId !== workspaceId) fail(409, "workspace_changed");
  return reply(res, 200, result);
}
