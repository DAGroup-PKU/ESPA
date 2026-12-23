// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import { isDeepStrictEqual as same } from "node:util";
import { projectTopic, topicFeeds } from "../../../macos/tools/web/topics.mjs";
import { fingerprint, sha256 } from "../fixtures/web/model.mjs";
import samples, { policy } from "../fixtures/web/topics-v1.mjs";
import { genericTopic } from "./topic-generic.mjs";
import { legacyTopic } from "./topic-legacy.mjs";

const frozen = "f4a6a1e89ac576d11ddf7d3ac004b35e08299bdda272d2385a3097145b016546";
const lanes = Object.values(policy.topics).flat();
const sum = (rows, field) => rows.reduce((n, row) => n + field(row), 0);

export function validateTopics(rows) {
  const file = readFileSync(new URL("../fixtures/web/topics-v1.sha256", import.meta.url), "utf8");
  const manifest = ["policy " + fingerprint(policy), ...rows.map(r => r.id + " " + fingerprint(r))].join("\n") + "\n";
  if (sha256(file) !== frozen || file !== manifest || rows.length !== 31 ||
      lanes.some(lane => policy.required.some(v => !rows.some(r => r.lane === lane && r.variant === v)))) {
    throw Error("Frozen topic inputs or labels changed");
  }
}

// Describe what the old provider actually returned. A missing result and an explicit empty list differ.
function legacyObservation(row, result) {
  const { evidence, error } = result;
  const sources = evidence?.sources ?? [];
  let state;
  if (error) state = error === "native_web_search_no_results" ? "no_results" : "unavailable";
  else if (evidence?.noGames || !sources.length) state = "empty";
  else if (row.lane === "index" && sources.some(s => !s.date)) state = "partial";
  else state = "hits";
  const matchedLinks = row.expected.items.filter(item => sources.some(s => s.url === item.url)).length;
  const olderAsCurrent = [];
  if (row.lane === "papers" && evidence?.date === row.day) {
    const payload = row.routes[0];
    const old = payload.status === 200 ? JSON.parse(payload.body).filter(p =>
      p.paper.submittedOnDailyAt?.slice(0, 10) < row.day) : [];
    for (const { paper } of old) {
      const url = "https://huggingface.co/papers/" + paper.id;
      if (sources.some(s => s.url === url)) olderAsCurrent.push(url);
    }
  }
  if (row.lane === "stock") {
    for (const source of sources) {
      const day = source.excerpt?.match(/^(\d{4}-\d\d-\d\d).*最新价/)?.[1];
      if (day && day < row.day) olderAsCurrent.push(source.url);
    }
  }
  return { state, matchedLinks, olderAsCurrent };
}

function expectedRefs(row, item) {
  if (row.lane === "index") return [row.routes.findIndex(r =>
    JSON.parse(r.body).chart.result[0].meta.symbol === item.symbol)];
  if (row.lane === "scores") return row.routes.flatMap((r, i) =>
    JSON.parse(r.body).events.some(e => e.links.some(link => link.href === item.url)) ? [i] : []);
  return [0];
}

function proof(row, receipts, projection) {
  const { citations, references } = projection;
  const evidence = row.expected.state !== "unavailable";
  if (!evidence) return same(citations, []) && same(references, []);
  if (receipts.length !== row.routes.length || citations?.length !== receipts.length ||
      !same(references, row.expected.items.map(item => expectedRefs(row, item)))) return false;
  return row.routes.every(({ url, body }, i) => {
    const { sources, documents, passages } = receipts[i].web.evidence;
    const p = passages[0], doc = documents[0];
    return p?.text === body && doc?.final_url === url && sources[0]?.url === url &&
      same(citations[i], { url, source_id: sources[0].source_id, snapshot_id: doc.snapshot_id,
        evidence_id: p.evidence_id, hash: sha256(body) });
  });
}

function blocked(probe, count) {
  const { report, receipts, projection } = probe;
  if (receipts.length || projection !== undefined || report.issues.length || report.hot.requests || report.hot.dns) return false;
  if (count === 0) return !report.requests && !report.dns && report.search.reasons.includes("blocked");
  return report.requests === count && report.dns === count && report.hot.blocked === count && !report.hot.hits;
}

export async function replayTopic(row, { generic = genericTopic, legacy = legacyTopic, project = projectTopic } = {}) {
  const { id, lane, variant, query, clock, day, symbol, routes, expected } = row;
  const issues = [];
  const check = (value, code) => { if (!value) issues.push(code); };
  const request = { lane, day, asOf: clock, ...(symbol && { symbol }) };
  check(same(topicFeeds(request), routes.map(r => r.url)), "feed_scope");
  // No fixture keys, expected values, or test variants are passed to the local projection.
  const input = { lane, query, clock, routes };
  const prior = await legacy(input);
  const refused = await legacy(input, { allowed: false });
  const { report, receipts, projection } = await generic(input, { project: values => project(request, values) });
  let late = 0;
  const denied = await generic(input, { permission: "deny", project: () => late++ });
  const revoked = await generic(input, { permission: "revoke", project: () => late++ });
  const authorization = {
    deny: blocked(denied, 0), revoke: blocked(revoked, 1 + routes.length), revokedCalls: revoked.report.hot.blocked,
    afterDenial: late, legacyOuterGate: same(refused, { status: "blocked", evidence: null, error: null, requests: [] }),
  };
  check(authorization.deny && authorization.revoke && authorization.legacyOuterGate && !late, "authorization");
  check(["returned", "error"].includes(prior.status) && routes.every(r =>
    same(prior.requests.filter(p => p.url === r.url), [{ url: r.url, status: r.status }])) &&
    prior.requests.every(p => routes.some(r => r.url === p.url) || p.status === policy.legacy.missing), "legacy_routes");
  const captures = routes.filter(r => r.status === 200).length;
  check(report.issues.length === 0 && report.requests === routes.length + 1 && report.dns === report.requests &&
    report.search.sources === routes.length && report.reads.length === routes.length &&
    report.reads.filter(r => r.snapshot).length === captures && report.hot.hits === captures + 1 &&
    report.hot.unavailable === routes.length - captures && !report.hot.requests && !report.hot.dns, "capture");
  const { state, items, older, references } = projection ?? {};
  check(same(state, expected.state), "state");
  check(same(items, expected.items), "items");
  check(same(older, expected.older), "older");
  const staleAsCurrent = Array.isArray(items) && items.some(i => i.day !== day || Date.parse(i.at) > Date.parse(clock));
  check(!staleAsCurrent, "outside_day");
  check(projection && proof(row, receipts, projection), "citation");
  const observed = legacyObservation(row, prior);
  return { id, lane, variant, inputHash: fingerprint(row), day, clock, expected,
    generic: report, legacy: { ...prior, observed }, authorization,
    projection: { state, items, older, references, staleAsCurrent }, issues };
}

function totals(cases) {
  const exact = cases.filter(c => !c.issues.length).length;
  return { cases: cases.length, exact, requiredItems: sum(cases, c => c.expected.items.length),
    matchedItems: sum(cases, c => c.issues.includes("items") || c.issues.includes("citation") ? 0 : c.expected.items.length),
    staleAsCurrent: cases.filter(c => c.projection.staleAsCurrent).length,
    permissionFailures: cases.filter(c => c.issues.includes("authorization")).length,
    captureFailures: cases.filter(c => c.issues.includes("capture")).length,
    simulatedRequests: sum(cases, c => c.generic.requests), simulatedDns: sum(cases, c => c.generic.dns),
    materialRequests: sum(cases, c => c.generic.reads.length),
    captures: sum(cases, c => c.generic.reads.filter(r => r.snapshot).length),
    revokedCalls: sum(cases, c => c.authorization.revokedCalls),
    legacyCalls: sum(cases, c => c.legacy.requests.length),
    legacyLinks: sum(cases, c => c.legacy.observed.matchedLinks),
    legacyOlderAsCurrent: sum(cases, c => c.legacy.observed.olderAsCurrent.length) };
}

export async function runTopicsV1() {
  validateTopics(samples);
  const cases = [];
  for (const row of samples) cases.push(await replayTopic(row));
  const groups = Object.fromEntries(lanes.map(lane => [lane, totals(cases.filter(c => c.lane === lane))]));
  const conclusions = Object.entries(policy.topics).map(([topic, members]) => {
    const verified = members.every(k => groups[k].exact === groups[k].cases);
    return { topic, lanes: members, decision: verified ? "local_projection" : "unsupported" };
  });
  const passed = conclusions.length === 4 && conclusions.every(c => c.decision === "local_projection");
  return { summary: { passed, ...totals(cases), groups, conclusions,
    failed: cases.filter(c => c.issues.length).map(c => c.id) }, cases };
}
