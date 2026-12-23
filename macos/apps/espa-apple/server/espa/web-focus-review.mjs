// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import { lockWorker, probe } from "./web-replay/guards.mjs";

const attempts = lockWorker();
probe(attempts);
probe(attempts, "development");
const { benchmark, fingerprint, paper, read, response, sha256 } = await import("./fixtures/web/model.mjs");
const { paper: pdf } = await import("./fixtures/web/pdf.mjs");
const { replayCase } = await import("./web-replay/acceptance-v1.mjs");
const { createWebSession } = await import("../../macos/tools/web-tools.mjs");

const chart = response({ url: "https://museum.invalid/events", body:
  "<table><tr><th>展室</th><th>预约规则</th></tr><tr><td>水彩室</td><td>仅接待预约团体</td></tr>" +
  "<tr><td>木刻室</td><td>周二免预约</td></tr></table>" });
const samples = benchmark("review", [
  { id: "ROOM", steps: [read(chart, ["展室", "预约规则", "水彩室", "仅接待预约团体"],
    { args: { focus: "水彩室如何预约" }, forbidden: ["周二免预约"] })] },
  paper({ id: "REVISION", event: "curtain", query: "Which fabric is specified in the final design?",
    ...pdf({ lines: [[36, 333, 20, "Theatre curtains"], [36, 275, 16, "Withdrawn proposal"],
      [36, 238, 12, "The curtain uses grey linen."], [36, 165, 16, "Final design"],
      [36, 111, 12, "The curtain uses red velvet."]] }),
    required: [{ page: 1, text: "The curtain uses red velvet." }], forbidden: ["grey linen"] }),
  paper({ id: "ENTITY", event: "trains", query: "What is the length of the coastal line?",
    ...pdf({ lines: [[36, 331, 20, "Coastal line"], [36, 283, 12, "Track length: 972 km."]] },
      { lines: [[36, 331, 20, "Mountain line"], [36, 283, 12, "Track length: 508 km."]] }),
    required: [{ page: 1, text: "Track length: 972 km." }], forbidden: ["508 km"] }),
]);

const reviews = [];
for (const sample of samples) {
  const { steps: [step] } = await replayCase(sample);
  reviews.push({ id: sample.id, retained: step.reading?.retained, required: step.expected.required, issues: step.issues });
}

async function ownership() {
  const address = "https://club.invalid/timetable";
  let transfers = 0;
  function session() {
    return createWebSession({
      resolveHost: async () => [{ address: "93.184.216.34" }],
      async net() {
        transfers++;
        const body = Buffer.from("<p>Thursday rehearsal</p>");
        return { ok: true, status: 200, contentType: "text/html", body, sent: 112, received: body.length };
      },
    });
  }
  const context = (botId, callId) => ({ botId, callId, workspaceId: "synthetic", runId: "scope",
    signal: new AbortController().signal, timezone: "UTC", deadline: Date.now() + 30000,
    budget: { externalRequests: 0 }, allows: () => true });
  const owner = session(), caller = session();
  try {
    const read = await owner.call("web_fetch", { url: address }, context("blue", "read"));
    const { snapshot_id } = read.web.evidence.documents[0];
    const args = { snapshot_id, query: "rehearsal" };
    const checks = [];
    for (const [target, name, expected] of [
      [owner, "ownerSession", "blocked"], [caller, "callerSession", "snapshot_unavailable"],
    ]) {
      const result = await target.call("find_in_page", args, context("red", name));
      const { evidence, metrics, execution } = result.web;
      const disclosed = evidence.sources.length + evidence.documents.length + evidence.passages.length;
      const passed = result.isError && execution.outcome === "failed" && execution.matches === "unknown" &&
        execution.coverage === "none" && execution.reasons.length === 1 && execution.reasons[0] === expected &&
        !disclosed && !metrics.traffic.length && !result.text.includes("Thursday");
      checks.push({ name, expected, actual: execution.reasons, disclosed, requests: metrics.traffic.length, passed });
    }
    return { transfers, checks };
  } finally {
    owner.close();
    caller.close();
  }
}

const scope = await ownership();
const passed = !attempts.length && reviews.every(r => !r.issues.length) &&
  scope.transfers === 1 && scope.checks.every(c => c.passed);
console.log(JSON.stringify({ scope, samples: fingerprint(samples), script: sha256(readFileSync(import.meta.filename)),
  reviews, attempts, passed }, null, 2));
if (!passed) process.exitCode = 1;
