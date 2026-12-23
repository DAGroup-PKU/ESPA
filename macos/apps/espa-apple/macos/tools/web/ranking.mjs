// SPDX-License-Identifier: MIT
import { createHash } from "node:crypto";
import { fields, limits } from "./contracts.mjs";
import { escape } from "./excerpts.mjs";
import { canonicalUrl } from "./identity.mjs";
import { capturedCards } from "./reader.mjs";
import { verifyTimeEvidence } from "./time-evidence.mjs";
import { strictInstant } from "./time-window.mjs";

const hub = "https://huggingface.co";
const board = hub + "/models?sort=trending";
const api = hub + "/api/models?sort=trendingScore&limit=10&expand=trendingScore";
const positions = Array.from({ length: 10 }, (_, i) => i + 1);
const common = ["category", "metric", "limit", "checkedAt"];

function supported(spec, keys) {
  return fields(spec, keys) && spec.category === "model" && spec.metric === "trending_score" &&
    spec.limit === positions.length && Number.isFinite(strictInstant(spec.checkedAt));
}

function modelId(id) {
  if (typeof id !== "string" || /(?:--|\.\.|\.git$|^(?:api|datasets|spaces|models)\/)/i.test(id)) return false;
  const parts = id.split("/");
  return parts.length === 2 && parts.every(part => /^[\w](?:[\w.-]{0,94}\w)?$/.test(part));
}

function missing(scope, reason) {
  return { scope, status: "unverified", reason, items: [], missingRanks: [...positions] };
}

function report(scope, evidence, items) {
  if (!items.length) return missing(scope, "no_usable_rows");
  const missingRanks = positions.filter(n => !items.some(item => item.rank === n));
  return { scope, status: missingRanks.length ? "partial" : "complete", category: "model",
    metric: "trending_score", items, missingRanks, source: evidence.url, retrievedAt: evidence.retrievedAt,
    ...(scope === "historical" && { capturedAt: evidence.at }), evidence };
}

function historicalRows(rows, origin) {
  const byRank = new Map(), byId = new Map(), conflicts = new Set();
  for (const [i, row] of rows.entries()) {
    const { rank, id, url } = row;
    if (!Number.isSafeInteger(rank) || rank < 1) continue;
    if (!modelId(id)) {
      conflicts.add(rank);
      continue;
    }
    const key = id.toLowerCase();
    const prior = byId.get(key);
    // Check even rows below the cutoff. A project cannot occupy two different positions.
    if (prior && prior !== rank) {
      conflicts.add(rank);
      conflicts.add(prior);
    }
    byId.set(key, rank);
    if (!fields(row, ["rank", "id", "url"]) || url !== origin + "/" + id) {
      conflicts.add(rank);
      continue;
    }
    const existing = byRank.get(rank);
    if (!existing) byRank.set(rank, { rank, id, url, pointer: "/rows/" + i });
    else if (existing.id !== id) conflicts.add(rank);
  }
  return positions.filter(rank => byRank.has(rank) && !conflicts.has(rank)).map(rank => byRank.get(rank));
}

function completeFetch(receipt, record) {
  const { execution, metrics, evidence } = receipt.web;
  if (!Array.isArray(execution.reasons) || execution.reasons.length ||
      !Array.isArray(execution.attempts) || execution.attempts.length !== 1 ||
      !Array.isArray(metrics?.traffic) || metrics.traffic.length !== 1 || metrics.cache_hit !== false) return false;
  const [attempt] = execution.attempts;
  const [transfer] = metrics.traffic;
  return evidence.sources[0].canonical_url === canonicalUrl(record) &&
    attempt?.state === "completed" && attempt.http_status === 200 && transfer?.http_status === 200 &&
    transfer.site === new URL(record).hostname && transfer.hop === 0 && transfer.attempt_id === attempt.attempt_id &&
    typeof attempt.attempt_id === "string" && transfer.request_id === attempt.attempt_id + "-0";
}

// Inputs are re-authorized host receipts. An archive's digest must come from a separate trusted record.
export function projectRanking(spec, inputs) {
  const unverified = reason => missing("historical", reason);
  if (!supported(spec, [...common, "window", "projectOrigin"]) || !Array.isArray(inputs))
    return unverified("invalid_request");
  const { window, checkedAt, category, metric, projectOrigin = hub } = spec;
  let selected, rows;
  for (const input of inputs) {
    if (!fields(input, ["record", "expectedHash", "receipt"])) continue;
    const { receipt, record, expectedHash } = input;
    if (!expectedHash) continue;
    const result = verifyTimeEvidence({ window, checkedAt, category, metric, expectedHash, record,
      subject: board, kind: "observation", format: "ranking" }, receipt);
    if (result.status !== "verified") continue;
    const url = new URL(record);
    if (url.origin === hub && /^\/(?:api\/)?models\/*$/i.test(url.pathname)) continue;
    if (!completeFetch(receipt, record)) continue;
    if (projectOrigin !== hub && !(typeof projectOrigin === "string" && /^https:\/\/[a-z0-9-]+\.invalid$/.test(projectOrigin) &&
        receipt.web.metrics?.cost_method === "simulated")) return unverified("invalid_project_origin");
    if (selected) {
      if (selected.url !== record || selected.content_hash !== expectedHash) return unverified("conflicting_archives");
      continue;
    }
    selected = result.evidence;
    rows = JSON.parse(receipt.web.evidence.passages[0].text).rows;
  }
  if (!selected) return unverified("no_verified_archive");
  return report("historical", selected, historicalRows(rows, projectOrigin));
}

function apiItems(doc, passages) {
  const [p] = passages;
  if (doc.parser_version !== "document-1" || doc.content_type !== "application/json" ||
      passages.length !== 1 || p.locator.block !== 0 || p.locator.start !== 0 ||
      createHash("sha256").update(p.text).digest("hex") !== doc.content_hash) return;
  const data = JSON.parse(p.text);
  const compact = p.text.replace(/"(?:\\.|[^"\\])*"|\s+/g, s => s.startsWith('"') ? s : "");
  if (!Array.isArray(data) || data.length > positions.length || JSON.stringify(data) !== compact) return;
  let previous = Infinity;
  const items = [];
  for (const [index, row] of data.entries()) {
    if (!fields(row, ["_id", "id", "trendingScore"]) || !modelId(row.id) ||
        !Number.isFinite(row.trendingScore) || row.trendingScore > previous) return;
    previous = row.trendingScore;
    items.push({ rank: index + 1, id: row.id, url: hub + "/" + row.id, score: row.trendingScore,
      pointer: "/" + index, evidence_id: p.evidence_id });
  }
  return items;
}

function pageItems(doc, evidence, text) {
  const cards = capturedCards(evidence);
  const { passages } = evidence;
  if (doc.parser_version !== "document-4" || doc.content_type !== "text/html" || !cards) return;
  let models = -1, sort = -1;
  for (const [i, p] of passages.entries()) {
    if (p.kind !== "document_excerpt" || p.source_id !== doc.source_id || p.snapshot_id !== doc.snapshot_id ||
        p.evidence_id !== doc.snapshot_id + "-" + i || p.locator.block !== i ||
        p.locator.start !== 0 || p.locator.end !== [...p.text].length) return;
    if (p.text === "Models") models = i;
    if (/^Sort(?: by)?:/i.test(p.text)) {
      if (sort !== -1 || !/^Sort(?: by)?: Trending$/i.test(p.text)) return;
      sort = i;
    }
  }
  if (models < 0 || sort <= models || !text.endsWith("\n" + passages.map(p => escape(p.text)).join("\n"))) return;
  const items = [];
  // Never skip a broken card and move later models up a position.
  for (const rank of positions) {
    const i = sort + 1 + items.length * 2;
    if (i === passages.length && items.length === cards.length) break;
    const card = cards[rank - 1];
    if (card?.block !== i || !passages[i]) return;
    const { text: id, evidence_id } = passages[i];
    if (!modelId(id) || !["/" + id, hub + "/" + id].includes(card.href) ||
        !/\bUpdated\b/.test(passages[i + 1]?.text)) return;
    items.push({ rank, id, url: hub + "/" + id, pointer: "/passages/" + i, evidence_id });
  }
  return items;
}

// A live response proves only what this fetch returned. Never assign it an archive timestamp.
export function readCurrentRanking(spec, receipt) {
  const unverified = reason => missing("current", reason);
  if (!supported(spec, common)) return unverified("invalid_request");
  try {
    const { checkedAt } = spec;
    const { documents: [doc], passages } = receipt.web.evidence;
    const record = doc.requested_url;
    if (![board, api].includes(record) || !completeFetch(receipt, record))
      return unverified("invalid_response");
    const now = strictInstant(checkedAt);
    const window = { timezone: "UTC", asOf: checkedAt, from: new Date(now - limits().duration).toISOString(),
      before: new Date(now + 1).toISOString() };
    const proof = verifyTimeEvidence({ window, checkedAt, subject: record, record, kind: "retrieval", format: "page" }, receipt);
    if (!proof.evidence) return unverified(proof.reason);
    const items = record === api ? apiItems(doc, passages) : pageItems(doc, receipt.web.evidence, receipt.text);
    if (!items || new Set(items.map(r => r.id.toLowerCase())).size !== items.length)
      return unverified("invalid_order");
    return report("current", proof.evidence, items);
  } catch {
    return unverified("invalid_record");
  }
}
