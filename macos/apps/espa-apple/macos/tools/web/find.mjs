// SPDX-License-Identifier: MIT
import { createHmac, timingSafeEqual } from "node:crypto";
import { failure, fields, limits } from "./contracts.mjs";
import { bounded } from "./transport.mjs";
import { compute, isolate } from "./compute.mjs";
import { findPassages, footer } from "./passages.mjs";

const messages = {
  invalid_input: "请检查快照编号、查询、模式、预算或游标。",
  parse_error: "无法处理快照。", blocked: "未获授权读取此快照。", snapshot_unavailable: "快照已失效或不存在。",
  budget_exhausted: "预算不足，无法展示完整证据。", timeout: "页内查找超时。", cancelled: "已取消页内查找。",
};
const valid = x => typeof x === "string" && x.isWellFormed() && x.trim() &&
  !/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/.test(x);

function input(args, key) {
  if (!fields(args, ["snapshot_id", "query", "mode", "max_chars", "cursor"])) return;
  const { snapshot_id, query } = args;
  const mode = "mode" in args ? args.mode : "literal";
  const max_chars = "max_chars" in args ? args.max_chars : 12000;
  if (!valid(snapshot_id) || !valid(query) || query.length > 2048 || [...query].length > 1024 ||
      !["literal", "passage"].includes(mode) || !Number.isSafeInteger(max_chars) ||
      max_chars < 1 || max_chars > 12000) return;
  // Only a position and its authentication tag travel with the caller. No query or document is serialized.
  const scope = JSON.stringify([snapshot_id, mode, query]);
  function cursor({ index, offset }) {
    const bytes = Buffer.alloc(8);
    bytes.writeUInt32BE(index);
    bytes.writeUInt32BE(offset, 4);
    const tag = createHmac("sha256", key).update(scope).update(bytes).digest().subarray(0, 16);
    return Buffer.concat([bytes, tag]).toString("base64url");
  }
  const position = { index: 0, offset: 0 };
  if ("cursor" in args) {
    if (typeof args.cursor !== "string" || !/^[\w-]{32}$/.test(args.cursor)) return;
    const bytes = Buffer.from(args.cursor, "base64url");
    position.index = bytes.readUInt32BE();
    position.offset = bytes.readUInt32BE(4);
    if (!timingSafeEqual(Buffer.from(cursor(position)), Buffer.from(args.cursor))) return;
  }
  return { snapshot_id, query, mode, limit: max_chars, cursor, position };
}

function result(start, stages, limit, reason, found, record) {
  let text = reason ? messages[reason] : found.text;
  let chars = [...text].length;
  if (chars > limit) { text = ""; chars = 0; }
  const evidence = reason ? { sources: [], documents: [], passages: [], truncated: false } : {
    sources: structuredClone(record.sources), documents: structuredClone(record.documents),
    passages: found.passages, truncated: !!found.next_cursor || found.passages.some(p => p.partial_context),
    ...(found.next_cursor && { next_cursor: found.next_cursor }),
  };
  const state = reason ? failure(reason, reason === "cancelled" && found ? "complete" : "none") : { outcome: "completed", matches: evidence.passages.length ? "hits" : "empty",
    coverage: "complete", reasons: [] };
  const metrics = { elapsed_ms: Date.now() - start, stages_ms: stages, traffic: [], cache_hit: !reason,
    output_chars: chars, output_bytes: Buffer.byteLength(text), tokens: null, token_method: null,
    cost: 0, currency: null, cost_method: "free" };
  return { text, isError: !!reason, web: { version: 1, operation: "find_in_page",
    execution: { ...state, attempts: [], queries: [] }, evidence, metrics } };
}

export async function findInPage(args, context, { lookupSnapshot, key, reject, replay }) {
  const start = Date.now();
  const stages = { search: 0, fetch: 0, parse: 0, rank: 0, extract: 0 };
  const params = input(args, key);
  const { signal, deadline, budget } = context;
  const { duration, chars } = limits(budget);
  const end = Math.min(start + duration, deadline);
  const limit = Math.max(0, Math.min(params?.limit ?? 12000, chars));
  let found;
  const fail = reason => ({ result: result(start, stages, limit, reason, found) });
  if (reject || !params) return fail(reject ?? "invalid_input");
  if (!limit || duration <= 0) return fail("budget_exhausted");
  params.limit = limit;
  const id = params.snapshot_id;
  const clock = new AbortController();
  const active = AbortSignal.any([signal, clock.signal]);
  const timer = setTimeout(() => clock.abort(), Math.max(0, end - start));

  function interrupted() {
    if (signal.aborted) return "cancelled";
    if (active.aborted || Date.now() >= end) return "timeout";
  }
  async function permit(resource_id, destination) {
    const stop = interrupted();
    if (stop) return stop;
    let allowed;
    try {
      allowed = await bounded(() => context.allows({ operation: "find_in_page", resource_id, destination }), active);
    } catch { allowed = false; }
    return interrupted() ?? (allowed === true ? undefined : "blocked");
  }

  try {
    let stop = await permit(id);
    if (stop) return fail(stop);
    if (replay?.pending) await bounded(() => replay.pending, active);
    const parent = lookupSnapshot(id);
    if (!parent || replay && !replay.result) return fail(interrupted() ?? "snapshot_unavailable");
    const { snapshot, result: original } = parent;
    const sites = original.web.metrics.traffic.map(t => t.site);

    async function verify() {
      for (const site of sites) {
        const denied = await permit(id, site) ?? await permit(snapshot.source_id, site);
        if (denied) return denied;
      }
      const denied = await permit(snapshot.source_id) ?? await permit(id);
      if (denied) return denied;
      if (lookupSnapshot(id) !== parent || replay && !replay.result) return "snapshot_unavailable";
    }
    stop = await verify();
    if (stop) return fail(stop);
    if (replay && !replay.result) return fail("snapshot_unavailable");
    if (replay) {
      const { text, web } = replay.result;
      found = { text, passages: structuredClone(web.evidence.passages), next_cursor: web.evidence.next_cursor };
    } else {
      const before = Date.now(), began = performance.now();
      if (isolate(parent.bytes)) {
        const { cursor, ...request } = params;
        const { blocks, source_id, snapshot_id, title, final_url } = snapshot;
        const computed = await compute("find", {
          snapshot: { blocks, source_id, snapshot_id, title, final_url }, params: request,
        }, context, end);
        stop = computed.reason;
        found = computed.found;
        stages.rank = computed.rank ?? 0;
        if (context.wall) context.wall.rank = computed.wallRank ?? 0;
      } else found = findPassages(snapshot, params, stages, context.wall);
      if (found?.nextPosition) {
        found.next_cursor = params.cursor(found.nextPosition);
        found.text += footer(found.next_cursor);
      }
      if (context.wall) context.wall.extract = Math.max(0, performance.now() - began - context.wall.rank);
      stages.extract = Math.max(0, Date.now() - before - stages.rank);
    }
    stop ??= await verify();
    if (stop || !found) return fail(stop ?? "budget_exhausted");
    return { result: result(start, stages, limit, null, found, original.web.evidence), expires: parent.expires, parent };
  } catch (error) {
    const reason = interrupted();
    if (!reason) throw error;
    return fail(reason);
  } finally { clearTimeout(timer); }
}
