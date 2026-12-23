// SPDX-License-Identifier: MIT
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { isDeepStrictEqual } from "node:util";
import { evaluator, reference as updated } from "./release-v1.mjs";
import { sha256 } from "../fixtures/web/model.mjs";
import { aggregateBenchV1, runBenchV1 } from "./bench-v1.mjs";
import { runProcessesV1 } from "./process-v1.mjs";

const root = resolve(import.meta.dirname, "../../..");
const archive = resolve(root, "docs/verification/macos-web-tool-phase-5");
const phase7 = ["--phase-7", "--verify-phase-7"].includes(process.argv[2]);
if (phase7) evaluator();
const raw = phase7 ? updated(5).raw : readFileSync(archive + ".json", "utf8");
const reference = JSON.parse(raw);
const digest = sha256(raw);

function check(report) {
  const { bench, cancellation, processes } = report;
  return report.reference === digest && reference.summary.passed &&
    bench.summary.passed && bench.rounds.every(r => r.stableHash === digest) &&
    cancellation.baseline.tool === reference.baseline.tool && cancellation.summary.passed &&
    processes.summary.passed && processes.summary.processes === processes.summary.sampled;
}

if (process.argv.length === 2 && !phase7 || process.argv.length === 3 && process.argv[2] === "--phase-7") {
  const bench = runBenchV1();
  // Keep real interrupt probes and child lifetimes outside the development latency population.
  const cancellation = JSON.parse(execFileSync(process.execPath,
    ["server/espa/web-replay.mjs", "--cancellation-v1", "--json"], { cwd: root, env: {}, encoding: "utf8" }));
  const processes = await runProcessesV1();
  const report = { reference: digest, bench, cancellation, processes };
  report.passed = check(report);
  process.stdout.write(JSON.stringify(report) + "\n");
  if (!report.passed) process.exitCode = 1;
} else if (process.argv.length === 3 && ["--verify", "--verify-phase-7"].includes(process.argv[2])) {
  const path = process.argv[2] === "--verify" ? archive : archive.replace("phase-5", "phase-7");
  const report = JSON.parse(readFileSync(path + "-timing.json", "utf8"));
  const { rounds, environment } = report.bench;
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
  if (!report.passed || !check(report) || !isDeepStrictEqual(report.bench, aggregateBenchV1(inputs, environment))) {
    throw Error("Archived measurements do not match the frozen report and budgets");
  }
  console.log("Verified five rounds, stage distributions, RSS and replay digest", digest);
} else throw Error("Usage: node server/espa/web-replay/verify-v1.mjs [--verify|--phase-7|--verify-phase-7]");
