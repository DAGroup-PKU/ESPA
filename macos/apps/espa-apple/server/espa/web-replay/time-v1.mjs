// SPDX-License-Identifier: MIT
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { mock } from "node:test";
import { isDeepStrictEqual } from "node:util";
import { pathToFileURL } from "node:url";
import { callTool } from "../../../macos/tools/web-tools.mjs";
import { verifyTimeEvidence } from "../../../macos/tools/web/time-evidence.mjs";
import { cases, protocol } from "../fixtures/web/time-v1.mjs";

const read = path => readFileSync(new URL(path, import.meta.url));
const retrieved = new Date(protocol.retrieved).toISOString();
const digest = value => createHash("sha256").update(value).digest("hex");

export async function capture(sample) {
  const { request, body } = sample;
  let sends = 0;
  const receipt = await callTool("web_fetch", { url: request.record }, {
    readSortLabels: true,
    context: { allows: ({ destination }) => !destination || destination === new URL(request.record).hostname },
    resolveHost: () => [{ address: "93.184.216.34" }],
    net(url, { address, method }) {
      if (url !== request.record || method !== "GET" || address !== "93.184.216.34") throw Error("unexpected_request");
      sends++;
      const contentType = request.format === "page" ? "text/html" : "application/json";
      return { ok: true, status: 200, contentType, body, sent: 85, received: Buffer.byteLength(body) };
    },
  });
  if (sends !== 1 || receipt.web.metrics.traffic.length !== 1 || receipt.web.metrics.traffic[0].method !== "simulated" ||
      receipt.web.evidence.documents[0]?.retrieved_at !== retrieved) throw Error("capture_mismatch");
  return receipt;
}

export async function replayTime() {
  const manifest = read("../fixtures/web/time-v1.sha256").toString();
  const fixture = digest(read("../fixtures/web/time-v1.mjs")), expanded = digest(JSON.stringify(cases));
  if (manifest !== fixture + "  time-v1.mjs\n" + expanded + "  JSON.stringify(cases)\n" ||
      cases.length !== 42 || new Set(cases.map(c => c.id)).size !== cases.length) throw Error("time_fixture_changed");
  const rows = [];
  mock.timers.enable({ apis: ["Date"], now: Date.parse(protocol.retrieved) });
  try {
    for (const sample of cases) {
      const { id, request, expected, body } = sample;
      const receipt = await capture(sample);
      const { status, reason, evidence } = verifyTimeEvidence(request, receipt);
      const actual = { status, reason, ...(evidence && { field: evidence.field, day: evidence.day }) };
      const [passage] = receipt.web.evidence.passages;
      const linked = evidence ? evidence.content_hash === digest(body) && evidence.url === request.record &&
        evidence.subject === request.subject && evidence.kind === request.kind &&
        evidence.source_id === passage.source_id && evidence.snapshot_id === passage.snapshot_id &&
        evidence.evidence_id === passage.evidence_id && evidence.retrievedAt === retrieved &&
        evidence.at === (expected.field === "retrieved_at" ? retrieved : JSON.parse(body)[expected.field]) &&
        evidence.pointer === (expected.field === "retrieved_at" ? "document.retrieved_at" : "/" + expected.field) :
        evidence === null && expected.status !== "verified";
      rows.push({ id, kind: request.kind, expected, actual, linked, passed: linked && isDeepStrictEqual(actual, expected),
        ...(evidence && { proof: { url: evidence.url, pointer: evidence.pointer, at: evidence.at, hash: evidence.content_hash } }) });
    }
  } finally { mock.timers.reset(); }
  const counts = Object.fromEntries(["verified", "outside", "unverified"].map(status =>
    [status, rows.filter(r => r.actual.status === status).length]));
  const modules = Object.fromEntries(["time-window", "time-evidence", "search-apis", "candidates", "reader", "search"]
    .map(name => [name, digest(read("../../../macos/tools/web/" + name + ".mjs"))]));
  return { protocol, fixture, expanded, modules, scorer: digest(read("./time-v1.mjs")), counts, rows,
    wrongAdmissions: rows.filter(r => r.actual.status === "verified" && !r.passed).length,
    passed: rows.every(r => r.passed) };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const report = await replayTime();
  console.log(JSON.stringify(report, null, 2));
  if (!report.passed) process.exitCode = 1;
}
