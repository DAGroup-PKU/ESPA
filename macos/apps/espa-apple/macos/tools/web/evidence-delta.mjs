// SPDX-License-Identifier: MIT
import { createHash } from "node:crypto";
import { fields, isRecord, limits } from "./contracts.mjs";
import { canonicalUrl } from "./identity.mjs";
import { rankingEvidence } from "./ranking-evidence.mjs";

const failed = reason => ({ ok: false, reason });
const valid = s => typeof s === "string" && s.length <= 1024 && s.isWellFormed() &&
  s.trim() === s && s.length > 0 && !/[\p{Cc}\p{Bidi_Control}]/u.test(s);
const unique = list => Array.isArray(list) && list.length <= 64 &&
  Array.from(list).every(valid) && new Set(list).size === list.length;
const digest = text => createHash("sha256").update(text).digest("hex");
const keys = ["added", "duplicates", "corroborated", "conflicts", "changed", "gaps", "newLeads", "repeatedLeads"];

function plan(request) {
  if (!fields(request, ["previous", "current", "claims", "required", "rankings"])) return;
  const { previous = [], current, claims = [], required = [], rankings = [] } = request;
  if (!unique(previous) || !unique(current) || !current.length || !unique(required) ||
      !Array.isArray(claims) || claims.length > 256 || !Array.isArray(rankings) || rankings.length > 64) return;
  const ids = new Set([...previous, ...current]);
  if (ids.size > 64) return;
  const selections = new Map(), boards = new Map();
  for (const field of claims) {
    if (!fields(field, ["callId", "evidence_id", "key", "start", "end", "origin"]) ||
        !ids.has(field.callId) || !valid(field.evidence_id) || !valid(field.key) ||
        ("origin" in field && !valid(field.origin)) || !Number.isSafeInteger(field.start) ||
        !Number.isSafeInteger(field.end) || field.start < 0 || field.end <= field.start) return;
    if (!selections.has(field.callId)) selections.set(field.callId, []);
    selections.get(field.callId).push(field);
  }
  for (const config of rankings) {
    if (!fields(config, ["callId", "scope", "window", "record", "expectedHash"])) return;
    const { callId, ...spec } = config;
    if (!ids.has(callId) || selections.has(callId) || boards.has(callId)) return;
    boards.set(callId, spec);
  }
  return { previous, current, required, ids: [...ids], selections, boards };
}

function citation(callId, doc, p) {
  return { callId, source_id: doc.source_id, snapshot_id: doc.snapshot_id, evidence_id: p.evidence_id,
    url: doc.final_url, content_hash: doc.content_hash, locator: p.locator };
}

function indexEvidence() {
  const leads = new Map(), texts = new Map(), ranges = new Map(), facts = new Map(), boards = new Map();

  function discover(item, out) {
    const url = canonicalUrl(item.url);
    const prior = leads.get(url);
    if (prior) out?.repeatedLeads.push({ item, against: [prior] });
    else {
      leads.set(url, item);
      out?.newLeads.push(item);
    }
  }

  function passage(item, text, out) {
    const hash = digest(text);
    const { start, end, block } = item.locator;
    const key = item.snapshot_id + ":" + block;
    const seen = ranges.get(key) ?? [];
    const prior = texts.get(hash) ?? seen.find(old => old.locator.start <= start && old.locator.end >= end);
    if (prior) out?.duplicates.push({ item, against: [prior] });
    else out?.added.push(item);
    if (!texts.has(hash)) texts.set(hash, item);
    if (!seen.some(old => old.locator.start <= start && old.locator.end >= end)) {
      seen.push(item);
      ranges.set(key, seen);
    }
  }

  function claim(item, text, out) {
    const group = facts.get(item.key) ?? [];
    const same = group.filter(old => old.item.value === item.value);
    const hash = digest(text);
    const url = canonicalUrl(item.url);
    const prior = same.find(old => old.hash === hash) ?? same.find(old =>
      old.url === url || item.origin && old.item.origin === item.origin);
    const known = same.filter(old => old.item.origin).map(old => old.item);
    if (prior) out?.duplicates.push({ item, against: [prior.item] });
    else if (!group.length) out?.added.push(item);
    else if (!same.length) out?.conflicts.push({ item, against: group.map(old => old.item) });
    // A different URL or different prose alone cannot establish independence.
    else if (item.origin && known.length) out?.corroborated.push({ item, against: known });
    else {
      out?.duplicates.push({ item, against: same.map(old => old.item) });
      out?.gaps.push({ callId: item.callId, reason: "origin_unverified", key: item.key });
    }
    // Keep aliases even when they add no support, so their next copy cannot count as independent.
    group.push({ item, hash, url });
    facts.set(item.key, group);
  }

  const pending = new Map();
  function ranking(callId, receipt, spec, out) {
    const { documents: [doc], passages: [p] } = receipt.web.evidence;
    const captured = doc?.retrieved_at;
    // A past live receipt is a baseline at its original fetch time, never a new answer.
    const baseline = !out && spec.scope === "current" && Date.parse(captured) <= Date.now();
    const result = rankingEvidence(spec, receipt, baseline ? captured : new Date().toISOString());
    if (!result.ok) {
      out?.gaps.push({ callId, reason: result.reason });
      return;
    }
    const { scope, asOf, missingRanks, items } = result;
    const key = scope === "current" ? scope : asOf;
    const history = boards.get(key) ?? [];
    const rows = items.map(row => ({ ...citation(callId, doc, p), ...row, kind: "rank", scope, asOf }));
    if (history.some(old => old.callId === callId)) {
      for (const item of rows)
        out.duplicates.push({ item, against: [history.find(old => old.callId === callId && old.rank === item.rank)] });
    } else if (history.at(-1)?.asOf > asOf) {
      out.gaps.push({ callId, reason: "out_of_order" });
      return;
    } else {
      const group = scope + ":" + asOf;
      if (!pending.has(group)) pending.set(group, { key, asOf, rows: [] });
      pending.get(group).rows.push(...rows);
    }
    for (const rank of missingRanks) out?.gaps.push({ callId, reason: "missing_rank", rank });
  }

  // Evaluate all simultaneous boards together. Two disagreeing fetches cannot establish a move.
  function finishBoards(out) {
    for (const { key, asOf, rows } of [...pending.values()].sort((a, b) => a.asOf.localeCompare(b.asOf))) {
      const history = boards.get(key) ?? [];
      const seen = new Map();
      if (out) for (const item of rows) {
        const name = item.id.toLowerCase();
        const exact = old => old.rank === item.rank && old.id.toLowerCase() === name;
        const related = old => old.rank === item.rank || old.id.toLowerCase() === name;
        const relevant = history.filter(related);
        const latest = relevant.at(-1)?.asOf;
        const against = relevant.filter(old => old.asOf === latest);
        const pair = item.rank + ":" + name;
        const prior = seen.get(pair) ?? against.find(exact);
        if (prior) {
          out.duplicates.push({ item, against: [prior] });
          continue;
        }
        seen.set(pair, item);
        const conflicts = rows.filter(old => related(old) && !exact(old));
        if (latest === asOf) conflicts.push(...against);
        if (conflicts.length) out.conflicts.push({ item, against: conflicts });
        else if (against.length) out.changed.push({ item, against });
        else out.added.push(item);
      }
      history.push(...rows);
      boards.set(key, history);
    }
    pending.clear();
  }
  function consume(callId, receipt, selections, board, out) {
    const { operation, execution, evidence } = receipt.web;
    const { documents: [doc], sources, passages } = evidence;
    if (board) {
      ranking(callId, receipt, board, out);
      return true;
    }
    if (evidence.truncated || execution.coverage !== "complete" || execution.matches !== "hits")
      out?.gaps.push({ callId, reason: evidence.truncated ? "truncated" : execution.reasons[0] ?? execution.matches });
    if (operation === "web_search") {
      if (selections) return false;
      for (const { source_id, url } of sources) discover({ callId, kind: "lead", source_id, url }, out);
      return true;
    }
    if (!doc || !passages.length) return !selections;
    for (const url of [doc.requested_url, doc.final_url]) {
      const key = canonicalUrl(url);
      if (!leads.has(key)) leads.set(key, { callId, kind: "lead", source_id: doc.source_id,
        url: sources[0].url, final_url: doc.final_url, snapshot_id: doc.snapshot_id });
    }
    if (selections) {
      for (const { evidence_id, key, origin, start, end } of selections) {
        const p = passages.find(p => p.evidence_id === evidence_id);
        if (!p || p.role === "context" || p.partial_context) return false;
        const points = [...p.text];
        if (end > points.length) return false;
        const value = points.slice(start, end).join("");
        if (!valid(value)) return false;
        claim({ ...citation(callId, doc, p), kind: "claim", key, value, start, end,
          ...(origin && { origin }) }, p.text, out);
      }
      return true;
    }
    for (const p of passages) {
      if (p.role === "context") continue;
      if (passages.length > 1 && /^(?:转载自|原文来自|Reprinted from)\s+https?:\/\/[^\s]+$/i.test(p.text)) continue;
      passage({ ...citation(callId, doc, p), kind: "passage" }, p.text, out);
    }
    return true;
  }

  return { consume, facts, finishBoards };
}

// Only host-selected call IDs are accepted. The session owns the material, permissions and lifetime.
export async function compareEvidence(session, request, context) {
  let input;
  try { input = plan(structuredClone(request)); }
  catch { return failed("invalid_input"); }
  if (!input || !isRecord(context?.budget)) return failed("invalid_input");
  const { permissionVersion } = context;
  const end = Math.min(context.deadline, Date.now() + limits(context.budget).duration);
  const review = await session.review(input.ids, context);
  if (!review.ok) return review;
  const records = new Map(review.receipts.map(({ callId, receipt }) => [callId, receipt]));
  const index = indexEvidence();
  const result = Object.fromEntries(keys.map(k => [k, []]));
  for (const [round, output] of [[input.previous, null], [input.current, result]]) {
    for (const id of round) {
      if (!index.consume(id, records.get(id), input.selections.get(id), input.boards.get(id), output))
        return failed("invalid_input");
    }
    index.finishBoards(output);
  }
  if (context.permissionVersion !== permissionVersion) return failed("blocked");
  if (context.signal.aborted) return failed("cancelled");
  if (Date.now() >= end) return failed("timeout");
  for (const key of input.required) {
    if (!index.facts.has(key)) result.gaps.push({ key, reason: "missing_claim" });
  }
  const counts = Object.fromEntries(keys.map(k => [k, result[k].length]));
  counts.gain = counts.added + counts.corroborated + counts.conflicts + counts.changed;
  return { ok: true, counts, ...result };
}
