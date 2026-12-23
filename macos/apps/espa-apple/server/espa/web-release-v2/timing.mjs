// SPDX-License-Identifier: MIT
import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { isDeepStrictEqual as same } from "node:util";
import { sha256 } from "../fixtures/web/model.mjs";
import { aggregateBenchV1, runBenchV1 } from "../web-replay/bench-v1.mjs";
import { runProcessesV1 } from "../web-replay/process-v1.mjs";
import policy from "../web-replay/policy-v1.json" with { type: "json" };

const root = resolve(import.meta.dirname, "../../..");
const digest = "79f5a540fc988b02ae412bb784a8b2cfeeea49655d35a9992a448a616b832d97";
const raw = readFileSync(resolve(root, "docs/verification/macos-web-tool-phase-7-1.json"));
if (sha256(raw) !== digest) throw Error("Phase 7.1 development reference changed");
const reference = JSON.parse(raw);
const released = ms => Number.isFinite(ms) && ms > 0 && ms <= policy.limits.cancelReleaseMs;

function verifyRounds(bench) {
  const { rounds, environment } = bench;
  if (!bench.summary.passed || rounds.length !== policy.wall.runs ||
      !rounds.every(r => r.stableHash === digest)) return false;
  const inputs = rounds.map(round => {
    const input = structuredClone(reference);
    input.peakRssKiB = round.peakRssKiB;
    const steps = input.cases.flatMap(c => c.steps);
    round.steps.forEach(({ cold, hot }, i) => {
      Object.assign(steps[i].cold, cold);
      Object.assign(steps[i].hot, hot);
    });
    return input;
  });
  return same(bench, aggregateBenchV1(inputs, environment));
}

function complete({ summary, cases }, size, key) {
  return summary.passed === true && !summary.issues.length && summary.failed === 0 &&
    summary.cases === size && cases.length === size && new Set(cases.map(key)).size === size &&
    cases.every(c => !c.issues.length);
}

function verifyCancellation(report) {
  const { summary, cases } = report;
  return complete(report, 23, c => [c.operation, c.at, c.revoke].join("/")) &&
    same(report.baseline, reference.baseline) && report.evaluation.policyHash === reference.evaluation.policyHash &&
    summary.cancelled === 12 && summary.revoked === 11 &&
    summary.wallMaxMs === Math.max(...cases.map(c => c.wallMs)) &&
    cases.every(c => released(c.wallMs) && c.timers.pending === 0 &&
      c.writes === 0 && c.pools === 0 && c.snapshots === 0 && Object.values(c.late).every(n => n === 0));
}

function verifyProcesses(report) {
  const { summary, cases } = report;
  const workers = cases.flatMap(c => c.workers);
  return complete(report, 10, c => c.task + "/" + c.action) &&
    workers.length === 12 && summary.processes === workers.length && summary.sampled === workers.length &&
    summary.peakRssKiB === Math.max(...workers.map(w => w.peakRssKiB)) &&
    workers.every(w => w.closed && w.peakRssKiB > 0 && w.peakRssKiB <= policy.wall.peakRssKiB) &&
    cases.every(c => c.closed === c.workers.length && (c.action === "complete" || released(c.releaseMs)));
}

function meetsBudgets(report) {
  return report.reference === digest && reference.summary.passed &&
    verifyRounds(report.bench) && verifyCancellation(report.cancellation) && verifyProcesses(report.processes);
}

export function verifyTiming(report) {
  return report.passed === true && meetsBudgets(report);
}

function cancellationProbe() {
  const child = spawnSync(process.execPath, ["server/espa/web-replay.mjs", "--cancellation-v1", "--json"],
    { cwd: root, env: {}, encoding: "utf8", timeout: 65000 });
  const result = JSON.parse(child.stdout);
  if (child.status !== 0 && result.summary.passed) throw Error("Cancellation probe exited unexpectedly");
  return result;
}

export async function measureTiming() {
  const report = { reference: digest, passed: false };
  // Keep cancellation and process lifetimes outside the five serial latency rounds.
  for (const [key, run] of [["bench", runBenchV1], ["cancellation", cancellationProbe], ["processes", runProcessesV1]]) {
    try { report[key] = await run(); }
    catch (error) {
      report[key] = { summary: { passed: false, issues: ["worker_failure"] }, error: error.code ?? error.name };
    }
  }
  report.passed = meetsBudgets(report);
  return report;
}
