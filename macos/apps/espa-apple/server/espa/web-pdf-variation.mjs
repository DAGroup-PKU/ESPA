// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { lockWorker, probe } from "./web-replay/guards.mjs";

const attempts = lockWorker();
for (const split of ["development", "acceptance", "acceptance/v2"]) probe(attempts, split);
const { benchmark, paper, fingerprint, sha256 } = await import("./fixtures/web/model.mjs");
const { paper: pdf } = await import("./fixtures/web/pdf.mjs");
const { replayCase } = await import("./web-replay/acceptance-v1.mjs");
const { parsePdf, pdfTarget } = await import("../../macos/tools/web/pdf.mjs");

const sheet = (...lines) => ({ lines: lines.map(([size, text], i) => [30, 350 - i * 36, size, text]) });
const need = (page, ...items) => items.map(text => ({ page, text }));
const samples = [];
function pair(id, input, query, compare, required, other) {
  const base = { event: id.split("-")[0], ...input };
  samples.push(paper({ ...base, id, query, required, forbidden: other.map(o => o.text) }),
    paper({ ...base, id: id + "-BOTH", query: compare, required: [...required, ...other] }));
}

// Keep the transcription and focus fixed. Change only the typography of the two labels.
for (const size of [16, 11]) {
  const input = pdf(sheet([20, "Workshop schedule"], [size, "Approved hours."],
    [11, "The workshop opens at 08:30."], [11, "No Saturday classes."],
    [size, "Withdrawn proposal."], [11, "The workshop opens at 09:45."], [11, "Saturday was optional."]));
  pair("TYPE-" + size, input, "Workshop schedule: current hours", "Compare approved and withdrawn hours",
    need(1, "08:30", "No Saturday classes."), need(1, "09:45"));
}

// Separate sensitivity to field syntax from a preference for the first page.
for (const form of ["field", "sentence"]) {
  for (const order of [1, 2]) {
    const zones = [["violet", "17"], ["amber", "24"]];
    if (order === 2) zones.reverse();
    const input = pdf(...zones.map(([name, value]) => sheet([20, "Climate log"],
      [11, form === "field" ? "Zone: " + name + "." : "The zone is " + name + "."],
      [11, "Target: " + value + " C."], [11, "Not for overnight use."])));
    pair("ZONE-" + form + "-" + order, input, "What temperature is used in the violet zone?",
      "Compare violet and amber", need(order, "17 C", "Not for overnight use."), need(3 - order, "24 C"));
  }
}

// Identical bytes, two ways of naming the same destination.
const rides = pdf(...[["Ridge", "12:10"], ["Grove", "16:50"]].map(([place, time]) =>
  sheet([20, place + " shuttle"], [11, "Departure at " + time + "."], [11, "No weekend service."])));
for (const [key, query] of [["label", "When does the Ridge shuttle depart?"],
  ["reordered", "When does the shuttle to Ridge depart?"]]) {
  const row = paper({ id: "RIDE-" + key, event: "RIDE", ...rides, query,
    required: need(1, "12:10", "No weekend service."), forbidden: ["16:50"] });
  samples.push(row);
}
samples.push(paper({ id: "RIDE-BOTH", event: "RIDE", ...rides, query: "Compare Ridge shuttle and Grove shuttle",
  required: [...need(1, "12:10", "No weekend service."), ...need(2, "16:50")] }));

const rows = benchmark("review", samples);
const cases = [];
for (const row of rows) {
  const { requests: [route], args } = row.steps[0];
  const { blocks } = parsePdf(Buffer.from(route.body, route.encoding));
  const target = pdfTarget(blocks, args.focus);
  const { steps: [step] } = await replayCase(row);
  const delivered = step.reading.ranges.map(r => r.block);
  assert.deepEqual(delivered, target ?? [...blocks.keys()]);
  cases.push({ id: row.id, document: route.sha256, transcription: fingerprint(route.pages),
    decision: !target ? "fallback" : target.length === blocks.length ? "whole" : "subset",
    delivered, retained: step.reading.retained, required: step.expected.required, issues: step.issues });
}
const passed = !attempts.length && cases.every(c => !c.issues.length);
console.log(JSON.stringify({ script: sha256(readFileSync(import.meta.filename)), inputs: fingerprint(rows),
  cases, attempts, passed }, null, 2));
if (!passed) process.exitCode = 1;
