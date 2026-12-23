// SPDX-License-Identifier: MIT
import { mock } from "node:test";
import { isDeepStrictEqual as same } from "node:util";
import { createWebSession } from "../../../macos/tools/web-tools.mjs";
import { webTraffic } from "../../../macos/agent/chat.mjs";
import { completed, dns, failed, response } from "../fixtures/web/model.mjs";
import { exchange } from "./transport.mjs";
import policy from "./policy-v1.json" with { type: "json" };

function state(result) {
  const { outcome, matches, coverage, reasons } = result.web.execution;
  return { outcome, matches, coverage, reasons, isError: result.isError };
}

function measure(route, result, site, check) {
  const { execution, metrics, evidence } = result.web;
  const [attempt] = execution.attempts, [record] = metrics.traffic;
  const { url, status, sent, received } = route;
  const provider = route.provider ?? "document";
  const metered = execution.attempts.length === 1 && attempt.provider === provider &&
    attempt.http_status === status && metrics.traffic.length === 1 && record.request_id &&
    record.attempt_id === attempt.attempt_id && record.method === "simulated" && record.hop === 0 &&
    record.site === site && record.http_status === status && record.sent_bytes === sent && record.received_bytes === received;
  const label = route.provider ? evidence.sources.length + " 条结果" : "已读取";
  const visible = same(webTraffic(result.text), [{ site, sent, received, source: route.provider ? "Mwmbl" : "网页读取",
    result: result.isError ? "失败" : label }]);
  check(metered, "request_meter");
  check(visible, "text_traffic");
  return { url, site, status, sent, received, metered: Boolean(metered), visible };
}

function verifyRead(route, source, result, snapshots, check) {
  const { sources, documents, passages, truncated } = result.web.evidence;
  const observed = state(result);
  check(same(observed, route.status === 200 ? completed() : failed("http_error")), "fetch_state");
  if (result.isError) {
    check(!sources.length && !documents.length && !passages.length, "failure_evidence");
    return { ...observed, url: route.url, snapshot: false, hash: null, passages: 0 };
  }
  const [doc] = documents;
  const { blocks, ...metadata } = snapshots.get(doc?.snapshot_id) ?? {};
  const linked = documents.length === 1 && doc.snapshot_id && doc.source_id === source.source_id &&
    doc.final_url === route.url && doc.requested_url === route.url && doc.capture_complete &&
    same(sources, [source]) && same(metadata, doc);
  check(linked, "snapshot_link");
  check(doc?.content_hash === route.sha256 && doc?.content_type === route.contentType.split(";")[0] &&
    doc?.parser_version === "document-1" && Date.parse(doc.retrieved_at) === Date.now(), "snapshot_hash");
  const [passage] = passages;
  check(!truncated && blocks?.length === 1 && passages.length === 1 &&
    passage.text === route.body && passage.text === blocks[0].text && passage.evidence_id &&
    passage.source_id === source.source_id && passage.snapshot_id === doc?.snapshot_id &&
    passage.kind === "document_excerpt" && passage.locator?.block === 0 &&
    passage.locator.start === 0 && passage.locator.end === [...passage.text].length, "excerpt_readback");
  return { ...observed, url: route.url, snapshot: Boolean(linked), hash: doc?.content_hash, passages: passages.length };
}

export async function genericTopic({ query, clock, routes }, { permission = "allow", create = createWebSession, project } = {}) {
  if (!["allow", "deny", "revoke"].includes(permission)) throw Error("Invalid permission probe");
  // Freeze discovery at the same URLs as the vertical feeds. Neither labels nor facts enter the snippets.
  const search = response({ url: "https://api.mwmbl.org/search?s=" + encodeURIComponent(query),
    provider: "mwmbl", contentType: "application/json",
    body: JSON.stringify(routes.map(({ url }, i) => ({ url, title: "Source " + (i + 1), extract: "" }))) });
  const issues = new Set(), snapshots = new Map(), calls = [], receipts = [];
  const check = (ok, code) => { if (!ok) issues.add(code); };
  const hot = { requests: 0, dns: 0, hits: 0, blocked: 0, unavailable: 0 };
  const report = { permission, requests: 0, dns: 0, transfers: [], reads: [], hot, issues: [] };
  let transport;
  const resolve = host => transport.resolveHost(host);
  const session = create({
    first: ["mwmbl"], fallback: [], resolveHost: resolve, resolveSearchHost: resolve,
    net: (...args) => transport.net(...args),
    onSnapshot(value) {
      check(!snapshots.has(value.snapshot_id), "snapshot_reused");
      snapshots.set(value.snapshot_id, structuredClone(value));
    },
  });

  async function invoke({ operation, args, callId, route, original }) {
    const replay = !!original, grants = [];
    const allowed = permission === "allow" || permission === "revoke" && !replay;
    const network = allowed && !replay;
    const lookup = dns(route.url), site = lookup.host;
    const step = { requests: network ? [route] : [], dns: network ? [lookup] : [] };
    const start = Date.now();
    const { result, error, issues: violations, trace } = await exchange(step, policy.budget, deps => {
      transport = deps;
      return session.call(operation, args, { workspaceId: "offline", runId: "topics", callId, timezone: "Asia/Shanghai",
        signal: deps.signal, deadline: start + policy.budget.deadlineMsPerCall, budget: { ...policy.budget },
        allows(request) {
          grants.push(request);
          return allowed && request.operation === operation && (!request.destination || request.destination === site);
        },
      });
    }, ms => mock.timers.setTime(start + ms));
    for (const code of violations) issues.add(code);
    if (error || !result?.web) throw Error("Missing topic receipt");
    const { execution, evidence, metrics } = result.web;
    const counts = replay ? hot : report;
    counts.requests += trace.requests;
    counts.dns += trace.dns;
    check(result.web.version === 1 && result.web.operation === operation &&
      metrics.cost === 0 && metrics.cost_method === "simulated" &&
      metrics.output_bytes === Buffer.byteLength(result.text) && metrics.output_chars === [...result.text].length &&
      metrics.output_chars <= policy.budget.outputChars, "receipt");
    check(grants.length && grants.every(g => g.operation === operation &&
      (!g.destination || g.destination === site)), "authorization");
    if (network) {
      check(grants.some(g => g.destination === site && g.resource_id === args.source_id), "destination");
      report.transfers.push(measure(route, result, site, check));
      check(!metrics.cache_hit, "cold_cache");
      calls.push({ operation, args, route, callId, original: structuredClone(result) });
    } else {
      check(!trace.requests && !trace.dns && !metrics.traffic.length && !webTraffic(result.text).length, "unexpected_network");
      if (!allowed || original.isError) {
        const reason = allowed ? "snapshot_unavailable" : "blocked";
        const leaked = routes.some(({ url, body }) => result.text.includes(url) || body && result.text.includes(body));
        check(!metrics.cache_hit && same(state(result), failed(reason)) && !leaked &&
          !evidence.sources.length && !evidence.documents.length && !evidence.passages.length, "denied_receipt");
        if (replay && execution.reasons.includes("blocked")) hot.blocked++;
        if (replay && execution.reasons.includes("snapshot_unavailable")) hot.unavailable++;
      } else {
        const doc = original.web.evidence.documents[0];
        for (const id of doc ? [doc.snapshot_id, doc.source_id] : [undefined]) {
          check(grants.some(g => g.destination === site && g.resource_id === id), "cache_authorization");
        }
        const text = original.text.split("\n").slice(1).join("\n").trimStart();
        check(metrics.cache_hit && same(execution, original.web.execution) && same(evidence, original.web.evidence) &&
          result.text === text && !result.isError, "cache_evidence");
        if (metrics.cache_hit) hot.hits++;
      }
    }
    return result;
  }

  mock.timers.enable({ apis: ["Date"], now: Date.parse(clock) });
  try {
    const found = await invoke({ operation: "web_search", args: { query }, route: search, callId: "search" });
    const { sources } = found.web.evidence;
    report.search = { ...state(found), sources: sources.length };
    if (permission !== "deny") {
      const { queries, attempts } = found.web.execution;
      check(same(state(found), completed()) && sources.length === routes.length && queries.length === 1 &&
        new Set(sources.map(s => s.source_id)).size === routes.length &&
        same(queries[0].source_ids, sources.map(s => s.source_id)), "candidate_pool");
      for (const [i, input] of routes.entries()) {
        const route = response(input);
        const source = sources.find(s => s.url === route.url);
        const origin = source?.origins[0];
        check(source?.source_id && source.origins.length === 1 && origin.provider === "mwmbl" &&
          origin.rank === i + 1 && origin.query_id === queries[0]?.query_id && origin.attempt_id === attempts[0]?.attempt_id &&
          origin.url === route.url && !origin.snippet && source.published_at === null, "candidate_origin");
        if (!source?.source_id) continue;
        const result = await invoke({ operation: "web_fetch", args: { source_id: source.source_id },
          route, callId: "read-" + i });
        report.reads.push(verifyRead(route, source, result, snapshots, check));
        receipts.push(result);
      }
      for (const call of calls) await invoke(call);
    }
    check(snapshots.size === report.reads.filter(r => r.snapshot).length, "snapshot_count");
    report.issues = [...issues];
    if (permission !== "allow" || issues.size) return { report, receipts: [] };
    return { report, receipts, projection: project?.(receipts) };
  } finally {
    session.close();
    mock.timers.reset();
  }
}
