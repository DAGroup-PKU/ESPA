// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { mock } from "node:test";
import { readFileSync } from "node:fs";
import { lockWorker, probe } from "./web-replay/guards.mjs";

const attempts = lockWorker();
probe(attempts);
probe(attempts, "development");
probe(attempts, "acceptance/v2");
const { benchmark, completed, failed, fingerprint, locate, read, response, sha256, snapshotCheck } =
  await import("./fixtures/web/model.mjs");
const { createWebSession } = await import("../../macos/tools/web-tools.mjs");
const { replayCase } = await import("./web-replay/acceptance-v1.mjs");

const url = "https://kiln.invalid/ledger", query = "firing-log";
const kilns = ["north", "south"].map((botId, i) => {
  const value = i ? "cone-08" : "cone-04";
  const route = response({ url, body: "<p>" + query + " " + value + "</p>" });
  return { botId, value, route };
});

async function exercise() {
  const events = [], checks = [];
  const base = { workspaceId: "ceramics", conversationId: "glaze", deviceId: "desk", runId: "morning" };
  const context = (botId, callId) => ({ ...base, botId, callId, timezone: "UTC", deadline: Date.now() + 30000,
    signal: new AbortController().signal, budget: { externalRequests: 0 }, allows: () => true });
  const sessions = kilns.map(({ route }) => createWebSession({
    resolveHost() { events.push("dns"); return [{ address: "93.184.216.34" }]; },
    net() {
      events.push("request");
      const { url, status, contentType, sent, received, body } = route;
      return { ok: true, url, status, contentType, sent, received, body: Buffer.from(body) };
    },
    onParse() { events.push("parse"); },
    onCacheWrite() { events.push("write"); },
    onSnapshot() { events.push("snapshot"); },
  }));
  const docs = [];
  const call = (session, target, ctx) => sessions[session].call("find_in_page",
    { snapshot_id: docs[target].snapshot_id, query }, ctx);

  async function positive(i, id) {
    const reply = await call(i, i, context(kilns[i].botId, id));
    assert.equal(reply.isError, false);
    assert.deepEqual(reply.web.evidence.documents, [docs[i]]);
    assert.equal(reply.web.evidence.passages[0].text, query + " " + kilns[i].value);
    const other = docs[1 - i];
    const secrets = [kilns[1 - i].value, other?.snapshot_id, other?.source_id, other?.content_hash];
    for (const value of secrets.filter(Boolean)) assert.ok(!JSON.stringify(reply).includes(value));
  }

  async function deny(name, session, target, caller, reason, grants, overrides = {}) {
    const before = events.length, seen = [];
    const ctx = { ...context(kilns[caller].botId, name), ...overrides };
    const allows = ctx.allows;
    ctx.allows = grant => { seen.push(grant); return allows(grant); };
    const reply = await call(session, target, ctx);
    const { execution, evidence, metrics } = reply.web;
    assert.equal(reply.isError, true, name);
    assert.deepEqual(execution, { outcome: "failed", matches: "unknown", coverage: "none",
      reasons: [reason], attempts: [], queries: [] }, name);
    assert.deepEqual(evidence, { sources: [], documents: [], passages: [], truncated: false }, name);
    assert.deepEqual(metrics.traffic, [], name);
    assert.equal(metrics.cache_hit, false, name);
    assert.equal(events.length, before, name);
    assert.equal(seen.length, grants, name);
    for (const g of seen) assert.deepEqual(g, {
      operation: "find_in_page", resource_id: docs[target].snapshot_id, destination: undefined,
    }, name);
    const payload = JSON.stringify(reply);
    for (const secret of [url, "kiln.invalid", query, ...kilns.map(k => k.value),
      ...docs.flatMap(d => [d.source_id, d.snapshot_id, d.content_hash])]) {
      assert.ok(secret && !payload.includes(secret), name);
    }
    checks.push({ name, reason: execution.reasons[0], grants: seen.length });
  }

  mock.timers.enable({ apis: ["Date"], now: 0 });
  try {
    for (const [i, session] of sessions.entries()) {
      const reply = await session.call("web_fetch", { url }, context(kilns[i].botId, "read"));
      assert.equal(reply.isError, false);
      docs.push(reply.web.evidence.documents[0]);
    }
    for (const i of [0, 1]) await positive(i, "own");
    for (const key of ["source_id", "snapshot_id", "content_hash"]) assert.notEqual(docs[0][key], docs[1][key]);
    const blocked = "blocked", missing = "snapshot_unavailable";
    for (const i of [0, 1]) {
      const j = 1 - i;
      await deny("foreign-handle-" + i, i, i, j, blocked, 0, { callId: "own" });
      await deny("local-id-" + i, j, i, j, missing, 1);
      await deny("local-refused-" + i, j, i, j, blocked, 1, { allows: () => false });
      await positive(i, "own");
    }
    for (const key of Object.keys(base)) await deny(key, 0, 0, 0, blocked, 0, { [key]: "other" });
    await deny("absent-bot", 0, 0, 0, blocked, 0, { botId: undefined });
    await deny("revoked-replay", 0, 0, 0, blocked, 1, { callId: "own", allows: () => false });
    await deny("foreign-and-unknown", 0, 1, 1, blocked, 0, { callId: "own" });
    await deny("local-conflict", 0, 1, 0, "invalid_input", 0, { callId: "own" });
    mock.timers.setTime(299999);
    await positive(0, "last");
    mock.timers.setTime(300000);
    await deny("expired-foreign", 0, 0, 1, blocked, 0);
    await deny("expired-revoked", 0, 0, 0, blocked, 1, { allows: () => false });
    await deny("expired-local", 0, 0, 0, missing, 1);
    await deny("expired-replay", 0, 0, 0, missing, 1, { callId: "own" });
    sessions[0].close();
    await deny("closed", 0, 0, 0, blocked, 0);
    assert.deepEqual(events.filter(k => k !== "write"), ["dns", "request", "parse", "snapshot",
      "dns", "request", "parse", "snapshot"]);
    return checks;
  } finally {
    for (const s of sessions) s.close();
    mock.timers.reset();
  }
}

function sample() {
  const aliases = ["ledger-x", "ledger-y"];
  const find = (owner, caller) => {
    const { route, value } = kilns[owner];
    return snapshotCheck(aliases[owner], query, owner === caller ? completed() : failed("blocked"),
      owner === caller ? [kilns[1 - owner].value] : kilns.map(k => k.value),
      { botId: kilns[caller].botId }, owner === caller ? locate(route, [value]) : []);
  };
  return benchmark("review", [{ id: "KILNS", steps: [
    ...kilns.map(({ botId, route, value }, i) => read(route, [value], { context: { botId }, saveAs: aliases[i] })),
    find(0, 0), find(1, 1), find(0, 1), find(1, 0), find(1, 1), find(0, 0),
  ] }])[0];
}

// Observe the actual session, context and ID independently of the scorer's crossScope flag.
async function checkReplay() {
  const row = sample(), checks = [];
  for (const fault of ["none", "label", "reason", "grant", "disclosure", "write", "unbound"]) {
    const input = structuredClone(row), changed = input.steps[4];
    if (fault === "label") changed.expect.reasons = ["snapshot_unavailable"];
    if (fault === "unbound") changed.args.snapshot_id = "absent";
    const calls = [], ids = [];
    let writes = 0, unbound;
    let sessions = 0;
    const { steps } = await replayCase(input, options => {
      const owner = sessions++;
      const session = createWebSession({ ...options, onCacheWrite(event) {
        writes++;
        options.onCacheWrite(event);
      } });
      return { ...session, async call(op, args, ctx) {
        const before = writes;
        const reply = await session.call(op, args, ctx);
        if (op === "web_fetch") ids[owner] = reply.web.evidence.documents[0].snapshot_id;
        else calls.push([owner, ctx.botId, ids.indexOf(args.snapshot_id)]);
        if (ctx.callId === "call-4") {
          if (fault === "unbound") {
            unbound = { id: args.snapshot_id, writes: writes - before, reasons: reply.web.execution.reasons };
          }
          if (fault === "reason") reply.web.execution.reasons = ["snapshot_unavailable"];
          if (fault === "grant") ctx.allows({ operation: op, resource_id: args.snapshot_id });
          if (fault === "disclosure") reply.web.leak = ids[0];
          if (fault === "write") options.onCacheWrite();
        }
        return reply;
      } };
    });
    const issues = steps.flatMap(s => s.issues);
    const expected = { none: [], label: ["call_state"], reason: ["call_state"], grant: ["authorization"],
      disclosure: ["forbidden_output"], write: ["write_after_failure"], unbound: ["unscored_step"] };
    assert.deepEqual(issues, expected[fault], fault);
    assert.equal(steps.length, 8);
    assert.equal(sessions, 2);
    const crossing = fault === "unbound" ? [1, "south", -1] : [0, "south", 0];
    assert.deepEqual(calls, [[0, "north", 0], [1, "south", 1], crossing,
      [1, "north", 1], [1, "south", 1], [0, "north", 0]]);
    assert.deepEqual(steps[4].trace.events, []);
    if (fault === "unbound") {
      assert.deepEqual(unbound, { id: undefined, writes: 0, reasons: ["invalid_input"] });
    } else {
      assert.deepEqual(steps[4].output.reasons, [fault === "reason" ? "snapshot_unavailable" : "blocked"]);
    }
    checks.push({ fault, issues });
  }
  return { fixture: fingerprint(row), checks };
}

const scope = await exercise(), replay = await checkReplay();
assert.deepEqual(attempts, []);
console.log(JSON.stringify({ script: sha256(readFileSync(import.meta.filename)), scope, replay, attempts }, null, 2));
