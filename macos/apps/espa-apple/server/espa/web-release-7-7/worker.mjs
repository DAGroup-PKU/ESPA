// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import { lockAcceptanceWorker, probe } from "../web-replay/guards.mjs";

const attempts = lockAcceptanceWorker();
probe(attempts, "development");
const { sha256 } = await import("../fixtures/web/model.mjs");
const { dataset, verifyAcceptanceInputs } = await import("../web-dataset-v2.mjs");
const { prefix, runtimeDigest, topicsDigest } = await import("./spec.mjs");
const evaluator = readFileSync(prefix + "-evaluator.json");
const regression = readFileSync(prefix + "-regressions.json");
const checked = JSON.parse(regression);
if (process.argv.length !== 4 || sha256(evaluator) !== process.argv[2] || sha256(regression) !== process.argv[3] ||
    checked.evaluator !== process.argv[2] || checked.candidate !== JSON.parse(evaluator).candidate ||
    checked.development.passed !== true || checked.topics.passed !== true ||
    checked.development.manifest !== dataset.developmentManifest ||
    checked.development.digest !== runtimeDigest || checked.topics.digest !== topicsDigest) {
  throw Error("Missing verified regressions");
}

// Never select individual rows. The frozen v1 scorer sees the same bound handles and real caller identities.
const { replayCase } = await import("../web-replay/acceptance-v1.mjs");
const { summarize } = await import("../web-replay/acceptance-score.mjs");
const { default: rows } = await import("../fixtures/web/acceptance/v2/index.mjs");
const manifest = readFileSync("server/espa/fixtures/web/acceptance/v2/manifest.sha256", "utf8");
verifyAcceptanceInputs(rows, manifest);
const cases = [];
for (const row of rows) cases.push(await replayCase(row));
const summary = summarize(cases);
const { auditPdf } = await import("./pdf-audit.mjs");
const pdf = auditPdf(rows, cases);
if (attempts.length) {
  summary.issues.push("offline_boundary");
  summary.passed = false;
}
process.stdout.write(JSON.stringify({ dataset: dataset.version, manifest: sha256(manifest),
  summary, cases, boundaryAttempts: attempts, pdf }) + "\n");
