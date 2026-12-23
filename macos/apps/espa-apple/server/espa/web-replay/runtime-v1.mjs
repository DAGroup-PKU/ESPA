// SPDX-License-Identifier: MIT
import { performance } from "node:perf_hooks";
import { mock } from "node:test";
import { isDeepStrictEqual as same } from "node:util";
import { createWebSession, TRAFFIC_PREFIX } from "../../../macos/tools/web-tools.mjs";
import { providers } from "../../../macos/tools/web/providers.mjs";
import { webTraffic } from "../../../macos/agent/chat.mjs";
import development from "../fixtures/web/development/index.mjs";
import { fingerprint, sha256 } from "../fixtures/web/model.mjs";
import { exchange } from "./transport.mjs";
import policy from "./policy-v1.json" with { type: "json" };

const { limits, development: expected } = policy;
const stages = ["search", "fetch", "parse", "rank", "extract"];
const array = a => Array.isArray(a) ? a : [];
const duration = ms => Number.isFinite(ms) && ms >= 0 ? ms : null;
const flag = b => typeof b === "boolean" ? b : null;
const sum = (rows, get) => rows.reduce((n, row) => n + get(row), 0);
const terms = step => step.args.queries ?? [step.args.query];
const emptyTransport = { requests: [], dns: [] };
const failed = reason => ({ outcome: "failed", matches: "unknown", coverage: "none", isError: true, reasons: [reason] });

function state(value, error) {
  const field = key => policy.states.some(s => s[key] === value?.[key]) ? value[key] : null;
  const reasons = Array.isArray(value?.reasons) ? value.reasons.map(r => policy.reasons.includes(r) ? r : null) : null;
  return { outcome: field("outcome"), matches: field("matches"), coverage: field("coverage"), reasons, isError: flag(error) };
}

function group(row, step) {
  if (step.operation === "find_in_page") return "find";
  if (step.operation === "web_search") {
    if (row.id === "MX01") return "batchSearch";
    return row.candidates?.length >= 7 ? "singleSearch" : null;
  }
  if (step.expect.matches === "hits") return row.id.startsWith("PDF") ? "pdfFetch" : "nonPdfFetch";
  return null;
}

function checkpoints(id, step, trace, check) {
  if (id === "ER03") check(trace.elapsedMs === 9000, "timeout_boundary");
  if (id === "RD02") check(trace.requests === 2 && trace.elapsedMs === 40, "redirect_boundary");
  if (id === "MX01" && step.operation === "web_search") {
    check(terms(step).length === 2 && trace.requests === 10 && trace.elapsedMs <= 76, "batch_latency");
  }
  if (id === "ISO07") check(trace.elapsedMs === 22 && trace.aborted &&
    trace.events.some(e => e.type === "request" && e.provider === "sogou" && e.atMs === 17), "cancel_boundary");
}

function measureTraffic(step, observation, text, check) {
  const { trace, result } = observation.response;
  const web = result?.web;
  const meters = array(web?.metrics?.traffic), attempts = array(web?.execution?.attempts);
  const visible = webTraffic(text), expectedLines = [];
  const controls = text.split("\n").filter(line => line.trimStart().startsWith(TRAFFIC_PREFIX));
  const requests = observation.hot ? [] : step.requests;
  const events = trace.events.filter(e => e.type === "request");
  const ids = new Set(), seen = new Set();
  check(meters.length === requests.length, "request_meter");
  check(controls.length === requests.length && visible.length === requests.length &&
    (!requests.length || text.split("\n\n")[0].split("\n").length === requests.length) &&
    same(webTraffic(text.split("\n\n")[0]), visible), "text_traffic");
  const hops = requests.map((route, i) => {
    const search = Boolean(route.provider);
    const site = new URL(route.url).hostname;
    const index = events.findIndex(e => e.route === i);
    const start = events[index], end = trace.events.find(e => e.type === "response" && e.route === i);
    const opts = observation.options[index];
    const maxBytes = search ? policy.budget.searchBytes : policy.budget.documentBytes;
    const maxMs = search ? limits.searchMs : limits.fetchHopMs;
    const error = Buffer.byteLength(route.body, route.encoding) > maxBytes ? "too_large" : route.error ?? null;
    const ms = end && start ? end.atMs - start.atMs : null;
    check(opts?.signal instanceof AbortSignal && opts.follow === false &&
      opts.timeout * 1000 <= maxMs && opts.maxBytes === maxBytes, "transport_limits");
    check(ms !== null && ms <= maxMs && (error === "ABORT_ERR" ? trace.aborted : ms === route.delayMs) &&
      end.status === route.status && end.error === error && end.sent === route.sent && end.received === route.received,
      "transport_response");
    const query = terms(step).indexOf(route.query);
    const queryId = web?.execution?.queries?.[query]?.query_id;
    const attempt = attempts.find(a => a?.provider === (route.provider ?? "document") &&
      (!search || a.query_id === queryId));
    const hop = search ? 0 : i;
    const meter = meters.find(m => m?.attempt_id === attempt?.attempt_id && m?.hop === hop);
    check(attempt && meter && !seen.has(meter) && typeof meter.request_id === "string" &&
      !!meter.request_id.trim() && !ids.has(meter.request_id) && meter.method === "simulated" &&
      meter.site === site && meter.http_status === (route.status || null) &&
      meter.sent_bytes === route.sent && meter.received_bytes === route.received, "request_meter");
    ids.add(meter?.request_id);
    seen.add(meter);
    const completed = attempt?.state === "completed";
    const result = search ? completed ? attempt.usable_count + " 条结果" : "失败" :
      route.redirect ? "重定向" : step.expect.outcome === "completed" ? "已读取" : "失败";
    const source = search ? providers[route.provider].name : "网页读取";
    expectedLines.push({ site, sent: route.sent, received: route.received, source, result });
    return { route: i, startMs: start?.atMs ?? null, endMs: end?.atMs ?? null, status: end?.status ?? null,
      sent: end?.sent ?? null, received: end?.received ?? null };
  });
  const keys = lines => lines.map(l => [l.site, l.sent, l.received, l.source, l.result].join("/")).sort();
  check(same(keys(visible), keys(expectedLines)), "text_traffic");
  return hops;
}

function stageTimes(value) {
  return Object.fromEntries(stages.map(k => [k, duration(value?.[k])]));
}

function permissions(step, observed, evidence, success, check) {
  const { hot, grants, parent } = observed;
  if (!hot && step.context?.abort === "before_dns") return;
  check(grants.length > 0 && grants.every(g => g?.operation === step.operation), "authorization");
  const checked = (site, id) => grants.some(g => g?.destination === site && g?.resource_id === id);
  if (step.operation === "find_in_page") {
    const doc = parent?.original?.web?.evidence?.documents?.[0];
    check(doc?.snapshot_id && checked(undefined, doc.snapshot_id), "authorization");
    if (success) {
      const site = new URL(parent.step.requests.at(-1).url).hostname;
      check(same(evidence?.documents?.[0], doc), "snapshot_link");
      check(checked(site, doc.snapshot_id) && checked(site, doc.source_id), "authorization");
    }
    return;
  }
  if (hot && !success) return;
  for (const request of step.requests) {
    const site = new URL(request.url).hostname;
    check(checked(site, undefined), "authorization");
    if (hot && step.operation === "web_fetch") {
      const snapshot = evidence?.documents?.[0]?.snapshot_id;
      check(snapshot && checked(site, snapshot), "authorization");
    }
  }
}

function compare(step, observed, target, original) {
  const { response, grants, parses, snapshots, hot, timing } = observed;
  const { trace, result, error } = response;
  const { web, isError } = result ?? {};
  const { evidence, execution, metrics } = web ?? {};
  const output = state(execution, isError);
  const text = typeof result?.text === "string" ? result.text : "";
  const chars = [...text].length, bytes = Buffer.byteLength(text);
  const issues = new Set(response.issues);
  const check = (ok, code) => { if (!ok) issues.add(code); };
  const find = step.operation === "find_in_page", read = step.operation === "web_fetch";
  const success = target.outcome === "completed";
  check(!error && web?.version === policy.contract && web.operation === step.operation &&
    !!text && !Object.hasOwn(result, "status") && Array.isArray(metrics?.traffic) && flag(evidence?.truncated) !== null &&
    [execution?.queries, execution?.attempts, evidence?.sources, evidence?.passages, evidence?.documents].every(Array.isArray),
    "result_envelope");
  check(same(output, target), "call_state");
  if (target.matches !== "hits") {
    const payload = JSON.stringify(result ?? {});
    check(!step.expect.forbidden.some(term => payload.includes(term)), "forbidden_output");
  }
  check(!text.includes("offline-fixture"), "credential_leak");
  if (!success) check(["sources", "documents", "passages"].every(k => evidence?.[k]?.length === 0), "late_evidence");
  if (hot && success) {
    const lines = typeof original?.text === "string" ? original.text.split("\n") : [];
    while (lines[0]?.startsWith(TRAFFIC_PREFIX)) lines.shift();
    check(same(evidence, original?.web?.evidence) && same(execution, original?.web?.execution) &&
      text === lines.join("\n").trimStart(), "cache_evidence");
  }
  permissions(step, observed, evidence, success, check);
  check(snapshots === Number(!hot && read && success) &&
    (!hot && !find && !target.reasons.includes("too_large") || parses === 0), "unexpected_write");
  check(metrics?.output_chars === chars && metrics.output_bytes === bytes &&
    chars <= Math.min(step.args.max_chars ?? Infinity, policy.budget.outputChars), "output_metrics");
  check(metrics?.cache_hit === (success && (hot || find)), "cache_hit");
  check(metrics?.tokens === null && metrics.token_method === null && metrics.cost === limits.offlineSpend &&
    metrics.currency === null && metrics.cost_method === (find ? "free" : "simulated"), "offline_cost");
  const { elapsedMs, requests, dns, peakConcurrency, sent, received, aborted } = trace;
  const stagesMs = stageTimes(metrics?.stages_ms);
  check(metrics?.elapsed_ms === elapsedMs && stages.every(key =>
    stagesMs[key] === (key === (read ? "fetch" : "search") ? elapsedMs : 0)), "stage_times");
  check(elapsedMs <= policy.budget.deadlineMsPerCall && requests <= (read ? limits.fetchRequests :
    policy.budget.requestsPerCall) && peakConcurrency <= policy.budget.concurrency, "call_budget");
  if (hot) check(!trace.events.length && !parses && !snapshots && !elapsedMs, "hot_activity");
  else checkpoints(observed.id, step, trace, check);
  const hops = measureTraffic(step, observed, text, check);
  const stageWallMs = observed.times.length === 1 ? stageTimes(observed.times[0]) : null;
  if (timing) {
    check(stageWallMs && stages.every(k => stageWallMs[k] !== null && stageWallMs[k] <= observed.wallMs) &&
      (!requests || stageWallMs[read ? "fetch" : "search"] > 0), "stage_wall");
  }
  return { output, requests, dns, peakConcurrency, sent, received, hops, aborted, elapsedMs, stagesMs,
    ...(timing && { wallMs: observed.wallMs, stageWallMs }), chars, bytes, cost: duration(metrics?.cost),
    costMethod: ["simulated", "free"].includes(metrics?.cost_method) ? metrics.cost_method : null,
    cacheHit: flag(metrics?.cache_hit), grants: grants.length, parses, snapshots, issues: [...issues] };
}

export async function replayRuntime(row, create = createWebSession, timing = false) {
  const { id, budget, timezone } = row;
  const saved = new Map(), trials = [];
  let active;
  const session = create({
    baiduKey: "offline-fixture",
    get first() { return active.step.first; },
    get fallback() { return active.step.fallback; },
    resolveHost: (...args) => active.resolveHost(...args),
    net(url, options) {
      active.options.push(options);
      return active.net(url, options);
    },
    onSnapshot() { active.snapshots++; },
    onParse() { active.parses++; },
    ...(timing && { onStages(value) { active.times.push(value); } }),
  });

  async function invoke({ step, args, index, parent }, hot) {
    const start = Date.now();
    const observation = { id, step, parent, timing, hot, times: [], grants: [], options: [], snapshots: 0, parses: 0 };
    const input = structuredClone(args);
    const context = { workspaceId: "offline", conversationId: "synthetic", runId: "replay",
      callId: "call-" + index, botId: step.context?.botId, timezone, budget: { ...budget },
      deadline: start + budget.deadlineMsPerCall,
      allows(grant) { observation.grants.push(grant); return step.context?.allows ?? true; } };
    const before = performance.now();
    observation.response = await exchange(hot ? emptyTransport : step, budget, deps => {
      active = Object.assign(observation, deps);
      context.signal = deps.signal;
      return session.call(step.operation, input, context);
    }, ms => mock.timers.setTime(start + ms));
    observation.wallMs = performance.now() - before;
    return observation;
  }

  mock.timers.enable({ apis: ["Date"], now: Date.parse(row.clock) });
  try {
    for (const [index, step] of row.steps.entries()) {
      const target = state(step.expect, step.expect.isError);
      const args = structuredClone(step.args);
      const trial = { step, index, args, target };
      if (step.operation === "find_in_page") {
        trial.parent = saved.get(step.args.snapshot_id);
        args.snapshot_id = trial.parent?.original?.web?.evidence?.documents?.[0]?.snapshot_id;
      }
      const observation = await invoke(trial, false);
      trial.end = Date.now();
      trial.original = structuredClone(observation.response.result);
      if (step.saveAs) saved.set(step.saveAs, trial);
      trial.cold = compare(step, observation, target);
      trials.push(trial);
    }
    // Move off the completion instant so an accidental sliding expiration is observable.
    mock.timers.setTime(Date.now() + 1);
    const steps = [];
    for (const trial of trials) {
      const { index, step, cold, target, original } = trial;
      const available = target.outcome === "completed";
      const expectedHot = available ? target : failed(step.context?.allows === false ? "blocked" : "snapshot_unavailable");
      const hot = compare(step, await invoke(trial, true), expectedHot, original);
      const issues = [...cold.issues.map(code => "cold_" + code), ...hot.issues.map(code => "hot_" + code)];
      steps.push({ index, operation: step.operation, group: group(row, step), target, cold, hot, issues });
    }
    for (const trial of trials) {
      if (trial.target.outcome !== "completed") continue;
      mock.timers.setTime(trial.end + limits.cacheTtlMs);
      const expired = compare(trial.step, await invoke(trial, true), failed("snapshot_unavailable"));
      steps[trial.index].expired = !expired.issues.length;
      if (expired.issues.length) steps[trial.index].issues.push("cache_expiry");
    }
    return { id, steps };
  } finally {
    session.close();
    mock.timers.reset();
  }
}

function totals(rows) {
  const elapsed = rows.map(r => r.elapsedMs).sort((a, b) => a - b);
  const at = p => elapsed[Math.ceil(p * rows.length) - 1] ?? null;
  return {
    steps: rows.length,
    ...Object.fromEntries(["requests", "dns", "sent", "received", "cost", "chars", "bytes"].map(key =>
      [key, sum(rows, r => r[key])])),
    peakConcurrency: Math.max(0, ...rows.map(r => r.peakConcurrency)),
    cacheHits: rows.filter(r => r.cacheHit).length,
    unavailable: rows.filter(r => r.output.reasons?.includes("snapshot_unavailable")).length,
    blocked: rows.filter(r => r.output.reasons?.includes("blocked")).length,
    virtualMs: { p50: at(0.5), p95: at(0.95) },
  };
}

function summarize(cases) {
  const steps = cases.flatMap(row => row.steps);
  const negative = cases.map(r => r.steps.filter(s => s.target.matches !== "hits")).filter(a => a.length);
  const matches = rows => rows.filter(s => same(s.cold.output, s.target)).length;
  const nonPositive = { cases: negative.length, steps: negative.flat().length, stateMatches: matches(negative.flat()),
    macro: sum(negative, rows => matches(rows) / rows.length) / negative.length };
  const operations = Object.keys(expected.operations);
  const cohort = key => ({
    ...totals(steps.map(s => s[key])),
    byOperation: Object.fromEntries(operations.map(op => [op, totals(steps.filter(s => s.operation === op).map(s => s[key]))])),
  });
  const cold = cohort("cold"), hot = cohort("hot");
  hot.byOriginalOutcome = Object.fromEntries(["completed", "failed", "cancelled"].map(outcome =>
    [outcome, totals(steps.filter(s => s.target.outcome === outcome).map(s => s.hot))]));
  const issues = [];
  const failed = steps.filter(s => s.issues.length).length;
  if (failed) issues.push("step_failure");
  if (cases.length !== expected.cases || steps.length !== expected.steps ||
      nonPositive.cases !== 18 || nonPositive.steps !== expected.nonPositive) issues.push("sample_count");
  for (const key of operations) {
    const actual = cold.byOperation[key];
    if (!Object.entries(expected.operations[key]).every(([k, v]) => actual[k] === v)) issues.push(key + "_totals");
    if (!Object.entries(expected.virtualMs[key]).every(([k, v]) => actual.virtualMs[k] <= v)) issues.push(key + "_latency");
  }
  return { passed: !issues.length, cases: cases.length, steps: steps.length, stateMatches: matches(steps),
    failed, issues, nonPositive, cold, hot };
}

export async function runRuntimeV1({ timing = false } = {}) {
  const manifest = development.map(row => row.id + " " + fingerprint(row) + "\n").join("");
  if (sha256(manifest) !== policy.baseline.developmentManifest ||
      development.some(row => !same(row.budget, policy.budget))) throw new Error("Frozen development inputs changed");
  const cases = [];
  for (const row of development) cases.push(await replayRuntime(row, createWebSession, timing));
  return { summary: summarize(cases), cases, ...(timing && { peakRssKiB: process.resourceUsage().maxRSS }) };
}
