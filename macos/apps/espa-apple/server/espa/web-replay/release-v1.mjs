// SPDX-License-Identifier: MIT
import { execFileSync } from "node:child_process";
import { readdirSync } from "node:fs";
import { resolve } from "node:path";
import { sha256 } from "../fixtures/web/model.mjs";
import { hashes, prefix, read, root, seal, verifyCandidate } from "./candidate-v1.mjs";

export function evaluator(create = false) {
  const candidate = verifyCandidate();
  const directory = "server/espa/web-replay/";
  const files = readdirSync(resolve(root, directory)).filter(name => name.endsWith(".mjs")).map(f => directory + f);
  files.push("server/espa/web-acceptance.mjs", "server/espa/web-replay.mjs", "server/espa/web-replay.test.mjs",
    "server/espa/web-benchmark.test.mjs", "server/espa/web-tools.test.mjs", "server/espa/tool-receipts.test.mjs",
    "server/espa/fixtures/web/long-v1.mjs", "server/espa/fixtures/web/long-v1.sha256");
  const inputs = { candidate, files: hashes(files) };
  const digest = seal(prefix + "-evaluator.json", inputs, create);
  return { candidate, evaluator: digest };
}

// Only source digests changed. Compare all observations, including failure codes, byte for byte.
export function reference(phase) {
  const raw = read("docs/verification/macos-web-tool-phase-" + phase + ".json");
  const prior = JSON.parse(raw);
  const fields = phase === 5 ? prior.evaluation.dependencies : prior.evaluation.topics;
  const affected = phase === 5 ? ["search-v1", "fetch-v1", "find-v1", "transport"] : ["transport"];
  const changes = {};
  for (const name of affected) {
    const digest = sha256(read("server/espa/web-replay/" + name + ".mjs"));
    changes[name] = { from: fields[name], to: digest };
    fields[name] = digest;
  }
  return { before: sha256(raw), changes, raw: JSON.stringify(prior) + "\n" };
}

export function regressions() {
  const identities = evaluator();
  function run(flag, phase) {
    const { before, changes, raw } = reference(phase);
    const current = execFileSync(process.execPath, ["server/espa/web-replay.mjs", flag, "--json"],
      { cwd: root, env: {}, encoding: "utf8", timeout: 65000, maxBuffer: 8 * 1024 * 1024 });
    if (current !== raw) throw Error("Unexpected changes from Phase " + phase);
    const { summary } = JSON.parse(current);
    return { before, changes, current: sha256(current), summary };
  }
  const development = run("--runtime-v1", 5);
  const topics = run("--topics-v1", 6);
  evaluator();
  return { ...identities, development, topics };
}
