// SPDX-License-Identifier: MIT
import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { sha256 } from "../fixtures/web/model.mjs";
import policy from "./policy-v1.json" with { type: "json" };

const root = resolve(import.meta.dirname, "../../..");
const read = name => readFileSync(new URL(name, import.meta.url));
const policyHash = sha256(read("policy-v1.json"));
const scorer = sha256(read("runtime-v1.mjs"));
const stages = ["search", "fetch", "parse", "rank", "extract"];
const modes = ["cold", "hot"];
const { runs, p95Ms, peakRssKiB: rssLimit } = policy.wall;
const machine = { platform: process.platform, arch: process.arch, node: process.version };
const entries = (keys, fn) => Object.fromEntries(keys.map(key => [key, fn(key)]));
const list = value => Array.isArray(value) ? value : [];
const finite = value => Number.isFinite(value) && value >= 0;
const rank = (values, p) => values.length && values.every(finite) ?
  values.toSorted((a, b) => a - b)[Math.ceil(values.length * p) - 1] : null;

// Derive membership from the frozen baseline. A changed result must not move a call out of its timing group.
function reference() {
  const file = read("../../../docs/verification/macos-web-tool-phase-0-3.json");
  if (sha256(file) !== policy.baseline.report) throw Error("Frozen replay baseline changed");
  return JSON.parse(file).cases.map(({ id, steps }) => ({
    id, steps: steps.map(({ operation, target, search }, index) => {
      let group = null;
      if (operation === "web_search" && search.cohort === "regular") group = id === "MX01" ? "batchSearch" : "singleSearch";
      if (operation === "web_fetch" && target.state === "hits") group = id.startsWith("PDF") ? "pdfFetch" : "nonPdfFetch";
      if (operation === "find_in_page") group = "find";
      const hit = ["empty", "hits"].includes(target.state);
      return { id, index, operation, group, outcome: hit ? "completed" : target.state };
    }),
  }));
}
const layout = reference();

function stats(samples, limitMs) {
  const distribution = values => ({ n: values.length, p50: rank(values, 0.5), p95: rank(values, 0.95) });
  return { ...distribution(samples.map(s => s.wallMs)), limitMs,
    stages: entries(stages, key => distribution(samples.map(s => s.stageWallMs[key]))) };
}

function groups(steps, mode) {
  const cohorts = { all: steps, ...entries(Object.keys(p95Ms), key => steps.filter(s => s.group === key)) };
  if (mode === "hot") {
    cohorts.cacheHits = steps.filter(s => s.outcome === "completed");
    cohorts.rejected = steps.filter(s => s.outcome !== "completed");
  }
  return entries(Object.keys(cohorts), key => stats(cohorts[key].map(s => s[mode]), p95Ms[key] ?? null));
}

function roundStats(input, index) {
  const issues = new Set();
  if (!input) return { round: index + 1, issues: ["worker_failure"], stableHash: null, peakRssKiB: null, steps: [] };
  const report = structuredClone(input);
  const { baseline, evaluation, summary, peakRssKiB } = report;
  if (baseline?.split !== "development" || baseline.version !== policy.dataset ||
      baseline.manifest !== policy.baseline.developmentManifest || evaluation?.policyHash !== policyHash ||
      evaluation.scorer !== scorer || evaluation.policy !== policy.policy || evaluation.contract !== policy.contract ||
      evaluation.scoring !== policy.scoring) issues.add("input_version");
  if (summary?.passed !== true || summary.steps !== policy.development.steps ||
      summary.cases !== policy.development.cases || summary.stateMatches !== policy.development.steps ||
      summary.issues?.length !== 0 || summary.quality?.search !== true || summary.quality?.evidence !== true) {
    issues.add("runtime_failure");
  }
  if (!Number.isSafeInteger(peakRssKiB) || peakRssKiB <= 0) issues.add("missing_rss");
  delete report.peakRssKiB;
  function measurement(sample) {
    const wallMs = finite(sample?.wallMs) ? sample.wallMs : null;
    const stageWallMs = entries(stages, key => finite(sample?.stageWallMs?.[key]) ? sample.stageWallMs[key] : null);
    if (wallMs === null || stages.some(key => stageWallMs[key] === null || stageWallMs[key] > wallMs)) {
      issues.add("missing_timing");
    }
    if (sample?.issues?.length !== 0) issues.add("runtime_failure");
    delete sample?.wallMs;
    delete sample?.stageWallMs;
    return { wallMs, stageWallMs };
  }
  if (list(report.cases).length !== layout.length) issues.add("case_count");
  const steps = layout.flatMap((expected, i) => {
    const row = report.cases?.[i];
    if (row?.id !== expected.id || list(row.steps).length !== expected.steps.length) issues.add("case_layout");
    return expected.steps.map(ref => {
      const step = row?.steps?.[ref.index];
      if (step?.index !== ref.index || step.operation !== ref.operation || step.group !== ref.group ||
          step.target?.outcome !== ref.outcome) issues.add("step_layout");
      if (step?.issues?.length !== 0 || step?.hot?.cacheHit !== (ref.outcome === "completed")) issues.add("runtime_failure");
      return { ...ref, cold: measurement(step?.cold), hot: measurement(step?.hot) };
    });
  });
  return { round: index + 1, stableHash: sha256(JSON.stringify(report) + "\n"),
    peakRssKiB: issues.has("missing_rss") ? null : peakRssKiB, issues: [...issues],
    ...entries(modes, mode => groups(steps, mode)), steps };
}

function median(rows) {
  return { n: rows[0].n, p50: rank(rows.map(r => r.p50), 0.5), p95: rank(rows.map(r => r.p95), 0.5) };
}

export function aggregateBenchV1(reports, environment = machine) {
  const rounds = reports.map(roundStats);
  const issues = new Set(rounds.flatMap(r => r.issues));
  if (environment.platform !== "darwin" || environment.arch !== "arm64") issues.add("uncalibrated_host");
  if (rounds.length !== runs) issues.add("round_count");
  if (new Set(rounds.map(r => r.stableHash)).size !== 1) issues.add("non_timing_drift");
  const complete = rounds.length === runs && rounds.every(r => r.cold && r.hot);
  const peakRssKiB = complete && rounds.every(r => finite(r.peakRssKiB)) ?
    Math.max(...rounds.map(r => r.peakRssKiB)) : null;
  if (peakRssKiB > rssLimit) issues.add("rss_budget");
  const times = entries(modes, mode => complete ? entries(Object.keys(rounds[0][mode]), key => {
    const rows = rounds.map(r => r[mode][key]);
    const { limitMs } = rows[0];
    const overall = median(rows);
    if (limitMs !== null && overall.p95 > limitMs) issues.add(mode + "_" + key + "_budget");
    return { ...overall, limitMs, stages: entries(stages, stage => median(rows.map(r => r.stages[stage]))) };
  }) : null);
  return { summary: { passed: !issues.size, issues: [...issues], runs: rounds.length, peakRssKiB, ...times },
    environment, rounds };
}

function measure() {
  const child = spawnSync(process.execPath, ["server/espa/web-replay.mjs", "--runtime-v1", "--timing", "--json"],
    { cwd: root, env: {}, encoding: "utf8", timeout: 65000, maxBuffer: 8 * 1024 * 1024 });
  if (child.error || child.signal) return null;
  try {
    const report = JSON.parse(child.stdout);
    // The CLI returns status 1 with a complete report for an unsuccessful replay.
    return child.status === 0 || child.status === 1 && report?.summary?.passed === false ? report : null;
  } catch { return null; }
}

export function runBenchV1() {
  return aggregateBenchV1(Array.from({ length: runs }, measure));
}
