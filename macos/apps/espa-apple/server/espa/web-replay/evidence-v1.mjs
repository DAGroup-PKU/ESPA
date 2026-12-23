// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import { isDeepStrictEqual } from "node:util";
import { sha256 } from "../fixtures/web/model.mjs";
import { runFetchV1 } from "./fetch-v1.mjs";
import { runFindV1 } from "./find-v1.mjs";
import { runLongV1 } from "./long-v1.mjs";
import policy from "./policy-v1.json" with { type: "json" };

export async function runEvidenceV1() {
  const file = new URL("../../../docs/verification/macos-web-tool-phase-7-1-fetch.json", import.meta.url);
  const raw = readFileSync(file, "utf8");
  const previous = sha256(raw);
  if (previous !== "e772df3b83cde9d9cf7093c368d85d47a710ddd799777ea278541cd996754c8c") {
    throw Error("Frozen Phase 7.1 read report changed");
  }
  const prior = JSON.parse(raw);
  // Each evaluator owns the simulated clock. Setup reads and long controls are outside the 86 steps.
  const { summary: fetch, cases: reads } = await runFetchV1();
  const { summary: find, cases } = await runFindV1();
  const { summary: long, cases: longCases } = await runLongV1();
  const fetchUnchanged = isDeepStrictEqual(reads, prior.cases) && isDeepStrictEqual(fetch, prior.summary);
  const evidence = {};
  for (const field of ["required", "retained", "passages", "verified"]) {
    evidence[field] = fetch.evidence[field] + find.evidence[field];
  }
  const steps = fetch.steps + find.steps;
  const stateMatches = fetch.stateMatches + find.stateMatches;
  const expected = policy.development;
  const passed = fetch.passed && find.passed && long.passed && fetchUnchanged &&
    steps === expected.operations.web_fetch.steps + expected.operations.find_in_page.steps &&
    stateMatches === steps && evidence.required === expected.fetchEvidence + expected.findEvidence &&
    evidence.retained === evidence.required && evidence.passages === evidence.verified;
  return { summary: { passed, previous, fetchUnchanged, steps, stateMatches, evidence, fetch, find, long },
    cases, longCases };
}
