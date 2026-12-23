// SPDX-License-Identifier: MIT
import { fields } from "./contracts.mjs";
import { escape } from "./excerpts.mjs";
import { projectRanking, readCurrentRanking } from "./ranking.mjs";
import { strictInstant } from "./time-window.mjs";

const api = "https://huggingface.co/api/models?sort=trendingScore&limit=10&expand=trendingScore";
const failed = reason => ({ ok: false, reason });

function dataFields(value, allowed) {
  return fields(value, allowed) && Reflect.ownKeys(value).every(key => {
    const d = Object.getOwnPropertyDescriptor(value, key);
    return typeof key === "string" && d.enumerable && Object.hasOwn(d, "value");
  });
}

function validSpec(spec) {
  if (!dataFields(spec, ["scope", "window", "record", "expectedHash"])) return false;
  if (spec.scope === "current") return Object.keys(spec).length === 1;
  return spec.scope === "historical" && dataFields(spec.window, ["timezone", "asOf", "day", "from", "before"]) &&
    typeof spec.record === "string" && typeof spec.expectedHash === "string" && /^[a-f0-9]{64}$/.test(spec.expectedHash);
}

// The host reauthorizes the original call before supplying its clone. HTML card bindings cannot survive cloning.
export function rankingEvidence(spec, receipt, checkedAt) {
  try {
    if (!validSpec(spec) || !Number.isFinite(strictInstant(checkedAt))) return failed("invalid_request");
    if (!dataFields(receipt, ["isError", "text", "web"]) || typeof receipt.text !== "string" ||
        !dataFields(receipt.web, ["version", "operation", "execution", "evidence", "metrics"]) ||
        !dataFields(receipt.web.evidence, ["sources", "documents", "passages", "truncated"]) ||
        receipt.web.operation !== "web_fetch") return failed("invalid_response");
    const { documents: [doc], passages: [passage] } = receipt.web.evidence;
    const [attempt] = receipt.web.execution.attempts;
    const historical = spec.scope === "historical";
    if (attempt?.provider !== "document" || typeof attempt.attempt_id !== "string" || !attempt.attempt_id.trim() ||
        doc?.content_type !== "application/json" || doc.requested_url !== (historical ? spec.record : api))
      return failed("invalid_response");

    const request = { category: "model", metric: "trending_score", limit: 10, checkedAt };
    const result = historical ?
      projectRanking({ ...request, window: spec.window }, [{ record: spec.record, expectedHash: spec.expectedHash, receipt }]) :
      readCurrentRanking(request, receipt);
    if (result.status === "unverified") return failed(result.reason);

    const { evidence, missingRanks } = result;
    if (!receipt.text.endsWith("\n" + escape(passage.text)) ||
        evidence.evidence_id !== passage.evidence_id || evidence.snapshot_id !== doc.snapshot_id ||
        evidence.source_id !== doc.source_id || evidence.content_hash !== doc.content_hash)
      return failed("invalid_record");
    const items = result.items.map(({ rank, id, url, pointer }) =>
      ({ rank, id, url, pointer, evidence_id: evidence.evidence_id }));
    const asOf = new Date(strictInstant(historical ? result.capturedAt : result.retrievedAt)).toISOString();
    return { ok: true, scope: spec.scope, asOf, items, missingRanks };
  } catch {
    return failed("invalid_response");
  }
}
