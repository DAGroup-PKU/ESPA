// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import { lockWorker, probe } from "./web-replay/guards.mjs";

const attempts = lockWorker();
for (const split of ["development", "acceptance", "acceptance/v2"]) probe(attempts, split);
const { benchmark, paper, fingerprint, sha256 } = await import("./fixtures/web/model.mjs");
const { paper: pdf } = await import("./fixtures/web/pdf.mjs");
const { replayCase } = await import("./web-replay/acceptance-v1.mjs");

const returns = pdf({ lines: [
  [30, 350, 20, "Library returns"],
  [30, 305, 16, "Current policy"],
  [30, 275, 11, "Books are due in 18 days."],
  [30, 250, 11, "Do not count closed days."],
  [30, 190, 16, "Retired pilot"],
  [30, 160, 11, "Books were due in 6 days."],
  [30, 135, 11, "Closing time was noon."],
] });
const shipments = pdf(...[["opal", 47], ["cedar", 32]].map(([name, count]) => ({ lines: [
  [30, 350, 20, "Delivery record"],
  [30, 300, 11, "Order: " + name + "."],
  [30, 260, 11, "Count: " + count + " boxes."],
  [30, 230, 11, "Do not include pallets."],
] })));
const required = (page, ...items) => items.map(text => ({ page, text }));
const current = required(1, "18 days", "Do not count closed days.");
const retired = required(1, "6 days");
const opal = required(1, "Order: opal.", "47 boxes");
const cedar = required(2, "Order: cedar.", "32 boxes", "Do not include pallets.");

// Keep the underlying PDF bytes fixed within each group, including the comparison requests.
const samples = benchmark("review", [
  ["SECTION", returns, "Current policy", current, ["6 days"]],
  ["TITLE-SECTION", returns, "Library returns: current policy", current, ["6 days"]],
  ["BOTH-POLICIES", returns, "Compare current policy and retired pilot", [...current, ...retired]],
  ["BODY-KEY", shipments, "Order: cedar.", cedar, ["47 boxes"]],
  ["BODY-QUESTION", shipments, "How many boxes belong to cedar?", cedar, ["47 boxes"]],
  ["BOTH-ORDERS", shipments, "Compare opal and cedar", [...opal, ...cedar]],
].map(([id, input, query, required, forbidden]) => paper({
  id, event: input === returns ? "loans" : "shipments", ...input, query, required, forbidden,
})));

const cases = [];
for (const sample of samples) {
  const { steps: [step] } = await replayCase(sample);
  cases.push({ id: sample.id, retained: step.reading?.retained, required: step.expected.required,
    blocks: step.reading?.ranges.map(range => range.block), issues: step.issues });
}
const passed = !attempts.length && cases.every(row => !row.issues.length);
console.log(JSON.stringify({ script: sha256(readFileSync(import.meta.filename)), inputs: fingerprint(samples),
  cases, attempts, passed }, null, 2));
if (!passed) process.exitCode = 1;
