// SPDX-License-Identifier: MIT
import { randomUUID } from "node:crypto";
import { fail } from "../../../macos/agent/bots.mjs";
import { reply } from "./http.mjs";
import { makeToolReceipt } from "../../../macos/agent/tool-receipts.mjs";

export function operationScope(req, workspaceId, botId, deviceId) {
  const runId = req.headers["x-espa-run-id"], callId = req.headers["x-espa-call-id"];
  const conversationId = req.headers["x-espa-conversation-id"];
  if ((runId === undefined) !== (callId === undefined)) fail(400, "invalid_tool_receipt_scope");
  return { workspaceId, botId, deviceId, conversationId, runId: runId ?? randomUUID(), callId: callId ?? randomUUID() };
}

// Preserve the original result shape on first delivery. A replay exposes the receipt, never private file contents or an old lease.
export async function operationResponse(res, receipts, spec, dispatch, { classify = () => "succeeded", flat = false } = {}) {
  async function execute() {
    try {
      const result = await dispatch();
      return { status: classify(result), result };
    } catch (error) {
      // These codes are deliberate rejections from validation, permission or optimistic-concurrency checks.
      if (error.notDispatched || (!error.outcomeUnknown && [400, 401, 403, 404, 409, 413, 422].includes(error.status))) {
        return { status: "failed", error };
      }
      throw error;
    }
  }
  let outcome;
  if (spec.effect === "read") {
    makeToolReceipt(spec, "accepted");
    try { outcome = await execute(); } catch (error) { outcome = { status: "failed", error }; }
    outcome.receipt = makeToolReceipt(spec, outcome.status);
    if (spec.review) outcome.receipt.privacy = spec.review.finish(outcome.result);
  } else {
    outcome = await receipts.execute(spec, execute);
  }
  const { receipt, result, error, replayed, inFlight } = outcome;
  if (error) {
    const status = Number.isInteger(error.status) ? error.status : 503;
    return reply(res, status, { error: error.status ? error.message : "mac_host_unavailable", receipt });
  }
  if (replayed) return reply(res, 200, { receipt, replayed: true, inFlight });
  return reply(res, 200, flat ? { ...result, receipt } : { result, receipt });
}
