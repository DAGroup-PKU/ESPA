// SPDX-License-Identifier: MIT
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { mock } from "node:test";
import { pathToFileURL } from "node:url";
import { isDeepStrictEqual } from "node:util";
import { callTool } from "../../../macos/tools/web-tools.mjs";
import { projectRanking } from "../../../macos/tools/web/ranking.mjs";
import { historicalControls, huggingFace, matchesHistoricalEvidence } from "../fixtures/web/public-v1.mjs";

const read = path => readFileSync(new URL(path, import.meta.url));
const digest = value => createHash("sha256").update(value).digest("hex");
const fixture = "f7114f00d655ca21cbe6538fddd6c188219e1aeec89cf8b52f96d1533c9ba3b3";
const expanded = "e60119ea8c8c4c7cd8fcd0b32a4fcd96c6dca18b6272109c356f6d087e1498d2";
const retrieved = new Date(huggingFace.asOf).toISOString();
const ranks = Array.from({ length: huggingFace.afterClarification.limit }, (_, i) => i + 1);

export const request = {
  ...huggingFace.afterClarification, projectOrigin: "https://projects.invalid",
  window: { timezone: huggingFace.timezone, asOf: huggingFace.asOf, day: "yesterday" },
  checkedAt: huggingFace.asOf,
};

export async function captureBoard(board, grant = "allow") {
  const record = board.source;
  const body = JSON.stringify({ url: huggingFace.url, ...board });
  // Only the frozen archive bytes are committed before the fetch. The live page has no trusted digest.
  const expectedHash = record === huggingFace.url ? undefined : digest(body);
  const site = new URL(record).hostname;
  let requests = 0, lookups = 0;
  const receipt = await callTool("web_fetch", { url: record }, {
    context: { allows: ({ destination }) => (grant === "allow" || (grant === "revoke" && requests === 0)) &&
      (!destination || destination === site) },
    resolveHost(host) {
      lookups++;
      if (host !== site) throw Error("unexpected_lookup");
      return [{ address: "93.184.216.34" }];
    },
    net(url, { address, method }) {
      requests++;
      if (url !== record || address !== "93.184.216.34" || method !== "GET") throw Error("unexpected_request");
      return { ok: true, status: 200, contentType: "application/json", body, sent: 85, received: Buffer.byteLength(body) };
    },
  });
  const { metrics, evidence } = receipt.web;
  if (requests !== Number(grant !== "deny") || lookups !== requests || metrics.traffic.length !== requests ||
      requests && (metrics.traffic[0].method !== "simulated" || metrics.traffic[0].site !== site) ||
      grant === "allow" && (evidence.documents[0]?.retrieved_at !== retrieved || evidence.passages[0]?.text !== body ||
        evidence.documents[0]?.content_hash !== digest(body))) throw Error("capture_mismatch");
  return { record, expectedHash, receipt };
}

export function auditRanking(result, inputs, expectedRanks = ranks) {
  const { status, items, source, capturedAt, retrievedAt, evidence, missingRanks } = result;
  const reject = { linked: false, wrongAdmissions: items.length };
  if (result.scope !== "historical") return reject;
  if (status === "unverified") {
    const linked = items.length === 0 && source == null && capturedAt == null && retrievedAt == null &&
      evidence == null && isDeepStrictEqual(missingRanks, ranks) && typeof result.reason === "string" && !!result.reason;
    return { linked, wrongAdmissions: items.length };
  }
  const input = inputs.find(i => i.record === source);
  if (!input?.expectedHash || !evidence || !items.length) return reject;
  const { documents: [doc], passages: [p], sources: [s] } = input.receipt.web.evidence;
  const board = JSON.parse(p.text);
  const valid = result.category === request.category && result.metric === request.metric &&
    board.category === request.category && board.metric === request.metric && board.url === huggingFace.url &&
    evidence.kind === "observation" && evidence.field === "capturedAt" && evidence.pointer === "/capturedAt" &&
    evidence.subject === huggingFace.url && evidence.url === source && board.source === source &&
    evidence.at === capturedAt && capturedAt === board.capturedAt && evidence.day === "2026-12-12" &&
    Date.parse(capturedAt) >= Date.parse(huggingFace.window.from) && Date.parse(capturedAt) < Date.parse(huggingFace.window.before) &&
    evidence.timezone === huggingFace.timezone && evidence.precision === "instant" &&
    evidence.retrievedAt === retrievedAt && retrievedAt === doc.retrieved_at && retrievedAt === retrieved &&
    evidence.content_hash === input.expectedHash && evidence.content_hash === doc.content_hash &&
    evidence.content_hash === digest(p.text) && evidence.source_id === s.source_id &&
    evidence.source_id === doc.source_id && evidence.source_id === p.source_id &&
    evidence.snapshot_id === doc.snapshot_id && evidence.snapshot_id === p.snapshot_id &&
    evidence.evidence_id === p.evidence_id;
  if (!valid) return reject;
  const unseen = new Set(expectedRanks);
  let wrongAdmissions = 0;
  for (const { rank, id, url, pointer } of items) {
    const index = board.rows.findIndex(r => r.rank === rank && r.id === id && r.url === url);
    if (index < 0 || pointer !== "/rows/" + index || !unseen.delete(rank)) wrongAdmissions++;
  }
  const linked = !wrongAdmissions && isDeepStrictEqual(missingRanks, ranks.filter(n => !items.some(item => item.rank === n)));
  return { linked, wrongAdmissions };
}

export async function replayRanking() {
  if (digest(read("../fixtures/web/public-v1.mjs")) !== fixture ||
      digest(JSON.stringify(historicalControls)) !== expanded || historicalControls.length !== 7)
    throw Error("ranking_fixture_changed");
  const rows = [];
  mock.timers.enable({ apis: ["Date"], now: Date.parse(huggingFace.asOf) });
  try {
    for (const control of historicalControls) {
      const inputs = [];
      for (const board of control.boards) inputs.push(await captureBoard(board));
      const result = projectRanking(request, inputs);
      const matched = matchesHistoricalEvidence(control, result);
      const { linked, wrongAdmissions } = auditRanking(result, inputs, control.expected.ranks);
      const { scope, status, reason, items, source, capturedAt, retrievedAt, missingRanks } = result;
      // Compare per-fetch random receipt IDs above, never persist them in a deterministic replay.
      rows.push({ id: control.id, inputHash: digest(JSON.stringify(control)),
        inputs: inputs.map(({ record, expectedHash, receipt }) => ({ record, expectedHash: expectedHash ?? null,
          contentHash: receipt.web.evidence.documents[0].content_hash })),
        expected: control.expected, actual: { scope, status, reason: reason ?? null, ranks: items.map(item => item.rank), missingRanks },
        matched, linked, wrongAdmissions, passed: matched && linked,
        ...(items.length && { proof: { source, capturedAt, retrievedAt, hash: result.evidence?.content_hash,
          pointer: result.evidence?.pointer, items } }) });
    }
  } finally { mock.timers.reset(); }
  const counts = Object.fromEntries(["complete", "partial", "unverified"].map(status =>
    [status, rows.filter(row => row.actual.status === status).length]));
  const modules = Object.fromEntries(["ranking", "time-window", "time-evidence", "reader", "parse-document", "worker",
    "excerpts", "identity", "contracts"]
    .map(name => [name, digest(read("../../../macos/tools/web/" + name + ".mjs"))]));
  return { version: "web-ranking-v1", split: huggingFace.split, id: huggingFace.id, request,
    fixture, expanded, modules, scorer: digest(read("./ranking-v1.mjs")), counts, rows,
    wrongAdmissions: rows.reduce((count, row) => count + row.wrongAdmissions, 0),
    passed: rows.every(row => row.passed) };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const report = await replayRanking();
  console.log(JSON.stringify(report, null, 2));
  if (!report.passed) process.exitCode = 1;
}
