// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import { lockAcceptanceWorker, probe } from "./guards.mjs";

const attempts = lockAcceptanceWorker();
probe(attempts, "development");
const { sha256 } = await import("../fixtures/web/model.mjs");
const evaluator = readFileSync("docs/verification/macos-web-tool-phase-7-evaluator.json");
if (process.argv.length !== 3 || sha256(evaluator) !== process.argv[2]) throw Error("Missing evaluator seal");
const { runAcceptance } = await import("./acceptance-v1.mjs");
const { default: rows } = await import("../fixtures/web/acceptance/index.mjs");
const report = await runAcceptance(rows, readFileSync("server/espa/fixtures/web/acceptance/manifest.sha256", "utf8"));
report.boundaryAttempts = attempts;
if (attempts.length) {
  report.summary.issues.push("offline_boundary");
  report.summary.passed = false;
}
process.stdout.write(JSON.stringify(report) + "\n");
