// SPDX-License-Identifier: MIT
import { once } from "node:events";
import { fail } from "./bots.mjs";

export const stopped = "已撤销本轮联网权限，本轮已停止。";
const withheld = "本轮已结束，联网权限已撤销，未重新读取结果。";

// Legacy progress was parsed from untrusted engine output. Preserve its cursor, never its measurement.
function legacyProgress(frame) {
  if (frame.type === "webTraffic" || frame.type === "reasoning") return { type: "reasoning", text: "" };
  if (frame.type === "error" && !["cancelled", "run_interrupted", "model_unavailable"].includes(frame.error))
    return { type: "error", error: "本轮请求未能完成。" };
  if (frame.type === "tool" && (frame.scope === "network" || ["联网搜索", "网页读取", "页内查找"].includes(frame.name))) {
    const { type, callId, status, kind, name, device, scope, destination } = frame;
    return { type, callId, status, kind, name, device, scope, destination };
  }
  return frame;
}

// Keep the original cursor and durable receipt, without replaying evidence to a withdrawn client.
function withdrawnFrame(frame, sequence, cutoff) {
  switch (frame.type) {
    case "start":
    case "taskStep": return frame;
    case "toolReceipt": return { type: frame.type, receipt: frame.receipt };
    case "done": {
      const { webCitations, webReferenceDetails, ...safe } = frame;
      return { ...safe, answer: sequence > cutoff ? stopped : withheld };
    }
    case "error": return { type: "error", error: ["cancelled", "run_interrupted"].includes(frame.error) ? frame.error : withheld,
      requestId: frame.requestId, conversationId: frame.conversationId, privacy: frame.privacy };
    case "tool": {
      const { type, callId, status, kind, name, device, scope, destination } = frame;
      return { type, callId, status, kind, name, device, scope, destination,
        ...(frame.webVersion === 1 && { webVersion: 1 }) };
    }
    case "delta": if (sequence > cutoff) return { type: "delta", replace: true, text: stopped };
  }
  return { type: "reasoning", text: "" };
}

export function replayFrame(frame) {
  if (frame.type === "changes") return { type: "reasoning", text: "" };
  if (frame.type === "reasoning") return { type: "reasoning", text: "" };
  if (frame.type === "localAction") {
    const { id, kind, webLookup, localReminder } = frame.proposal;
    return { ...frame, actionPending: false, proposal: { id, kind, webLookup, localReminder, detail: "操作已结束。" } };
  }
  if (frame.type === "tool") {
    const { type, callId, kind, name, status, device, scope, destination, webVersion, parentCallId, engineStepId, engineMessageId } = frame;
    return { type, callId, kind, name, status, device, scope, destination, webVersion, parentCallId, engineStepId, engineMessageId };
  }
  if (frame.type === "webTraffic" && frame.webVersion !== 1) return { type: "reasoning", text: "" };
  return frame;
}

export async function streamRun({ journal, change, live, chat, initial }, after, res, signal) {
  const { runId } = initial;
  const old = journal.legacy(runId);
  if (!initial.replayAvailable) fail(410, "run_replay_expired");
  if (!Number.isSafeInteger(after) || after < 0 || after > initial.lastSequence) fail(400, "invalid_event_cursor");
  res.writeHead(200, { "Content-Type": "application/x-ndjson", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff" });
  res.flushHeaders();
  const heartbeat = setInterval(() => {
    if (!res.destroyed && !res.writableNeedDrain) res.write("\n");
  }, 20_000);
  try {
    while (!signal.aborted && !res.destroyed) {
      const state = journal.get(runId);
      if (!state?.replayAvailable) break;
      if (after === state.lastSequence) {
        if (state.status !== "queued" && state.status !== "running") break;
        await once(change, runId, { signal });
        continue;
      }
      const page = journal.page(runId, after);
      if (!page.length) throw new Error("missing_event");
      for (const row of page) {
        if (row.sequence !== after + 1) throw new Error("invalid_event_sequence");
        const execution = live.get(runId);
        const stored = execution?.deltas.get(row.sequence) ?? replayFrame(JSON.parse(row.frame));
        const frame = state.revokedAfter !== null ? withdrawnFrame(stored, row.sequence, state.revokedAfter)
          : old ? legacyProgress(stored) : stored;
        if (frame.type === "localAction") {
          const card = execution?.proposals.has(frame.proposal.id) && chat.lookupProposal?.(runId, frame.proposal.id);
          frame.actionPending = !!card;
          if (frame.actionPending) frame.proposal = card;
        }
        after = row.sequence;
        if (!res.write(JSON.stringify({ ...frame, sequence: after }) + "\n")) {
          await once(res, "drain", { signal });
          // A completion or revocation can replace every remaining row while the socket is blocked.
          break;
        }
      }
    }
  } finally { clearInterval(heartbeat); }
  if (!res.destroyed) res.end();
}
