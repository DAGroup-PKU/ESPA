// SPDX-License-Identifier: MIT
import { sha256 } from "../fixtures/web/model.mjs";
import { parsePdf, pdfSelection } from "../../../macos/tools/web/pdf.mjs";

const reasons = new Set(["unfocused", "unmatched", "open_comparison", "ambiguous", "matched", "comparison",
  "all", "reference", "appendix", "figure", "table", "cross_page", "cover"]);
const unknown = reason => ({ reason, mode: "unknown", consistent: null });

// Recompute only after scoring. Anchors and truncation can legitimately change the delivered ranges.
function inspect(step, reading) {
  try {
    const route = step.requests.at(-1);
    const bytes = Buffer.from(route.body, route.encoding);
    if (!reading.verified || sha256(bytes) !== reading.expectedHash ||
        !reading.ranges.every(r => r.verified)) return unknown("unverified");
    if (reading.anchorMatched !== null) return unknown("anchor");
    if (reading.truncated !== false) return unknown("truncated");
    const { blocks } = parsePdf(bytes);
    if (!blocks.length || blocks.length !== reading.blocks) return unknown("unverified");
    const { target, reason } = pdfSelection(blocks, step.args.focus?.trim());
    if (!reasons.has(reason)) return unknown("unverified");
    const mode = reason === "unfocused" ? "unfocused" : !target ? "fallback" :
      target.length === blocks.length ? "whole" : "subset";
    const selected = target ?? [...blocks.keys()];
    const consistent = selected.length === reading.ranges.length && selected.every((index, i) => {
      const r = reading.ranges[i], block = blocks[index];
      return r.block === index && r.page === block.page && r.start === 0 && r.end === [...block.text].length;
    });
    return { reason, mode, consistent };
  } catch {
    return unknown("unverified");
  }
}

export function auditPdf(rows, cases) {
  return cases.flatMap(({ id, steps }, n) => steps.filter(s => s.operation === "web_fetch" &&
    s.reading?.format === "application/pdf" && s.reading.quality === "readable").map(({ index, reading }) => {
    const step = rows[n]?.id === id ? rows[n].steps[index] : undefined;
    return { id, index, ...inspect(step, reading) };
  }));
}
