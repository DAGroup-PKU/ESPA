// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { sha256 } from "../fixtures/web/model.mjs";
import policy from "./policy-v1.json" with { type: "json" };

const root = resolve(import.meta.dirname, "../../..");
const file = readFileSync(resolve(root, "docs/verification/macos-web-tool-phase-0-3.json"), "utf8");
assert.equal(sha256(file), policy.baseline.report);
const archive = JSON.parse(file);
const steps = report => report.cases.flatMap(row => row.steps);
const inputs = report => report.cases.map(row => [row.id, row.inputHash, row.steps.map(s => s.operation)]);
const percentile = (values, p) => values.toSorted((a, b) => a - b)[Math.ceil(values.length * p) - 1];

// Keep the same sample even when a previously unsupported operation starts returning evidence.
const groups = { search: [], fetch: [], singleSearch: [], smallSearch: [], nonPdfFetch: [] };
let index = 0;
for (const row of archive.cases) {
  for (const step of row.steps) {
    const i = index++;
    if (step.operation === "web_search") {
      groups.search.push(i);
      if (step.search.cohort === "regular" && row.id !== "MX01") groups.singleSearch.push(i);
      if (step.search.cohort === "small") groups.smallSearch.push(i);
    } else if (step.operation === "web_fetch") {
      groups.fetch.push(i);
      if (!row.id.startsWith("PDF") && step.target.state === "hits") groups.nonPdfFetch.push(i);
    }
  }
}
const counts = Object.fromEntries(Object.entries(groups).map(([name, ids]) => [name, ids.length]));
assert.deepEqual(counts, { search: 66, fetch: 84, singleSearch: 46, smallSearch: 1, nonPdfFetch: 67 });

let reference;
const rounds = [];
for (let i = 0; i < policy.wall.runs; i++) {
  const report = JSON.parse(execFileSync(process.execPath, ["server/espa/web-replay.mjs", "--timing", "--json"],
    { cwd: root, env: {}, encoding: "utf8", maxBuffer: 8 * 1024 * 1024 }));
  assert.equal(report.baseline.split, "development");
  assert.equal(report.baseline.manifest, archive.baseline.manifest);
  assert.deepEqual(inputs(report), inputs(archive));
  const measured = steps(report);
  const round = { peakRssKiB: report.peakRssKiB };
  assert(Number.isFinite(round.peakRssKiB) && round.peakRssKiB > 0);
  for (const [name, ids] of Object.entries(groups)) {
    const times = ids.map(j => measured[j].wallMs);
    assert(times.every(ms => Number.isFinite(ms) && ms >= 0));
    round[name] = { p50: percentile(times, 0.5), p95: percentile(times, 0.95) };
  }
  rounds.push(round);
  delete report.peakRssKiB;
  for (const entry of Object.values(report.summary.timing)) delete entry.wallMs;
  for (const step of steps(report)) delete step.wallMs;
  const stable = JSON.stringify(report);
  reference ??= stable;
  assert(stable === reference, "Non-timing replay drift in round " + (i + 1));
}

const medianMs = {};
for (const name of Object.keys(groups)) {
  const median = key => percentile(rounds.map(r => r[name][key]), 0.5);
  medianMs[name] = { p50: median("p50"), p95: median("p95") };
}
const maxRssKiB = Math.max(...rounds.map(r => r.peakRssKiB));
console.log(JSON.stringify({ matchesArchive: reference === JSON.stringify(archive), counts, rounds, medianMs, maxRssKiB }, null, 2));
