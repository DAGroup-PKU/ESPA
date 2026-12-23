// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { mock } from "node:test";
import { lockWorker, probe } from "./guards.mjs";
import { exchange } from "./transport.mjs";
import { completed, defaultClock, dns, locate, response } from "../fixtures/web/model.mjs";
import policy from "./policy-v1.json" with { type: "json" };

const url = "https://garden.invalid/spring";
const query = "青禾 种苗装箱说明";
const sentence = "🌱 每盒 12 株，仅限春季，不含运费。";
const required = ["12 株", "仅限春季", "不含运费"];
const page = response({ url, body: "<html><head><title>青禾</title></head><body><p>" + sentence + "</p></body></html>" });
const search = response({ provider: "mwmbl", url: "https://api.mwmbl.org/search?s=" + encodeURIComponent(query),
  contentType: "application/json", body: JSON.stringify([{ url, title: query, extract: "查看本季装箱说明。" }]) });
const [original] = locate(page, [sentence]);
const slice = (text, { start, end }) => [...text].slice(start, end).join("");

async function replay() {
  const attempts = lockWorker();
  probe(attempts);
  const { createWebSession } = await import("../../../macos/tools/web-tools.mjs");
  const steps = [], snapshots = new Map();
  let transport;
  const lookup = host => transport.resolveHost(host);
  function session() {
    return createWebSession({ first: ["mwmbl"], fallback: [], resolveHost: lookup, resolveSearchHost: lookup,
      net: (...args) => transport.net(...args), onSnapshot: snapshot => snapshots.set(snapshot.snapshot_id, snapshot) });
  }
  async function invoke(tool, callId, operation, args, route) {
    const start = Date.now(), grants = [];
    const site = dns(route?.url ?? url).host;
    const plan = route ? { dns: [dns(route.url)], requests: [route] } : { dns: [], requests: [] };
    const { result, trace, issues, error } = await exchange(plan, policy.budget, deps => {
      transport = deps;
      return tool.call(operation, args, {
        workspaceId: "offline", runId: callId === "direct" ? "direct" : "chain", callId, timezone: "Asia/Shanghai",
        budget: policy.budget, signal: deps.signal, deadline: start + policy.budget.deadlineMsPerCall,
        allows(grant) {
          grants.push(grant);
          return grant.operation === operation && (!grant.destination || grant.destination === site);
        },
      });
    }, ms => mock.timers.setTime(start + ms));
    assert.deepEqual(issues, []);
    assert.equal(error, null);
    const { web, text, isError } = result;
    const { outcome, matches, coverage, reasons } = web.execution;
    const state = { outcome, matches, coverage, reasons, isError };
    assert.deepEqual(state, completed());
    assert.equal(web.version, 1);
    assert.equal(web.operation, operation);
    const { metrics, evidence } = web;
    assert.equal(metrics.output_chars, [...text].length);
    assert.ok(metrics.output_chars <= policy.budget.outputChars);
    assert.equal(metrics.output_bytes, Buffer.byteLength(text));
    assert.equal(metrics.cost, 0);
    assert.equal(metrics.cache_hit, !route);
    assert.equal(trace.requests, plan.requests.length);
    assert.equal(trace.dns, plan.dns.length);
    assert.equal(metrics.traffic.length, trace.requests);
    if (route) {
      const [meter] = metrics.traffic;
      assert.deepEqual([meter.method, meter.site, meter.http_status, meter.sent_bytes, meter.received_bytes],
        ["simulated", site, 200, trace.sent, trace.received]);
    }
    const { sources, documents, passages, truncated } = evidence;
    assert.equal(sources.length, 1);
    const [source] = sources;
    assert.equal(source.url, url);
    assert.equal(truncated, false);
    assert.equal(documents.length, Number(route !== search));
    assert.equal(passages.length, documents.length);
    const resources = route ? [args.source_id] : [args.snapshot_id, source.source_id];
    for (const id of resources) assert.ok(grants.some(g => g.destination === site && g.resource_id === id));
    if (route === search) {
      assert.deepEqual(web.execution.queries[0].source_ids, [source.source_id]);
      assert.ok(text.includes(source.source_id) && !required.some(term => text.includes(term)));
      assert.equal(source.origins[0].provider, "mwmbl");
      assert.equal(source.origins[0].url, url);
    } else {
      const [doc] = documents, [part] = passages;
      const { blocks, ...metadata } = snapshots.get(doc.snapshot_id);
      assert.deepEqual(metadata, doc);
      assert.deepEqual([doc.requested_url, doc.final_url, doc.content_hash, doc.capture_complete], [url, url, page.sha256, true]);
      assert.equal(doc.source_id, source.source_id);
      assert.equal(part.source_id, source.source_id);
      assert.equal(part.snapshot_id, doc.snapshot_id);
      assert.equal(part.text, slice(blocks[part.locator.block].text, part.locator));
      assert.equal(part.text, slice(page.body, original));
      assert.ok(text.includes(part.text));
      if (!route) {
        assert.equal(slice(blocks[part.locator.block].text, part.match), args.query);
        assert.ok(text.includes(part.evidence_id));
      }
    }
    const missing = required.filter(term => !passages.some(p => p.text.includes(term)));
    assert.deepEqual(missing, route === search ? required : []);
    steps.push({ callId, operation, args, state, missing, output_chars: metrics.output_chars,
      output_bytes: metrics.output_bytes, requests: trace.requests, dns: trace.dns, cache_hit: metrics.cache_hit,
      source_id: source.source_id, url: source.url, document: documents[0], passages });
    return evidence;
  }

  mock.timers.enable({ apis: ["Date"], now: Date.parse(defaultClock) });
  const chain = session(), direct = session();
  try {
    const found = await invoke(chain, "search", "web_search", { query }, search);
    const read = await invoke(chain, "read", "web_fetch", { source_id: found.sources[0].source_id }, page);
    assert.deepEqual(read.sources, found.sources);
    const match = await invoke(chain, "find", "find_in_page", {
      snapshot_id: read.documents[0].snapshot_id, query: "12 株", mode: "literal",
    });
    assert.deepEqual(match.sources, read.sources);
    assert.deepEqual(match.documents, read.documents);
    await invoke(direct, "direct", "web_fetch", { url }, page);
    assert.equal(snapshots.size, 2);
    assert.deepEqual(attempts, []);
    return { version: 1, clock: defaultClock, provider: search.provider, snippet: found.sources[0].origins[0].snippet,
      html: page.body, original, required, steps };
  } finally {
    chain.close();
    direct.close();
    mock.timers.reset();
  }
}

// Keep real IDs in the archive. Compare only after checking derived IDs and retaining every cross-reference.
export function comparable(report) {
  const [found, read, find, direct] = report.steps;
  const ids = [found.source_id, direct.source_id, read.document.snapshot_id, direct.document.snapshot_id];
  assert.match(ids[0], /^[a-f0-9]{20}-s0$/);
  for (const id of ids.slice(1)) assert.match(id, /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/);
  for (const step of [read, direct]) {
    const id = step.passages[0].evidence_id;
    assert.equal(id, step.document.snapshot_id + "-0");
    ids.push(id);
  }
  const { snapshot_id, locator, match, role, evidence_id } = find.passages[0];
  const digest = createHash("sha256").update(JSON.stringify([snapshot_id, locator, match, role])).digest("base64url");
  assert.equal(evidence_id, digest.slice(0, 22));
  ids.push(evidence_id);
  assert.equal(new Set(ids).size, ids.length);
  const names = new Map(ids.map((id, i) => [id, "id-" + i]));
  return JSON.parse(JSON.stringify(report, (key, value) => {
    if (!["source_id", "snapshot_id", "evidence_id"].includes(key)) return value;
    assert.ok(names.has(value), "Unknown evidence reference");
    return names.get(value);
  }));
}

export function runHandoff() {
  const root = resolve(import.meta.dirname, "../../..");
  const allowed = ["server/espa/web-replay", "server/espa/fixtures/web/model.mjs", "macos/tools"];
  return JSON.parse(execFileSync(process.execPath, ["--permission", ...allowed.map(p => "--allow-fs-read=" + resolve(root, p)),
    import.meta.filename, "--worker"], { cwd: root, timeout: 10000,
    env: { HOME: "/offline", TZ: "UTC", DAPA_BAIDU_SEARCH_API_KEY: "offline-fixture" } }));
}

if (import.meta.main) {
  const args = process.argv.slice(2);
  if (args.length === 1 && args[0] === "--worker") {
    process.stdout.write(JSON.stringify(await replay()));
  } else {
    if (args.length && (args.length !== 1 || args[0] !== "--verify")) throw Error("Expected [--verify]");
    const report = runHandoff();
    const result = comparable(report);
    if (args.length) assert.deepEqual(result, comparable(JSON.parse(readFileSync(0, "utf8"))));
    else process.stdout.write(JSON.stringify(report, null, 2) + "\n");
  }
}
