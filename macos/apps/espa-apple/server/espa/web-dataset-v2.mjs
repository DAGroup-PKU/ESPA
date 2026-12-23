// SPDX-License-Identifier: MIT
import { isDeepStrictEqual as same } from "node:util";
import { fingerprint, sha256 } from "./fixtures/web/model.mjs";
import policy from "./web-replay/policy-v1.json" with { type: "json" };

// The dataset version identifies the complete pair. Unchanged rows keep their own revision and digest.
export const dataset = Object.freeze({
  version: "web-v2",
  developmentManifest: policy.baseline.developmentManifest,
  acceptanceManifest: "892af11ed4bdb736ec249532f193ea69609b47a33397bcfffa978948579753ee",
  parent: policy.dataset,
  previousManifest: policy.baseline.acceptanceManifest,
});

export function verifyAcceptanceInputs(rows, manifest) {
  if (sha256(manifest) !== dataset.acceptanceManifest || rows.length !== policy.acceptance.cases ||
      rows.some(row => row.split !== "acceptance" || !same(row.budget, policy.budget)) ||
      rows.map(row => row.id + " " + fingerprint(row) + "\n").join("") !== manifest) {
    throw Error("Frozen web-v2 acceptance inputs changed");
  }
}
