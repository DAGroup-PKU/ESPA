// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { closeSync, openSync, readdirSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { dataset } from "../web-dataset-v2.mjs";
import { summarize } from "../web-replay/acceptance-score.mjs";
import { sha256 } from "../fixtures/web/model.mjs";
import { hashes, prefix as prior, read, root, seal } from "../web-replay/candidate-v1.mjs";
import { comparable, runHandoff } from "../web-replay/handoff-v1.mjs";
import { development, inputs, prefix, verifyCandidate } from "./candidate.mjs";

const directory = "server/espa/web-release-v2/";
const fixture = "server/espa/fixtures/web/";
const replay = "server/espa/web-replay/";
const file = name => prefix + (name ? "-" + name : "") + ".json";
const options = { cwd: root, timeout: 65000, maxBuffer: 8 * 1024 * 1024, encoding: "utf8",
  env: { HOME: "/offline", TZ: "UTC", DAPA_BAIDU_SEARCH_API_KEY: "offline-fixture" } };
const permissions = names => ["--permission", ...names.map(p => "--allow-fs-read=" + resolve(root, p))];

function auditInputs() {
  const audit = "server/espa/web-audit-v2.mjs";
  const allowed = [audit, "server/espa/web-dataset-v2.mjs", replay + "policy-v1.json",
    ...["model.mjs", "phase-0-1.mjs", "pdf.mjs", "search.mjs", "development", "acceptance"].map(f => fixture + f)];
  const result = execFileSync(process.execPath, [...permissions(allowed), audit, "--audit-inputs"], options);
  if (result !== read(inputs)) throw Error("Input audit differs from Phase 7.2");
}

function evaluator(create = false) {
  const candidate = verifyCandidate();
  if (create) auditInputs();
  const old = JSON.parse(read(prior + "-evaluator.json")).files;
  const modules = readdirSync(resolve(root, directory)).filter(f => f.endsWith(".mjs")).map(f => directory + f);
  const files = hashes([...Object.keys(old), ...modules, replay + "focus-ranking.test.mjs",
    "server/espa/web-focus-review.mjs",
    "server/espa/web-ownership.mjs", "server/espa/web-audit-v2.mjs",
    "server/shared/daily-news.test.mjs", "server/shared/public-web-search.test.mjs",
    "../espa/native-host/public-web-search.test.mjs"]);
  for (const name of ["acceptance-v1", "acceptance-score", "search-v1", "fetch-v1", "find-v1",
    "ranking", "quality", "transport", "guards", "bench-v1", "topics-v1"]) {
    const key = replay + name + ".mjs";
    assert.equal(files[key], old[key], key);
  }
  const evaluator = seal(file("evaluator"), { candidate, files }, create);
  return { candidate, evaluator };
}

function replaySplit(mode, expected) {
  const raw = execFileSync(process.execPath, ["server/espa/web-replay.mjs", mode, "--json"], options);
  if (raw !== expected) throw Error("Unexpected changes in " + mode);
  const { baseline, summary } = JSON.parse(raw);
  assert.equal(summary.passed, true);
  return { passed: true, manifest: baseline.manifest, tool: baseline.tool, digest: sha256(raw), summary };
}

function regressions(identity, create) {
  const raw = read(development);
  const { baseline } = JSON.parse(raw);
  const data = replaySplit("--runtime-v1", raw);
  const earlier = JSON.parse(read("docs/verification/macos-web-tool-phase-6.json"));
  // The topic rows and scores are unchanged. Replace only the reviewed implementation digests.
  earlier.baseline.modules = { ...baseline.modules, "web/topics": earlier.baseline.modules["web/topics"] };
  earlier.baseline.genericTool = baseline.tool;
  earlier.baseline.tool = JSON.parse(read(file("candidate"))).topics;
  earlier.evaluation.topics.transport = sha256(read(replay + "transport.mjs"));
  const topics = replaySplit("--topics-v1", JSON.stringify(earlier) + "\n");
  assert.deepEqual(evaluator(), identity);
  return seal(file("regressions"), { ...identity, development: data, topics }, create);
}

function independent(identity, regression) {
  const worker = directory + "worker.mjs";
  const allowed = [worker, replay, "server/espa/web-dataset-v2.mjs", file("evaluator"), file("regressions"),
    "macos/agent", "macos/tools", "macos/lumi", "server/shared/model-protocol.mjs",
    ...["acceptance", "model.mjs", "pdf.mjs", "search.mjs"].map(f => fixture + f)];
  const child = spawnSync(process.execPath,
    [...permissions(allowed), worker, identity.evaluator, regression], options);
  if (child.status !== 0) {
    return { workerFailure: child.error?.code ?? child.signal ?? child.status };
  }
  try { return JSON.parse(child.stdout); }
  catch { return { workerFailure: "invalid_worker_output" }; }
}

// Reserve a distinct archive before launching a non-repeatable measurement or the held-out split.
async function capture(name, first, produce) {
  const target = file(name);
  const previous = first ? null : read(target);
  const fd = first ? openSync(resolve(root, target), "wx") : null;
  try {
    const report = await produce();
    const raw = JSON.stringify(report) + "\n";
    if (first) writeFileSync(fd, raw);
    if (raw !== (previous ?? read(target))) throw Error("Archive mismatch: " + target);
    console.log(sha256(raw), JSON.stringify(name ? { passed: report.passed } : report.summary ?? report));
    return report;
  } finally {
    if (first) closeSync(fd);
  }
}

async function run(mode) {
  if (mode === "--freeze-evaluator" || mode === "--check") return console.log(evaluator(mode === "--freeze-evaluator"));
  const identity = evaluator();
  if (mode === "--regressions" || mode === "--verify-regressions") {
    return console.log(regressions(identity, mode === "--regressions"));
  }
  if (mode === "--first" || mode === "--verify") {
    const regression = regressions(identity, false);
    if (mode === "--verify") {
      const saved = JSON.parse(read(file("")));
      assert.equal(saved.candidate, identity.candidate);
      assert.equal(saved.evaluator, identity.evaluator);
      assert.equal(saved.regression, regression);
      assert.equal(saved.dataset, dataset.version);
      assert.equal(saved.manifest, dataset.acceptanceManifest);
      assert.deepEqual(saved.boundaryAttempts, []);
      assert.deepEqual(saved.summary, summarize(saved.cases));
      assert.deepEqual(saved.summary.counts, JSON.parse(read(file("candidate"))).config.acceptance);
    }
    const result = await capture("", mode === "--first", () => ({
      ...identity, regression, ...independent(identity, regression),
    }));
    if (!result.summary?.passed) process.exitCode = 1;
  } else if (mode === "--timing" || mode === "--verify-timing") {
    const { measureTiming, verifyTiming } = await import("./timing.mjs");
    const report = await capture("timing", mode === "--timing", async () => mode === "--timing" ?
      { ...identity, ...await measureTiming() } : JSON.parse(read(file("timing"))));
    assert.equal(report.candidate, identity.candidate);
    assert.equal(report.evaluator, identity.evaluator);
    assert.ok(verifyTiming(report), "Timing, cancellation or child process checks failed");
  } else {
    const report = runHandoff();
    assert.deepEqual(comparable(report), comparable(JSON.parse(read(prior + "-handoff.json"))));
    if (mode === "--handoff") console.log(seal(file("handoff"), report, true));
    else assert.deepEqual(comparable(report), comparable(JSON.parse(read(file("handoff")))));
  }
  assert.deepEqual(evaluator(), identity);
}

const modes = ["--freeze-evaluator", "--check", "--regressions", "--verify-regressions", "--first", "--verify",
  "--timing", "--verify-timing", "--handoff", "--verify-handoff"];
if (process.argv.length !== 3 || !modes.includes(process.argv[2])) throw Error("Expected one mode: " + modes.join("|"));
await run(process.argv[2]);
