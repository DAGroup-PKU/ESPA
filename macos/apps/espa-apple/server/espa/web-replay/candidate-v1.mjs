// SPDX-License-Identifier: MIT
import { readFileSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { fingerprint, sha256 } from "../fixtures/web/model.mjs";
import policy from "./policy-v1.json" with { type: "json" };

export const root = resolve(import.meta.dirname, "../../..");
export const prefix = "docs/verification/macos-web-tool-phase-7";
export const read = file => readFileSync(resolve(root, file), "utf8");
const hash = file => sha256(read(file));
const reference = "docs/verification/macos-web-tool-phase-";
const expected = {
  5: "2367f2c49267ef58fe0a8d98d1fa2de2f01db70d70d5313dc315947c6bc3808d",
  6: "73e13eae56dcc4e5dfb1dfd91ebdd30ac02bd9aef6784133a90776f703116464",
};

function baseline(phase) {
  const file = reference + phase + ".json";
  const raw = read(file);
  if (sha256(raw) !== expected[phase]) throw Error("Reference changed: " + file);
  const { baseline, evaluation } = JSON.parse(raw);
  const modules = Object.fromEntries(Object.keys(baseline.modules).map(name =>
    [name, hash("macos/tools/" + name + ".mjs")]));
  if (fingerprint(modules) !== baseline.tool || hash("macos/agent/chat.mjs") !== baseline.consumer ||
      hash("server/espa/web-replay/policy-v1.json") !== evaluation.policyHash) {
    throw Error("Candidate differs from Phase " + phase);
  }
  return baseline.tool;
}

export function hashes(files) {
  return Object.fromEntries(files.toSorted().map(name => [name, hash(name)]));
}

function candidate(commit) {
  if (!/^[0-9a-f]{40}$/.test(commit)) throw Error("Supply the base commit of the working tree");
  const product = baseline(5), topics = baseline(6);
  const files = [
    "docs/development/tools/WEB-CONTRACT.md", "server/espa/web-replay/policy-v1.json",
    "server/espa/fixtures/web/development/manifest.sha256",
    ...["model.mjs", "pdf.mjs", "search.mjs", "phase-0-1.mjs", "topics-v1.mjs", "topics-v1.sha256"]
      .map(f => "server/espa/fixtures/web/" + f),
    ...["0-3", 1, 2, 3, 4, 5, 6].map(n => reference + n + ".json"),
    ...Object.keys(JSON.parse(read(reference + "6.json")).baseline.modules).map(m => "macos/tools/" + m + ".mjs"),
    ...["chat", "chat-tools", "chat-runs", "harness", "tool-receipts", "search-evidence", "workspace-task-policy"]
      .map(m => "macos/agent/" + m + ".mjs"),
    "macos/tools/web.mjs", "server/espa/web-tools.mjs", "server/espa/server.mjs", "server/espa/espa-new.sh",
    "server/shared/local-workspace.mjs", "server/shared/public-web-search.mjs", "server/shared/daily-news.mjs",
    "../../setup.py", "../../MANIFEST.in", "server/espa/web-replay/candidate-v1.mjs",
  ];
  return { commit, product, topics, parsers: ["document-1", "pdf-1"],
    runtime: { node: process.version, platform: process.platform, arch: process.arch, tz: "UTC" },
    config: { policy: policy.policy, dataset: policy.dataset, scoring: policy.scoring, contract: policy.contract,
      manifests: policy.baseline, acceptance: policy.acceptance, quality: policy.quality,
      budget: policy.budget, limits: policy.limits, wall: policy.wall, transport: "offline-fixture" },
    files: hashes(files) };
}

export function seal(file, data, create) {
  const raw = JSON.stringify(data, null, 2) + "\n";
  if (create) writeFileSync(resolve(root, file), raw, { flag: "wx" });
  if (read(file) !== raw) throw Error("Frozen identity mismatch: " + file);
  return sha256(raw);
}

export function verifyCandidate() {
  const file = prefix + "-candidate.json";
  return seal(file, candidate(JSON.parse(read(file)).commit), false);
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [, , mode, commit] = process.argv;
  if (mode === "--freeze" && process.argv.length === 4) {
    console.log(seal(prefix + "-candidate.json", candidate(commit), true));
  } else if (mode === "--check" && process.argv.length === 3) console.log(verifyCandidate());
  else throw Error("Usage: candidate-v1.mjs --freeze BASE_COMMIT | --check");
}
