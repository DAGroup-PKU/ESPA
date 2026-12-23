// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { fileURLToPath } from "node:url";
import { dataset, verifyAcceptanceInputs } from "./web-dataset-v2.mjs";
import { completed, decoded, defaultClock, failed, fingerprint, locate, response, seed, sha256 } from "./fixtures/web/model.mjs";
import policy from "./web-replay/policy-v1.json" with { type: "json" };

const allowed = process.permission?.has;
const readable = file => allowed("fs.read", fileURLToPath(new URL(file, import.meta.url)));
if (process.argv.length !== 3 || process.argv[2] !== "--audit-inputs" || !allowed ||
    allowed("child") || allowed("fs.write") || allowed("fs.read", homedir()) ||
    readable("../../macos/tools/web-tools.mjs") || readable("./web-replay/acceptance-v1.mjs")) {
  throw Error("Use the read-only Phase 7.2 data audit command");
}

assert.equal(sha256(readFileSync(new URL("./web-replay/policy-v1.json", import.meta.url))),
  "cbde08416edee200aec6c769fd360961c7b2d18cb231b670764af8aa0fab3506");
const { default: development } = await import("./fixtures/web/development/index.mjs");
const { default: previous } = await import("./fixtures/web/acceptance/index.mjs");
const { default: current } = await import("./fixtures/web/acceptance/v2/index.mjs");
const load = split => readFileSync(new URL("./fixtures/web/" + split + "/manifest.sha256", import.meta.url), "utf8");
const digest = rows => sha256(rows.map(r => r.id + " " + fingerprint(r) + "\n").join(""));
const manifest = load("acceptance/v2");
assert.equal(digest(development), dataset.developmentManifest);
assert.equal(sha256(load("development")), dataset.developmentManifest);
assert.equal(digest(previous), dataset.previousManifest);
assert.equal(sha256(load("acceptance")), dataset.previousManifest);
verifyAcceptanceInputs(current, manifest);
assert.deepEqual(current.map(r => r.id), previous.map(r => r.id));
const changes = current.filter((row, i) => fingerprint(row) !== fingerprint(previous[i]));
assert.deepEqual(changes.map(r => r.id), ["ISO09"]);
const [replacement] = changes;
const original = previous.find(r => r.id === replacement.id);

// Only the replacement can introduce overlap. Compare even with the retired sample.
function checkIsolation(row, others) {
  const content = route => (route.pages ? route.pages.flat().join(" ") : decoded(route)
    .replace(/<head>.*?<\/head>/gs, "").replace(/<[^>]+>/g, ""))
    .normalize("NFKC").replace(/\[[a-f0-9]{12}\]/g, "").replace(/\s+/g, "").toLowerCase();
  const documents = row.steps.flatMap(s => s.requests);
  const query = row.steps.at(-1).args.query;
  for (const other of others) {
    assert.ok(other.event !== row.event && other.topic !== row.topic);
    for (const step of other.steps) {
      assert.ok(![step.args.query, step.args.focus, ...(step.args.queries ?? [])].includes(query));
    }
    const prior = [...(other.candidates ?? []).map(p => p.document),
      ...other.steps.filter(s => s.operation !== "web_search").flatMap(s => s.requests)];
    for (const a of documents) for (const b of prior) {
      assert.ok(a.url.split("#")[0] !== b.url.split("#")[0]);
      assert.ok(a.sha256 !== b.sha256 && content(a) !== content(b));
    }
  }
}

function checkOwnership(row) {
  assert.ok(row.version === dataset.version && row.seed === seed && row.clock === defaultClock &&
    row.timezone === "Asia/Shanghai" && row.topic && row.event && !row.independentSteps && !row.candidates);
  assert.deepEqual(row.steps.map(s => s.operation), ["web_fetch", "web_fetch", "find_in_page",
    "find_in_page", "find_in_page"]);
  const [first, second, a, b, cross] = row.steps;
  const captures = [first, second], local = [a, b];
  const query = cross.args.query;
  assert.ok(query?.trim() && first.args.url === second.args.url && new URL(first.args.url).hostname.endsWith(".invalid"));
  for (const s of row.steps) {
    assert.ok(s.context.botId?.trim());
    assert.deepEqual(s.context, { botId: s.context.botId, allows: true });
  }
  assert.notEqual(first.context.botId, second.context.botId);
  assert.notEqual(first.saveAs, second.saveAs);
  const facts = captures.map(s => s.expect.required[0].text);
  assert.notEqual(facts[0], facts[1]);
  for (const [i, capture] of captures.entries()) {
    const [r] = capture.requests;
    assert.ok(capture.saveAs && capture.requests.length === 1 && r.url === capture.args.url &&
      r.method === "GET" && r.status === 200 && sha256(Buffer.from(r.body, r.encoding)) === r.sha256 &&
      /^<p>[^<]+<\/p>$/.test(decoded(r)) && decoded(r).includes(query) && !decoded(r).includes(facts[1 - i]));
    assert.deepEqual(capture.dns.map(d => d.host), [new URL(r.url).hostname]);
    const self = local.find(s => s.args.snapshot_id === capture.saveAs);
    assert.equal(self.context.botId, capture.context.botId);
    for (const s of [capture, self]) {
      const { required, forbidden, ...state } = s.expect;
      assert.deepEqual(state, completed());
      assert.deepEqual(required, locate(r, [facts[i]]));
      assert.ok(facts[i].trim() && forbidden.includes(facts[1 - i]));
    }
  }
  for (const s of [...local, cross]) {
    assert.equal(s.args.query, query);
    assert.deepEqual([s.dns, s.requests], [[], []]);
  }
  const parent = captures.find(s => s.saveAs === cross.args.snapshot_id);
  assert.ok(parent && captures.some(s => s !== parent && s.context.botId === cross.context.botId));
  const { forbidden, ...state } = cross.expect;
  assert.deepEqual(state, { ...failed("blocked"), required: [] });
  assert.ok(facts.every(f => forbidden.includes(f)));
}

const counts = rows => {
  const steps = rows.flatMap(r => r.steps);
  return { cases: rows.length, steps: steps.length, requests: steps.flatMap(s => s.requests).length,
    dns: steps.flatMap(s => s.dns).length, evidence: steps.flatMap(s => s.expect.required).length,
    ...Object.fromEntries(Object.keys(policy.development.operations).map(op =>
      [op, steps.filter(s => s.operation === op).length])) };
};
checkOwnership(replacement);
checkIsolation(replacement, [...development, ...previous]);
assert.deepEqual(counts(current), counts(previous));
assert.deepEqual(counts([replacement]), counts([original]));
for (const key of ["cases", "steps", "requests", "evidence"]) assert.equal(counts(current)[key], policy.acceptance[key]);

const faults = {
  label: s => { s[4].expect.reasons = ["snapshot_unavailable"]; },
  identity: s => { s[4].context = s.find(p => p.saveAs === s[4].args.snapshot_id).context; },
  unbound: s => { s[4].args.snapshot_id = "absent"; },
  grant: s => { s[4].context.allows = false; },
  location: s => { s[2].expect.required[0].start++; },
  bytes: s => { s[0].requests[0].body += "x"; },
};
for (const change of Object.values(faults)) {
  const copy = structuredClone(replacement);
  change(copy.steps);
  assert.throws(() => checkOwnership(copy), { code: "ERR_ASSERTION" });
  assert.throws(() => verifyAcceptanceInputs(current.map(r => r === replacement ? copy : r), manifest), /Frozen/);
}
const overlaps = {
  event: { event: replacement.event },
  query: { steps: [replacement.steps.at(-1)] },
  url: { url: replacement.steps[0].args.url + "#anchor" },
  content: { body: replacement.steps[0].requests[0].body.replaceAll("p>", "div>") },
};
for (const patch of Object.values(overlaps)) {
  const route = response({ url: patch.url ?? "https://unrelated.invalid/", body: patch.body ?? "<p>unrelated</p>" });
  const other = { steps: [{ args: {}, operation: "web_fetch", requests: [route] }], ...patch };
  assert.throws(() => checkIsolation(replacement, [other]), { code: "ERR_ASSERTION" });
}
assert.throws(() => verifyAcceptanceInputs(previous, load("acceptance")), /Frozen/);
assert.throws(() => verifyAcceptanceInputs(development, manifest), /Frozen/);
assert.throws(() => verifyAcceptanceInputs(current.slice(1), manifest), /Frozen/);
assert.throws(() => verifyAcceptanceInputs(current.toReversed(), manifest), /Frozen/);
console.log(JSON.stringify({ dataset, change: { id: replacement.id, before: fingerprint(original),
  after: fingerprint(replacement), counts: counts([replacement]) }, unchanged: current.length - changes.length,
  development: counts(development), acceptance: counts(current), rejected: Object.keys(faults),
  overlaps: Object.keys(overlaps), audit: sha256(readFileSync(import.meta.filename)) }, null, 2));
