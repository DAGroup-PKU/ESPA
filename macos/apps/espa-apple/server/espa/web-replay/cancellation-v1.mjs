// SPDX-License-Identifier: MIT
import { AsyncLocalStorage, createHook } from "node:async_hooks";
import { getEventListeners } from "node:events";
import { performance } from "node:perf_hooks";
import { setImmediate as turn } from "node:timers/promises";
import { isDeepStrictEqual as same } from "node:util";
import { createWebSession, TRAFFIC_PREFIX } from "../../../macos/tools/web-tools.mjs";
import { webTraffic } from "../../../macos/agent/chat.mjs";
import policy from "./policy-v1.json" with { type: "json" };

const search = "web_search", read = "web_fetch", find = "find_in_page";
const marker = "SYNTHETIC-LATE-47";
const url = "https://page.invalid/article";
const address = [{ address: "93.184.216.34" }];
const checkpoints = [
  { operation: search, at: "dns", dns: 1, requests: 0 },
  { operation: read, at: "dns", dns: 1, requests: 0 },
  { operation: search, at: "queue", dns: 1, requests: 1 },
  { operation: search, at: "parallel", dns: 3, requests: 3, coverage: "partial" },
  { operation: search, at: "fallback", dns: 2, requests: 2, coverage: "partial" },
  { operation: read, at: "redirect", dns: 2, requests: 1 },
  { operation: read, at: "parse", dns: 1, requests: 1, parses: 1 },
  { operation: search, at: "publish", dns: 1, requests: 1, coverage: "complete" },
  { operation: read, at: "publish", dns: 1, requests: 1, parses: 1, coverage: "complete" },
  { operation: read, at: "replay", dns: 0, requests: 0 },
  { operation: find, at: "publish", dns: 0, requests: 0, coverage: "complete" },
];
const cases = [
  ...checkpoints,
  ...checkpoints.map(c => ({ ...c, revoke: true, coverage: "none", dns: c.at === "redirect" ? 1 : c.dns })),
  { operation: read, at: "late", dns: 1, requests: 1 },
];

// Only count timers created under this Tool call, not the watchdog or the surrounding test runner.
export function observeTimers() {
  const scope = new AsyncLocalStorage();
  const pending = new Set();
  let started = 0;
  const hook = createHook({
    init(id, type) {
      if (type === "Timeout" && scope.getStore()) { pending.add(id); started++; }
    },
    destroy(id) { pending.delete(id); },
  }).enable();
  return {
    run: task => scope.run(true, task),
    status: () => ({ started, pending: pending.size }),
    close() { hook.disable(); scope.disable(); },
  };
}

function measure(operation, requests, result, check) {
  const { execution, metrics } = result?.web ?? {};
  const traffic = Array.isArray(metrics?.traffic) ? metrics.traffic : [];
  const text = typeof result?.text === "string" ? result.text : "";
  const lines = text.split("\n").filter(l => l.startsWith(TRAFFIC_PREFIX));
  const providers = { "api.mwmbl.org": "mwmbl", "cn.bing.com": "bing", "www.so.com": "so360" };
  const ids = new Set();
  const meters = requests.map(({ site, sent, received, status }, index) => {
    const record = traffic[index];
    const attempt = execution?.attempts?.[operation === search ? index : 0];
    const matched = record?.site === site && record.sent_bytes === sent && record.received_bytes === received &&
      record.http_status === status && record.method === "simulated" && record.hop === (operation === search ? 0 : index) &&
      typeof record.request_id === "string" && !!record.request_id.trim() && !ids.has(record.request_id) &&
      !!record.attempt_id && attempt?.attempt_id === record.attempt_id &&
      attempt.provider === (operation === search ? providers[site] : "document") &&
      (sent !== null || lines[index]?.startsWith(TRAFFIC_PREFIX + " " + site + " · 上传 未知 · 下载 未知"));
    ids.add(record?.request_id);
    return { status, sent, received, matched: !!matched };
  });
  const known = requests.filter(r => r.sent !== null).map(({ site, sent, received }) => ({ site, sent, received }));
  check(metrics?.cost === 0 && metrics.currency === null && metrics.cost_method === (operation === find ? "free" : "simulated") &&
    Array.isArray(metrics.traffic) && traffic.length === requests.length && meters.every(m => m.matched) &&
    metrics.output_bytes === Buffer.byteLength(text) && metrics.output_chars === [...text].length &&
    lines.length === requests.length &&
    same(known, webTraffic(text).map(({ site, sent, received }) => ({ site, sent, received }))), "metering");
  return meters;
}

async function runCase(plan, create) {
  const { operation, at, revoke = false } = plan;
  const controller = new AbortController();
  const delayed = Promise.withResolvers();
  const requests = [], issues = new Set();
  const check = (ok, issue) => { if (!ok) issues.add(issue); };
  const observed = { dns: 0, requests: 0, parses: 0, pools: 0, snapshots: 0, writes: 0 };
  const counts = () => ({ ...observed });
  let measuring = false, cutoff, stopTime, snapshot, destinationGrants = 0, held = 0;
  function interrupt() {
    if (cutoff) return;
    cutoff = counts();
    stopTime = performance.now();
    if (!revoke) controller.abort();
  }
  function resolveHost() {
    if (!measuring) return address;
    observed.dns++;
    if (at === "dns" || at === "redirect" && observed.dns === 2) {
      interrupt();
      if (!revoke) return delayed.promise;
    }
    return address;
  }
  const body = { status: 200, ok: true, body: Buffer.from(marker), contentType: "text/plain", sent: 45, received: 113 };
  function net(target, { signal }) {
    if (!measuring) return body;
    const site = new URL(target).hostname;
    const index = observed.requests++;
    const wire = { site, signal, sent: null, received: null, status: null };
    requests.push(wire);
    function respond(data) {
      Object.assign(wire, { sent: data.sent, received: data.received, status: data.status || null });
      return data;
    }
    if (at === "late") {
      setImmediate(interrupt);
      return delayed.promise;
    }
    if (at === "redirect") {
      if (revoke) interrupt();
      return respond({ status: 302, redirect: "https://final.invalid/page", sent: 31, received: 58 });
    }
    if (at === "queue" || at === "parallel" && site !== "api.mwmbl.org" || at === "fallback" && index) {
      // A live grant can change without aborting in-flight requests.
      if (revoke) {
        if (observed.requests === plan.requests) interrupt();
        return respond({ status: 503, ok: false, sent: 27 + index, received: 9 + index });
      }
      held++;
      if (held === (at === "parallel" ? 2 : 1)) setImmediate(interrupt);
      return new Promise(resolve => {
        signal.addEventListener("abort", () => {
          held--;
          resolve(respond({ status: 0, ok: false, sent: 27 + index, received: 9 + index }));
        }, { once: true });
      });
    }
    if (operation !== search) return respond(body);
    const rows = at === "fallback" ? [] : [{ url, title: marker }];
    return respond({ ...body, body: Buffer.from(JSON.stringify(rows)), contentType: "application/json" });
  }
  const session = create({
    first: at === "parallel" ? ["mwmbl", "bing", "so360"] : ["mwmbl"],
    fallback: at === "fallback" ? ["bing", "so360"] : [],
    resolveHost, resolveSearchHost: resolveHost, net,
    onParse() {
      if (!measuring) return;
      observed.parses++;
      if (at === "parse") interrupt();
    },
    onSnapshot() { observed.snapshots++; },
    onPool() { observed.pools++; },
    onCacheWrite() { observed.writes++; },
  });
  const context = (callId, overrides) => ({
    workspaceId: "isolated", runId: "run", callId, timezone: "UTC", deadline: Date.now() + 3000,
    signal: new AbortController().signal, allows: () => true,
    budget: { externalRequests: 0, concurrency: at === "queue" ? 1 : 3 }, ...overrides,
  });
  function allows({ destination, resource_id }) {
    if (destination) destinationGrants++;
    if (at === "publish" && destination && (
      operation === search && observed.requests || operation === read && observed.parses ||
      operation === find && resource_id === snapshot && destinationGrants > 2
    )) interrupt();
    if (at === "replay" && resource_id === snapshot) interrupt();
    return !(cutoff && revoke);
  }
  const watch = observeTimers();
  let alarm;
  try {
    if (operation === find || at === "replay") {
      const setup = await session.call(read, { url }, context(at === "replay" ? "probe" : "load"));
      snapshot = setup.web.evidence.documents[0]?.snapshot_id;
      check(snapshot && !setup.isError && observed.snapshots === 1 && observed.writes === 1, "setup");
      observed.snapshots = observed.writes = 0;
    }
    const args = operation === read ? { url } : operation === find ? { snapshot_id: snapshot, query: "LATE" } :
      at === "queue" ? { queries: ["one", "two", "three"] } : { query: "one" };
    const timeout = new Promise(resolve => { alarm = setTimeout(resolve, policy.limits.cancelReleaseMs + 500); });
    measuring = true;
    const call = watch.run(() => session.call(operation, args, context("probe", { signal: controller.signal, allows })));
    const result = await Promise.race([call, timeout]);
    clearTimeout(alarm);
    if (!result) controller.abort();
    await turn();
    await turn();
    const timers = watch.status();
    const wallMs = stopTime === undefined ? null : performance.now() - stopTime;
    const { execution, evidence, metrics } = result?.web ?? {};
    const reason = revoke ? "blocked" : "cancelled", expected = revoke ? "failed" : "cancelled";
    check(cutoff && result?.isError === true && result.web?.operation === operation &&
      execution?.outcome === expected && execution.matches === "unknown" &&
      execution.coverage === (plan.coverage ?? "none") && same(execution.reasons, [reason]), "terminal_state");
    check(wallMs > 0 && wallMs <= policy.limits.cancelReleaseMs, "release_deadline");
    check(timers.started && timers.pending === 0 && held === 0 &&
      requests.every(r => r.signal instanceof AbortSignal && !getEventListeners(r.signal, "abort").length), "resource_release");
    check(observed.dns === plan.dns && observed.requests === plan.requests &&
      observed.parses === (plan.parses ?? 0) && (at !== "queue" || execution?.queries?.length === 3), "checkpoint");
    check(!observed.pools && !observed.snapshots && !observed.writes && metrics?.cache_hit === false &&
      same(evidence, { sources: [], documents: [], passages: [], truncated: false }) &&
      !JSON.stringify(result).includes(marker), "unpublished");
    const meters = measure(operation, requests, result, check);
    const ignored = at === "late" || at === "dns" && !revoke || at === "redirect" && !revoke;
    if (ignored) check(!held && result && (at !== "late" || requests[0]?.signal?.aborted), "detached");
    const original = JSON.stringify(result);
    delayed.resolve(at === "late" ? body : address);
    await turn();
    check(watch.status().pending === 0, "resource_release");
    check(original === JSON.stringify(result), "late_mutation");
    // A fresh permission cannot replay a cancelled call. A previously successful read keeps its own receipt.
    if (result) {
      const probe = await session.call(operation, args, context("probe"));
      if (at === "replay") {
        check(!probe.isError && probe.web.metrics.cache_hit && !probe.web.metrics.traffic.length &&
          probe.web.evidence.documents[0]?.snapshot_id === snapshot, "replay_lost");
      } else {
        check(probe.isError && same(probe.web.execution.reasons, ["snapshot_unavailable"]) &&
          !probe.web.metrics.cache_hit && !JSON.stringify(probe).includes(marker), "cached_failure");
      }
    }
    const late = Object.fromEntries(Object.keys(observed).map(k => [k, observed[k] - (cutoff?.[k] ?? 0)]));
    check(cutoff && Object.values(late).every(n => n === 0), "after_stop");
    const field = key => policy.states.some(s => s[key] === execution?.[key]) ? execution[key] : null;
    const actual = execution?.reasons?.[0];
    return { operation, at, revoke, outcome: field("outcome"), coverage: field("coverage"),
      reason: policy.reasons.includes(actual) ? actual : null, ...observed, meters, late, timers, wallMs, issues: [...issues] };
  } finally {
    clearTimeout(alarm);
    delayed.resolve(address);
    session.close();
    watch.close();
  }
}

export async function runCancellationV1(create = createWebSession) {
  const results = [];
  for (const plan of cases) results.push(await runCase(plan, create));
  const failed = results.filter(c => c.issues.length);
  const total = field => results.reduce((n, c) => n + c[field], 0);
  const summary = { passed: !failed.length, cases: results.length, cancelled: results.filter(c => !c.revoke).length,
    revoked: results.filter(c => c.revoke).length, failed: failed.length,
    dns: total("dns"), requests: total("requests"), pools: total("pools"), snapshots: total("snapshots"), writes: total("writes"),
    wallMaxMs: Math.max(...results.map(c => c.wallMs)), issues: [...new Set(failed.flatMap(c => c.issues))] };
  return { summary, cases: results };
}
