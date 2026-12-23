// SPDX-License-Identifier: MIT
import { createHash } from "node:crypto";
import { isIP } from "node:net";
import { fields } from "./contracts.mjs";
import { localDay, resolveTimeWindow, strictInstant } from "./time-window.mjs";

class TimeIssue extends Error {}
function requireValue(ok, reason = "invalid_record") {
  if (!ok) throw new TimeIssue(reason);
}

function exactUrl(value) {
  requireValue(typeof value === "string" && value.length <= 8192);
  const url = new URL(value);
  requireValue(url.href === value && url.protocol === "https:" && !url.port && !url.hash &&
    !url.username && !url.password && url.hostname.includes(".") && !isIP(url.hostname) &&
    !/\.(?:localhost|local|internal)$/.test(url.hostname) && !url.hostname.endsWith("."));
  return url;
}

function timestamp(value) {
  requireValue(value !== null && value !== undefined && value !== "", "missing_time");
  requireValue(typeof value !== "string" || !/^\d{4}-\d\d-\d\d$/.test(value), "insufficient_precision");
  const ms = strictInstant(value);
  requireValue(Number.isFinite(ms), "invalid_time");
  return ms;
}

// Only the host chooses an exact record and supplies a fresh, authorized fetch receipt.
// A digest binds the text to the receipt, but cannot establish who published a record.
function material(spec, receipt, checked) {
  const { record, expectedHash, format } = spec;
  const { version, operation, execution, evidence } = receipt.web;
  requireValue(receipt.isError === false && version === 1 && operation === "web_fetch" &&
    execution.outcome === "completed" && execution.matches === "hits" && execution.coverage === "complete" &&
    evidence.truncated === false && evidence.sources.length === 1 && evidence.documents.length === 1);
  const [source] = evidence.sources, [doc] = evidence.documents, [p] = evidence.passages;
  requireValue(source.url === record && doc.requested_url === record && doc.final_url === record &&
    doc.quality === "readable" && doc.capture_complete === true && typeof doc.content_hash === "string" &&
    /^[a-f0-9]{64}$/.test(doc.content_hash) &&
    (expectedHash === undefined || doc.content_hash === expectedHash));
  const { source_id, snapshot_id, evidence_id, text, locator } = p;
  requireValue([source_id, snapshot_id].every(id => typeof id === "string" && id.trim()) &&
    source_id === source.source_id && source_id === doc.source_id && snapshot_id === doc.snapshot_id &&
    evidence_id === snapshot_id + "-0" && p.kind === "document_excerpt" && typeof text === "string" &&
    text.length <= 24000 && text.trim() && Number.isSafeInteger(locator.block) && locator.block >= 0 &&
    Number.isSafeInteger(locator.start) && locator.start >= 0 && Number.isSafeInteger(locator.end) &&
    locator.end - locator.start === [...text].length);
  const captured = strictInstant(doc.retrieved_at);
  requireValue(captured <= checked, "invalid_record");
  const citation = { url: record, subject: spec.subject, source_id, snapshot_id, evidence_id,
    content_hash: doc.content_hash, retrievedAt: doc.retrieved_at };
  if (format === "page") {
    requireValue(spec.subject === record && ["document-1", "document-2", "document-3", "document-4"].includes(doc.parser_version));
    return { citation, captured };
  }

  requireValue(doc.parser_version === "document-1" && doc.content_type === "application/json" &&
    evidence.passages.length === 1 && locator.block === 0 && locator.start === 0 &&
    locator.end <= 12000 && createHash("sha256").update(text).digest("hex") === doc.content_hash);
  const data = JSON.parse(text);
  // Reject ambiguous keys and noncanonical encodings of the small, approved JSON records.
  const compact = text.replace(/"(?:\\.|[^"\\])*"|\s+/g, s => s.startsWith('"') ? s : "");
  requireValue(data && !Array.isArray(data) && typeof data === "object" && JSON.stringify(data) === compact);
  return { data, citation, captured };
}

// A later edit can be newer than the question, but never newer than the fetched record.
function chronology(first, modified, captured) {
  const start = timestamp(first);
  requireValue(start <= captured, "future");
  if (modified != null) {
    const end = timestamp(modified);
    requireValue(end <= captured, "future");
    requireValue(start <= end, "inconsistent_time");
  }
  return start;
}

function recordFields(spec, data, captured) {
  const { format, subject, record, kind } = spec;
  if (format === "page") return {};
  if (format === "hf-model") {
    requireValue(typeof data.id === "string" && /^[\w.-]+\/[\w.-]+$/.test(data.id) &&
      subject === "https://huggingface.co/" + data.id &&
      record === "https://huggingface.co/api/models/" + data.id + "?expand=createdAt&expand=lastModified");
    if (kind !== "event") return {};
    chronology(data.createdAt, data.lastModified, captured);
    return { field: "createdAt", at: data.createdAt };
  }
  requireValue(data.url === subject);
  if (format === "ranking") {
    requireValue(subject === "https://huggingface.co/models?sort=trending" &&
      spec.expectedHash && record !== subject && data.source === record &&
      spec.category === "model" && spec.metric === "trending_score" && data.category === spec.category &&
      data.metric === spec.metric && Array.isArray(data.rows) && data.rows.length > 0 &&
      data.rows.every(row => typeof row?.id === "string" && row.id.trim()));
    return kind === "observation" ? { field: "capturedAt", at: data.capturedAt } : {};
  }
  requireValue(format === "article" && subject === record);
  if (kind === "publication") {
    const { datePublished, dateModified, originalPublishedAt, isRepost } = data;
    requireValue(isRepost === undefined || typeof isRepost === "boolean");
    const published = chronology(datePublished, dateModified, captured);
    if (isRepost || Object.hasOwn(data, "originalPublishedAt")) {
      const original = timestamp(originalPublishedAt);
      requireValue(original <= published, "inconsistent_time");
      return { field: "originalPublishedAt", at: originalPublishedAt };
    }
    return { field: "datePublished", at: datePublished };
  }
  if (kind === "event") {
    if (data.occurredAt != null) {
      timestamp(data.occurredAt);
      if (data.eventDate != null)
        requireValue(localDay(data.occurredAt, data.eventTimezone) === data.eventDate, "inconsistent_time");
      return { field: "occurredAt", at: data.occurredAt };
    }
    if (data.eventDate != null) return { field: "eventDate", at: data.eventDate, zone: data.eventTimezone };
  }
  return {};
}

function verify(spec, receipt) {
  requireValue(fields(spec, ["window", "checkedAt", "subject", "record", "format", "kind", "category", "metric", "expectedHash"]) &&
    ["publication", "event", "observation", "retrieval"].includes(spec.kind), "invalid_request");
  exactUrl(spec.subject);
  exactUrl(spec.record);
  let window;
  try { window = resolveTimeWindow(spec.window); }
  catch { throw new TimeIssue("invalid_window"); }
  const checked = timestamp(spec.checkedAt), cutoff = strictInstant(window.asOf);
  requireValue(checked >= cutoff, "invalid_request");
  const { data, citation, captured } = material(spec, receipt, checked);
  const selected = recordFields(spec, data, captured);
  const { field, at, zone } = spec.kind === "retrieval" ? { field: "retrieved_at", at: citation.retrievedAt } : selected;
  const from = strictInstant(window.from), before = strictInstant(window.before);
  let day, precision = "instant";
  if (field === "eventDate") {
    requireValue(zone === window.timezone && typeof at === "string" && /^\d{4}-\d\d-\d\d$/.test(at),
      "insufficient_precision");
    const date = resolveTimeWindow({ asOf: window.asOf, timezone: zone, day: at });
    const start = strictInstant(date.from), end = strictInstant(date.before);
    requireValue(start <= cutoff && start <= captured, "future");
    requireValue(end > from && start < before, "outside_window");
    requireValue(start >= from && end <= before && end <= cutoff && end <= captured, "insufficient_precision");
    day = at;
    precision = "day";
  } else {
    const ms = timestamp(at);
    requireValue(ms <= cutoff && ms <= captured, "future");
    requireValue(ms >= from && ms < before, "outside_window");
    day = localDay(at, window.timezone);
  }
  const pointer = field === "retrieved_at" ? "document.retrieved_at" : "/" + field;
  return { status: "verified", reason: null, window, evidence: { ...citation, kind: spec.kind,
    field, pointer, at, day, precision, timezone: window.timezone } };
}

export function verifyTimeEvidence(request, receipt) {
  try { return verify(request, receipt); }
  catch (error) {
    const reason = error instanceof TimeIssue ? error.message : "invalid_record";
    return { status: reason === "outside_window" ? "outside" : "unverified", reason, evidence: null };
  }
}
