// SPDX-License-Identifier: MIT
import { instant, isError, isRecord, documentFailure } from "../tools/web/contracts.mjs";

const reasons = new Set([
  "invalid_input", "blocked", "not_configured", "dns_error", "http_error", "timeout", "rate_limited", "parse_error",
  "challenge", "too_large", "unsupported_type", "empty_body", "anchor_missing", "requires_rendering", "no_usable_source",
  "snapshot_unavailable", "budget_exhausted", "cancelled",
]);
const text = s => typeof s === "string" && s.trim().length > 0;
const count = n => Number.isSafeInteger(n) && n >= 0;
const duration = n => Number.isFinite(n) && n >= 0;
const array = (items, valid) => Array.isArray(items) && items.every(valid);
const nullable = (value, valid) => value === null || valid(value);
const http = n => count(n) && n >= 100 && n <= 599;
const url = value => {
  const parsed = typeof value === "string" && URL.parse(value);
  return parsed && ["http:", "https:"].includes(parsed.protocol) && !parsed.username && !parsed.password;
};

function validState(state) {
  if (!isRecord(state)) return false;
  const { outcome, matches, coverage, reasons: codes } = state;
  if (!array(codes, r => reasons.has(r)) || new Set(codes).size !== codes.length) return false;
  if (outcome === "cancelled") return matches === "unknown" && codes.includes("cancelled") &&
    ["none", "partial", "complete"].includes(coverage);
  if (codes.includes("cancelled")) return false;
  if (outcome === "failed") return matches === "unknown" && coverage === "none" && codes.length > 0;
  if (outcome !== "completed" || !["hits", "empty"].includes(matches)) return false;
  if (coverage === "partial") return codes.length > 0;
  return coverage === "complete" && codes.every(r => matches === "empty" &&
    ["no_usable_source", "empty_body", "anchor_missing", "requires_rendering"].includes(r));
}

function validAttempt(a) {
  return isRecord(a) && text(a.attempt_id) && text(a.provider) &&
    ["skipped", "completed", "failed", "cancelled"].includes(a.state) &&
    (a.failure_stage === undefined || a.provider === "document" && a.state === "failed" && documentFailure(a.failure_stage, a.reason)) &&
    (a.discarded_count === undefined ? !(a.state === "completed" && a.reason === "parse_error") :
      a.state === "completed" && a.reason === "parse_error" && count(a.discarded_count) && a.discarded_count > 0 &&
      count(a.raw_count) && a.raw_count > a.discarded_count && a.usable_count <= a.raw_count - a.discarded_count) &&
    (a.http_status === undefined || nullable(a.http_status, http)) &&
    !(a.state === "completed" && a.http_status >= 400) &&
    (a.reason === undefined ? !["failed", "cancelled"].includes(a.state) : reasons.has(a.reason)) &&
    nullable(a.raw_count, count) && nullable(a.usable_count, count) && duration(a.elapsed_ms);
}

function validMetrics(m, attempts) {
  return isRecord(m) && duration(m.elapsed_ms) && isRecord(m.stages_ms) &&
    ["search", "fetch", "parse", "rank", "extract"].every(k => duration(m.stages_ms[k])) &&
    typeof m.cache_hit === "boolean" && count(m.output_chars) && count(m.output_bytes) &&
    nullable(m.tokens, count) && nullable(m.token_method, text) && nullable(m.cost, duration) &&
    nullable(m.currency, text) && text(m.cost_method) &&
    array(m.traffic, t => isRecord(t) && text(t.request_id) && attempts.has(t.attempt_id) && text(t.site) &&
      count(t.hop) && nullable(t.http_status, http) && nullable(t.sent_bytes, count) &&
      nullable(t.received_bytes, count) && text(t.method)) && (!m.cache_hit || m.traffic.length === 0);
}

function validSource(s, attempts) {
  return isRecord(s) && text(s.source_id) && text(s.title) && url(s.url) && url(s.canonical_url) &&
    nullable(s.publisher, text) && text(s.content_group_id) &&
    (s.published_at === null ? s.date_precision === null : text(s.published_at) && ["instant", "day"].includes(s.date_precision)) &&
    array(s.origins, o => isRecord(o) && text(o.query_id) && attempts.has(o.attempt_id) && text(o.provider) &&
      count(o.rank) && o.rank > 0 && typeof o.snippet === "string");
}

function validPage(evidence, hits, args, finding = false) {
  const { sources, documents, passages } = evidence;
  if (sources.length !== 1 || !Array.isArray(documents) || documents.length !== 1) return false;
  const [doc] = documents;
  return isRecord(doc) && doc.source_id === sources[0].source_id && text(doc.snapshot_id) && !/\s/.test(doc.snapshot_id) &&
    url(doc.requested_url) && (finding ? doc.snapshot_id === args.snapshot_id : doc.requested_url === URL.parse(args.url)?.href) &&
    doc.requested_url === sources[0].url &&
    url(doc.final_url) && Number.isFinite(instant(doc.retrieved_at)) && text(doc.title) && text(doc.content_type) &&
    typeof doc.content_hash === "string" && /^[a-f0-9]{64}$/.test(doc.content_hash) && text(doc.parser_version) &&
    ["readable", "empty", "requires_rendering"].includes(doc.quality) && nullable(doc.anchor_matched, v => typeof v === "boolean") &&
    typeof doc.capture_complete === "boolean" && array(passages, p => isRecord(p) && text(p.evidence_id) &&
      p.source_id === doc.source_id && p.snapshot_id === doc.snapshot_id && text(p.text) &&
      ["document_excerpt", "provider_excerpt"].includes(p.kind) && Array.isArray(p.context_blocks) &&
      isRecord(p.locator) && count(p.locator.block) && count(p.locator.start) && count(p.locator.end) &&
      p.locator.end === p.locator.start + [...p.text].length) &&
    (hits ? passages.length > 0 && doc.quality === "readable" && doc.anchor_matched !== false : !passages.length);
}

function validFind(evidence, hits, args, output) {
  if (!validPage(evidence, hits, args, true)) return false;
  const { passages, next_cursor } = evidence;
  const footer = /\n\n（还有匹配，下一页游标 ([\w-]{32})）$/.exec(output);
  if (next_cursor !== footer?.[1] || (next_cursor !== undefined && (!hits || !evidence.truncated))) return false;
  if (hits !== passages.some(p => p.role === "match")) return false;
  return passages.every(p => {
    if (p.kind !== "document_excerpt" || !["context", "match"].includes(p.role) || !p.context_blocks.every(count)) return false;
    if (p.role === "context" || args.mode === "passage") return true;
    const { match, locator } = p;
    return isRecord(match) && count(match.start) && count(match.end) && match.start >= locator.start &&
      match.end <= locator.end && [...p.text].slice(match.start - locator.start, match.end - locator.start).join("") === args.query;
  });
}

// Validate the v1 envelope before any status, identifier or display material is used by the host.
export function validWebResult(operation, args, result, limit) {
  const web = result.web;
  if (!isRecord(web) || web.version !== 1 || web.operation !== operation || typeof result.text !== "string") return false;
  const { execution: state, evidence, metrics } = web;
  if (!validState(state) || result.isError !== isError(state) || !array(state.attempts, validAttempt) || !isRecord(evidence)) return false;
  const attempts = new Set(state.attempts.map(a => a.attempt_id));
  if (operation !== "web_fetch" && state.attempts.some(a => a.failure_stage !== undefined)) return false;
  if (state.attempts.some(a => a.discarded_count !== undefined) && (operation !== "web_search" ||
      state.outcome === "completed" && (state.coverage !== "partial" || !state.reasons.includes("parse_error")))) return false;
  if (attempts.size !== state.attempts.length || !validMetrics(metrics, attempts) || metrics.output_chars > limit ||
      metrics.output_chars !== [...result.text].length || metrics.output_bytes !== Buffer.byteLength(result.text) ||
      typeof evidence.truncated !== "boolean" || !array(evidence.sources, s => validSource(s, attempts))) return false;
  const ids = new Set(evidence.sources.map(s => s.source_id));
  if (ids.size !== evidence.sources.length || !array(state.queries, q => validState(q) && text(q.query_id) &&
      count(q.input_index) && count(q.filtered_count) && count(q.omitted_count) &&
      array(q.filters, f => isRecord(f) && text(f.reason) && count(f.count)) && array(q.source_ids, id => ids.has(id)))) return false;
  const hits = state.matches === "hits";
  if (hits && !text(result.text)) return false;
  if (operation === "find_in_page") {
    if (state.attempts.length || state.queries.length || metrics.traffic.length || metrics.cost !== 0) return false;
    if (state.outcome === "completed") return state.coverage === "complete" && !state.reasons.length &&
      metrics.cache_hit && validFind(evidence, hits, args, result.text);
    if (evidence.next_cursor !== undefined) return false;
  } else if (operation === "web_fetch") {
    if (state.queries.length) return false;
    if (state.outcome === "completed") return state.attempts.length === 1 && state.attempts[0].state === "completed" &&
      state.attempts[0].provider === "document" && validPage(evidence, hits, args);
  } else if (state.outcome === "completed") {
    const query = state.queries[0];
    if (state.queries.length !== 1 || query.matches !== state.matches || query.coverage !== state.coverage ||
        query.input_index !== 0 || query.reasons.join() !== state.reasons.join() ||
        !state.attempts.some(a => a.state === "completed") || state.attempts.some(a => a.query_id !== query.query_id) ||
        hits !== (ids.size > 0)) return false;
    const matchesAttempt = o => state.attempts.some(a => a.attempt_id === o.attempt_id &&
      a.state === "completed" && o.provider === a.provider && o.query_id === a.query_id);
    if (evidence.sources.some(s => !query.source_ids.includes(s.source_id) || !s.origins.length ||
      !s.origins.every(matchesAttempt))) return false;
  }
  return (hits || !ids.size) && Array.isArray(evidence.documents) && !evidence.documents.length &&
    Array.isArray(evidence.passages) && !evidence.passages.length;
}
