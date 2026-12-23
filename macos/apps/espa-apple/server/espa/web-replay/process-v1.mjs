// SPDX-License-Identifier: MIT
import { performance } from "node:perf_hooks";
import { setImmediate as turn } from "node:timers/promises";
import { isDeepStrictEqual as same } from "node:util";
import { webTraffic } from "../../../macos/agent/chat.mjs";
import { createWebSession } from "../../../macos/tools/web-tools.mjs";
import policy from "./policy-v1.json" with { type: "json" };

const url = "https://page.invalid/synthetic", marker = "CHECKPOINT-77";
const counts = { provider: 120, rank: 1000, document: 590000, find: 1100 };
const search = task => task === "provider" || task === "rank";
function fixture(task) {
  const count = counts[task];
  if (search(task)) {
    const extract = task === "provider" ? "Some synthetic text in the search excerpt. ".repeat(90) : "";
    const rows = Array.from({ length: count }, (_, i) => ({ title: marker + " " + i, url: url + "/" + i, extract }));
    return Buffer.from(JSON.stringify(rows));
  }
  if (task === "document") return Buffer.from("<p>" + marker + " " + "&amp;".repeat(count) + "</p>");
  const rows = Array.from({ length: count }, (_, i) => marker + " " + i + " evidence for excerpts. " + "x".repeat(61));
  return Buffer.from(rows.join("\n"));
}

const plans = [
  ...Object.keys(counts).flatMap(task => [{ task, action: "complete" }, { task, action: "cancel" }]),
  { task: "document", action: "close" },
  { task: "document", action: "timeout" },
];

function alive(pid) {
  if (!Number.isSafeInteger(pid) || pid <= 0 || pid === process.pid) return;
  try { process.kill(pid, 0); return true; }
  catch (e) { if (e.code === "ESRCH") return false; }
}

function metered(result, task, bytes) {
  const { execution, metrics } = result.web;
  const visible = webTraffic(result.text);
  if (metrics.cost !== 0 || metrics.output_bytes !== Buffer.byteLength(result.text) ||
      metrics.output_chars !== [...result.text].length || metrics.output_chars > policy.budget.outputChars) return false;
  if (task === "find") return metrics.traffic.length === 0 && !visible.length && !execution.attempts.length;
  const site = search(task) ? "api.mwmbl.org" : "page.invalid";
  const [record] = metrics.traffic;
  return metrics.traffic.length === 1 && record.site === site && record.http_status === 200 && record.hop === 0 &&
    record.method === "simulated" && record.request_id && record.attempt_id === execution.attempts[0]?.attempt_id &&
    record.sent_bytes === 77 && record.received_bytes === bytes + 60 && visible.length === 1 &&
    visible[0].site === site && visible[0].sent === 77 && visible[0].received === bytes + 60;
}

async function runCase({ task, action }, create) {
  const finding = task === "find", complete = action === "complete", timeout = action === "timeout";
  const operation = search(task) ? "web_search" : finding ? "find_in_page" : "web_fetch";
  const body = fixture(task);
  const expected = complete && task === "provider" ? ["provider", "rank"] : [task];
  if (finding && complete) expected.push("find");
  const controller = new AbortController();
  const issues = new Set(), children = new Map();
  const check = (ok, reason) => { if (!ok) issues.add(reason); };
  let dns = 0, requests = 0, writes = 0, snapshots = 0, pools = 0, snapshotBytes = 0;
  let start, stop, snapshot, started = 0, closed = 0;
  function validPassage(p) {
    const { block, start, end } = p.locator;
    return p.snapshot_id === snapshot?.snapshot_id && p.source_id === snapshot.source_id && !!p.text &&
      snapshot.blocks[block]?.text.slice(start, end) === p.text;
  }
  const resolveHost = () => { dns++; return [{ address: "93.184.216.34" }]; };
  const session = create({
    first: ["mwmbl"], fallback: [], resolveHost, resolveSearchHost: resolveHost,
    net() {
      requests++;
      const contentType = search(task) ? "application/json" : finding ? "text/plain" : "text/html";
      return { status: 200, ok: true, contentType, body, sent: 77, received: body.length + 60 };
    },
    onSnapshot(value) { snapshots++; snapshot = value; snapshotBytes = Buffer.byteLength(JSON.stringify(value)); },
    onPool() { pools++; },
    onCacheWrite() { writes++; },
    onCompute(event) {
      const { pid, peakRssKiB, exitCode, exitSignal } = event;
      check(expected[closed] === event.task && start !== undefined, "task");
      if (event.event === "started") {
        started++;
        check(!children.has(pid) && alive(pid) === true, "start");
        children.set(pid, { peakRssKiB });
        if (!complete && !timeout && stop === undefined) {
          stop = performance.now();
          if (action === "close") session.close();
          else controller.abort();
        }
        return;
      }
      closed++;
      const child = children.get(pid);
      check(event.event === "closed" && (child || timeout) && !child?.closed && alive(pid) === false, "reaped");
      check(complete ? exitCode === 0 && exitSignal === null : exitCode === null && exitSignal === "SIGKILL", "exit");
      if (child) check(child.peakRssKiB > 0 && peakRssKiB >= child.peakRssKiB, "rss");
      if (peakRssKiB !== null) check(peakRssKiB > 0 && peakRssKiB <= policy.wall.peakRssKiB, "rss");
      children.set(pid, { task: Object.hasOwn(counts, event.task) ? event.task : null,
        started: !!child, closed: true, peakRssKiB: Number.isFinite(peakRssKiB) ? peakRssKiB : null,
        exitCode: Number.isInteger(exitCode) ? exitCode : null, exitSignal: exitSignal === "SIGKILL" ? "SIGKILL" : null });
    },
  });
  const context = (callId, duration = 5000) => ({
    workspaceId: "synthetic", runId: "sample", callId, timezone: "UTC", deadline: Date.now() + duration,
    budget: { externalRequests: 0 }, signal: controller.signal, allows: () => true,
  });
  try {
    let args = search(task) ? { query: "CHECKPOINT" } : { url };
    if (finding) {
      const setup = await session.call("web_fetch", { url }, context("warm"));
      const snapshot_id = setup.web.evidence.documents[0]?.snapshot_id;
      check(!setup.isError && snapshot_id && metered(setup, "document", body.length) &&
        writes === 1 && snapshots === 1 && dns === 1 && requests === 1 && snapshotBytes > 128 * 1024, "warm");
      dns = requests = writes = snapshots = 0;
      args = { snapshot_id, query: "CHECKPOINT", mode: "passage", max_chars: 1200 };
    }
    start = performance.now();
    const duration = timeout ? 70 : 5000;
    // Deadlines use integer UTC ticks. Bound the entire timed call instead of subtracting clocks.
    if (timeout) stop = start;
    const result = await session.call(operation, args, context("first", duration));
    check(closed === (finding ? 1 : expected.length), "await_close");
    const { execution, metrics, evidence } = result.web;
    check(result.web.operation === operation && metered(result, task, body.length), "metering");
    if (complete) {
      check(!result.isError && execution.outcome === "completed" && execution.matches === "hits" &&
        execution.coverage === "complete" && metrics.cache_hit === finding && result.text.includes(marker), "success");
      if (search(task)) {
        check(execution.attempts[0]?.raw_count === counts[task] && evidence.sources.length === 6 &&
          evidence.sources.every(s => s.title.includes(marker) && s.url.startsWith(url + "/")), "sources");
      } else {
        check(evidence.documents.length === 1 && evidence.documents[0]?.snapshot_id === snapshot?.snapshot_id &&
          evidence.passages.length && evidence.passages.every(validPassage), "passages");
      }
      if (finding) {
        const next = await session.call(operation, { ...args, cursor: evidence.next_cursor }, context("next"));
        const more = next.web.evidence;
        const first = new Set(evidence.passages.map(p => p.text));
        check(closed === expected.length, "await_close");
        check(!!evidence.next_cursor && !next.isError && next.web.metrics.cache_hit && metered(next, task, body.length) &&
          !!more.next_cursor && more.next_cursor !== evidence.next_cursor && more.passages.length &&
          more.passages.every(p => validPassage(p) && p.text.includes(marker) && !first.has(p.text)), "cursor");
      }
    } else {
      const reason = timeout ? "timeout" : "cancelled";
      check(result.isError && execution.outcome === (timeout ? "failed" : "cancelled") &&
        execution.matches === "unknown" && execution.coverage === (task === "rank" ? "complete" : "none") &&
        same(execution.reasons, [reason]), "terminal_state");
      check(!metrics.cache_hit && !JSON.stringify(result).includes(marker) &&
        same(evidence, { sources: [], documents: [], passages: [], truncated: false }), "unpublished");
    }
    const before = JSON.stringify(result);
    await turn();
    check(before === JSON.stringify(result), "late_mutation");
    const ended = performance.now();
    check(children.size === expected.length && closed === expected.length && (timeout || started === expected.length), "processes");
    const releaseMs = stop === undefined ? null : ended - stop;
    if (!complete) check(releaseMs > 0 && releaseMs <= policy.limits.cancelReleaseMs, "release_deadline");
    check(requests === Number(!finding) && dns === requests, "dispatch");
    check(writes === (complete ? finding ? 2 : 1 : 0) && snapshots === Number(complete && task === "document") &&
      pools === Number(complete && search(task)), "publication");
    const workers = [...children.values()];
    const peakRssKiB = Math.max(0, ...workers.map(c => c.peakRssKiB ?? 0)) || null;
    return { task, action, bytes: body.length, snapshotBytes, started, closed, peakRssKiB, workers, dns, requests,
      writes, snapshots, pools, wallMs: ended - start, releaseMs, issues: [...issues] };
  } finally { session.close(); }
}

export async function runProcessesV1(create = createWebSession) {
  const cases = [];
  for (const plan of plans) cases.push(await runCase(plan, create));
  const count = action => cases.filter(c => c.action === action).length;
  const issues = [...new Set(cases.flatMap(c => c.issues))];
  const workers = cases.flatMap(c => c.workers);
  const summary = { passed: !issues.length, cases: cases.length, failed: cases.filter(c => c.issues.length).length,
    processes: cases.reduce((n, c) => n + c.closed, 0), completed: count("complete"), cancelled: count("cancel"),
    closed: count("close"), timedOut: count("timeout"), sampled: workers.filter(w => w.peakRssKiB > 0).length,
    peakRssKiB: Math.max(...cases.map(c => c.peakRssKiB)) || null,
    releaseMaxMs: Math.max(...cases.filter(c => c.action !== "timeout").map(c => c.releaseMs)) || null, issues };
  return { summary, cases };
}
