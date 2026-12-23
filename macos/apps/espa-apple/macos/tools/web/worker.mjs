// SPDX-License-Identifier: MIT
import { providers } from "./providers.mjs";
import { parseDocument } from "./parse-document.mjs";
import { parsePdf } from "./pdf.mjs";
import { preparePool } from "./candidates.mjs";
import { findPassages } from "./passages.mjs";

function calculate(task, data) {
  switch (task) {
    case "provider": return providers[data.provider].parse(data);
    case "document": return data.pdf ? parsePdf(data.body) :
      parseDocument(data.body, data.contentType, data.hash, data.sortLabels, data.readCards, data.preferArticleContent,
        data.modelCard, data.repository);
    case "rank": return preparePool(data);
    case "find": {
      const stages = { rank: 0 }, wall = { rank: 0 };
      const found = findPassages(data.snapshot, data.params, stages, wall);
      return { found, rank: stages.rank, wallRank: wall.rank };
    }
    default: return { reason: "parse_error" };
  }
}

process.once("message", ({ task, data }) => {
  process.send({ event: "started", peakRssKiB: process.resourceUsage().maxRSS });
  let result;
  try { result = calculate(task, data); }
  catch { result = { reason: "parse_error" }; }
  process.send({ event: "done", result, peakRssKiB: process.resourceUsage().maxRSS }, () => process.disconnect());
});
