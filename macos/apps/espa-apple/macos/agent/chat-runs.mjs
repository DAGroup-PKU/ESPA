// SPDX-License-Identifier: MIT
import { EventEmitter } from "node:events";
import { active, openRunJournal } from "./run-journal.mjs";
import { stopped, streamRun } from "./run-events.mjs";
import { fail } from "./bots.mjs";
import { validateProxy } from "./web-proxy.mjs";
import { approvalScope } from "./chat-approval.mjs";

export function createChatRuns(file, chat, openWeb, resolveWebProxy, supportedOperations = () => [], resolveMailAccount, tasks) {
  const journal = openRunJournal(file);
  const shutdown = new AbortController();
  const change = new EventEmitter();
  change.setMaxListeners(0);
  const live = new Map();
  const draining = new Map();
  function release(runId) {
    const execution = live.get(runId);
    live.delete(runId);
    if (execution?.web) {
      const pending = execution.web.close();
      draining.set(runId, pending);
      pending.finally(() => draining.delete(runId));
    }
    return execution;
  }
  function record(runId, frame, status) {
    journal.append(runId, frame, status, live.get(runId));
    change.emit(runId);
  }

  function receipt(row) {
    const owner = live.get(row.runId);
    const ids = owner?.proposals ?? [];
    const queuePosition = row.status === "queued" ? owner?.position?.() : 0;
    return { runId: row.runId, workspaceId: row.workspaceId, conversationId: row.conversationId,
      webEnabled: row.webEnabled === null ? null : Boolean(row.webEnabled), webRevoked: row.revokedAfter !== null,
      requestId: row.requestId, status: row.status, lastSequence: row.lastSequence, replayAvailable: Boolean(row.replayAvailable),
      ...(row.status === "queued" && owner?.hostQueued && { hostQueued: true }),
      ...(queuePosition > 0 && { queuePosition }),
      pendingActionIds: [...ids].filter((id) => chat.hasProposal(id)) };
  }

  function status(workspaceId, runId) {
    journal.expireReplay();
    const row = journal.get(runId);
    if (!row || row.workspaceId !== workspaceId) fail(404, "run_not_found");
    return receipt(row);
  }

  function start(turn, checkWorkspace, robots) {
    const { existing, runId } = journal.admit(turn);
    if (existing) return [200, receipt(existing)];
    const controller = new AbortController();
    const proposals = new Set();
    // Derive the route only for new runs. A retry must match the original request and replay its stored mode.
    const online = turn.publicWebSearchEnabled === true;
    const mode = { ...approvalScope(turn, runId, "local-mac"),
      ...(turn.chatOperations && { chatOperations: [...turn.chatOperations] }),
      ...(turn.chatTaskVersion === 1 && { chatTaskVersion: 1, chatTaskOperations: [...turn.chatTaskOperations] }),
      ...(turn.chatTaskSourcesVersion === 1 && { chatTaskSourcesVersion: 1 }),
      ...(turn.chatMailChannel === "smtp" && { chatMailChannel: "smtp", chatMailChannelVersion: 1,
        chatMailVerificationId: turn.chatMailVerificationId }),
      ...(turn.chatMailAccountVersion === 1 && { chatMailAccountVersion: 1, chatMailRevision: turn.chatMailRevision,
        ...(turn.chatMailAccountId && { chatMailAccountId: turn.chatMailAccountId }) }),
      ...(online && resolveWebProxy && { webNetworkMode: "follow",
        ...(turn.webParallelSearch === true && { webParallelSearch: true }),
        ...(turn.webMultiSourceSearch === true && { webMultiSourceSearch: true }) }) };
    const execution = { controller, proposals, deltas: new Map(), online, modelId: turn.modelId, mode };
    live.set(runId, execution);
    const emit = (frame) => {
      if (!live.has(runId)) return;
      if (execution.ending && frame.type !== "webTraffic" && frame.type !== "webInterrupted") return;
      if (frame.type === "reasoning" && frame.text === "") return;
      if (frame.type === "localAction") proposals.add(frame.proposal.id);
      let state = "running";
      if (frame.type === "done") state = ["timeout", "interrupted"].includes(frame.finishReason) ? "interrupted" : "completed";
      if (frame.type === "error") state = ["run_interrupted", "model_interrupted", "engine_unavailable",
        "runtime_interrupted", "runtime_timeout"].includes(frame.error)
        ? "interrupted" : "failed";
      if (!active(state) && execution.review && !frame.privacy)
        frame = { ...frame, requestId: turn.requestId, conversationId: turn.conversationId, privacy: execution.review.summary(), masking: execution.review.masking?.() };
      record(runId, frame.type === "start" ? { ...frame, ...mode } : frame, state);
      if (!active(state)) release(runId);
    };
    chat.run(turn, { local: true, durableRun: true, runId, robots, requestedAt: Date.now(), signal: controller.signal, emit,
      readPublic: tasks?.read,
      tasks: mode.chatTaskVersion === 1 ? { ...tasks, available: () => tasks.available(turn) } : undefined,
      supportsOperation: name => mode.chatTaskVersion === 1
        ? mode.chatTaskOperations.includes(name) && tasks?.available(turn)
        : supportedOperations().includes(name) && mode.chatOperations?.includes(name),
      resolveMailAccount: sender => resolveMailAccount?.(turn, sender),
      onQueued(position) { execution.hostQueued = true; execution.position = position; },
      async onStart(offlineRequest, review) {
        checkWorkspace();
        execution.position = undefined;
        execution.review = review;
        journal.markRunning(runId);
        if (execution.online && openWeb && !offlineRequest) {
          let proxy;
          if (mode.webNetworkMode) {
            try {
              const target = await resolveWebProxy({ signal: controller.signal });
              proxy = target === null ? null : Object.freeze(validateProxy(target?.host, target?.port));
            } catch (error) {
              emit({ type: "start", requestId: turn.requestId, conversationId: turn.conversationId,
                modelId: turn.modelId, engine: "LUMI", device: "mac" });
              if (mode.chatTaskVersion === 1) {
                emit({ type: "done", finishReason: "stop", requestId: turn.requestId, conversationId: turn.conversationId,
                  modelId: turn.modelId, engine: "LUMI", device: "mac", taskDraftRetained: true,
                  answer: "无法确认 Mac 当前网络设置。本轮未联网或发送，输入已保留。" });
              } else emit({ type: "error", error: "web_proxy_unavailable" });
              throw error;
            }
            controller.signal.throwIfAborted();
            checkWorkspace();
          }
          execution.web = openWeb(Object.freeze({ workspaceId: turn.workspaceId, conversationId: turn.conversationId,
            deviceId: "local-mac", runId }), () => {
            try { checkWorkspace(); return true; }
            catch { stop(turn.workspaceId, runId, true); return false; }
          }, proxy, mode.webParallelSearch, mode.webMultiSourceSearch);
          return execution.web;
        }
      },
    }).then(() => {
      if (live.has(runId)) emit({ type: "error", error: "run_incomplete" });
    }).catch(() => emit({ type: "error", error: "chat_execution_failed" }));
    return [201, receipt(journal.get(runId))];
  }

  function stop(workspaceId, runId, revoke) {
    const prior = status(workspaceId, runId);
    const execution = live.get(runId);
    if (revoke) {
      if (prior.webEnabled === false || prior.webRevoked) return prior;
      journal.withdraw(runId);
    }
    if (!execution) return revoke ? status(workspaceId, runId) : prior;
    const turn = chat.currentTurn?.();
    const summary = turn?.runId === runId ? turn.interruptionAnswer?.(revoke) : !revoke && execution.summary;
    release(runId);
    execution.controller.abort();
    if (revoke) {
      const route = { requestId: prior.requestId, conversationId: prior.conversationId,
        modelId: execution.modelId, engine: "LUMI", device: "mac" };
      if (!prior.lastSequence) record(runId, { type: "start", ...route, ...execution.mode }, "running");
      const answer = [summary, stopped].filter(Boolean).join("\n\n");
      record(runId, { type: "delta", replace: true, text: answer }, "running");
      record(runId, { type: "done", ...route, answer, finishReason: "stop", privacy: execution.review?.summary(), masking: execution.review?.masking?.() }, "completed");
    } else {
      if (summary) record(runId, { type: "delta", replace: true, text: summary }, "running");
      record(runId, { type: "error", error: "cancelled", requestId: prior.requestId,
        conversationId: prior.conversationId, privacy: execution.review?.summary(), masking: execution.review?.masking?.() }, "cancelled");
    }
    return status(workspaceId, runId);
  }

  // Aborting a socket can make its final counters available. Allow only metering until it settles.
  function drainTransfers(runId, execution) {
    if (execution.ending) return execution.ending;
    const turn = chat.currentTurn?.();
    if (turn?.runId !== runId || !turn.webProgress?.pending) return;
    execution.summary = turn.interruptionAnswer?.(false);
    execution.ending = Promise.resolve().then(async () => {
      await execution.web?.close();
      if (live.has(runId)) turn.webProgress.flush();
    });
    execution.controller.abort();
    return execution.ending;
  }

  async function stopAndWait(workspaceId, runId, revoke) {
    if (!revoke && live.has(runId)) {
      status(workspaceId, runId);
      const drainingTraffic = drainTransfers(runId, live.get(runId));
      if (drainingTraffic) await drainingTraffic;
    }
    const result = stop(workspaceId, runId, revoke);
    await draining.get(runId);
    return result;
  }

  async function timeout(workspaceId, runId) {
    const prior = status(workspaceId, runId);
    const execution = live.get(runId);
    if (!execution) return prior;
    if (execution.ending) return stopAndWait(workspaceId, runId, false);
    const turn = chat.currentTurn?.();
    if (turn?.runId === runId && turn.timeout) {
      await turn.timeout();
    } else {
      // A queued request has no tool session or engine events to finish.
      release(runId);
      execution.controller.abort();
      const route = { requestId: prior.requestId, conversationId: prior.conversationId,
        modelId: execution.modelId, engine: "LUMI", device: "mac" };
      const answer = "本轮请求超时，尚未取得可交付的结果。";
      if (!prior.lastSequence) record(runId, { type: "start", ...route, ...execution.mode }, "running");
      record(runId, { type: "delta", replace: true, text: answer }, "running");
      record(runId, { type: "done", ...route, answer, finishReason: "timeout", privacy: execution.review?.summary(), masking: execution.review?.masking?.() }, "interrupted");
    }
    return status(workspaceId, runId);
  }

  function forget(workspaceId, conversationId) {
    const ids = journal.forget(workspaceId, conversationId);
    for (const id of ids) {
      const execution = release(id);
      execution?.controller.abort();
      change.emit(id);
    }
    chat.forgetConversation?.(workspaceId, conversationId);
  }

  function events(workspaceId, runId, after, res, signal) {
    return streamRun({ journal, change, live, chat, initial: status(workspaceId, runId) },
      after, res, AbortSignal.any([signal, shutdown.signal]));
  }

  return { start, status, events, forget, timeout,
    get busy() { return live.size > 0 || draining.size > 0; },
    cancel: (workspaceId, runId) => stopAndWait(workspaceId, runId, false),
    revokeWeb: (workspaceId, runId) => stopAndWait(workspaceId, runId, true),
    list(workspaceId, conversationId, requestId) {
      journal.expireReplay();
      if (requestId !== undefined) {
        const row = journal.lookup(workspaceId, conversationId, requestId);
        return row ? [receipt(row)] : [];
      }
      return journal.list(workspaceId, conversationId).map(receipt);
    },
    async close() {
      shutdown.abort();
      const transfers = [];
      for (const [runId, execution] of live) {
        const interrupt = () => {
          if (!release(runId)) return;
          execution.controller.abort();
          record(runId, { type: "error", error: "run_interrupted" }, "interrupted");
        };
        const pending = drainTransfers(runId, execution);
        if (pending) transfers.push(pending.then(interrupt));
        else interrupt();
      }
      if (transfers.length) await Promise.all(transfers);
      journal.close();
      return Promise.allSettled(draining.values());
    },
  };
}
