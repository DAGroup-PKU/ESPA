// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { fork } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { once } from "node:events";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";
import { isDeepStrictEqual } from "node:util";
import { botProfileStore } from "../../macos/agent/bots.mjs";
import { createChat } from "../../macos/agent/chat.mjs";
import { sessionStore } from "../../macos/agent/harness.mjs";
import { createToolReceiptStore } from "../../macos/agent/tool-receipts.mjs";
import { basicResult } from "../../macos/tools/basic.mjs";
import { startEngine } from "./fixtures/workbench-opencode-engine.mjs";
import { recoveryFollowup, regrantedCalculatorCallId, regrantedCalculatorPrompt, revokedCalculatorCallId, startModel } from "./fixtures/workbench-opencode-model.mjs";
import { createServer as createMacServer } from "./server.mjs";

const tool = "task_calculator";
const model = { providerID: "lumi", id: "fixture" };
const args = { operation: "add", a: 20, b: 22 };
const alternateArgs = { operation: "add", a: 21, b: 21 };
const calculatorPermissions = [{ action: "*", resource: "*", effect: "deny" }, { action: tool, resource: "*", effect: "allow" }];

async function calculatorHost(t, sessions, { dispatch, replayFile, register } = {}) {
  const token = randomUUID();
  const hookToken = randomUUID();
  const server = createServer(async (req, res) => {
    const hook = req.url === "/before" && register;
    if (req.method !== "POST" || (!hook && req.url !== "/calculator") ||
        req.headers.authorization !== "Bearer " + (hook ? hookToken : token))
      return res.writeHead(403).end();
    try {
      let raw = "";
      for await (const part of req) raw += part;
      const body = JSON.parse(raw);
      if (hook) {
        const grant = register(body);
        if (!grant) return res.writeHead(403).end();
        return res.writeHead(200, { "Content-Type": "application/json" }).end(JSON.stringify(grant));
      }
      const { transport, request } = body;
      if (request.method !== "tools/call") return res.writeHead(400).end();
      const call = { transport, request, id: request.id, tool: request.params.name,
        args: request.params.arguments, _meta: request.params._meta };
      const task = sessions.get(call._meta?.["ai.opencode/sessionID"]);
      if (!task || call.tool !== "calculator") return res.writeHead(403).end();
      if (!register) assert.deepEqual(call.args, args);
      task.callbacks.push(call);
      task.entered.resolve();
      if (dispatch) {
        const value = await dispatch(task, call, res);
        if (!res.destroyed) res.end(value);
        return;
      }
      await task.release.promise;
      // The marker lets the next model request distinguish two otherwise identical tool results.
      res.end(basicResult(call.tool, call.args) + " [" + task.runId + "]");
    } catch (error) { res.writeHead(400).end(error.message); }
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => { server.closeAllConnections(); return new Promise(resolve => server.close(resolve)); });
  const url = "http://127.0.0.1:" + server.address().port + "/calculator";
  const script = fileURLToPath(new URL("./fixtures/workbench-calculator.mjs", import.meta.url));
  const command = [process.execPath, script, url, token];
  if (replayFile) command.push(replayFile);
  return { mcp: { task: { type: "local", command, codemode: false, enabled: true } },
    callHook: { url: new URL("/before", url).href, token: hookToken },
    redeliver: ({ transport, request }, signal) => fetch(url, { method: "POST", signal,
      headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" }, body: JSON.stringify({ transport, request }) }) };
}

async function createCalculatorSession(location, harness) {
  await mkdir(location, { recursive: true });
  const session = await harness.api("POST", "/api/session", { location: { directory: location }, permissions: calculatorPermissions });
  const sessionId = session.data.id;
  await harness.api("POST", "/api/session/" + sessionId + "/model", { model });
  return sessionId;
}

async function newTask(location, harness, sessions, owner, { allowToolFailure = false, bindHost } = {}) {
  const sessionId = await createCalculatorSession(location, harness);
  const task = { runId: "mac_" + randomUUID(), sessionId, callbacks: [], calls: [], successes: [], failures: [], answer: "",
    entered: Promise.withResolvers(), release: Promise.withResolvers(), firstSuccess: Promise.withResolvers() };
  await bindHost?.(task);
  sessions.set(sessionId, task);
  const end = Promise.withResolvers();
  const observe = ({ type, data }) => {
    if (type === "session.tool.called") task.calls.push(data);
    if (type === "session.tool.success") { task.successes.push(data); task.firstSuccess.resolve(data); }
    if (type === "session.tool.failed" && allowToolFailure) { task.failures.push(data); return; }
    if (type === "session.text.delta") task.answer += data.delta;
    if (type === "session.execution.succeeded") end.resolve();
    if (["session.error", "session.tool.failed", "session.execution.failed", "session.execution.interrupted"].includes(type))
      end.reject(new Error(owner + " " + type + " " + JSON.stringify(data)));
  };
  const channel = "session:" + sessionId;
  harness.on(channel, observe);
  task.done = Promise.all([harness.api("POST", "/api/session/" + sessionId + "/prompt", { text: "PROBE_TASK_" + owner }),
    end.promise]).finally(() => { harness.off(channel, observe); sessions.delete(sessionId); });
  return task;
}

async function waitForCallback(task, signal) {
  await Promise.race([task.entered.promise, task.done.then(() => { throw new Error("Task ended before its callback"); }),
    once(signal, "abort").then(() => { throw signal.reason; })]);
}

async function ordinaryChat(directory, harness, signal) {
  const file = join(directory, "sessions.json");
  const chat = createChat({ harness, store: sessionStore(file), workspaceRoot: join(directory, "chat") });
  const turn = { requestId: randomUUID(), conversationId: randomUUID(), workspaceId: "probe",
    modelId: "lumi-managed:dapa/fixture", publicWebSearchEnabled: false, approvalMode: "ask",
    messages: [{ role: "user", content: "PROBE_CHAT" }] };
  const token = randomUUID();
  const server = createMacServer({ token, internalToken: randomUUID(), chat, profiles: botProfileStore(join(directory, "profiles")),
    roster: () => ({ workspaceId: turn.workspaceId, bots: [] }) });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  try {
    const url = "http://127.0.0.1:" + server.address().port + "/__dapa/native/v1/runs";
    const headers = { Authorization: "Bearer " + token, "Content-Type": "application/json" };
    const admitted = await fetch(url, { method: "POST", headers, body: JSON.stringify(turn), signal });
    assert.equal(admitted.status, 201);
    const { runId, conversationId } = await admitted.json();
    assert.equal(conversationId, turn.conversationId);
    const events = await fetch(url + "/" + runId + "/events", { headers, signal });
    assert.equal(events.status, 200);
    const frames = (await events.text()).trim().split("\n").filter(Boolean).map(line => JSON.parse(line));
    assert.equal(frames.at(-1)?.type, "done", JSON.stringify(frames));
    assert.equal(frames.filter(frame => frame.type === "delta").map(frame => frame.text).join(""), "CHAT:READY");
    assert.ok(!frames.some(frame => ["tool", "toolReceipt", "localAction"].includes(frame.type)));
    const sessions = Object.values(JSON.parse(await readFile(file, "utf8")));
    assert.equal(sessions.length, 1);
    return { runId, sessionId: sessions[0].sessionID };
  } finally {
    server.close();
    server.closeAllConnections();
    await server.resourcesClosed;
  }
}

async function probe(t, sharedDirectory) {
  const directory = await mkdtemp(join(tmpdir(), "espa-workbench-opencode-"));
  const sessions = new Map();
  const tasks = [];
  const timeout = AbortSignal.timeout(35_000);
  const binary = join(homedir(), "Library/Application Support/ESPA2-Dev/Host/engine/espa-agent");
  try {
    const { url, requests } = await startModel(t);
    const { mcp } = await calculatorHost(t, sessions);
    const harness = await startEngine(t, { directory, binary, modelURL: url, mcp });
    for (const owner of ["A", "B"]) {
      const location = join(directory, sharedDirectory ? "work" : "work-" + owner);
      const task = await newTask(location, harness, sessions, owner);
      tasks.push(task);
      await waitForCallback(task, timeout);
    }
    const [a, b] = tasks;
    const chatRun = await ordinaryChat(directory, harness, timeout);
    assert.equal(new Set([a.sessionId, b.sessionId, chatRun.sessionId]).size, 3);
    assert.equal(sessions.size, 2);
    b.release.resolve();
    await b.done;
    assert.equal(sessions.size, 1);
    a.release.resolve();
    await a.done;

    const turns = requests.filter(req => req.kind === "turn");
    assert.equal(turns.length, 5, JSON.stringify(requests));
    assert.equal(a.callbacks[0].transport === b.callbacks[0].transport, sharedDirectory);
    for (const [index, owner] of ["A", "B"].entries()) {
      const task = tasks[index];
      const rounds = turns.filter(req => req.owner === owner);
      assert.equal(rounds.length, 2);
      for (const req of rounds) {
        assert.equal(req.model, "dapa/fixture");
        assert.deepEqual(req.tools, [tool]);
      }
      assert.deepEqual(rounds[0].toolResults, []);
      assert.deepEqual(rounds[1].toolResults, [{ id: "call-task-" + owner, content: "42 [" + task.runId + "]" }]);
      assert.equal(task.answer, owner + ":42");
      assert.equal(task.callbacks.length, 1);
      assert.equal(task.calls.length, 1);
      const [called] = task.calls;
      assert.deepEqual(called.input, args);
      assert.equal(called.sessionID, task.sessionId);
      assert.equal(called.id, rounds[1].toolResults[0].id);
      assert.deepEqual(task.successes.map(event => event.id), [called.id]);
      const [callback] = task.callbacks;
      assert.equal(callback._meta["ai.opencode/sessionID"], task.sessionId);
      t.diagnostic(JSON.stringify({ owner, runId: task.runId, sessionId: task.sessionId, tools: rounds[0].tools,
        modelCallId: rounds[1].toolResults[0].id, engineCallId: called.id, transport: callback.transport,
        mcpId: callback.id, meta: callback._meta }));
    }
    const chat = turns.filter(req => req.owner === "chat");
    assert.equal(chat.length, 1);
    assert.deepEqual(chat[0].tools, []);
    assert.deepEqual(chat[0].toolResults, []);
    t.diagnostic(JSON.stringify({ owner: "chat", ...chatRun, tools: chat[0].tools, completionOrder: ["chat", "B", "A"] }));
  } finally {
    for (const task of tasks) task.release.resolve();
    t.after(() => rm(directory, { recursive: true, force: true }));
  }
}

test("concurrent calculator tasks in separate directories and an ordinary chat", { timeout: 60_000 }, t => probe(t, false));
test("concurrent calculator tasks sharing a directory and an ordinary chat", { timeout: 60_000 }, t => probe(t, true));

test("concurrent identical calls, callback redelivery and MCP reconnect in one OpenCode session", { timeout: 60_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), "espa-workbench-pair-"));
  const replayFile = join(directory, "replay.json");
  const sessions = new Map();
  const binary = join(homedir(), "Library/Application Support/ESPA2-Dev/Host/engine/espa-agent");
  const receipts = createToolReceiptStore();
  const held = [];
  const attempts = [];
  const executions = [];
  const bothEntered = Promise.withResolvers();
  const resultsReceived = Promise.withResolvers();
  const finishModel = Promise.withResolvers();
  const signal = AbortSignal.timeout(35_000);

  async function dispatch(task, call) {
    // Match the transport-scoped callId constructed by macos/tools/browser-tools.mjs.
    const callId = createHash("sha256").update(JSON.stringify([call.transport, call.id])).digest("hex");
    const spec = { workspaceId: "probe", runId: task.runId, callId, operation: "calculator", effect: "read", args: call.args };
    const attempt = { runId: spec.runId, callId, transport: call.transport, rpcId: call.id };
    attempts.push(attempt);
    const outcome = await receipts.execute(spec, async () => {
      if (held.length < 2) {
        const gate = Promise.withResolvers();
        held.push(gate);
        if (held.length === 2) bothEntered.resolve();
        await gate.promise;
      }
      executions.push(callId);
      return { status: "succeeded", result: basicResult(call.tool, call.args) + " [" + callId + "]" };
    });
    Object.assign(attempt, { replayed: outcome.replayed, inFlight: outcome.inFlight, status: outcome.receipt.status });
    return outcome.result ?? outcome.receipt.status;
  }

  try {
    const { url, requests } = await startModel(t, { beforeFinalReply: () => {
      resultsReceived.resolve();
      return finishModel.promise;
    } });
    const { mcp, redeliver } = await calculatorHost(t, sessions, { dispatch, replayFile });
    const harness = await startEngine(t, { directory, binary, modelURL: url, mcp });
    const location = join(directory, "work");
    const task = await newTask(location, harness, sessions, "PAIR");
    const earlyEnd = task.done.then(() => { throw new Error("Task ended before the fault injection finished"); });
    const timeout = once(signal, "abort").then(() => { throw signal.reason; });
    const duringTask = pending => Promise.race([pending, earlyEnd, timeout]);
    await duringTask(bothEntered.promise);
    const ids = ["call-pair-first", "call-pair-second"];
    assert.equal(task.callbacks.length, 2);
    const [first, second] = task.callbacks;
    assert.equal(first.transport, second.transport);
    assert.notEqual(first.id, second.id);
    assert.notEqual(first._meta.progressToken, second._meta.progressToken);
    for (const callback of task.callbacks) {
      assert.equal(callback._meta["ai.opencode/sessionID"], task.sessionId);
      assert.deepEqual(Object.keys(callback._meta).sort(), ["ai.opencode/sessionID", "progressToken"]);
      assert.deepEqual(callback.args, args);
      assert.ok(ids.every(id => !JSON.stringify(callback.request).includes(id)));
    }
    const [firstKey, secondKey] = attempts.map(attempt => attempt.callId);
    assert.notEqual(firstKey, secondKey);
    const pending = await redeliver(first, signal);
    assert.equal(pending.status, 200);
    assert.equal(await pending.text(), "accepted");
    assert.deepEqual(executions, []);

    held[1].resolve();
    const success = await duringTask(task.firstSuccess.promise);
    assert.equal(success.content[0].text, "42 [" + secondKey + "]");
    held[0].resolve();
    await duringTask(resultsReceived.promise);
    assert.deepEqual(executions, [secondKey, firstKey]);
    const completed = await redeliver(first, signal);
    assert.equal(completed.status, 200);
    assert.equal(await completed.text(), "succeeded");
    assert.deepEqual(executions, [secondKey, firstKey]);

    const query = "?" + new URLSearchParams({ "location[directory]": location });
    const state = async () => (await harness.api("GET", "/api/mcp" + query)).data.find(row => row.name === "task")?.status.status;
    assert.equal(await state(), "connected");
    await harness.api("POST", "/api/experimental/mcp/task/disconnect" + query);
    assert.equal(await state(), "disabled");
    // The fresh engine-owned MCP process redelivers one known logical call with an old and a fresh wire ID.
    const renumbered = Math.max(first.id, second.id) + 1;
    const newFrame = structuredClone(first.request);
    newFrame.id = renumbered;
    newFrame.params._meta.progressToken = renumbered;
    await writeFile(replayFile, JSON.stringify([first.request, newFrame]), { mode: 0o600, flag: "wx" });
    await duringTask(harness.api("POST", "/api/experimental/mcp/task/connect" + query));
    assert.equal(await state(), "connected");
    assert.equal(attempts.length, 6);
    const [original, other, inFlight, settled, ...reconnected] = attempts;
    assert.ok(attempts.every(attempt => attempt.runId === task.runId));
    assert.deepEqual([inFlight.callId, settled.callId], [original.callId, original.callId]);
    assert.deepEqual([inFlight, settled].map(a => [a.replayed, a.inFlight, a.status]),
      [[true, true, "accepted"], [true, false, "succeeded"]]);
    const [sameWireId, newWireId] = [first.id, renumbered].map(id => reconnected.find(a => a.rpcId === id));
    assert.equal(sameWireId.transport, newWireId.transport);
    assert.notEqual(sameWireId.transport, first.transport);
    const dispatched = [original, other, sameWireId, newWireId];
    assert.ok(dispatched.every(a => !a.replayed && !a.inFlight && a.status === "succeeded"));
    assert.equal(new Set(dispatched.map(a => a.callId)).size, 4);
    assert.deepEqual(executions.slice().sort(), dispatched.map(a => a.callId).sort());
    assert.deepEqual(task.callbacks.slice(4).find(c => c.id === first.id).request, first.request);
    assert.deepEqual(task.callbacks.slice(4).find(c => c.id === renumbered).request, newFrame);

    finishModel.resolve();
    await task.done;
    assert.equal(task.answer, "PAIR:42");
    assert.deepEqual(task.calls.map(event => event.id).sort(), ids);
    const engineResults = task.successes.map(event => ({ id: event.id, content: event.content[0].text }));
    assert.deepEqual(engineResults.map(r => r.content), [secondKey, firstKey].map(key => "42 [" + key + "]"));
    const rounds = requests.filter(req => req.owner === "PAIR" && req.kind === "turn");
    assert.deepEqual(rounds.map(round => round.tools), [[tool], [tool]]);
    assert.deepEqual(rounds[0].toolResults, []);
    assert.deepEqual(rounds[1].toolResults.map(r => r.id).sort(), ids);
    assert.deepEqual(new Map(rounds[1].toolResults.map(r => [r.id, r.content])), new Map(engineResults.map(r => [r.id, r.content])));
    const stale = await redeliver(first, signal);
    assert.equal(stale.status, 403);
    await stale.body.cancel();
    assert.equal(attempts.length, 6);
    t.diagnostic(JSON.stringify({ runId: task.runId, sessionId: task.sessionId, attempts, executions,
      engineResults, modelResults: rounds[1].toolResults }));
  } finally {
    for (const gate of held) gate.resolve();
    finishModel.resolve();
    t.after(() => receipts.close());
    t.after(() => rm(directory, { recursive: true, force: true }));
  }
});

test("execute.before binds concurrent calls to receipts across a lost reply and MCP reconnect", { timeout: 60_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), "espa-workbench-hook-"));
  const location = join(directory, "work");
  const replayFile = join(directory, "replay.json");
  const receiptFile = join(directory, "receipts.sqlite");
  const receipts = createToolReceiptStore(receiptFile);
  const sessions = new Map();
  const tickets = new Map();
  const attempts = [];
  const calculations = [];
  const lostId = "call-pair-first";
  const otherId = "call-pair-second";
  const bothEntered = Promise.withResolvers();
  const calculate = Promise.withResolvers();
  const committed = Promise.withResolvers();
  const dropped = Promise.withResolvers();
  const modelContinued = Promise.withResolvers();
  const finishModel = Promise.withResolvers();

  function register({ sessionID, messageID, id, tool: offeredTool, input }) {
    const task = sessions.get(sessionID);
    if (!task || offeredTool !== tool || !isDeepStrictEqual(input, args) ||
        typeof messageID !== "string" || !messageID || typeof id !== "string" || !id) return null;
    const callId = createHash("sha256").update(JSON.stringify([sessionID, messageID, id])).digest("hex");
    const ticket = randomUUID();
    tickets.set(ticket, { sessionID, messageID, id, spec: { workspaceId: "probe", runId: task.runId, callId,
      operation: "calculator", effect: "read", args: input } });
    return { ticket };
  }

  async function dispatch(task, call, res) {
    const { _espaTicket, ...input } = call.args;
    const grant = tickets.get(_espaTicket);
    if (!grant || grant.sessionID !== task.sessionId || grant.spec.runId !== task.runId || !isDeepStrictEqual(input, grant.spec.args)) {
      res.statusCode = 403;
      return;
    }
    const attempt = { id: grant.id, runId: task.runId, callId: grant.spec.callId, transport: call.transport, rpcId: call.id };
    attempts.push(attempt);
    const outcome = await receipts.execute(grant.spec, async () => {
      if (attempts.length === 2) bothEntered.resolve();
      await calculate.promise;
      calculations.push(grant.id);
      return { status: "succeeded", result: basicResult(call.tool, input) + " [" + grant.id + "]" };
    });
    Object.assign(attempt, { replayed: outcome.replayed, inFlight: outcome.inFlight, receipt: outcome.receipt });
    if (!outcome.replayed && grant.id === lostId) {
      // Leave this exact response unsent until the real MCP disconnect closes its socket.
      const closed = once(res, "close");
      committed.resolve({ call, spec: grant.spec });
      await closed;
      dropped.resolve(!res.headersSent && !res.writableEnded);
      return;
    }
    return outcome.result ?? JSON.stringify(outcome);
  }

  try {
    const { url, requests } = await startModel(t, { lostReplyCallId: lostId, beforeFinalReply: results => {
      modelContinued.resolve(results);
      return finishModel.promise;
    } });
    const { mcp, callHook, redeliver } = await calculatorHost(t, sessions, { dispatch, register, replayFile });
    const binary = join(homedir(), "Library/Application Support/ESPA2-Dev/Host/engine/espa-agent");
    const harness = await startEngine(t, { directory, binary, modelURL: url, mcp, callHook });
    const task = await newTask(location, harness, sessions, "PAIR", { allowToolFailure: true });
    const signal = AbortSignal.timeout(30_000);
    const timeout = once(signal, "abort").then(() => { throw signal.reason; });
    const earlyEnd = task.done.then(() => { throw new Error("Run ended before reconnect"); });
    const duringTask = pending => Promise.race([pending, earlyEnd, timeout]);

    await duringTask(bothEntered.promise);
    const grants = [...tickets.values()];
    assert.deepEqual(grants.map(g => g.id).sort(), [lostId, otherId]);
    assert.equal(new Set(grants.map(g => g.messageID)).size, 1);
    assert.deepEqual(attempts.map(a => a.id).sort(), [lostId, otherId]);
    assert.equal(new Set(attempts.map(a => a.callId)).size, 2);
    assert.ok(grants.every(g => g.spec.runId === task.runId && g.sessionID === task.sessionId));
    assert.deepEqual(calculations, []);

    const original = task.callbacks.find(c => tickets.get(c.args._espaTicket)?.id === lostId);
    for (const changed of [args, { ...original.args, _espaTicket: lostId }, { ...original.args, a: 21 }]) {
      const invalid = structuredClone(original);
      invalid.request.params.arguments = changed;
      const refused = await redeliver(invalid, signal);
      assert.equal(refused.status, 403);
      await refused.body.cancel();
    }
    assert.equal(attempts.length, 2);
    calculate.resolve();
    const { call, spec } = await duringTask(committed.promise);
    assert.equal((await duringTask(task.firstSuccess.promise)).id, otherId);
    const reader = createToolReceiptStore(receiptFile);
    try { assert.deepEqual(reader.get(spec), attempts.find(a => a.id === lostId).receipt); }
    finally { reader.close(); }
    assert.equal(receipts.get(spec).status, "succeeded");
    const query = "?" + new URLSearchParams({ "location[directory]": location });
    const state = async () => (await harness.api("GET", "/api/mcp" + query)).data.find(row => row.name === "task")?.status.status;
    assert.equal(await state(), "connected");
    await duringTask(harness.api("POST", "/api/experimental/mcp/task/disconnect" + query));
    assert.equal(await state(), "disabled");
    assert.equal(await duringTask(dropped.promise), true);
    const modelResults = await duringTask(modelContinued.promise);
    assert.deepEqual(task.failures.map(e => e.id), [lostId]);
    assert.equal(modelResults.find(r => r.id === otherId).content, "42 [" + otherId + "]");

    const retry = structuredClone(call.request);
    retry.id = Math.max(...attempts.map(a => a.rpcId)) + 1;
    retry.params._meta.progressToken = retry.id;
    await writeFile(replayFile, JSON.stringify([retry]), { flag: "wx", mode: 0o600 });
    await duringTask(harness.api("POST", "/api/experimental/mcp/task/connect" + query));
    assert.equal(await state(), "connected");
    assert.equal(attempts.length, 3);
    const first = attempts.find(a => a.id === lostId);
    const replay = attempts.at(-1);
    assert.notEqual(replay.transport, first.transport);
    assert.notEqual(replay.rpcId, first.rpcId);
    assert.deepEqual([replay.id, replay.runId, replay.callId], [lostId, task.runId, first.callId]);
    assert.deepEqual([first.replayed, replay.replayed, replay.inFlight], [false, true, false]);
    assert.deepEqual(replay.receipt, first.receipt);
    const [reply] = JSON.parse(await readFile(replayFile + ".replies", "utf8"));
    assert.equal(reply.id, retry.id);
    assert.equal(reply.result.isError, false);
    assert.deepEqual(JSON.parse(reply.result.content[0].text), { replayed: true, inFlight: false, receipt: first.receipt });
    assert.deepEqual(calculations.slice().sort(), [lostId, otherId]);
    assert.deepEqual(task.calls.map(e => e.id).sort(), [lostId, otherId]);
    assert.ok(task.calls.every(e => e.assistantMessageID === grants[0].messageID));

    finishModel.resolve();
    await task.done;
    assert.equal(task.answer, "PAIR:INTERRUPTED");
    const rounds = requests.filter(r => r.kind === "turn" && r.owner === "PAIR");
    assert.equal(rounds.length, 2);
    assert.deepEqual(rounds[0].tools, [tool]);
    const schema = JSON.parse(rounds[0].bodyJSON).tools[0].function.parameters;
    assert.deepEqual(Object.keys(schema.properties).sort(), ["a", "b", "operation"]);
    const stale = await redeliver(original, signal);
    assert.equal(stale.status, 403);
    await stale.body.cancel();
    // Even a live binding for the same session must reject a ticket issued to its previous run.
    sessions.set(task.sessionId, { ...task, runId: "mac_" + randomUUID() });
    const differentRun = await redeliver(original, signal);
    assert.equal(differentRun.status, 403);
    await differentRun.body.cancel();
    sessions.delete(task.sessionId);
    assert.equal(attempts.length, 3);
    const exposed = requests.filter(r => r.bodyJSON).some(r =>
      ["_espaTicket", callHook.token, ...tickets.keys()].some(value => r.bodyJSON.includes(value)));
    assert.equal(exposed, false, "Plugin or callback credential reached the model");
    t.diagnostic(JSON.stringify({ runId: task.runId, messageID: grants[0].messageID, attempts, calculations,
      lostReply: first.id, engineFailure: task.failures[0].error, modelAnswer: task.answer }));
  } finally {
    calculate.resolve();
    finishModel.resolve();
    t.after(() => receipts.close());
    t.after(() => rm(directory, { recursive: true, force: true }));
  }
});

async function startRecoveryHost(t, { directory, port, hookToken, mcpToken, phase }) {
  const script = fileURLToPath(new URL("./fixtures/workbench-recovery-host.mjs", import.meta.url));
  const child = fork(script, [directory, String(port), hookToken, mcpToken, phase], {
    cwd: directory, execArgv: [], env: { HOME: directory }, stdio: ["ignore", "ignore", "inherit", "ipc"],
  });
  const exit = once(child, "exit");
  const stop = () => {
    if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
    return exit;
  };
  t.after(stop);
  const signal = AbortSignal.timeout(25_000);
  const commits = [];
  child.on("message", message => {
    child.emit("host:" + message.type, message);
    if (message.type === "committed") {
      commits.push(message);
      if (commits.length === 2) child.emit("host:pair", commits);
    }
  });
  function wait(type) {
    return Promise.race([once(child, "host:" + type, { signal }).then(([message]) => message),
      exit.then(state => { throw new Error("Recovery host exited while waiting for " + type + ": " + state); })]);
  }
  function command(command, response, fields) {
    const pending = wait(response);
    child.send({ command, ...fields });
    return pending;
  }
  const ready = await wait("ready");
  return { ...ready, command, wait, stop, pair: () => commits.length === 2 ? Promise.resolve(commits) : wait("pair") };
}

for (const recovery of ["allowed", "revoked"]) {
  test("restarted calculator host continues the same OpenCode turn: " + recovery, { timeout: 60_000 }, async t => {
    const directory = await mkdtemp(join(tmpdir(), "espa-workbench-restart-"));
    const hookToken = randomUUID();
    const mcpToken = randomUUID();
    const hostOptions = { directory, hookToken, mcpToken };
    const ids = ["call-pair-first", "call-pair-second"];
    try {
      const { url, requests } = await startModel(t, { recovery });
      const original = await startRecoveryHost(t, { ...hostOptions, port: 0, phase: "original" });
      const origin = "http://127.0.0.1:" + original.port;
      const calculator = fileURLToPath(new URL("./fixtures/workbench-calculator.mjs", import.meta.url));
      const mcp = { task: { type: "local", enabled: true, codemode: false,
        command: [process.execPath, calculator, origin + "/calculator", mcpToken, "--recover-host"] } };
      const binary = join(homedir(), "Library/Application Support/ESPA2-Dev/Host/engine/espa-agent");
      const harness = await startEngine(t, { directory, binary, modelURL: url, mcp, callHook: { url: origin + "/before", token: hookToken } });
      const task = await newTask(join(directory, "work"), harness, new Map(), "PAIR", {
        allowToolFailure: recovery === "revoked",
        bindHost: ({ sessionId, runId }) => original.command("bind", "bound", { sessionId, runId }),
      });
      const commits = await Promise.race([original.pair(), task.done.then(() => { throw new Error("Turn ended before host restart"); })]);
      assert.deepEqual(commits.map(c => c.id).sort(), ids);
      assert.equal(new Set(commits.map(c => c.callId)).size, 2);
      for (const c of commits) {
        assert.equal(c.headersSent, false);
        assert.equal(c.runId, task.runId);
        assert.deepEqual([c.receipt.status, c.receipt.runId, c.receipt.callId], ["succeeded", task.runId, c.callId]);
      }
      const before = await original.command("stats", "stats");
      assert.deepEqual(before.calculations.map(c => c.id).sort(), ids);
      assert.deepEqual(before.recoveries, []);
      assert.equal(task.successes.length + task.failures.length, 0);
      assert.ok(!requests.some(request => request.toolResults.length));
      if (recovery === "revoked") {
        await original.command("revoke", "revoked", { runId: task.runId });
        await harness.api("PATCH", "/api/session/" + task.sessionId,
          { permissions: [{ action: "*", resource: "*", effect: "deny" }] });
      }
      assert.deepEqual(await original.stop(), [null, "SIGKILL"]);
      const restored = await startRecoveryHost(t, { ...hostOptions, port: original.port, phase: "restore" });
      assert.notEqual(restored.pid, original.pid);
      await task.done;
      await restored.command("finish", "finished", { runId: task.runId, sessionId: task.sessionId });
      const late = await fetch(origin + "/recover", { method: "POST", signal: AbortSignal.timeout(3000),
        headers: { Authorization: "Bearer " + mcpToken, "Content-Type": "application/json" },
        body: JSON.stringify({ request: commits[0].request }) });
      assert.equal(late.status, 403);
      await late.body.cancel();
      const after = await restored.command("stats", "stats");
      assert.deepEqual(after.calculations, before.calculations);
      assert.deepEqual(after.recoveries.map(c => c.id).sort(), ids);
      assert.deepEqual(task.calls.map(c => c.id).sort(), ids);
      assert.equal(new Set(task.calls.map(c => c.assistantMessageID)).size, 1);
      assert.ok(task.calls.every(c => c.sessionID === task.sessionId));
      for (const call of task.calls) assert.deepEqual(call.input, args);

      const turns = requests.filter(r => r.owner === "PAIR" && r.kind === "turn");
      assert.equal(turns.length, 2);
      assert.deepEqual(turns[0].tools, [tool]);
      assert.deepEqual(turns[0].toolResults, []);
      assert.deepEqual(turns[1].tools, recovery === "allowed" ? [tool] : []);
      const results = turns[1].toolResults;
      assert.deepEqual(results.map(r => r.id).sort(), ids);
      const markers = [];
      for (const id of ids) {
        const commit = commits.find(c => c.id === id);
        const read = after.recoveries.find(c => c.id === id);
        const event = task.calls.find(c => c.id === id);
        assert.equal(read.callId, createHash("sha256").update(JSON.stringify([event.sessionID, event.assistantMessageID, id])).digest("hex"));
        assert.deepEqual([read.runId, read.callId], [task.runId, commit.callId]);
        const content = results.find(r => r.id === id).content;
        const marker = commit.result.match(/\/([a-f0-9-]+)\]$/)[1];
        markers.push(marker);
        if (recovery === "allowed") {
          assert.equal(read.status, 200);
          assert.deepEqual(read.receipt, commit.receipt);
          assert.equal(content, commit.result);
        } else {
          assert.equal(read.status, 403);
          assert.equal(read.receipt, undefined);
          assert.deepEqual(JSON.parse(content), { error: { type: "tool.execution", message: "calculator permission revoked" }, content: [] });
          assert.ok(!requests.some(r => r.bodyJSON?.includes(marker)));
        }
      }
      assert.notEqual(markers[0], markers[1]);
      assert.deepEqual(task.successes.map(c => c.id).sort(), recovery === "allowed" ? ids : []);
      assert.deepEqual(task.failures.map(c => c.id).sort(), recovery === "revoked" ? ids : []);
      assert.equal(task.answer, recovery === "allowed" ? "PAIR:SUM=84 [" + markers.join(",") + "]" : "PAIR:DENIED");
      const privateValues = ["_espaTicket", hookToken, mcpToken, ...commits.map(c => c.request.params.arguments._espaTicket)];
      assert.ok(!requests.some(r => privateValues.some(value => r.bodyJSON?.includes(value))));
      t.diagnostic(JSON.stringify({ recovery, originalPID: original.pid, restoredPID: restored.pid, runId: task.runId,
        sessionID: task.sessionId, recoveries: after.recoveries, modelTools: turns[1].tools, modelResults: results,
        answer: task.answer, calculations: after.calculations.length }));
    } finally {
      t.after(() => rm(directory, { recursive: true, force: true }));
    }
  });
}

async function waitForClosedPair(host) {
  const signal = AbortSignal.timeout(8000);
  for (;;) {
    const { closed } = await host.command("stats", "stats");
    if (closed.length >= 2) return closed;
    await delay(25, undefined, { signal });
  }
}

async function checkOrdinaryFollowup({ engine, path, waitPath, host, requests, turns, after, interruptions,
  notification, answer, markers, permissionTiming }) {
  const { data: prompt } = await engine.api("POST", path + "/prompt", { text: recoveryFollowup });
  await engine.api("POST", waitPath);
  const allTurns = requests.filter(r => r.owner === "PAIR" && r.kind === "turn");
  assert.equal(allTurns.length, turns.length + 1);
  assert.equal(allTurns.filter(r => r.phase === "recovery").length, 1);
  const follow = allTurns.at(-1);
  assert.equal(follow.phase, "followup");
  assert.deepEqual(follow.tools, permissionTiming === "allowed" ? [tool] : []);
  const wire = JSON.parse(follow.bodyJSON).messages;
  const textOf = m => typeof m.content === "string" ? m.content : (m.content ?? []).map(p => p.text ?? "").join("");
  assert.ok(textOf(wire.findLast(m => m.role === "user")).includes(recoveryFollowup));
  assert.equal(wire.filter(m => m.role === "assistant" && textOf(m) === answer).length, 1);

  assert.deepEqual(follow.toolResults.map(r => r.id).sort(), interruptions.map(p => p.id).sort());
  for (const record of follow.toolResults) {
    const originalError = interruptions.find(p => p.id === record.id).state.error;
    assert.deepEqual(JSON.parse(record.content), { error: originalError, content: [] });
  }
  for (const marker of markers) {
    const visibleIn = wire.filter(m => JSON.stringify(m).includes(marker));
    if (permissionTiming === "revoked") assert.deepEqual(visibleIn, []);
    else {
      assert.equal(visibleIn.length, 1);
      assert.equal(visibleIn[0].role, "assistant");
      assert.equal(textOf(visibleIn[0]), answer);
    }
  }
  const history = (await engine.api("GET", path + "/context")).data;
  const wakes = history.filter(m => m.type === "synthetic" && m.metadata?.runId === notification.metadata.runId);
  assert.deepEqual(wakes.map(m => m.id), [notification.id]);
  const start = history.indexOf(wakes[0]);
  const question = history.findIndex(m => m.id === prompt.id);
  assert.ok(question > start);
  assert.equal(history[question].type, "user");
  const answers = messages => messages.filter(m => m.type === "assistant").map(textOf);
  assert.deepEqual(answers(history.slice(start + 1, question)), [answer]);
  const replies = answers(history.slice(question + 1));
  assert.equal(replies.length, 1);
  assert.deepEqual(JSON.parse(replies[0]), { toolRecords: follow.toolResults, lastAnswer: answer });
  const stats = await host.command("stats", "stats");
  assert.deepEqual(stats.recoveries, after.recoveries);
  assert.deepEqual(stats.calculations, after.calculations);
  return { notices: wakes.length, recoveryRequests: allTurns.filter(r => r.phase === "recovery").length,
    tools: follow.tools, reply: JSON.parse(replies[0]) };
}

async function startNotificationController(t, recordFile, connection, options = {}) {
  const script = fileURLToPath(new URL("./fixtures/workbench-recovery-controller.mjs", import.meta.url));
  const child = fork(script, [recordFile], { execArgv: [], env: {}, stdio: ["ignore", "ignore", "inherit", "ipc"] });
  const exit = once(child, "exit");
  const stop = () => {
    if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
    return exit;
  };
  t.after(stop);
  const pending = once(child, "message", { signal: AbortSignal.timeout(15_000) });
  child.send({ ...connection, ...options });
  const [event] = await Promise.race([pending, exit.then(state => { throw new Error("Controller exited before reporting: " + state); })]);
  assert.equal(event.type, options.pauseBeforeAck ? "accepted" : "acknowledged", event.message);
  assert.equal(event.pid, child.pid);
  return { id: event.id, pid: child.pid, exit, stop };
}

async function replayAfterControllerExit(t, { directory, engine, host, intent, expectedId, permissionTiming, waitForModel, revoke }) {
  const recordFile = join(directory, "recovery-notice.json");
  const readRecord = async () => JSON.parse(await readFile(recordFile, "utf8"));
  const pending = { purpose: "calculator-resume", ...intent };
  const connection = { origin: engine.origin, auth: engine.auth };
  const beforeRead = permissionTiming === "revoked";
  if (beforeRead) await host.command("holdRead", "holding");
  const entered = beforeRead ? host.wait("readPending") : waitForModel();
  const [first] = await Promise.all([
    startNotificationController(t, recordFile, connection, { intent, pauseBeforeAck: true }), entered,
  ]);
  assert.equal(first.id, expectedId);
  const path = "/api/session/" + intent.sessionId;
  const history = (await engine.api("GET", path + "/context")).data;
  assert.deepEqual(history.filter(m => m.type === "synthetic").map(m => m.id), [expectedId]);
  assert.deepEqual(await first.stop(), [null, "SIGKILL"]);
  assert.deepEqual(await readRecord(), pending);

  if (permissionTiming !== "allowed") await revoke();
  const beforeRetry = await host.command("stats", "stats");
  assert.equal(beforeRetry.recoveries.length, beforeRead ? 0 : 2);
  // The new process receives only the record path and connection details.
  const retry = await startNotificationController(t, recordFile, connection);
  assert.notEqual(retry.pid, first.pid);
  assert.equal(retry.id, first.id);
  assert.deepEqual(await retry.exit, [0, null]);
  assert.deepEqual(await readRecord(), { ...pending, acknowledgedId: expectedId });
  const afterRetry = await host.command("stats", "stats");
  assert.deepEqual(afterRetry.recoveries, beforeRetry.recoveries);
  assert.deepEqual(afterRetry.calculations, beforeRetry.calculations);
  if (beforeRead) {
    await host.command("releaseRead", "released");
    await waitForModel();
  }
  return { firstPID: first.pid, restartedPID: retry.pid, firstId: first.id, replayId: retry.id,
    readsBeforeRetry: beforeRetry.recoveries.length };
}

function checkRevokedCall({ directory, sessionId, runId, original, responses, resumed, finalTurn, commits, before, after, replayUnder }) {
  const id = revokedCalculatorCallId;
  assert.deepEqual(resumed.tools, [tool]);
  assert.deepEqual(resumed.emittedCall, { id, type: "function", function: { name: tool, arguments: JSON.stringify(args) } });
  assert.equal(responses.length, 2);
  const [attempt, completion] = responses;
  const attempts = attempt.content.filter(p => p.type === "tool");
  assert.equal(attempts.length, 1);
  const [part] = attempts;
  assert.deepEqual([part.id, part.name, part.state.input, part.state.status], [id, tool, args, "error"]);
  assert.notEqual(attempt.id, original.id);
  const callId = createHash("sha256").update(JSON.stringify([sessionId, attempt.id, id])).digest("hex");
  assert.ok(commits.every(c => c.callId !== callId && c.id !== id));
  assert.equal(before.dispatches, 2);
  assert.equal(after.dispatches, before.dispatches);
  assert.deepEqual(before.denials, []);
  assert.equal(after.denials.length, replayUnder ? 2 : 1, JSON.stringify({ error: part.state.error, modelResult: finalTurn?.toolResults.at(-1) }));
  const [denial, replay] = after.denials;
  assert.deepEqual([denial.sessionId, denial.runId, denial.messageId, denial.id, denial.callId, denial.status],
    [sessionId, runId, attempt.id, id, callId, 403]);
  if (replayUnder) {
    assert.deepEqual([denial.allowed, denial.replayed], [false, false]);
    assert.deepEqual(replay, { ...denial, allowed: replayUnder === "regranted", replayed: true });
  }
  const receipts = createToolReceiptStore(join(directory, "receipts.sqlite"));
  try {
    for (const c of commits) assert.deepEqual(receipts.get(c.receipt), c.receipt);
    const saved = receipts.get({ workspaceId: "probe", runId, callId });
    assert.deepEqual(saved, denial.receipt);
    assert.deepEqual([saved.runId, saved.callId, saved.operation, saved.effect, saved.status], [runId, callId, "calculator", "read", "failed"]);
  } finally { receipts.close(); }
  assert.equal(finalTurn.phase, "revoked-call-result");
  assert.deepEqual(finalTurn.tools, replayUnder === "regranted" ? [tool] : []);
  const results = finalTurn.toolResults.filter(r => r.id === id);
  assert.equal(results.length, 1);
  assert.deepEqual(JSON.parse(results[0].content), { error: part.state.error, content: [] });
  assert.equal(part.state.error.message, "calculator permission revoked");
  const answer = completion.content.filter(p => p.type === "text").map(p => p.text).join("");
  assert.equal(answer, replayUnder === "regranted" ? "该调用在 calculator 撤权时被拒绝，未执行。" : "calculator 权限已撤销，本次调用未执行。");
  return { modelCallId: id, failedReceipt: denial.receipt, toolError: part.state.error, answer,
    previousExecutions: before.calculations.length, newExecutions: after.calculations.length - before.calculations.length };
}

async function verifyNewCallAfterRegrant({ host, engine, path, waitPath, scope, directory, requests, afterReplay, receiptsBefore }) {
  const [executed, { data: prompt }] = await Promise.all([
    host.wait("committed"), engine.api("POST", path + "/prompt", { text: regrantedCalculatorPrompt }),
  ]);
  await engine.api("POST", waitPath);
  const history = (await engine.api("GET", path + "/context")).data;
  const promptIndex = history.findIndex(m => m.id === prompt.id && m.type === "user");
  assert.ok(promptIndex >= 0);
  const answers = history.slice(promptIndex + 1).filter(m => m.type === "assistant");
  assert.equal(answers.length, 2);
  const [step, completion] = answers;
  const parts = step.content.filter(p => p.type === "tool");
  const id = regrantedCalculatorCallId;
  assert.equal(parts.length, 1);
  assert.deepEqual([parts[0].id, parts[0].name, parts[0].state.input], [id, tool, args]);
  const callId = createHash("sha256").update(JSON.stringify([scope.sessionId, step.id, id])).digest("hex");
  const { runId } = scope;
  assert.ok(receiptsBefore.every(receipt => receipt.callId !== callId));
  assert.deepEqual([executed.id, executed.runId, executed.callId], [id, runId, callId]);
  assert.match(executed.result, /^42 \[call-pair-after-regrant\/[a-f0-9-]{36}\]$/);
  const receipts = createToolReceiptStore(join(directory, "receipts.sqlite"));
  try {
    for (const old of receiptsBefore) assert.deepEqual(receipts.get(old), old);
    const saved = receipts.get({ workspaceId: "probe", runId, callId });
    assert.deepEqual(saved, executed.receipt);
    assert.deepEqual([saved.operation, saved.effect, saved.status], ["calculator", "read", "succeeded"]);
  } finally { receipts.close(); }
  const stats = await host.command("stats", "stats");
  assert.deepEqual(stats.calculations, [...afterReplay.calculations, { runId, callId, id }]);
  assert.equal(stats.dispatches, afterReplay.dispatches + 1);
  assert.deepEqual(stats.denials, afterReplay.denials);
  const turns = requests.filter(r => r.phase === "regranted-call" || r.phase === "regranted-call-result");
  assert.deepEqual(turns.map(r => r.phase), ["regranted-call", "regranted-call-result"]);
  assert.deepEqual(turns[0].tools, [tool]);
  assert.deepEqual(turns[0].emittedCall, { id, type: "function", function: { name: tool, arguments: JSON.stringify(args) } });
  assert.deepEqual(turns[1].toolResults.filter(r => r.id === id), [{ id, content: executed.result }]);
  assert.equal(completion.content.filter(p => p.type === "text").map(p => p.text).join(""), executed.result);
  return { receipt: executed.receipt, result: executed.result, calculations: stats.calculations.length };
}

async function startRetryBarrier(t) {
  const token = randomUUID();
  const arrived = Promise.withResolvers();
  const release = Promise.withResolvers();
  const server = createServer(async (req, res) => {
    if (req.method !== "POST" || req.url !== "/retry-ready" || req.headers.authorization !== "Bearer " + token)
      return res.writeHead(403).end();
    try {
      let body = "";
      for await (const chunk of req) body += chunk;
      arrived.resolve(JSON.parse(body));
      await release.promise;
      res.writeHead(204).end();
    } catch { res.writeHead(400).end(); }
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => {
    release.resolve();
    server.closeAllConnections();
    return new Promise(resolve => server.close(resolve));
  });
  return { config: { url: "http://127.0.0.1:" + server.address().port + "/retry-ready", token },
    arrived: arrived.promise, release: release.resolve };
}

function readDenialSnapshot(directory) {
  const receipts = new DatabaseSync(join(directory, "receipts.sqlite"), { readOnly: true });
  const calculator = new DatabaseSync(join(directory, "calculator.sqlite"), { readOnly: true });
  try {
    return {
      receipts: receipts.prepare("SELECT * FROM toolReceipts ORDER BY callId").all(),
      tickets: calculator.prepare("SELECT * FROM calls ORDER BY callId").all(),
      runs: calculator.prepare("SELECT * FROM runs ORDER BY runId").all(),
      executions: calculator.prepare("SELECT * FROM calculations ORDER BY sequence").all(),
    };
  } finally { calculator.close(); receipts.close(); }
}

async function checkRestartedDenial(t, { directory, host, engine, hookToken, mcpToken, barrier, scope, dropped,
  finished, replayUnder, regrant, requests, before, commits, deniedInput }) {
  const { sessionId, runId } = scope;
  const ended = replayUnder === "ended";
  const other = { sessionId: "ses_" + randomUUID(), runId: "mac_" + randomUUID() };
  await host.command("bind", "bound", other);
  if (ended) await host.command("finish", "finished", scope);
  if (replayUnder === "regranted") await regrant();
  const old = await host.command("stats", "stats");
  assert.equal(old.dispatches, 2);
  assert.deepEqual(old.calculations, before.calculations);
  assert.deepEqual(old.denials.map(d => d.receipt), [dropped.receipt]);
  const snapshot = readDenialSnapshot(directory);
  const grant = snapshot.runs.find(row => row.sessionId === sessionId && row.runId === runId);
  assert.deepEqual([grant.active, grant.allowed], [ended ? 0 : 1, replayUnder === "regranted" ? 1 : 0]);
  assert.deepEqual(snapshot.tickets.map(row => row.callId), commits.map(c => c.callId).sort());
  assert.equal(snapshot.receipts.length, 3);
  for (const { callId, status } of [...commits.map(c => c.receipt), dropped.receipt]) {
    assert.equal(snapshot.receipts.find(row => row.callId === callId && row.runId === runId)?.status, status);
  }

  assert.deepEqual(await host.stop(), [null, "SIGKILL"]);
  const restored = await startRecoveryHost(t, { directory, port: host.port, hookToken, mcpToken, phase: "restore" });
  assert.notEqual(restored.pid, host.pid);
  assert.equal(restored.port, host.port);
  const clean = await restored.command("stats", "stats");
  assert.deepEqual(clean.denials, []);
  assert.equal(clean.dispatches, 0);
  assert.deepEqual(clean.calculations, before.calculations);
  assert.deepEqual(readDenialSnapshot(directory), snapshot);

  // Active runs are probed with another bound runId; ended runs are probed with the exact original request.
  const probe = (requestedRun, input) => fetch("http://127.0.0.1:" + restored.port + "/before", { method: "POST", signal: AbortSignal.timeout(3000),
    headers: { Authorization: "Bearer " + hookToken, "Content-Type": "application/json" },
    body: JSON.stringify({ sessionID: sessionId, messageID: dropped.messageId, id: dropped.id, tool, input,
      runId: requestedRun, callId: dropped.callId }) });
  const originalInput = JSON.parse(requests.find(r => r.phase === "recovery").emittedCall.function.arguments);
  assert.deepEqual(originalInput, deniedInput);
  const changedInput = isDeepStrictEqual(originalInput, args) ? alternateArgs : args;
  let conflictStatus;
  try {
    const response = await probe(ended ? runId : other.runId, originalInput);
    assert.equal(response.status, ended ? 403 : 409);
    assert.equal(await response.text(), ended ? "calculator registration denied" : "calculator call identity mismatch");
    if (!ended) {
      const conflict = await probe(runId, changedInput);
      conflictStatus = conflict.status;
      assert.equal(conflictStatus, 409);
      assert.equal(await conflict.text(), "calculator argument conflict");
      assert.deepEqual(await restored.command("stats", "stats"), clean);
      assert.deepEqual(readDenialSnapshot(directory), snapshot);
    }
  } finally {
    barrier.release();
    await finished;
  }
  const after = await restored.command("stats", "stats");
  assert.equal(after.dispatches, 0);
  assert.deepEqual(after.calculations, before.calculations);
  assert.deepEqual(after.recoveries, []);
  const expected = { ...old.denials[0], allowed: replayUnder === "regranted", replayed: true };
  assert.deepEqual(after.denials, ended ? [] : [expected]);
  if (!ended) {
    const replay = await probe(runId, { b: originalInput.b, a: originalInput.a, operation: originalInput.operation });
    assert.equal(replay.status, 403);
    assert.deepEqual(await replay.json(), { error: "calculator permission revoked", replayed: true, receipt: dropped.receipt });
  }
  assert.deepEqual(readDenialSnapshot(directory), snapshot);
  const { data: history } = await engine.api("GET", "/api/session/" + sessionId + "/context");
  const attempt = history.find(m => m.type === "assistant" && m.content.some(p => p.type === "tool" && p.id === dropped.id));
  assert.equal(attempt?.id, dropped.messageId);
  const derived = createHash("sha256").update(JSON.stringify([sessionId, attempt.id, dropped.id])).digest("hex");
  assert.equal(dropped.callId, derived);
  const turns = requests.filter(r => r.phase === "revoked-call-result");
  assert.equal(turns.length, 1);
  const results = turns[0].toolResults.filter(r => r.id === dropped.id);
  assert.equal(results.length, 1);
  const error = JSON.parse(results[0].content).error;
  assert.equal(error.message, ended ? "Calculator hook registration denied" : "calculator permission revoked");
  const tokens = [hookToken, mcpToken, barrier.config.token, ...commits.map(c => c.request.params.arguments._espaTicket)];
  assert.ok(!requests.some(r => tokens.some(token => r.bodyJSON?.includes(token))));
  t.diagnostic(JSON.stringify({ state: replayUnder, originalPID: host.pid, restoredPID: restored.pid, runId, callId: dropped.callId,
    originalInput, conflictStatus, replayed: after.denials[0]?.replayed ?? false, receipts: snapshot.receipts.length,
    executions: after.calculations.length, newDispatches: after.dispatches, toolError: error.message }));
}

async function interruptedSession(t, processName, permissionTiming, { restartController = false, retryRevokedCalculator = false, replayUnder,
  restartAfterDenial = false, deniedInput = args } = {}) {
  const directory = await mkdtemp(join(tmpdir(), "espa-workbench-interrupt-"));
  const work = join(directory, "work");
  const processFile = join(directory, "calculator-processes.jsonl");
  const processes = async () => (await readFile(processFile, "utf8")).trim().split("\n").map(row => JSON.parse(row));
  const hookToken = randomUUID();
  const mcpToken = randomUUID();
  const ids = ["call-pair-first", "call-pair-second"];
  const recovery = permissionTiming === "revoked" ? "revoked" : "allowed";
  const modelEntered = Promise.withResolvers();
  const releaseModel = Promise.withResolvers();
  try {
    const { url, requests } = await startModel(t, { recovery, interruptedPair: true, retryRevokedCalculator, deniedInput,
      beforeFinalReply: () => { modelEntered.resolve(); return releaseModel.promise; } });
    const host = await startRecoveryHost(t, { directory, port: 0, hookToken, mcpToken, phase: "original" });
    const origin = "http://127.0.0.1:" + host.port;
    const calculator = fileURLToPath(new URL("./fixtures/workbench-calculator.mjs", import.meta.url));
    const mcp = { task: { type: "local", enabled: true, codemode: false,
      command: [process.execPath, calculator, origin + "/calculator", mcpToken, "--track-process", processFile] } };
    const callHook = { url: origin + "/before", resumeURL: origin + "/resume-context", token: hookToken };
    const runId = "mac_" + randomUUID();
    if (replayUnder) callHook.retryDeniedRunId = runId;
    const barrier = restartAfterDenial ? await startRetryBarrier(t) : undefined;
    if (barrier) callHook.retryBarrier = barrier.config;
    const binary = join(homedir(), "Library/Application Support/ESPA2-Dev/Host/engine/espa-agent");
    let engine = await startEngine(t, { directory, binary, modelURL: url, mcp, callHook });
    const enginePID = engine.child.pid;
    const sessionId = await createCalculatorSession(work, engine);
    const path = "/api/session/" + sessionId;
    const scope = { sessionId, runId };
    await host.command("bind", "bound", scope);
    await engine.api("POST", path + "/prompt", { text: "PROBE_TASK_PAIR" });
    const commits = (await host.pair()).slice();
    assert.deepEqual(commits.map(c => c.id).sort(), ids);
    assert.ok(commits.every(c => c.runId === runId && !c.headersSent && c.receipt.status === "succeeded"));
    assert.equal(new Set(commits.map(c => c.transport)).size, 1);
    assert.equal(new Set(commits.map(c => c.callId)).size, 2);
    const initialProcesses = await processes();
    const originalMcp = initialProcesses.find(p => p.transport === commits[0].transport);
    assert.ok(Number.isSafeInteger(originalMcp?.pid) && originalMcp.pid > 0);
    const originalHistory = (await engine.api("GET", path + "/context")).data;
    const original = originalHistory.find(m => m.type === "assistant" && m.content.some(p => p.type === "tool"));
    assert.deepEqual(original.content.filter(p => p.type === "tool").map(p => p.id).sort(), ids);
    const before = await host.command("stats", "stats");
    assert.deepEqual(before.calculations.map(c => c.id).sort(), ids);
    assert.deepEqual(before.closed, []);
    assert.ok(!requests.some(r => r.toolResults.length));

    if (processName === "OpenCode") {
      const exit = await engine.crashFixture();
      assert.deepEqual(exit, { pid: enginePID, code: null, signal: "SIGKILL" });
    } else {
      // The transport on both pending callbacks identifies the process created for this isolated session.
      process.kill(originalMcp.pid, "SIGKILL");
    }
    const closed = await waitForClosedPair(host);
    assert.deepEqual(closed.map(c => c.callId).sort(), commits.map(c => c.callId).sort());
    assert.ok(closed.every(c => !c.headersSent && c.transport === originalMcp.transport));
    const waitPath = "/api/experimental/session/" + sessionId + "/wait";
    if (processName === "stdio MCP") await engine.api("POST", waitPath);
    const revokeGrant = () => host.command("revoke", "revoked", { runId });
    const denyEngineTools = () => engine.api("PATCH", path, { permissions: [{ action: "*", resource: "*", effect: "deny" }] });
    if (recovery === "revoked" && !restartController) await revokeGrant();
    if (processName === "OpenCode") {
      engine = await engine.restartFixture();
      assert.notEqual(engine.child.pid, enginePID);
    } else {
      assert.equal(engine.child.pid, enginePID);
      const query = "?" + new URLSearchParams({ "location[directory]": work });
      await engine.api("POST", "/api/experimental/mcp/task/disconnect" + query);
      await engine.api("POST", "/api/experimental/mcp/task/connect" + query);
      const status = (await engine.api("GET", "/api/mcp" + query)).data.find(row => row.name === "task").status;
      assert.equal(status.status, "connected");
    }
    assert.equal((await engine.api("GET", path)).data.id, sessionId);
    const revoke = async () => {
      await revokeGrant();
      await denyEngineTools();
    };
    const regrant = async () => {
      await host.command("regrant", "regranted", scope);
      await engine.api("PATCH", path, { permissions: calculatorPermissions });
    };
    if (recovery === "revoked" && !restartController) await denyEngineTools();
    const earlier = requests.filter(r => r.owner === "PAIR" && r.kind === "turn");
    assert.equal(earlier.length, processName === "OpenCode" ? 1 : 2);
    if (processName === "stdio MCP") {
      assert.deepEqual(earlier[1].toolResults.map(r => r.id).sort(), ids);
      for (const r of earlier[1].toolResults) assert.match(JSON.parse(r.content).error.message, /Connection closed/);
    }

    assert.equal((await host.command("arm", "armed", scope)).status, 200);
    const wrongRun = await fetch(callHook.resumeURL, { method: "POST", signal: AbortSignal.timeout(3000),
      headers: { Authorization: "Bearer " + hookToken, "Content-Type": "application/json" },
      body: JSON.stringify({ sessionID: sessionId, runId: "mac_" + randomUUID() }) });
    assert.equal(wrongRun.status, 403);
    await wrongRun.body.cancel();
    const notificationId = "msg_" + createHash("sha256").update(JSON.stringify(["calculator-resume", sessionId, runId, original.id]))
      .digest("hex").slice(0, 32);
    const notification = { id: notificationId, text: "Resume the interrupted calculator calls.", metadata: { espaCalculatorResume: true, runId } };
    let deliveries = 0;
    const deliver = async () => {
      const { data } = await engine.api("POST", path + "/synthetic", notification);
      assert.equal(data.id, notificationId);
      assert.equal(data.sessionID, sessionId);
      assert.equal(data.type, "synthetic");
      assert.equal(data.payload.text, notification.text);
      assert.deepEqual(data.payload.metadata, notification.metadata);
      deliveries++;
    };
    const waitForModel = () => Promise.race([modelEntered.promise,
      once(AbortSignal.timeout(8000), "abort").then(() => { throw new Error("Recovery did not reach the model"); })]);
    let controller;
    let lostResponse;
    try {
      if (restartController) {
        controller = await replayAfterControllerExit(t, { directory, engine, host, intent: { ...scope, assistantId: original.id },
          expectedId: notificationId, permissionTiming, waitForModel, revoke });
      } else {
        await Promise.all([deliver(), deliver()]);
        await waitForModel();
        await Promise.all([deliver(), deliver()]);
      }
      if (replayUnder) {
        await host.command("dropDenial", "dropArmed", scope);
        lostResponse = Promise.all([host.wait("denialDropped"), barrier ? barrier.arrived : host.wait("retryWaiting")]);
      }
    } finally { releaseModel.resolve(); }
    const finished = engine.api("POST", waitPath);
    if (lostResponse) {
      const [dropped, waiting] = await Promise.race([lostResponse, finished.then(() => {
        throw new Error("The tool turn finished before the disconnected registration reached the retry barrier");
      })]);
      assert.deepEqual([dropped.runId, dropped.id, dropped.status, dropped.headersSent, dropped.receipt.status],
        [runId, revokedCalculatorCallId, 403, false, "failed"]);
      assert.deepEqual([waiting.runId, waiting.callId], [runId, dropped.callId]);
      if (barrier) {
        assert.deepEqual(waiting, { runId, callId: dropped.callId });
        return await checkRestartedDenial(t, { directory, host, engine, hookToken, mcpToken, barrier, scope, dropped,
          finished, replayUnder, regrant, requests, before, commits, deniedInput });
      }
      const persisted = createToolReceiptStore(join(directory, "receipts.sqlite"));
      try { assert.deepEqual(persisted.get(dropped.receipt), dropped.receipt); } finally { persisted.close(); }
      const whenDropped = await host.command("stats", "stats");
      assert.equal(whenDropped.denials.length, 1);
      assert.deepEqual(whenDropped.denials[0].receipt, dropped.receipt);
      assert.deepEqual(whenDropped.calculations, before.calculations);
      if (replayUnder === "regranted") await regrant();
      await host.command("releaseRetry", "retryReleased", scope);
    }
    await finished;
    const history = (await engine.api("GET", path + "/context")).data;
    const stored = history.find(m => m.id === original.id);
    const interruptions = stored.content.filter(p => p.type === "tool");
    assert.deepEqual(interruptions.map(p => p.id).sort(), ids);
    for (const p of interruptions) {
      assert.equal(p.state.status, "error");
      assert.equal(p.state.error.type, processName === "OpenCode" ? "aborted" : "tool.execution");
      assert.deepEqual(p.state.input, args);
    }
    assert.deepEqual(history.filter(m => m.type === "synthetic" && m.metadata?.runId === runId).map(m => m.id), [notificationId]);
    const after = await host.command("stats", "stats");
    assert.deepEqual(after.calculations, before.calculations);
    assert.deepEqual(after.recoveries.map(c => c.id).sort(), ids);
    const turns = requests.filter(r => r.owner === "PAIR" && r.kind === "turn");
    assert.equal(turns.length, earlier.length + (retryRevokedCalculator ? 2 : 1), JSON.stringify({ phases: turns.map(r => r.phase),
      denials: after.denials, originalErrors: interruptions.map(p => p.state.error),
      executionError: history.findLast(m => m.error)?.error }));
    const resumed = turns[earlier.length];
    assert.equal(resumed.phase, "recovery");
    if (restartController && recovery === "revoked") {
      // The in-flight list can predate revocation. The result and next turn must honor the new grant.
      assert.ok(resumed.tools.length === 0 || isDeepStrictEqual(resumed.tools, [tool]));
    } else {
      assert.deepEqual(resumed.tools, recovery === "allowed" ? [tool] : []);
    }
    assert.deepEqual(resumed.toolResults.map(r => r.id).sort(), ids);
    const markers = [];
    for (const id of ids) {
      const commit = commits.find(c => c.id === id);
      const read = after.recoveries.find(c => c.id === id);
      const derived = createHash("sha256").update(JSON.stringify([sessionId, original.id, id])).digest("hex");
      assert.deepEqual([read.runId, read.callId, commit.callId], [runId, derived, derived]);
      const result = resumed.toolResults.find(r => r.id === id).content;
      const marker = commit.result.match(/\/([a-f0-9-]+)\]$/)[1];
      markers.push(marker);
      if (recovery === "allowed") {
        assert.equal(read.status, 200);
        assert.deepEqual(read.receipt, commit.receipt);
        assert.equal(result, commit.result);
      } else {
        assert.equal(read.status, 403);
        assert.equal(read.receipt, undefined);
        assert.deepEqual(JSON.parse(result), { error: { type: "tool.execution", message: "calculator permission revoked" }, content: [] });
        assert.ok(!requests.some(r => r.bodyJSON?.includes(marker)));
      }
    }
    assert.notEqual(markers[0], markers[1]);
    const wake = history.findIndex(m => m.type === "synthetic" && m.metadata?.runId === runId);
    const responses = history.slice(wake + 1).filter(m => m.type === "assistant");
    const privateValues = ["_espaTicket", hookToken, mcpToken, ...commits.map(c => c.request.params.arguments._espaTicket)];
    if (retryRevokedCalculator) {
      const verified = checkRevokedCall({ directory, sessionId, runId, original, responses, resumed, finalTurn: turns.at(-1),
        commits, before, after, replayUnder });
      let fresh;
      if (replayUnder) {
        if (replayUnder === "revoked") await regrant();
        fresh = await verifyNewCallAfterRegrant({ host, engine, path, waitPath, scope, directory, requests,
          afterReplay: after, receiptsBefore: [...commits.map(c => c.receipt), verified.failedReceipt] });
      }
      assert.ok(!requests.some(r => privateValues.some(value => r.bodyJSON?.includes(value))));
      await host.command("finish", "finished", scope);
      t.diagnostic(JSON.stringify({ processName, permissionTiming, sessionId, recoveryTools: resumed.tools, finalTools: turns.at(-1).tools,
        ...verified, replayUnder, replayedDenial: after.denials[1], fresh }));
      return;
    }
    assert.equal(responses.length, 1);
    const answer = responses[0].content.filter(p => p.type === "text").map(p => p.text).join("");
    assert.equal(answer, recovery === "allowed" ? "PAIR:SUM=84 [" + markers.join(",") + "]" : "PAIR:DENIED");
    const newProcesses = (await processes()).filter(p => initialProcesses.every(old => old.transport !== p.transport && old.pid !== p.pid));
    assert.ok(newProcesses.length > 0);
    if (permissionTiming === "revoke after recovery") await revoke();
    await host.command("finish", "finished", scope);
    if (!restartController) {
      await deliver();
      await engine.api("POST", waitPath);
      assert.equal(deliveries, 5);
    }
    assert.equal(requests.filter(r => r.owner === "PAIR" && r.kind === "turn").length, turns.length);
    const followup = await checkOrdinaryFollowup({ engine, path, waitPath, host, requests, turns, after, interruptions,
      notification, answer, markers, permissionTiming });
    assert.ok(!requests.some(r => privateValues.some(value => r.bodyJSON?.includes(value))));
    t.diagnostic(JSON.stringify({ processName, permissionTiming, deliveries: restartController ? 2 : deliveries, controller,
      recoveryTools: resumed.tools, followup, enginePID, resumedEnginePID: engine.child.pid,
      originalMcpPID: originalMcp.pid, newMcpPIDs: newProcesses.map(p => p.pid), sessionId,
      runId, messageID: original.id, interruptions: interruptions.map(p => [p.id, p.state.error.type]),
      modelResults: resumed.toolResults, answer, calculations: after.calculations.length }));
  } finally {
    t.after(() => rm(directory, { recursive: true, force: true }));
  }
}

for (const processName of ["OpenCode", "stdio MCP"]) {
  for (const timing of ["allowed", "revoked", "revoke after recovery"]) {
    test("interrupted session after " + processName + " exit: " + timing, { timeout: 60_000 },
      t => interruptedSession(t, processName, timing));
  }
  for (const timing of ["allowed", "revoked", "revoke after model read"]) {
    test("controller exits before acknowledging recovery after " + processName + " exit: " + timing, { timeout: 60_000 },
      t => interruptedSession(t, processName, timing, { restartController: true }));
  }
  for (const timing of ["revoked", "revoke after model read"]) {
    test("calculator requested from a stale tool list after " + processName + " exit: " + timing, { timeout: 60_000 },
      t => interruptedSession(t, processName, timing, { restartController: true, retryRevokedCalculator: true }));
  }
  for (const replayUnder of ["revoked", "regranted"]) {
    test("lost 403 replays the denied calculator call after " + processName + " exit: " + replayUnder, { timeout: 60_000 },
      t => interruptedSession(t, processName, "revoked", { restartController: true, retryRevokedCalculator: true, replayUnder }));
  }
  for (const replayUnder of ["revoked", "regranted", "ended"]) {
    test("restarted host receives the lost denial replay after " + processName + " exit: " + replayUnder, { timeout: 60_000 },
      t => interruptedSession(t, processName, "revoked", { restartController: true, retryRevokedCalculator: true, replayUnder, restartAfterDenial: true }));
  }
}

for (const replayUnder of ["revoked", "regranted"]) {
  test("restarted host receives the lost denial replay with the other operands recorded: " + replayUnder, { timeout: 60_000 },
    t => interruptedSession(t, "OpenCode", "revoked", { restartController: true, retryRevokedCalculator: true,
      replayUnder, restartAfterDenial: true, deniedInput: alternateArgs }));
}
