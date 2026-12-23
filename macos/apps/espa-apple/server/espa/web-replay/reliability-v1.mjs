// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import { isDeepStrictEqual } from "node:util";
import { sha256 } from "../fixtures/web/model.mjs";
import { runRuntimeV1 } from "./runtime-v1.mjs";
import { runSearchV1 } from "./search-v1.mjs";
import { runEvidenceV1 } from "./evidence-v1.mjs";

function unchanged(phase, hash, actual) {
  const file = new URL("../../../docs/verification/macos-web-tool-phase-" + phase + ".json", import.meta.url);
  const raw = readFileSync(file, "utf8");
  if (sha256(raw) !== hash) throw Error("Frozen Phase " + phase + " report changed");
  const { baseline, evaluation, ...prior } = JSON.parse(raw);
  return actual.summary.passed && isDeepStrictEqual(actual, prior);
}

export async function runReliabilityV1(options) {
  const report = await runRuntimeV1(options);
  // Keep scoring and its previously frozen per-step comparisons outside the timed calls.
  const search = unchanged(2, "3fc3122beb1d226f6cbfc17d916ece9cd1691e236abd18282e5663a006ec6080", await runSearchV1());
  const evidence = unchanged("7-1-evidence", "20381c6d00892e38467ecc5fff0ce28cd5fbabcfd3381191f12ce25f2c13ee03", await runEvidenceV1());
  report.summary.quality = { search, evidence };
  report.summary.passed &&= search && evidence;
  return report;
}
