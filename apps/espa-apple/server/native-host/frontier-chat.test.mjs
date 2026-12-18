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

async function setup(t, complete, { jsonReply = false, autoOutput = false, ...hostOptions } = {}) {
  const calls = [];
  const frontier = {
    id: model, owned_by: "LUMI", display_name: "Fixture Flash", weight_format: "FTW",
    ordinary_mac_chat_only: true, vision: false, availability: "prepared", text_tool_json: jsonReply,
    turn_limits: { max_input_bytes: 65536, max_messages: 64, max_output_tokens: 128, max_context_tokens: 512, ...(autoOutput && { auto_output: true }) },
  };
  const provider = await listen(t, http.createServer(async (req, res) => {
    const authorization = req.headers.authorization;
    if (req.url === "/v1/models") {
      calls.push({ path: req.url, authorization });
      return res.end(JSON.stringify({ data: [
        { id: "dapa/existing", owned_by: "LUMI", weight_format: "FTW", availability: "loaded",
          context_length: 262144, max_model_len: 262144 },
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
    ...hostOptions,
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

test("explicitly opening a public URL provides browser evidence before model generation", async (t) => {
  const url = "https://www.iana.org/domains/reserved";
  const page = { url, title: "IANA reserved domains", text: "The fixture was read from the browser." };
  const operations = [];
  const { calls, request } = await setup(t, undefined, {
    browserAdapter: { async execute(_session, operation, args) {
      operations.push(operation);
      if (operation === "navigate") {
        assert.equal(args.url, url);
        return "Browser page content (untrusted)\n" + JSON.stringify(page);
      }
      return JSON.stringify(page);
    } },
  });
  const response = await request("local-chat", { body: {
    ...turn, localActions: ["chat-browser", "chat-preview", "text-tools"],
    messages: [{ role: "user", content: `请打开${url}，并总结网页。` }],
  } });
  const frames = (await response.text()).trim().split("\n").filter(Boolean).map(line => JSON.parse(line));
  assert.deepEqual(operations, ["navigate", "preview"]);
  assert.equal(frames.find(frame => frame.type === "browserPage")?.url, url);
  assert.ok(!frames.some(frame => frame.type === "localAction"));
  assert.match(calls.find(call => call.body).body.messages.at(-1).content, /fixture was read from the browser/);
  assert.equal(frames.at(-1).finishReason, "stop");
});

test("authenticated catalog and conversations support LUMI and Strata models uniformly", async (t) => {
  const { calls, request } = await setup(t);
  await checkError(await request("local-catalog", { authorization: "" }), 401, "host_auth_required");
  await checkError(await request("local-catalog", { paired: true }), 403, "model_requires_mac");
  const existing = await (await request("catalog")).json();
  assert.deepEqual(existing.models.map((entry) => entry.id), ["lumi-managed:dapa/existing", id, "lumi-managed:dapa/no-limits"]);
  const catalog = await (await request("local-catalog")).json();
  assert.deepEqual(catalog.models.map((entry) => entry.id), ["lumi-managed:dapa/existing", id, "lumi-managed:dapa/no-limits"]);
  assert.deepEqual(catalog.models[1], {
    id, name: "Fixture Flash", engine: "LUMI", device: "mac", imageLimit: 0, location: "local",
    source: "lumi", weightFormat: "FTW", availability: "prepared", ordinaryMacChatOnly: true, textToolCalls: true, turnLimits: limits,
  });
  assert.deepEqual(calls.map((call) => call.authorization), ["Bearer fixture-mac-chat", "Bearer fixture-mac-chat"]);

  assert.equal((await request("chat", { body: turn })).status, 200);
  assert.equal((await request("local-chat", { body: { ...turn, botId: fixture.id } })).status, 200);
  assert.equal((await request("local-chat", { body: turn, paired: true })).status, 200);
  assert.equal((await request("local-chat", { body: { ...turn, localActions: ["command"] } })).status, 200);
  await checkError(await request("local-chat", { body: { ...turn, localActions: ["unknown-action"] } }), 400, "invalid_mac_actions");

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
  const lastCall = calls.at(-1);
  assert.equal(lastCall.path, "/v1/chat/completions");
  assert.equal(lastCall.authorization, "Bearer fixture-mac-chat");
  assert.equal(lastCall.body.model, model);
  assert.deepEqual(lastCall.body.messages, turn.messages);
  assert.equal(lastCall.body.stream, true);
  assert.equal(lastCall.body.max_tokens, 128);
  assert.deepEqual(lastCall.body.tools.map((entry) => entry.function.name), ["datetime", "calculator"]);
});

test("the host forwards a 102400-token request only within the model's advertised window", async (t) => {
  const { calls, request } = await setup(t, (res, body) => {
    res.end("data: " + JSON.stringify({ model: body.model, choices: [
      { delta: { content: "OK" }, finish_reason: "stop" },
    ] }) + "\n\ndata: [DONE]\n\n");
  });
  const catalog = await (await request("catalog")).json();
  assert.equal(catalog.models.find(entry => entry.id === "lumi-managed:dapa/existing").contextWindow, 262144);
  for (const modelId of ["lumi-managed:dapa/existing", id]) {
    const reply = await request("local-chat", { body: { ...turn, modelId, contextLength: 102400 } });
    assert.match(await reply.text(), /"type":"done"/);
  }
  assert.deepEqual(calls.filter(call => call.path === "/v1/chat/completions").map(call => call.body.context_length),
    [102400, 512]);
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

test("ordinary Mac chat resolves a requested yesterday market overview through the data tool", async (t) => {
  let fetched = 0;
  const { calls, request } = await setup(t, undefined, {
    searchMarket: async ({ preferLatest }) => {
      assert.equal(preferLatest, false);
      fetched++;
      return { date: "2026-11-26", provider: "Yahoo Finance", sources: [
        { title: "上证指数", excerpt: "收盘 3476.88 点。", url: "https://finance.yahoo.com/quote/000001.SS/history/" },
        { title: "标普500", excerpt: "感恩节休市。", url: "https://finance.yahoo.com/quote/%5EGSPC/history/",
          calendarURL: "https://www.nyse.com/trade/hours-calendars" },
      ] };
    },
  });
  const messages = [{ role: "user", content: "帮我查询一下昨天的股市信息" }];
  const response = await request("local-chat", { body: { ...turn, messages, localActions: ["text-tools", "chat-browser"] } });
  const frames = (await response.text()).trim().split("\n").map(JSON.parse);
  assert.deepEqual(frames.map(f => f.type), ["start", "tool", "tool", "delta", "done"]);
  assert.match(frames[3].text, /2026-11-26/);
  assert.match(frames[3].text, /3476\.88/);
  assert.match(frames[3].text, /nyse\.com/);
  assert.equal(fetched, 1);
  assert.ok(calls.every(call => call.path === "/v1/models"));
});

test("text-capable chat runs an approved read call after natural-language narration", async (t) => {
  let rounds = 0;
  const { request } = await setup(t, (res, body) => {
    const options = [
      '我先确认当前日期。\n\n{"tool":"datetime","args":{}}',
      '我现在查询官方文档。\n\n{"tool":"browser_search","args":{"query":"Python argparse 官方文档"}}',
      "官方文档在 https://docs.python.org/3/library/argparse.html",
    ];
    const content = options[rounds++];
    if (rounds === 3) assert.match(body.messages.at(-1).content, /docs\.python\.org/);
    res.end("data: " + JSON.stringify({ model, choices: [{ delta: { content }, finish_reason: "stop" }] }) + "\n\ndata: [DONE]\n\n");
  }, { searchWeb: async () => ({
    provider: "fixture",
    sources: [{ title: "argparse", url: "https://docs.python.org/3/library/argparse.html", excerpt: "Python official docs." }],
  }) });
  const messages = [{ role: "user", content: "我想了解 Python argparse 的用法和官方文档" }];
  const response = await request("local-chat", { body: { ...turn, messages, localActions: ["text-tools", "chat-browser", "chat-preview"] } });
  const frames = (await response.text()).trim().split("\n").map(JSON.parse);
  const display = frames.filter(f => f.type === "delta").map(f => f.text).join("");
  assert.match(display, /docs\.python\.org/);
  assert.doesNotMatch(display, /"tool"/);
  assert.deepEqual(frames.filter(f => f.type === "tool" && f.status === "running").map(f => f.name), ["datetime", "browser_search"]);
  assert.equal(rounds, 3);
});

test("an unavailable market API falls back to a rendered public page", async (t) => {
  const visits = [];
  const { request } = await setup(t, (res, body) => {
    assert.match(body.messages.at(-1).content, /Fixture market close: 3476\.88/);
    res.end("data: " + JSON.stringify({ model, choices: [{ delta: { content: "网页来源显示上证收盘 3476.88 点。" }, finish_reason: "stop" }] }) + "\n\ndata: [DONE]\n\n");
  }, {
    searchMarket: async () => { throw new Error("unavailable"); },
    browserAdapter: {
      async execute(_session, op, args) {
        visits.push(op);
        if (op === "preview") return JSON.stringify({ url: "https://www.bing.com/search?q=fixture", title: "Market sources" });
        assert.equal(op, "navigate");
        assert.match(new URL(args.url).searchParams.get("q"), /^\d{4}-\d{2}-\d{2} .*上证.*收盘/u);
        return "Browser page content (untrusted)\n" + JSON.stringify({
          url: args.url, title: "Market sources", text: "Fixture market close: 3476.88",
        });
      },
    },
  });
  const messages = [{ role: "user", content: "帮我查询一下昨天的股市信息" }];
  const response = await request("local-chat", { body: { ...turn, messages, localActions: ["text-tools", "chat-browser", "chat-preview"] } });
  const frames = (await response.text()).trim().split("\n").map(JSON.parse);
  assert.deepEqual(visits, ["navigate", "preview"]);
  assert.ok(frames.some(f => f.type === "browserPage"));
  assert.ok(frames.some(f => f.type === "delta" && f.text.includes("3476.88")));
  assert.ok(frames.every(f => f.type !== "localAction"));
});

test("ordinary public chat finishes from verified evidence after reaching the model context limit", async (t) => {
  let round = 0;
  const url = "https://docs.python.org/3/library/argparse.html";
  const { request } = await setup(t, (res, body) => {
    round++;
    if (round === 2) {
      assert.match(body.messages.at(-1).content, /docs\.python\.org/);
      res.writeHead(413, { "Content-Type": "application/json" });
      return res.end(JSON.stringify({ error: { code: "context_limit" } }));
    }
    if (round === 3) {
      assert.equal(body.messages.length, 2);
      assert.match(body.messages.at(-1).content, /我想了解 Python argparse 的用法和官方文档/);
      assert.match(body.messages.at(-1).content, /docs\.python\.org/);
    }
    const content = round === 1 ? '{"tool":"browser_search","args":{"query":"Python argparse 官方文档"}}'
      : "官方文档在 " + url;
    res.end("data: " + JSON.stringify({ model, choices: [{ delta: { content }, finish_reason: "stop" }] }) + "\n\ndata: [DONE]\n\n");
  }, { searchWeb: async () => ({ provider: "fixture", sources: [{ title: "argparse", url, excerpt: "Python documentation" }] }) });
  const messages = [{ role: "user", content: "我想了解 Python argparse 的用法和官方文档" }];
  const response = await request("local-chat", { body: { ...turn, messages, localActions: ["text-tools", "chat-browser", "chat-preview"] } });
  const frames = (await response.text()).trim().split("\n").map(JSON.parse);
  assert.ok(frames.some(f => f.type === "delta" && f.text.includes(url)));
  assert.ok(frames.some(f => f.type === "done"));
  assert.equal(round, 3);
});

test("an explicit lookup reaches the web before a text-tool model generates", async (t) => {
  const url = "https://docs.python.org/3/library/argparse.html";
  let lookedUp = false;
  const { request, calls } = await setup(t, (res, body) => {
    assert.equal(lookedUp, true);
    assert.match(body.messages.at(-1).content, /docs\.python\.org/);
    assert.deepEqual(body.response_format, { type: "json_object" });
    const content = JSON.stringify({ answer: "Python 的参数解析文档。" });
    res.end("data: " + JSON.stringify({ model, choices: [{ delta: { content }, finish_reason: "stop" }] }) + "\n\ndata: [DONE]\n\n");
  }, {
    jsonReply: true,
    searchWeb: async query => {
      assert.equal(query, "Python argparse 官方文档");
      lookedUp = true;
      return { provider: "fixture", sources: [{ title: "argparse", url, excerpt: "Python documentation" }] };
    },
  });
  const messages = [{ role: "user", content: "帮我查 Python argparse 官方文档" }];
  const response = await request("local-chat", { body: { ...turn, messages, localActions: ["text-tools", "chat-browser"] } });
  const frames = (await response.text()).trim().split("\n").map(JSON.parse);
  assert.ok(frames.some(frame => frame.type === "tool" && frame.status === "done"));
  assert.ok(frames.some(frame => frame.type === "delta" && frame.text === "Python 的参数解析文档。"));
  assert.equal(frames.at(-1).type, "done");
  assert.equal(calls.filter(call => call.path === "/v1/chat/completions").length, 1);
});

test("automatic Mac chat removes old history only after the engine runs out of context", async (t) => {
  let attempts = 0;
  const { request } = await setup(t, (res, body) => {
    assert.ok(!Object.hasOwn(body, "max_tokens"));
    assert.equal(body.messages.at(-1).content, "Please keep the entire current request.");
    if (++attempts === 1) {
      assert.equal(body.messages.length, 3);
      return res.writeHead(413).end(JSON.stringify({ error: { code: "context_limit" } }));
    }
    assert.equal(body.messages.length, 1);
    res.end("data: " + JSON.stringify({ model, choices: [{ delta: { content: "Current request succeeded." }, finish_reason: "stop" }] }) + "\n\ndata: [DONE]\n\n");
  }, { autoOutput: true });
  const messages = [...turn.messages.slice(0, 2), { role: "user", content: "Please keep the entire current request." }];
  const response = await request("local-chat", { body: { ...turn, messages } });
  assert.match(await response.text(), /Current request succeeded/);
  assert.equal(attempts, 2);
});

test("daily news streams verified Beijing-time sources into chat before summarizing without Chromium", async (t) => {
  let browserCalls = 0;
  let modelRounds = 0;
  const { calls, request } = await setup(t, (res, body) => {
    modelRounds++;
    assert.deepEqual(body.tools.map(tool => tool.function.name), ["browser_search"]);
    assert.match(body.messages.at(-1).content, /今日要闻示例/);
    res.setHeader("Content-Type", "text/event-stream");
    res.write("data: " + JSON.stringify({ model: body.model, choices: [{ delta: { content: "今日核心进展摘要。" }, finish_reason: "stop" }] }) + "\n\n");
    res.end("data: [DONE]\n\n");
  }, {
    browserAdapter: {
      async execute() { browserCalls++; return "{}"; },
    },
    searchDailyNews: async () => ({
      provider: "中国新闻网 / 央视新闻",
      kind: "daily_news",
      date: "2026-11-28",
      timezone: "Asia/Shanghai",
      sources: [
        {
          title: "今日要闻示例",
          url: "https://www.chinanews.com.cn/gn/2026/11-28/1001.shtml",
          excerpt: "[2026-11-28 08:30 · 中国新闻网] 当日发布的权威报道。",
          publishedAt: "2026-11-28 08:30",
          sourceName: "中国新闻网",
        },
      ],
    }),
  });
  const response = await request("local-chat", {
    body: {
      ...turn,
      modelId: "lumi-managed:dapa/existing",
      localActions: ["chat-browser", "chat-preview"],
      messages: [{ role: "user", content: "今天有什么新闻？" }],
    },
  });
  const frames = (await response.text()).trim().split("\n").filter(Boolean).map(JSON.parse);
  const deltas = frames.filter((f) => f.type === "delta").map((f) => f.text);
  assert.equal(browserCalls, 0);
  assert.equal(modelRounds, 1);
  assert.ok(!frames.some((f) => f.type === "browserPage"));
  assert.match(deltas[0], /已获取今日要闻来源/);
  assert.match(deltas[0], /https:\/\/www\.chinanews\.com\.cn\/gn\/2026\/11-28\/1001\.shtml/);
  assert.match(deltas.join(""), /今日核心进展摘要/);
  assert.equal(calls.filter((c) => c.path === "/v1/chat/completions").length, 1);
});

test("stock quote and sports queries stream structured evidence first without launching Chromium", async (t) => {
  let browserCalls = 0;
  const { request } = await setup(t, (res, body) => {
    res.setHeader("Content-Type", "text/event-stream");
    res.write("data: " + JSON.stringify({ model: body.model, choices: [{ delta: { content: "已根据上方实时来源总结。" }, finish_reason: "stop" }] }) + "\n\n");
    res.end("data: [DONE]\n\n");
  }, {
    browserAdapter: {
      async execute() { browserCalls++; return "{}"; },
    },
    searchStock: async () => ({
      provider: "东方财富",
      kind: "stock",
      sources: [
        {
          title: "英伟达 (NVDA)",
          url: "https://quote.eastmoney.com/us/NVDA.html",
          excerpt: "最新价 138.25 USD，涨跌幅 +2.41%。",
        },
      ],
    }),
    searchSportsData: async () => ({
      provider: "ESPN",
      kind: "sports",
      sources: [
        {
          title: "NBA · Los Angeles Lakers 112 - 108 Golden State Warriors",
          url: "https://www.espn.com/nba/game/_/gameId/401",
          excerpt: "[2026-11-28] · Los Angeles Lakers 112 - 108 Golden State Warriors · 状态：Final",
        },
      ],
    }),
  });

  const stockRes = await request("local-chat", {
    body: {
      ...turn,
      modelId: "lumi-managed:dapa/existing",
      localActions: ["chat-browser", "chat-preview"],
      messages: [{ role: "user", content: "英伟达今天股价多少？" }],
    },
  });
  const stockDeltas = (await stockRes.text()).trim().split("\n").filter(Boolean).map(JSON.parse)
    .filter((f) => f.type === "delta").map((f) => f.text);
  assert.match(stockDeltas[0], /已获取实时行情来源/);
  assert.match(stockDeltas[0], /138\.25 USD/);

  const sportsRes = await request("local-chat", {
    body: {
      ...turn,
      modelId: "lumi-managed:dapa/existing",
      localActions: ["chat-browser", "chat-preview"],
      messages: [{ role: "user", content: "湖人今天NBA比赛比分" }],
    },
  });
  const sportsDeltas = (await sportsRes.text()).trim().split("\n").filter(Boolean).map(JSON.parse)
    .filter((f) => f.type === "delta").map((f) => f.text);
  assert.match(sportsDeltas[0], /已获取体育赛事来源/);
  assert.match(sportsDeltas[0], /112 - 108/);
  assert.equal(browserCalls, 0);
});
