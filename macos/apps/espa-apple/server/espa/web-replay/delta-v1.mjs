// SPDX-License-Identifier: MIT
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { mock } from "node:test";
import { pathToFileURL } from "node:url";
import { isDeepStrictEqual } from "node:util";
import { createWebSession } from "../../../macos/tools/web-tools.mjs";
import { compareEvidence } from "../../../macos/tools/web/evidence-delta.mjs";
import { protocol, records, cases } from "../fixtures/web/delta-v1.mjs";

const read = path => readFileSync(new URL(path, import.meta.url));
const digest = value => createHash("sha256").update(value).digest("hex");
const routes = "93.184.216.34";

export function fixtureSession() {
  let active, sends = 0, dns = 0;
  const receipts = new Map(), claims = [];
  const context = { workspaceId: "bench", botId: "one", runId: "public-delta",
    signal: new AbortController().signal, timezone: protocol.timezone, deadline: Date.now() + 30000,
    budget: { externalRequests: 0 }, allows: () => true };
  const session = createWebSession({
    first: ["tavily"], fallback: [],
    resolveHost() { dns++; return [{ address: routes }]; },
    resolveSearchHost() { dns++; return [{ address: routes }]; },
    net(url, { address }) {
      const search = !!active.leads;
      if (address !== routes || url !== (search ? "https://api.tavily.com/search" : active.url))
        throw Error("unexpected_request");
      sends++;
      const body = search ? JSON.stringify({ results: active.leads.map((url, i) =>
        ({ url, title: "Cedar results " + i, content: "A discovery snippet, not the underlying measurement." })) }) : active.body;
      return { ok: true, status: 200, contentType: search ? "application/json" : "text/html",
        sent: 50, received: Buffer.byteLength(body), body };
    },
  });
  async function capture(callId, record = records[callId]) {
    if (receipts.has(callId)) return;
    if (record.parent) await capture(record.parent);
    active = record;
    const operation = record.leads ? "web_search" : record.parent ? "find_in_page" : "web_fetch";
    const args = record.leads ? { query: "Cedar" } : record.parent ? {
      snapshot_id: receipts.get(record.parent).web.evidence.documents[0].snapshot_id, query: record.query,
    } : { url: record.url, ...(record.max_chars && { max_chars: record.max_chars }) };
    const receipt = await session.call(operation, args, { ...context, callId, budget: {} });
    if (receipt.web.execution.outcome !== "completed" || receipt.web.metrics.traffic.length !== Number(!record.parent))
      throw Error("capture_mismatch " + callId + " " + receipt.web.execution.reasons);
    receipts.set(callId, receipt);
    if (record.claim) {
      const { key, number, origin } = record.claim;
      const [p] = receipt.web.evidence.passages;
      const offset = p.text.indexOf(number);
      if (offset < 0) throw Error("missing_annotation");
      const start = [...p.text.slice(0, offset)].length;
      claims.push({ callId, evidence_id: p.evidence_id, key, start, end: start + [...number].length, ...(origin && { origin }) });
    }
  }
  return { session, receipts, context, claims, capture, traffic: () => ({ sends, dns }) };
}

function linked(item, receipts) {
  const { sources, documents, passages } = receipts.get(item.callId)?.web.evidence ?? {};
  const source = sources?.find(s => s.source_id === item.source_id);
  if (!source) return false;
  if (item.kind === "lead") return item.url === source.url;
  const [doc] = documents;
  const p = passages.find(row => row.evidence_id === item.evidence_id);
  if (!p || item.snapshot_id !== doc.snapshot_id || item.source_id !== doc.source_id ||
      item.content_hash !== doc.content_hash || item.url !== doc.final_url ||
      p.source_id !== item.source_id || p.snapshot_id !== item.snapshot_id ||
      !isDeepStrictEqual(p.locator, item.locator) || p.text.length === 0) return false;
  if (item.kind === "claim") return item.key === records[item.callId].claim.key &&
    item.value === records[item.callId].claim.number &&
    item.value === [...p.text].slice(item.start, item.end).join("");
  return item.kind === "passage";
}

export async function score(sample) {
  const { id, previous, current, required, expected } = sample;
  const { session, context, claims, capture, receipts, traffic } = fixtureSession();
  try {
    const ids = [...new Set([...previous, ...current])];
    for (const name of ids) await capture(name);
    const before = traffic();
    const delta = await compareEvidence(session, { previous, current, required, claims }, context);
    if (!delta.ok) throw Error(id + " " + delta.reason);
    const review = await session.review(ids, context);
    const links = new Map(review.receipts.map(r => [r.callId, r.receipt]));
    const actual = {}, evidence = [];
    let bound = review.ok && links.size === ids.length;
    const ref = item => ({ callId: item.callId, kind: item.kind, ...(item.locator && { block: item.locator.block }),
      ...(item.kind === "claim" && { value: item.value, start: item.start, end: item.end }) });
    for (const kind of Object.keys(expected)) {
      actual[kind] = delta[kind].length;
      if (kind === "gaps") continue;
      for (const row of delta[kind]) {
        const item = row.item ?? row;
        const against = row.against ?? [];
        const paired = !["added", "newLeads"].includes(kind);
        bound &&= current.includes(item.callId) && linked(item, links) && linked(item, receipts) &&
          paired === (against.length > 0) && against.every(old => linked(old, links) && linked(old, receipts));
        evidence.push({ kind, item: ref(item), against: against.map(ref) });
      }
    }
    const gain = expected.added + expected.corroborated + expected.conflicts + expected.changed;
    const zeroNetwork = isDeepStrictEqual(traffic(), before);
    const passed = bound && zeroNetwork && isDeepStrictEqual(actual, expected) && delta.counts.gain === gain &&
      Object.entries(actual).every(([key, n]) => delta.counts[key] === n);
    return { id, expected, actual, gain: delta.counts.gain, initial: before, zeroNetwork,
      linked: bound, evidence, gaps: delta.gaps.map(g => g.reason), passed };
  } finally { session.close(); }
}

export async function replayDelta() {
  const file = digest(read("../fixtures/web/delta-v1.mjs"));
  const expanded = digest(JSON.stringify({ protocol, records, cases }));
  if (read("../fixtures/web/delta-v1.sha256").toString() !== file + "  delta-v1.mjs\n" +
      expanded + "  JSON.stringify({protocol,records,cases})\n" || cases.length !== 31 ||
      new Set(cases.map(c => c.id)).size !== 31) throw Error("delta_fixture_changed");
  const rows = [];
  mock.timers.enable({ apis: ["Date"], now: Date.parse(protocol.now) });
  try {
    for (const sample of cases) rows.push(await score(sample));
  } finally { mock.timers.reset(); }
  const modules = Object.fromEntries(["evidence-delta", "ranking-evidence", "search", "identity", "ranking", "reader", "find"]
    .map(name => [name, digest(read("../../../macos/tools/web/" + name + ".mjs"))]));
  return { protocol, file, expanded, modules, scorer: digest(read("./delta-v1.mjs")),
    passed: rows.every(r => r.passed), rows };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const report = await replayDelta();
  console.log(JSON.stringify(report, null, 2));
  if (!report.passed) process.exitCode = 1;
}
