// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { lockWorker, probe } from "./web-replay/guards.mjs";

const attempts = lockWorker();
for (const split of ["development", "acceptance", "acceptance/v2"]) probe(attempts, split);
const { benchmark, paper, fingerprint, sha256 } = await import("./fixtures/web/model.mjs");
const { paper: pdf } = await import("./fixtures/web/pdf.mjs");
const { replayCase } = await import("./web-replay/acceptance-v1.mjs");
const { parsePdf, pdfSelection } = await import("../../macos/tools/web/pdf.mjs");

const sheet = lines => ({ lines: lines.map(([size, text], i) => [30, 360 - i * 33, size, text]) });
const need = (page, ...items) => items.map(text => ({ page, text }));
const samples = [], expected = new Map();
function add(id, input, query, required, forbidden, reason, target) {
  const row = paper({ id, event: id.split("-")[0], ...input, query, required, forbidden });
  if (!query) delete row.steps[0].args.focus;
  samples.push(row);
  expected.set(id, { reason, target });
}

// Vary five factors independently. Each assertion addresses the original page and line numbers.
for (const variant of ["field", "sentence"]) {
  for (const size of [11, 16]) {
    for (const reversed of [false, true]) {
      for (const page of [1, 2, 3]) {
        const names = ["Wool", "Silk"];
        names.splice(page - 1, 0, "Linen");
        const input = pdf(...names.map(name => {
          const field = variant === "field" ? "Fabric: " + name + "." : "The fabric is " + name + ".";
          const time = { Linen: 18, Silk: 13, Wool: 27 }[name];
          const active = [[size, "Adopted procedure."], [11, "Dry for " + time + " hours."], [11, "Do not iron."]];
          const inactive = [[size, "Rejected procedure."], [11, "Dry for 36 hours."], [11, "Previously a trial."]];
          return sheet([[21, "Laundry chart"], [11, field], ...reversed ? inactive : active,
            ...reversed ? active : inactive]);
        }));
        const start = (page - 1) * 8, at = start + (reversed ? 5 : 2);
        const id = ["DRY", variant, size, reversed ? "old" : "new", page].join("-");
        for (const [form, focus] of [["direct", "Linen: current drying time"], ["question", "How long is linen dried under the approved rules?"]]) {
          add(id + "-" + form, input, focus, need(page, "18 hours", "Do not iron."),
            ["36 hours", "13 hours", "27 hours"], "matched", [start, start + 1, at, at + 1, at + 2]);
        }
      }
    }
  }
}

const tours = pdf(...["Jasper", "Jet", "Jasper"].map((name, i) => sheet([[20, name + " tour"],
  [11, "Stop " + (i + 1) + "."], [11, "No refunds."]])));
const both = [...need(1, "Stop 1."), ...need(3, "Stop 3.")];
const all = [...both, ...need(2, "Stop 2.")];
const firstAndLast = [0, 1, 2, 6, 7, 8];
add("TOUR-frame", tours, "Stops for Jasper", both, ["Stop 2."], "matched", firstAndLast);
add("TOUR-order", tours, "Tour of Jasper", both, ["Stop 2."], "matched", firstAndLast);
add("TOUR-both", tours, "Compare Jet tour and Jasper tour", all, [], "comparison", [...Array(9).keys()]);
add("TOUR-unknown", tours, "Tour of Coral", all, [], "unmatched");
add("TOUR-none", tours, undefined, all, [], "unfocused");
add("TOUR-open", tours, "Compare Jasper tour with the others", all, [], "open_comparison", [...Array(9).keys()]);
const tie = pdf(...["Drum", "Horn"].map((name, i) => sheet([[20, name], [15, "Booking"],
  [11, "Desk " + (i + 1) + "."], [11, "No refunds."], [11, "Closed at noon."]])));
add("TIE-section", tie, "Booking", [...need(1, "Desk 1."), ...need(2, "Desk 2.")],
  [], "ambiguous", [...Array(10).keys()]);

const rows = benchmark("review", samples);
const cases = [];
for (const row of rows) {
  const { requests: [route], args } = row.steps[0];
  const { blocks } = parsePdf(Buffer.from(route.body, route.encoding));
  const { target, reason, candidates, exclusions } = pdfSelection(blocks, args.focus);
  const { steps: [step] } = await replayCase(row);
  assert.deepEqual({ reason, target }, expected.get(row.id), row.id);
  assert.deepEqual(step.reading.ranges.map(r => r.block), target ?? [...blocks.keys()], row.id);
  const mode = !args.focus ? "unfocused" : !target ? "fallback" : target.length === blocks.length ? "whole" : "subset";
  cases.push({ id: row.id, document: route.sha256, mode, reason, candidates, exclusions, target,
    retained: step.reading.retained, required: step.expected.required, issues: step.issues });
}
const passed = !attempts.length && cases.every(c => !c.issues.length && c.retained === c.required);
console.log(JSON.stringify({ script: sha256(readFileSync(import.meta.filename)),
  inputs: fingerprint([rows, [...expected]]), cases, attempts, passed }, null, 2));
if (!passed) process.exitCode = 1;
