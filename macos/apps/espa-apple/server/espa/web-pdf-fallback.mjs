// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import { lockWorker, probe } from "./web-replay/guards.mjs";

const attempts = lockWorker();
for (const split of ["development", "acceptance", "acceptance/v2"]) probe(attempts, split);
const { benchmark, paper, fingerprint, sha256 } = await import("./fixtures/web/model.mjs");
const { paper: pdf } = await import("./fixtures/web/pdf.mjs");
const { replayCase } = await import("./web-replay/acceptance-v1.mjs");
const { auditPdf } = await import("./web-release-7-7/pdf-audit.mjs");

// Both names occur once on each page. A cross-reference does not own the time or the restriction.
const venues = [
  { name: "Elm", time: "08:20", rule: "No walk-ins." },
  { name: "Oak", time: "14:50", rule: "No backpacks." },
];
const samples = [];
for (const style of ["field", "prose"]) {
  for (const order of ["forward", "reverse"]) {
    const pair = order === "forward" ? venues : venues.toReversed();
    const labels = pair.map(v => style === "field" ? "Venue: " + v.name + "." :
      "This timetable applies to " + v.name + ".");
    const document = pdf(...pair.map(({ time, rule }, i) => ({ lines: [
      [35, 340, 19, "Open day"], [35, 300, 11, labels[i]], [35, 260, 11, "Doors open at " + time + "."],
      [35, 220, 11, rule], [35, 180, 11, "For " + pair[1 - i].name + ", see the other notice."],
    ] })));
    function add(kind, query, target) {
      const required = [], forbidden = [];
      for (const [i, { name, time, rule }] of pair.entries()) {
        if (target && name !== target) forbidden.push(time, rule);
        else for (const text of [labels[i], time, rule]) required.push({ text, page: i + 1 });
      }
      const id = [style, order, kind].join("-");
      const row = paper({ id, event: "gallery", ...document, query, required, forbidden });
      if (!query) delete row.steps[0].args.focus;
      samples.push(row);
    }
    for (const { name } of venues) add(name, "Opening time and restrictions for " + name, name);
    if (style === "prose") {
      add("compare", "Compare opening times and restrictions for Elm and Oak");
      add("absent", "Opening time and restrictions for Willow");
      add("unfocused");
    }
  }
}

const rows = benchmark("review", samples);
const results = [];
for (const row of rows) results.push(await replayCase(row));
const diagnostics = auditPdf(rows, results);
const cases = results.map(({ id, steps: [step] }, i) => {
  const { reason, mode, consistent } = diagnostics.find(d => d.id === id);
  return { id, document: rows[i].steps[0].requests[0].sha256, reason, mode, consistent,
    delivered: step.reading.ranges.map(r => r.block), required: step.expected.required,
    retained: step.reading.retained, issues: step.issues };
});
const passed = !attempts.length && cases.every(c => !c.issues.length && c.retained === c.required);
console.log(JSON.stringify({ script: sha256(readFileSync(import.meta.filename)),
  inputs: fingerprint(rows), cases, attempts, passed }, null, 2));
if (!passed) process.exitCode = 1;
