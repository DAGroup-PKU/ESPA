// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import { once } from "node:events";
import http from "node:http";
import { test } from "node:test";
import { createHost } from "./host.mjs";

const token = "35".repeat(32);
const limits = { maxInputBytes: 65536, maxMessages: 64, maxOutputTokens: 128, maxContextTokens: 512 };
const model = "dapa/fixture-flash";
const id = "lumi-managed:" + model;
const fixture = { id: "fixture-bot", name: "Fixture Bot" };
const turn = {
  workspaceId: "fixture-space", conversationId: "fixture-thread", requestId: "fixture-turn", modelId: id,
  messages: [
    { role: "user", content: "Keep this earlier instruction." },
    { role: "assistant", content: "I kept it." },
    { role: "user", content: "  继续原来的对话  " },
  ],
};

async function listen(t, server) {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => new Promise((resolve) => {
    server.close(resolve);
    server.closeAllConnections();
  }));
  return "http://127.0.0.1:" + server.address().port;
}

async function setup(t, complete, { jsonReply = false } = {}) {
  const calls = [];
  const frontier = {
    id: model, owned_by: "LUMI", display_name: "Fixture Flash", weight_format: "FTW",
    ordinary_mac_chat_only: true, vision: false, availability: "prepared", text_tool_json: jsonReply,
    turn_limits: { max_input_bytes: 65536, max_messages: 64, max_output_tokens: 128, max_context_tokens: 512 },
  };
  const provider = await listen(t, http.createServer(async (req, res) => {
    const authorization = req.headers.authorization;
    if (req.url === "/v1/models") {
      calls.push({ path: req.url, authorization });
      return res.end(JSON.stringify({ data: [
        { id: "dapa/existing", owned_by: "LUMI", weight_format: "FTW", availability: "loaded" },
        frontier,
        { ...frontier, id: "dapa/no-limits", turn_limits: undefined },
      ] }));
    }
    if (req.url === "/v1/chat/completions") {
      const chunks = [];
      for await (const chunk of req) chunks.push(chunk);
      const body = JSON.parse(Buffer.concat(chunks));
      calls.push({ path: req.url, authorization, body });
      if (complete) return complete(res, body);
      res.setHeader("Content-Type", "text/event-stream");
      res.write("data: " + JSON.stringify({ model, choices: [{ delta: { content: "42" }, finish_reason: "stop" }] }) + "\n\n");
      return res.end("data: [DONE]\n\n");
    }
    res.writeHead(404).end();
  }));
  const host = await listen(t, createHost({
    token,
    roster: () => ({ workspaceId: turn.workspaceId, bots: [fixture] }),
    providers: [{
      key: "lumi-managed", url: provider, engine: "LUMI", tools: true,
      headers: () => ({ Authorization: "Bearer fixture-existing" }),
      macChatHeaders: () => ({ Authorization: "Bearer fixture-mac-chat" }),
    }],
  }));
  function request(path, { body, authorization = "Bearer " + token, paired = false } = {}) {
    return fetch(host + "/__dapa/native/v1/" + path, {
      method: body ? "POST" : "GET",
      headers: {
        "Content-Type": "application/json", Authorization: authorization,
        ...(paired ? { "x-dapa-native-workbench-device": "fixture-paired" } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
    });
  }
  return { calls, request };
}

async function checkError(response, status, code) {
  assert.equal(response.status, status);
  assert.deepEqual(await response.json(), { error: code });
}

test("only the authenticated Mac catalog and ordinary conversation can select a bounded FTW model", async (t) => {
  const { calls, request } = await setup(t);
  await checkError(await request("local-catalog", { authorization: "" }), 401, "host_auth_required");
  await checkError(await request("local-catalog", { paired: true }), 403, "model_requires_mac");
  const existing = await (await request("catalog")).json();
  assert.deepEqual(existing.models.map((entry) => entry.id), ["lumi-managed:dapa/existing"]);
  const catalog = await (await request("local-catalog")).json();
  assert.deepEqual(catalog.models.map((entry) => entry.id), ["lumi-managed:dapa/existing", id]);
  assert.deepEqual(catalog.models[1], {
    id, name: "Fixture Flash", engine: "LUMI", device: "mac", imageLimit: 0, location: "local",
    source: "lumi", weightFormat: "FTW", availability: "prepared", ordinaryMacChatOnly: true, textToolCalls: true, turnLimits: limits,
  });
  assert.deepEqual(calls.map((call) => call.authorization), ["Bearer fixture-existing", "Bearer fixture-mac-chat"]);

  await checkError(await request("chat", { body: turn }), 409, "model_unavailable");
  await checkError(await request("local-chat", { body: { ...turn, botId: fixture.id } }), 409, "model_unavailable");
  await checkError(await request("local-chat", { body: turn, paired: true }), 409, "model_unavailable");
  await checkError(await request("local-chat", { body: { ...turn, localActions: ["command"] } }), 400, "invalid_request");
  assert.ok(calls.every((call) => call.path === "/v1/models"));

  const response = await request("local-chat", { body: turn });
  assert.equal(response.status, 200);
  const frames = (await response.text()).trimEnd().split("\n").map(JSON.parse);
  assert.deepEqual(frames.map((frame) => frame.type), ["start", "delta", "done"]);
  assert.equal(frames[1].text, "42");
  for (const receipt of [frames[0], frames[2]]) {
    assert.equal(receipt.requestId, turn.requestId);
    assert.equal(receipt.conversationId, turn.conversationId);
    assert.equal(receipt.modelId, id);
    assert.equal(receipt.device, "mac");
    assert.equal(receipt.engine, "LUMI");
  }
  assert.deepEqual(calls.at(-1), {
    path: "/v1/chat/completions",
    authorization: "Bearer fixture-mac-chat",
    body: { model, messages: turn.messages, stream: true, max_tokens: 128 },
  });
});

test("the Mac host bounds full UTF-8 history before inference and preserves known runtime errors", async (t) => {
  const { calls, request } = await setup(t, (res) => {
    res.writeHead(413, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ error: { code: "context_limit", message: "Fixture runtime detail" } }));
  });
  const longHistory = Array.from({ length: 65 }, (_, index) => ({
    role: index % 2 === 0 ? "user" : "assistant", content: "turn",
  }));
  const largeHistory = [{ role: "user", content: "界".repeat(21845) }, ...turn.messages.slice(1)];
  for (const messages of [longHistory, largeHistory]) {
    await checkError(await request("local-chat", { body: { ...turn, messages } }), 413, "context_limit");
  }
  assert.ok(calls.every((call) => call.path === "/v1/models"));
  await checkError(await request("local-chat", { body: turn }), 413, "context_limit");
  assert.equal(calls.at(-1).path, "/v1/chat/completions");
});

test("an interrupted provider stream yields a bounded error receipt without provider details or completion", async (t) => {
  const { request } = await setup(t, (res) => {
    res.setHeader("Content-Type", "text/event-stream");
    const start = { model, choices: [{ delta: {} }] };
    const failure = { error: { code: "runtime_failed", message: "Fixture runtime detail" } };
    for (const frame of [start, failure]) res.write("data: " + JSON.stringify(frame) + "\n\n");
    res.end();
  });
  const response = await request("local-chat", { body: turn });
  assert.equal(response.status, 200);
  const frames = (await response.text()).trimEnd().split("\n").map(JSON.parse);
  assert.deepEqual(frames.map((frame) => frame.type), ["start", "error"]);
  assert.deepEqual(frames.at(-1), { type: "error", error: "runtime_failed" });
});

test("image workspace errors reach the workspace without exposing provider details", async t => {
  const {request} = await setup(t, res => {
    res.setHeader("Content-Type","text/event-stream");
    res.end('data: {"error":{"code":"vision_workspace_insufficient","message":"private details"}}\n\n');
  });
  const response = await request("local-chat",{body:turn});
  await checkError(response,422,"vision_workspace_insufficient");
});

test("bounded ordinary chat executes model-selected tools and feeds the result back as text", async (t) => {
  let passes = 0;
  const { request } = await setup(t, (res, body) => {
    assert.equal(body.tools, undefined);
    assert.match(body.messages[0].content, /calculator/);
    const content = passes++ === 0 ? '{"tool":"calculator","args":{"operation":"add","a":3,"b":4}}' : "seven";
    if (passes === 2) assert.deepEqual(JSON.parse(body.messages.at(-1).content), { tool: "calculator", result: "7" });
    res.end("data: " + JSON.stringify({ model, choices: [{ delta: { content }, finish_reason: "stop" }] }) + "\n\ndata: [DONE]\n\n");
  });
  const response = await request("local-chat", { body: { ...turn, localActions: ["text-tools"] } });
  const events = (await response.text()).trim().split("\n").map(JSON.parse);
  assert.deepEqual(events.map(e => e.type), ["start", "tool", "tool", "delta", "done"]);
  assert.equal(events.at(-2).text, "seven");
});

test("bounded chat never dispatches a truncated model request", async (t) => {
  const content = '{"tool":"calculator","args":{"operation":"multiply","a":3,"b":4}}';
  const { request } = await setup(t, res => {
    res.end("data: " + JSON.stringify({ model, choices: [{ delta: { content }, finish_reason: "length" }] }) + "\n\ndata: [DONE]\n\n");
  });
  const response = await request("local-chat", { body: { ...turn, localActions: ["text-tools"] } });
  const events = (await response.text()).trim().split("\n").map(JSON.parse);
  assert.ok(events.every(event => event.type !== "tool"));
  assert.equal(events.at(-1).finishReason, "length");
});

test("a lost stream terminator cannot dispatch a complete-looking text tool call", async (t) => {
  const { request } = await setup(t, (res) => {
    const content = JSON.stringify({ tool: "datetime", args: {} });
    res.end("data: " + JSON.stringify({ model, choices: [{ delta: { content }, finish_reason: "stop" }] }) + "\n\n");
  });
  const response = await request("local-chat", { body: { ...turn, localActions: ["text-tools"] } });
  const frames = (await response.text()).trim().split("\n").filter(Boolean).map(JSON.parse);
  assert.ok(frames.some(frame => frame.error === "runtime_stream_interrupted"));
  assert.ok(!frames.some(frame => frame.type === "tool"));
});

test("structured chat executes a selected tool and leaves quoted tool examples as answer text", async (t) => {
  let rounds = 0;
  const example = 'Example: {"tool":"datetime","args":{}}';
  const { request } = await setup(t, (res, body) => {
    assert.deepEqual(body.response_format, { type: "json_object" });
    const content = rounds++ === 0 ? JSON.stringify({ tool: "datetime", args: {} }) : JSON.stringify({ answer: example });
    res.end("data: " + JSON.stringify({ model, choices: [{ delta: { content }, finish_reason: "stop" }] }) + "\n\ndata: [DONE]\n\n");
  }, { jsonReply: true });
  const response = await request("local-chat", { body: { ...turn, localActions: ["text-tools"] } });
  const events = (await response.text()).trim().split("\n").map(JSON.parse);
  assert.equal(rounds, 2);
  assert.equal(events.filter(f => f.type === "tool" && f.status === "running").length, 1);
  assert.equal(events.find(f => f.type === "delta").text, example);
});

test("structured chat never extracts an action embedded in ordinary prose", async (t) => {
  const { request } = await setup(t, res => {
    const content = 'For example:\n{"tool":"datetime","args":{}}';
    res.end("data: " + JSON.stringify({ model, choices: [{ delta: { content }, finish_reason: "stop" }] }) + "\n\ndata: [DONE]\n\n");
  }, { jsonReply: true });
  const response = await request("local-chat", { body: { ...turn, localActions: ["text-tools"] } });
  const events = (await response.text()).trim().split("\n").map(JSON.parse);
  assert.ok(events.some(f => f.error === "invalid_model_tool_reply"));
  assert.ok(events.every(f => f.type !== "tool"));
});
