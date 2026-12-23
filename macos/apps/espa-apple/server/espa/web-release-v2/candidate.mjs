// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { fingerprint, sha256 } from "../fixtures/web/model.mjs";
import { hashes, prefix as prior, read, root, seal } from "../web-replay/candidate-v1.mjs";
import { dataset } from "../web-dataset-v2.mjs";

export const prefix = prior + "-3";
export const development = prior + "-1.json";
export const inputs = prior + "-2-dataset.json";
export const reference = {
  [prior + "-candidate.json"]: "f7d65e43541b550c6150e4c7043a194c090888ebdce79be19d009f91f5f1a352",
  [prior + "-evaluator.json"]: "7caafc7265f76c7d9142c6f8665a54594a0a4e5e566c569184751913505c00a8",
  [prior + ".json"]: "cc02d3bda1ed9945f8e17dbacb10dab2df56f9b62bb9a26fbe4f947b2195cea4",
  [prior + "-handoff.json"]: "c21fe6205f8d06a06ed813e7138df26b7d2d3ad0659e46a73bb3041a159f8258",
  [development]: "79f5a540fc988b02ae412bb784a8b2cfeeea49655d35a9992a448a616b832d97",
  [prior + "-1-fetch.json"]: "e772df3b83cde9d9cf7093c368d85d47a710ddd799777ea278541cd996754c8c",
  [prior + "-1-evidence.json"]: "20381c6d00892e38467ecc5fff0ce28cd5fbabcfd3381191f12ce25f2c13ee03",
  [prior + "-1-review.json"]: "4646ebf2cc8957d361eab47946f073aba48132a74cd8b9053d93e381890b6383",
  [prior + "-1-ranking.json"]: "799bd218e0069f14d7e26242b2cb5ddb7a4c2c8b76b6916ebf350a62983afdf1",
  [inputs]: "2752a80dc182907f74dbc4e3c4d94c2f00223b15b1388ebefb5cbb4f82329523",
  [prior + "-2-ownership.json"]: "8bcc6babf25ff83abf5f52fe33659d03036a6cc87a7e559855c7ee096707c37b",
};

function candidate() {
  assert.deepEqual(hashes(Object.keys(reference)), reference);
  assert.deepEqual(JSON.parse(read(inputs)).dataset, dataset);
  const old = JSON.parse(read(prior + "-candidate.json"));
  const { modules, tool: product } = JSON.parse(read(development)).baseline;
  assert.equal(fingerprint(modules), product);
  const topics = fingerprint({ ...modules, "web/topics": old.files["macos/tools/web/topics.mjs"] });
  assert.equal(topics, "8c44100f70c66304639f732c203f507fe56e7b40ad2f2bc5098c8a5eb0f5a059");

  // Keep the original consumer and contract pins. Only the reviewed 7.1 modules and packaging changed.
  const expected = { ...old.files, ...reference,
    "../../setup.py": "7731a0820d02751b054b99fd871b43729756a5db176072cbd7eec17365102e1c",
    "../../MANIFEST.in": "1433c2c4f8922b38b99577f315f857e7cf67a0148228ca74ca5178c3e64e48b4",
    "server/espa/espa-new.sh": "bc42a9e05e01dcdb8f92dbf659d1cc4d47f7c5ddd2831d05c7ef75046f950f65",
    "server/espa/web-dataset-v2.mjs": "abd3f95e1ae3ac4561e34b11d1283f0e93f955a7e560acc868f282432ff65731",
  };
  for (const [key, digest] of Object.entries(modules)) expected["macos/tools/" + key + ".mjs"] = digest;
  assert.deepEqual(hashes(Object.keys(expected)), expected);
  const files = hashes([...Object.keys(expected), "server/espa/web-release-v2/candidate.mjs",
    "macos/tools/browser-tools.mjs", "macos/tools/workspace.mjs", "macos/agent/workbench.mjs",
    "server/shared/model-protocol.mjs", "../espa/native-host/public-web-search.mjs"]);
  const commit = execFileSync("git", ["rev-parse", "HEAD"], { cwd: root, encoding: "utf8" }).trim();
  const runtime = { node: process.version, platform: process.platform, arch: process.arch, tz: process.env.TZ };
  assert.deepEqual(runtime, old.runtime);
  const config = { ...old.config, dataset: dataset.version,
    manifests: { ...old.config.manifests, acceptanceManifest: dataset.acceptanceManifest } };
  return { commit, product, topics, parsers: old.parsers, runtime, config, files };
}

export const verifyCandidate = () => seal(prefix + "-candidate.json", candidate(), false);
if (import.meta.main) {
  const mode = process.argv.length === 3 && process.argv[2];
  if (mode === "--freeze") console.log(seal(prefix + "-candidate.json", candidate(), true));
  else if (mode === "--check") console.log(verifyCandidate());
  else throw Error("Usage: candidate.mjs --freeze|--check");
}
