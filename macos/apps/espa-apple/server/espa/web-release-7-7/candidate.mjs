// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { fingerprint, sha256 } from "../fixtures/web/model.mjs";
import { hashes, prefix as prior, read, root, seal } from "../web-replay/candidate-v1.mjs";
import { dataset } from "../web-dataset-v2.mjs";
import { directory, prefix, previous, indexes, development } from "./spec.mjs";

const tests = ["reader", "pdf", "packaging"].map(name => "server/espa/web-replay/" + name + ".test.mjs");
export const inputs = prior + "-2-dataset.json";

function references() {
  const expected = { ...indexes };
  for (const [file, digest] of Object.entries(indexes)) {
    const raw = read(file);
    assert.equal(sha256(raw), digest, file);
    for (const line of raw.trimEnd().split("\n")) {
      const [hash, name] = line.split("  ");
      if (expected[name]) assert.equal(expected[name], hash, name);
      expected[name] = hash;
    }
  }
  assert.deepEqual(hashes(Object.keys(expected)), expected);
  return expected;
}

// Pin every file from the previous evaluator, allowing only the three reviewed test updates.
export function evaluatorFiles() {
  const expected = JSON.parse(read(previous + "-evaluator.json")).files;
  const reviewed = references();
  for (const key of tests) expected[key] = reviewed[key];
  assert.deepEqual(hashes(Object.keys(expected)), expected);
  return expected;
}

function candidate() {
  const reviewed = references();
  const old = JSON.parse(read(previous + "-candidate.json"));
  const { baseline, evaluation } = JSON.parse(read(development));
  assert.deepEqual(JSON.parse(read(inputs)).dataset, dataset);
  assert.equal(old.config.dataset, dataset.version);
  assert.equal(old.config.manifests.acceptanceManifest, dataset.acceptanceManifest);
  assert.equal(baseline.manifest, dataset.developmentManifest);
  assert.deepEqual(evaluation.parsers, old.parsers);
  assert.equal(fingerprint(baseline.modules), baseline.tool);
  const topics = fingerprint({ ...baseline.modules, "web/topics": old.files["macos/tools/web/topics.mjs"] });
  for (const key of ["macos/tools/web/pdf.mjs", "macos/tools/web/focus.mjs", ...tests]) {
    old.files[key] = reviewed[key];
  }
  for (const [name, digest] of Object.entries(baseline.modules)) {
    assert.equal(old.files["macos/tools/" + name + ".mjs"], digest, name);
  }
  assert.deepEqual(hashes(Object.keys(old.files)), old.files);
  const files = hashes([...Object.keys(old.files), ...Object.keys(reviewed),
    directory + "candidate.mjs", directory + "spec.mjs"]);
  const commit = execFileSync("git", ["rev-parse", "HEAD"], { cwd: root, encoding: "utf8" }).trim();
  const runtime = { node: process.version, platform: process.platform, arch: process.arch, tz: process.env.TZ };
  assert.deepEqual(runtime, old.runtime);
  return { commit, product: baseline.tool, topics, parsers: old.parsers, runtime, config: old.config, files };
}

export const verifyCandidate = () => seal(prefix + "-candidate.json", candidate(), false);
if (import.meta.main) {
  const mode = process.argv.length === 3 && process.argv[2];
  if (mode === "--freeze") console.log(seal(prefix + "-candidate.json", candidate(), true));
  else if (mode === "--check") console.log(verifyCandidate());
  else throw Error("Usage: candidate.mjs --freeze|--check");
}
