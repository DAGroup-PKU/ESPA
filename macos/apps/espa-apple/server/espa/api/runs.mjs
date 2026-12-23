// SPDX-License-Identifier: MIT
import { fail } from "../../../macos/agent/bots.mjs";
import { identifier, uuid } from "./identity.mjs";
import { readJSON, reply } from "./http.mjs";

export async function handleRuns(req, res, { path, paired, signal, localServices, roster, runs, validateChat,
  robotGrant, receipts, browser }) {
  if (paired) fail(403, "mac_only");
  const url = new URL(req.url, "http://localhost");
  const [route] = path.split("?");
  const workspaceId = roster().workspaceId;
  if (route === "runs" && req.method === "POST" && !url.search) {
    const turn = await readJSON(req, 40 * 1024 * 1024);
    if (turn?.chatMailChannel !== undefined && !localServices) fail(403, "mac_only");
    validateChat(turn, true);
    if (turn.coding || turn.botId || turn.messages.some((m) => m.jpegImages?.length)) fail(400, "ordinary_text_chat_required");
    const [status, result] = runs.start(turn, () => {
      if (roster().workspaceId !== turn.workspaceId) fail(409, "workspace_changed");
    }, robotGrant(turn, localServices));
    return reply(res, status, result);
  }
  if (route === "runs" && (req.method === "GET" || req.method === "DELETE")) {
    const id = url.searchParams.get("conversationId");
    const keys = [...url.searchParams.keys()].sort().join();
    const exact = req.method === "GET" && keys === "conversationId,requestId,workspaceId";
    const requestId = exact ? url.searchParams.get("requestId") : undefined;
    if (!identifier(id) || (exact ? !identifier(requestId) : !["conversationId", "conversationId,workspaceId"].includes(keys)))
      fail(400, "invalid_conversation");
    if (url.searchParams.has("workspaceId") && url.searchParams.get("workspaceId") !== workspaceId) fail(409, "workspace_changed");
    if (req.method === "DELETE") {
      runs.forget(workspaceId, id);
      receipts.forgetConversation(workspaceId, id);
      browser?.forgetConversation?.(workspaceId, id);
      return reply(res, 200, { ok: true });
    }
    return reply(res, 200, { runs: runs.list(workspaceId, id, requestId) });
  }
  const [resource, id, operation, ...extra] = route.split("/");
  const runId = id?.toLowerCase();
  if (resource !== "runs" || !uuid.test(runId ?? "") || extra.length || operation === "") fail(404, "run_not_found");
  if (!operation && req.method === "GET" && !url.search) return reply(res, 200, runs.status(workspaceId, runId));
  if (operation === "cancel" && req.method === "POST" && !url.search) return reply(res, 200, await runs.cancel(workspaceId, runId));
  if (operation === "timeout" && req.method === "POST" && !url.search) return reply(res, 200, await runs.timeout(workspaceId, runId));
  if (operation === "revoke-web" && req.method === "POST" && !url.search) return reply(res, 200, await runs.revokeWeb(workspaceId, runId));
  if (operation === "events" && req.method === "GET") {
    const cursor = url.searchParams.get("after") ?? "0";
    if ((url.search && [...url.searchParams.keys()].join() !== "after") || !/^\d+$/.test(cursor)) fail(400, "invalid_event_cursor");
    return await runs.events(workspaceId, runId, Number(cursor), res, signal);
  }
  fail(405, "method_not_allowed");
}
