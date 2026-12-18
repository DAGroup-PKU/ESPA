// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import { once } from "node:events";
import { chmodSync, mkdirSync, mkdtempSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import http from "node:http";
import { createInterface } from "node:readline";
import { Readable } from "node:stream";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { crc32, deflateSync } from "node:zlib";
import { botProfileStore, createGenerationTally, createHost, generationMeasurement, legacyLumiFTWEvidence } from "./host.mjs";
import { createGateway, COOKIE } from "../mobile-gateway/gateway.mjs";
import { automationPermissionStore } from "./workbench.mjs";
import { openStore } from "../mobile-gateway/store.mjs";

const token = "df".repeat(32);
const bot = { id: "real-id", name: "Fixture Bot", instructions: "Use metric units.", disabledBuiltinTools: [] };
const turn = {
  workspaceId: "space",
  conversationId: "conversation",
  requestId: "turn",
  modelId: "lumi:llm",
  botId: bot.id,
  messages: [{ role: "user", content: "Hello" }],
};
const prefix = "/__dapa/native/v1/";
async function listen(server, t) {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(
    () =>
      new Promise((resolve) => {
        server.closeAllConnections();
        server.close(resolve);
      }),
  );
  return server.address().port;
}
async function setup(t, generate, {
  modelIds = ["llm"], providerKey = "lumi", attestLegacy,
  modelCards = modelIds.map((id) => ({ id, owned_by: "LUMI", weight_format: "FTW" })), ...options
} = {}) {
  const received = [];
  const port = await listen(
    http.createServer(async (req, res) => {
      if (req.url === "/v1/models") {
        res.setHeader("Content-Type", "application/json");
        return res.end(JSON.stringify({ data: modelCards }));
      }
      const raw = [];
      for await (const part of req) raw.push(part);
      const body = JSON.parse(Buffer.concat(raw));
      received.push(body);
      res.setHeader("Content-Type", "text/event-stream");
      const frames = generate?.(received.length, body) ?? [{ delta: { content: "42" }, finish_reason: "stop" }];
      for (const { usage, ...choice } of frames)
        res.write("data: " + JSON.stringify({ model: body.model, choices: [choice], ...(usage ? { usage } : {}) }) + "\n\n");
      res.end("data: [DONE]\n\n");
    }),
    t,
  );
  const host = await listen(
    createHost({
      token,
      roster: () => ({ workspaceId: "space", bots: [bot] }),
      providers: [{ key: providerKey, url: "http://127.0.0.1:" + port, engine: "Fixture", tools: true, attestLegacy }],
      ...options,
    }),
    t,
  );
  return { host, received };
}
async function request(port, path, body, headers = {}) {
  const url = "http://127.0.0.1:" + port + prefix + path;
  return fetch(url, {
    method: body ? "POST" : "GET",
    headers: { "Content-Type": "application/json", ...headers },
    body: body ? JSON.stringify(body) : undefined,
  });
}
const auth = { Authorization: "Bearer " + token };

test("native model preparation is restricted to the Mac, workspace and fixed FTW manager paths", async (t) => {
  const calls = [];
  const modelId = "dapa/qwen3.5-0.8b-4bit";
  const { host } = await setup(t, undefined, { modelDownload: async (path, body) => {
    calls.push([path, body]);
    if (path === "catalog") return { models: [], installedModels: [], currentJob: null };
    return { job: { model: body.model ?? "dapa/imported-model" } };
  } });
  const catalog = { workspaceId: "space", action: "catalog" };
  assert.equal((await request(host, "model-downloads", catalog)).status, 401);
  assert.equal((await request(host, "model-downloads", catalog,
    { ...auth, "x-dapa-native-workbench-device": "paired" })).status, 403);
  assert.equal((await request(host, "model-downloads", { ...catalog, workspaceId: "other" }, auth)).status, 409);
  assert.equal((await request(host, "model-downloads", { ...catalog, url: "https://fixture.invalid" }, auth)).status, 400);
  assert.equal((await request(host, "model-downloads", { ...catalog, action: "download", modelId: "qwen3:4b" }, auth)).status, 400);
  const folder = "/Users/example/Downloads/本地模型 Qwen";
  const importing = { ...catalog, action: "import", path: folder };
  assert.equal((await request(host, "model-downloads", importing)).status, 401);
  assert.equal((await request(host, "model-downloads", importing,
    { ...auth, "x-dapa-native-workbench-device": "paired" })).status, 403);
  for (const path of ["./downloads/weights", "https://huggingface.co/weights", "/local/model\u0000", "/" + "a".repeat(4096)]) {
    assert.equal((await request(host, "model-downloads", { ...importing, path }, auth)).status, 400);
  }
  assert.equal((await request(host, "model-downloads", { ...importing, name: "unchecked" }, auth)).status, 400);
  assert.deepEqual(await (await request(host, "model-downloads", catalog, auth)).json(),
    { models: [], installedModels: [], currentJob: null });
  assert.deepEqual(await (await request(host, "model-downloads", { ...catalog, action: "download", modelId }, auth)).json(),
    { job: { model: modelId } });
  assert.deepEqual(await (await request(host, "model-downloads", importing, auth)).json(),
    { job: { model: "dapa/imported-model" } });
  assert.deepEqual(calls, [["catalog", undefined], ["download", { model: modelId }], ["import", { path: folder }]]);
});

test("local FTW trials bind a recoverable request ID and stay outside the paired and tool routes", async (t) => {
  const calls = [];
  const id = "7e5cf840-ff34-4b9e-9bec-84375fd3d2cc";
  const modelId = "dapa/deepseek-v4-pro";
  const { host } = await setup(t, undefined, { modelTrial: async (path, body, _signal, workspaceId) => {
    calls.push([path, body, workspaceId]);
    return path === "trials" ? { models: [] } : { job: { id, modelId, status: "running" } };
  } });
  const catalog = { workspaceId: "space", action: "catalog" };
  const run = { ...catalog, action: "run", id, modelId, prompt: "short fixture" };
  assert.equal((await request(host, "model-trials", catalog)).status, 401);
  assert.equal((await request(host, "model-trials", catalog,
    { ...auth, "x-dapa-native-workbench-device": "paired" })).status, 403);
  assert.equal((await request(host, "model-trials", { ...run, workspaceId: "other" }, auth)).status, 409);
  for (const invalid of [{ ...run, id: "../escape" }, { ...run, tools: [] }, { ...run, prompt: "界".repeat(80) }]) {
    assert.equal((await request(host, "model-trials", invalid, auth)).status, 400);
  }
  assert.deepEqual(await (await request(host, "model-trials", catalog, auth)).json(), { models: [] });
  assert.equal((await (await request(host, "model-trials", run, auth)).json()).job.id, id);
  for (const action of ["status", "cancel"]) {
    assert.equal((await request(host, "model-trials", { ...catalog, action, id }, auth)).status, 200);
  }
  assert.deepEqual(calls, [
    ["trials", undefined, "space"], ["trials/run", { id, modelId, prompt: run.prompt }, "space"],
    ["trials/" + id, undefined, "space"], ["trials/" + id + "/cancel", {}, "space"],
  ]);
});

test("native catalog and chat verify supported local LUMI formats on the LUMI route", async (t) => {
  const { host, received } = await setup(t, undefined, {
    modelCards: [
      { id: "llm", owned_by: "LUMI", weight_format: "LUMI" },
      { id: "old-lumi", owned_by: "LUMI" },
      { id: "wrong-format", owned_by: "LUMI", weight_format: "UNKNOWN_BIN" },
      { id: "wrong-owner", owned_by: "other", weight_format: "LUMI" },
    ],
  });
  const modelFields = { engine: "Fixture", device: "mac", location: "local", source: "lumi", imageLimit: 0 };
  const catalog = await (await request(host, "catalog", null, auth)).json();
  assert.deepEqual(catalog.models, [
    { ...modelFields, id: "lumi:llm", name: "llm", weightFormat: "LUMI", availability: "loaded" },
  ]);
  assert.deepEqual(catalog.unavailableModels, ["old-lumi", "wrong-format"].map((id) => ({
    ...modelFields, id: "lumi:" + id, name: id, availability: "format-unverified",
  })));
  for (const id of ["old-lumi", "wrong-format", "wrong-owner"]) {
    const blocked = await request(host, "chat", { ...turn, modelId: "lumi:" + id }, auth);
    assert.equal(blocked.status, 409);
    assert.equal((await blocked.json()).error, id === "wrong-owner" ? "model_unavailable" : "model_format_unverified");
  }
  assert.equal(received.length, 0);
});

test("legacy FTW evidence requires the exact registered live process and complete owned archive", async (t) => {
  const uid = process.getuid?.();
  if (!uid) return t.skip("requires a non-root desktop user");
  const home = mkdtempSync(join(tmpdir(), "dapa-legacy-lumi-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const directory = join(home, "Library", "Application Support", "LUMI-local");
  const label = "local.lumi.qwen36-35b";
  const executable = join(directory, "bin", "lumi-apple-serve");
  const model = join(directory, "Models", "qwen36-35b");
  const registration = join(directory, label + ".plist");
  const manifest = join(model, "freetoken_weight.json");
  const file = "freetoken-00000.ftw";
  const shard = join(model, file);
  mkdirSync(join(directory, "bin"), { recursive: true });
  mkdirSync(model, { recursive: true });
  writeFileSync(executable, "fixture executable", { mode: 0o700 });
  writeFileSync(registration, "fixture registration", { mode: 0o600 });
  writeFileSync(shard, "owned", { mode: 0o600 });
  const archive = { format: "freetoken_weight", version: 1, total_bytes: 5,
    shards: [{ file, global_off: 0, nbytes: 5 }] };
  writeFileSync(manifest, JSON.stringify(archive), { mode: 0o600 });
  const binary = statSync(executable);
  const args = [executable, "--model-dir", model, "--model-id", "qwen36-35b",
    "--host", "127.0.0.1", "--port", "8080"];
  const pid = "456";
  const command = args.join(" ");
  const started = "Mon Nov 16 15:13:03 2026";
  const outputs = { plist: JSON.stringify({ Label: label, ProgramArguments: args }),
    launch: [`\tpath = ${registration}`, "\tstate = running", `\tprogram = ${executable}`, `\tpid = ${pid}`].join("\n"),
    socket: `p${pid}\nf4\nn127.0.0.1:8080`, process: `${uid} ${started} ${command}`,
    mappings: `p${pid}\nftxt\nD0x${binary.dev.toString(16)}\ni${binary.ino}\nn${executable}` };
  const execute = async (tool, args) => {
    const reply = { "/usr/bin/plutil": "plist", "/bin/launchctl": "launch", "/bin/ps": "process",
      "/usr/sbin/lsof": args.includes("-d") ? "mappings" : "socket" }[tool];
    assert.ok(reply);
    return { stdout: outputs[reply] };
  };
  const check = () => legacyLumiFTWEvidence({ home, uid, execute });
  const evidence = await check();
  assert.match(evidence.identity, /^[a-f0-9]{64}$/);
  assert.equal(evidence.vision, false);
  assert.deepEqual(await check(), evidence);
  const visionArgs = [...args, "--vision", "true"];
  outputs.plist = JSON.stringify({ Label: label, ProgramArguments: visionArgs });
  assert.equal(await check(), null);
  outputs.process = `${uid} ${started} ${visionArgs.join(" ")}`;
  assert.equal((await check()).vision, true);
  outputs.plist = JSON.stringify({ Label: label, ProgramArguments: args });
  outputs.process = `${uid} Mon Nov 16 15:13:04 2026 ${command}`;
  assert.notEqual((await check()).identity, evidence.identity);
  outputs.process = `${uid} ${started} ${command}`;
  for (const [field, invalid] of [
    ["launch", outputs.launch.replace(`\tpid = ${pid}`, "\tpid = 789")],
    ["socket", outputs.socket.replace("127.0.0.1", "*")],
    ["socket", outputs.socket + "\np789\nf4\nn127.0.0.1:8080"],
    ["process", `${uid} ${started} ${command} --model-dir /different`],
    ["mappings", outputs.mappings.replace(`i${binary.ino}`, `i${binary.ino + 1}`)],
    ["plist", JSON.stringify({ Label: label, ProgramArguments: [...args, "--model-id", "wrong-model"] })],
  ]) {
    const expected = outputs[field];
    outputs[field] = invalid;
    assert.equal(await check(), null, field);
    outputs[field] = expected;
  }
  chmodSync(shard, 0o622);
  assert.equal(await check(), null);
  chmodSync(shard, 0o600);
  writeFileSync(shard, "incomplete");
  assert.equal(await check(), null);
  writeFileSync(shard, "owned");
  writeFileSync(manifest, JSON.stringify({ ...archive, format: "GGUF" }));
  assert.equal(await check(), null);
});

test("managed LUMI registry yields prepared FTW and non-LUMI sources are never contacted", async (t) => {
  const managed = await setup(t, undefined, {
    providerKey: "lumi-managed",
    modelCards: [
      { id: "dapa/ready", owned_by: "LUMI", weight_format: "LUMI" },
      { id: "dapa/contradictory", owned_by: "LUMI", weight_format: "UNSUPPORTED_RAW" },
      { id: "dapa/old", owned_by: "LUMI" },
      { id: "dapa/runtime-missing", owned_by: "LUMI", weight_format: "LUMI", availability: "runtime-unavailable" },
      { id: "arbitrary", owned_by: "LUMI" },
    ],
  });
  const catalog = await (await request(managed.host, "catalog", null, auth)).json();
  assert.deepEqual(catalog.models.map(({ id, weightFormat, availability }) => ({
    id, weightFormat, availability,
  })), [{ id: "lumi-managed:dapa/ready", weightFormat: "LUMI", availability: "prepared" }]);
  assert.deepEqual(catalog.unavailableModels.map(({ id, weightFormat, availability }) => [id, weightFormat, availability]), [
    ["lumi-managed:dapa/contradictory", undefined, "format-unverified"],
    ["lumi-managed:dapa/old", undefined, "format-unverified"],
    ["lumi-managed:dapa/runtime-missing", "LUMI", "runtime-unavailable"],
  ]);
  for (const [id, error] of [["dapa/old", "model_format_unverified"], ["dapa/runtime-missing", "model_unavailable"]]) {
    const rejected = await request(managed.host, "chat", { ...turn, modelId: "lumi-managed:" + id }, auth);
    assert.equal(rejected.status, 409);
    assert.equal((await rejected.json()).error, error);
  }
  assert.equal(managed.received.length, 0);
  const legacy = await setup(t, undefined, { providerKey: "ollama" });
  const legacyCatalog = await (await request(legacy.host, "catalog", null, auth)).json();
  assert.deepEqual(legacyCatalog.models, []);
  assert.deepEqual(legacyCatalog.unavailableModels, []);
  assert.equal((await request(legacy.host, "chat", { ...turn, modelId: "ollama:llm" }, auth)).status, 409);
  assert.equal(legacy.received.length, 0);
});

test("Mac local actions are proposed only on the dedicated route and bind the result to the current turn", async (t) => {
  const { host, received } = await setup(t, (_count, body) => {
    if (!body.tools?.some(({ function: tool }) => tool.name === "mac_project_command") ||
        body.messages.at(-1).role === "tool") {
      return [{ delta: { content: "done" }, finish_reason: "stop" }];
    }
    return [{ delta: { tool_calls: [{ index: 0, id: "fixture-call", function: {
      name: "mac_project_command", arguments: '{"command":"path"}',
    } }] }, finish_reason: "tool_calls" }];
  });
  const payload = { ...turn, localActions: ["command"] };
  const pairedRoute = await request(host, "chat", payload, auth);
  assert.match(await pairedRoute.text(), /"type":"done"/);
  assert.equal(received[0].tools.some(({ function: tool }) => tool.name === "mac_project_command"), false);
  const response = await request(host, "local-chat", payload, auth);
  assert.equal(response.status, 200);
  let pending = "";
  const decoder = new TextDecoder();
  for await (const chunk of response.body) {
    pending += decoder.decode(chunk, { stream: true });
    while (pending.includes("\n")) {
      const line = pending.slice(0, pending.indexOf("\n"));
      pending = pending.slice(line.length + 1);
      const frame = JSON.parse(line);
      if (frame.type !== "localAction") continue;
      assert.equal(frame.proposal.command, "path");
      const reply = { id: frame.proposal.id.toUpperCase(), requestId: turn.requestId, output: "approved fixture output" };
      assert.equal((await request(host, "local-action-result", { ...reply, requestId: "other" }, auth)).status, 409);
      assert.equal((await request(host, "local-action-result", reply, auth)).status, 200);
      assert.equal((await request(host, "local-action-result", reply, auth)).status, 409);
    }
  }
  assert.equal(received.at(-1).messages.at(-1).content, "approved fixture output");
});

test("a source answer sends the evidence to inference without offering any tools", async (t) => {
  const { host, received } = await setup(t, undefined, { searchWeb: () => assert.fail("already has sources") });
  const payload = { ...turn, botId: null, localActions: ["source-answer", "chat-browser", "chat-app"],
    messages: [{ role: "user", content: "Use the verified repository description to answer." }] };
  for (const [route, headers] of [["local-chat", auth], ["chat", { ...auth, "x-dapa-native-workbench-device": "phone" }]]) {
    const response = await request(host, route, payload, headers);
    assert.equal(response.status, 200);
    assert.match(await response.text(), /"type":"done"/);
    assert.equal(received.at(-1).tools, undefined);
    assert.deepEqual(received.at(-1).messages, payload.messages);
  }
});

test("Mac Daily Papers queries the official date even with a model without tools", async (t) => {
  const queries = [];
  const source = { title: "Fixture paper", url: "https://huggingface.co/papers/2611.34051", excerpt: "Fixture abstract", upvotes: 42 };
  const { host, received } = await setup(t, (_count, body) => {
    if (body.messages.at(-1).content.includes(source.excerpt)) return [{ delta: {}, finish_reason: "stop" }];
    return [{ delta: { content: "regular chat" }, finish_reason: "stop" }];
  }, {
    providerKey: "lumi-managed",
    modelCards: [{ id: "dapa/fixture", owned_by: "LUMI", weight_format: "LUMI", capabilities: { tools: false } }],
    searchWeb: () => assert.fail("Daily Papers must use its official dated listing"),
    searchPapers: async (date, { fallbackToCurrent }) => {
      if (fallbackToCurrent) {
        queries.push("homepage");
        return { provider: "Hugging Face Daily Papers", date: "2025-01-13", sources: [source], currentListing: true };
      }
      queries.push(date);
      if (date === "2026-11-28") throw new Error("unavailable");
      return { provider: "Hugging Face Daily Papers", date, sources: date === "2026-11-27" ? [source] : [] };
    },
  });
  const send = async (content, localActions = ["chat-browser"]) => {
    const response = await request(host, "local-chat", {
      ...turn, modelId: "lumi-managed:dapa/fixture", botId: null, localActions,
      messages: [{ role: "user", content }],
    }, auth);
    assert.equal(response.status, 200);
    return (await response.text()).trim().split("\n").filter(Boolean).map(JSON.parse);
  };
  const text = frames => frames.filter(frame => frame.type === "delta").map(frame => frame.text).join("");
  const empty = await send("总结一下 Hugging Face 2026-11-29 的热门 Daily Papers");
  assert.match(text(empty), /2026-11-29，官方榜单暂无条目/u);
  assert.ok(text(empty).includes("https://huggingface.co/api/daily_papers?date=2026-11-29"));
  assert.equal(empty.at(-1).type, "done");
  const failure = await send("整理 Hugging Face 2026-11-28 每日论文");
  assert.match(text(failure), /2026-11-28，暂未能读取官方榜单/u);
  assert.equal(received.length, 0);
  const ranked = await send("总结一下 Hugging Face 2026-11-27 的热门 Daily Papers");
  assert.ok(text(ranked).includes(source.url));
  assert.match(text(ranked), /\| 序号 \| 来源 \| 要点 \|/u);
  assert.match(text(ranked), /\| 1 \|/u);
  assert.match(text(ranked), /本轮模型未能完成论文摘要/u);
  assert.equal(ranked.at(-1).type, "done");
  assert.equal(received.length, 1);
  assert.match(received.at(-1).messages.at(-1).content, /Fixture abstract/);
  assert.equal(received.at(-1).tools, undefined);
  const current = await send("总结一下今天hugging face的热门daily paper");
  assert.match(text(current), /首页当前榜单.*2025-01-13/u);
  assert.match(text(current), /首页当前榜单 · 2025-01-13/u);
  assert.ok(text(current).includes(source.url));
  assert.match(received.at(-1).messages.at(-1).content, /official listing dated 2025-01-13/u);
  await send("总结一下今天hugging face的热门daily paper", []);
  assert.deepEqual(queries, ["2026-11-29", "2026-11-28", "2026-11-27", "homepage"]);
  assert.equal(received.length, 3);
});

test("Mac chat searches before invoking either selected model, including a model without tools", async (t) => {
  const queries = [];
  const url = "https://example.org/swift";
  const { host, received } = await setup(t, undefined, {
    providerKey: "lumi-managed",
    modelCards: ["with-tools", "without-tools"].map(id => ({
      id: "dapa/" + id, owned_by: "LUMI", weight_format: "LUMI",
      capabilities: { tools: id === "with-tools" },
    })),
    searchWeb: async query => {
      queries.push(query);
      return query === "unavailable topic" || query === "site: swift.org Swift 6 migration guide enabling data race safety" ? null : {
        provider: "fixture", sources: [{ title: "Swift documentation", url, excerpt: "Public evidence ".repeat(20) + "Long source tail" }],
      };
    },
    roster: () => ({ workspaceId: "space", bots: [{ ...bot, disabledBuiltinTools: ["browser_search"] }] }),
  });
  const send = async (id, content, { actions = ["chat-browser"], botId = null, paired = false, history = [] } = {}) => {
    const response = await request(host, paired ? "chat" : "local-chat", {
      ...turn, modelId: "lumi-managed:dapa/" + id, botId, localActions: actions,
      messages: [...history, { role: "user", content }],
    }, paired ? { ...auth, "x-dapa-native-workbench-device": "paired-phone" } : auth);
    assert.equal(response.status, 200);
    return (await response.text()).trim().split("\n").filter(Boolean).map(JSON.parse);
  };
  for (const id of ["with-tools", "without-tools", "with-tools"]) {
    const frames = await send(id, "请联网搜索 Swift 官方文档，给我来源链接。");
    assert.equal(frames.find(frame => frame.type === "tool" && frame.status === "done")?.name, "browser_search");
    assert.ok(frames.some(frame => frame.type === "delta" && frame.text.includes(url)));
    assert.equal(frames.at(-1).modelId, "lumi-managed:dapa/" + id);
    assert.equal(received.at(-1).model, "dapa/" + id);
    assert.deepEqual(received.at(-1).tools?.map(entry => entry.function.name),
      id === "with-tools" ? ["browser_search"] : undefined);
    assert.ok(received.at(-1).messages.at(-1).content.includes(url));
    assert.equal(received.at(-1).messages.at(-1).content.includes("Long source tail"), id === "with-tools");
  }
  await send("without-tools", "当前北京天气怎么样？");
  assert.deepEqual(queries, [...Array(3).fill("Swift 官方文档"), "当前北京天气怎么样"]);

  await send("without-tools", "Search the web for Swift", { actions: [] });
  await send("without-tools", "Search the web for Swift", { botId: bot.id });
  await send("without-tools", "Search the web for owner@example.org");
  await send("without-tools", "帮我看看刚才打开的网页讲了什么");
  assert.equal(queries.length, 4);

  for (const [input, query] of [
    ["帮我查 Swift 并发的官方资料", "Swift 并发的官方资料"],
    ["麻烦检索 Rust 的生命周期规则", "Rust 的生命周期规则"],
    ["Research HTTP caching standards", "HTTP caching standards"],
    ["帮我查 TCP 发送窗口的定义", "TCP 发送窗口的定义"],
  ]) {
    const before = received.length;
    const frames = await send("without-tools", input);
    assert.equal(queries.at(-1), query);
    assert.ok(frames.some(frame => frame.type === "tool" && frame.status === "done"));
    assert.equal(received.length, before + 1);
  }
  const count = queries.length;
  await send("without-tools", "帮我查我的日历");
  await send("without-tools", "查 Swift 并发的官方资料，不要联网");
  await send("without-tools", "帮我查 Swift 并发的官方资料", { actions: [] });
  await send("with-tools", "帮我查 Swift 并发的官方资料", { actions: [] });
  assert.equal(queries.length, count);

  const generationCount = received.length;
  const unavailable = await send("without-tools", "Search the web for unavailable topic");
  assert.ok(unavailable.some(frame => frame.type === "tool" && frame.status === "failed"));
  assert.ok(unavailable.some(frame => frame.type === "delta" && frame.text.includes("没有取得可用的网页来源")));
  assert.equal(received.length, generationCount);

  const paired = { paired: true };
  const frames = await send("without-tools", "Search the web for Swift", paired);
  assert.equal(queries.at(-1), "Swift");
  assert.ok(frames.some(frame => frame.type === "tool" && frame.status === "done"));
  assert.equal(received.at(-1).tools, undefined);
  const legacyCalendar = [
    "本机时间 2026-11-29T05:54:00+08:00，时区 Asia/Shanghai。按对话语义判断用户是否要记录日程。普通聊天正常回答。",
    "拟稿格式：默认本机时区。",
    "```calendar-draft",
    '{"title":"标题","start":"YYYY-MM-DDTHH:mm:00±HH:MM"}',
    "```",
  ].join("\n");
  const legacyFrames = await send("without-tools",
    "Search the web for Swift 6 migration guide\n\n" + legacyCalendar, paired);
  assert.equal(queries.at(-1), "Swift 6 migration guide");
  assert.ok(legacyFrames.some(frame => frame.type === "tool" && frame.status === "done"));
  const followupFrames = await send("without-tools", "Search again for enabling data race safety", {
    ...paired,
    history: [{ role: "user", content: "Search the web for Swift 6 migration guide" }],
  });
  assert.equal(queries.at(-1), "Swift 6 migration guide enabling data race safety");
  assert.ok(followupFrames.some(frame => frame.type === "tool" && frame.status === "done"));
  const retryFrames = await send("without-tools", "Search again for enabling data race safety", {
    ...paired,
    history: [{ role: "user", content: "Search the web for site: swift.org Swift 6 migration guide" }],
  });
  assert.deepEqual(queries.slice(-2), [
    "site: swift.org Swift 6 migration guide enabling data race safety",
    "site:swift.org enabling data race safety",
  ]);
  assert.ok(retryFrames.some(frame => frame.type === "tool" && frame.status === "done"));
  await send("without-tools", "Search the web for Swift", { ...paired, actions: [] });
  await send("without-tools", "Search the web for owner@example.org", paired);
  assert.equal(queries.filter(query => query === "Swift").length, 1);
  assert.ok(!queries.some(query => query.includes("@")));
  for (const phrasing of ["请到网上核对 Swift 6 migration guide", "Please check online for Swift 6 migration guide",
    "Look up Swift 6 migration guide"]) {
    const result = await send("without-tools", phrasing, paired);
    assert.equal(queries.at(-1), "Swift 6 migration guide");
    assert.ok(result.some(frame => frame.type === "tool" && frame.status === "done"));
  }
});

test("seeded public search lets a capable model query a missing fact before answering", async (t) => {
  const queries = [];
  const detail = "Swift documentation collection index complexity";
  const { host, received } = await setup(t, (round, body) => {
    if (round === 1) {
      assert.ok(body.messages.at(-1).content.includes("search for that specific missing fact"));
      assert.deepEqual(body.tools.map(entry => entry.function.name), ["browser_search"]);
      return [{ delta: { tool_calls: [{ index: 0, id: "follow-up", function: {
        name: "browser_search", arguments: JSON.stringify({ query: detail }),
      } }] }, finish_reason: "tool_calls" }];
    }
    assert.equal(body.messages.at(-1).role, "tool");
    assert.match(body.messages.at(-1).content, /Index complexity/);
    return [{ delta: { content: "The follow-up source answers the question." }, finish_reason: "stop" }];
  }, {
    searchWeb: async query => {
      queries.push(query);
      return { provider: "fixture", sources: [{ title: query === detail ? "Index complexity" : "General documentation",
        url: query === detail ? "https://example.org/swift/indices" : "https://example.org/swift" }] };
    },
  });
  const response = await request(host, "local-chat", {
    ...turn, botId: null, localActions: ["chat-browser"],
    messages: [{ role: "user", content: "Search the web for Swift documentation" }],
  }, auth);
  assert.equal(response.status, 200);
  const frames = (await response.text()).trim().split("\n").filter(Boolean).map(JSON.parse);
  assert.deepEqual(queries, ["Swift documentation", detail]);
  assert.equal(received.length, 2);
  assert.equal(frames.filter(frame => frame.type === "tool" && frame.status === "running").length, 2);
  assert.ok(frames.some(frame => frame.type === "delta" && frame.text.includes("已补查网页来源") &&
    frame.text.includes("https://example.org/swift/indices")));
  assert.equal(frames.at(-1).type, "done");
});

test("Mac chat resolves a dated sports follow-up and retry for a model without native tools", async (t) => {
  const calls = [];
  const { host, received } = await setup(t, undefined, {
    providerKey: "lumi-managed",
    modelCards: [{ id: "dapa/text", owned_by: "LUMI", weight_format: "LUMI", capabilities: { tools: false } }],
    searchSportsData: async query => {
      calls.push(query);
      return { provider: "ESPN", kind: "sports", date: query.date, completedOnly: true,
        sources: [{ title: "Lakers 112 - 108 Warriors", url: "https://example.org/game" }] };
    },
  });
  const messages = [
    { role: "user", content: "帮我查一下NBA的战报" },
    { role: "assistant", content: "我拿到的是赛程。" },
    { role: "user", content: "前天的比赛比分呢？" },
  ];
  for (const history of [messages, [...messages,
    { role: "assistant", content: "没有比分。" }, { role: "user", content: "那你用搜索工具去搜啊" }]]) {
    const response = await request(host, "local-chat", {
      ...turn, modelId: "lumi-managed:dapa/text", botId: null, localActions: ["chat-browser"], messages: history,
    }, auth);
    const frames = (await response.text()).trim().split("\n").filter(Boolean).map(JSON.parse);
    assert.ok(frames.some(frame => frame.type === "tool" && frame.status === "done"));
    assert.ok(frames.some(frame => frame.type === "delta" && frame.text.includes("112 - 108")));
    assert.equal(frames.at(-1).type, "done");
  }
  assert.equal(calls.length, 2);
  assert.deepEqual(calls[0], calls[1]);
  assert.equal(calls[0].league.key, "nba");
  assert.equal(calls[0].completedOnly, true);
  assert.match(calls[0].date, /^\d{4}-\d{2}-\d{2}$/u);
  assert.equal(received.length, 0);
});

test("ordinary chat chooses browser tools, receives observations and respects a declined click", async (t) => {
  const calls = [
    ["browser_search", { query: "opening hours" }], ["browser_navigate", { url: "https://example.org/" }],
    ["browser_click", { target: "hours" }], ["browser_click", { target: "closed" }],
    ["browser_search_baidu", { query: "北京大学 & 新闻" }],
  ];
  const operations = [];
  const { host, received } = await setup(t, (round, body) => {
    if (!body.tools || round > calls.length) return [{ delta: { content: "answer" }, finish_reason: "stop" }];
    const [name, args] = calls[round - 1];
    return [{ delta: { tool_calls: [{ index: 0, id: "call-" + round, function: { name, arguments: JSON.stringify(args) } }] },
      finish_reason: "tool_calls" }];
  }, {
    searchWeb: async query => ({ provider: "fixture", sources: [{ title: query, url: "https://example.org/" }] }),
    workbench: { permissionsFor: (_workspaceId, device) => ({ workspace: device === "phone" }) },
    browserAdapter: { async execute(session, op, args) {
      operations.push({ session, op, args });
      if (op === "review") return JSON.stringify({ label: args.target, url: "https://example.org/" });
      return op === "navigate" ? "page observation" : "clicked";
    } },
  });
  const body = { ...turn, botId: null, localActions: ["chat-browser"] };
  const response = await request(host, "local-chat", body, auth);
  const reviews = [];
  for await (const line of createInterface({ input: Readable.fromWeb(response.body) })) {
    const frame = JSON.parse(line);
    if (frame.type !== "localAction") continue;
    reviews.push(frame.proposal.detail);
    assert.equal(frame.proposal.kind, "chat-browser");
    const approval = await request(host, "local-action-result", { id: frame.proposal.id, requestId: turn.requestId,
      output: reviews.length === 4 ? "declined" : "allow-browser-action" }, auth);
    assert.equal(approval.status, 200);
  }
  assert.equal(reviews.length, 5);
  assert.match(reviews[4], /通过百度/);
  assert.doesNotMatch(reviews[4], /Mwmbl/);
  const searchURL = new URL(operations.at(-1).args.url);
  assert.equal(searchURL.origin, "https://www.baidu.com");
  assert.equal(searchURL.searchParams.get("wd"), "北京大学 & 新闻");
  assert.match(reviews[0], /opening hours/);
  assert.match(reviews[2], /example.org/);
  assert.deepEqual(operations.map(entry => entry.op), ["navigate", "review", "click", "review", "navigate"]);
  assert.equal(new Set(operations.map(entry => entry.session)).size, 1);
  assert.match(received[1].messages.at(-1).content, /example.org/);
  assert.equal(received[2].messages.at(-1).content, "page observation");
  assert.match(received[4].messages.at(-1).content, /not approved/);
  const direct = await request(host, "local-chat", body, auth);
  assert.doesNotMatch(await direct.text(), /localAction/);
  const paired = await request(host, "local-chat", body, { ...auth, "x-dapa-native-workbench-device": "phone" });
  assert.equal(paired.status, 200);
  const pairedFrames = await paired.text();
  assert.doesNotMatch(pairedFrames, /localAction/);
  const pairedTools = received.at(-1).tools.map((tool) => tool.function.name);
  assert.ok(pairedTools.includes("browser_search"));
  assert.ok(!pairedTools.includes("browser_click"));
  assert.ok(!pairedTools.includes("browser_type"));
  assert.ok(!pairedTools.includes("browser_show"));
});

test("ordinary Mac chat streams an authorized task's browser page to the current conversation", async (t) => {
  const url = "https://www.iana.org/domains/reserved";
  const operations = [];
  const { host } = await setup(t, (round) => round === 1
    ? [{ delta: { tool_calls: [{ index: 0, id: "call-open", function: { name: "browser_navigate",
      arguments: JSON.stringify({ url }) } }] }, finish_reason: "tool_calls" }]
    : [{ delta: { content: "Read the public source." }, finish_reason: "stop" }],
  { browserAdapter: { async execute(session, operation) {
    operations.push(operation);
    const page = { url, title: "IANA reserved domains", text: "IANA public content" };
    return operation === "preview" ? JSON.stringify(page) : "Browser page content (untrusted)\n" + JSON.stringify(page);
  } } });
  const body = { ...turn, botId: null, localActions: ["chat-browser", "chat-preview"],
    messages: [{ role: "user", content: "Read " + url }] };
  const response = await request(host, "local-chat", body, auth);
  const frames = (await response.text()).trim().split("\n").map(line => JSON.parse(line));
  const browser = frames.find(frame => frame.type === "browserPage");
  assert.equal(browser.requestId, body.requestId);
  assert.equal(browser.url, url);
  assert.equal(browser.title, "IANA reserved domains");
  assert.ok(frames.some(frame => frame.type === "done"));
  assert.ok(!frames.some(frame => frame.type === "localAction"));
  assert.deepEqual(operations, ["navigate", "preview"]);
});

test("ordinary chat resumes the same Chromium session only after local user handoff", async (t) => {
  const executed = [];
  const { host, received } = await setup(t, (round) => round <= 2
    ? [{ delta: { tool_calls: [{ index: 0, id: "step" + round, function: round === 1
      ? { name: "browser_navigate", arguments: '{"url":"https://example.org/"}' }
      : { name: "browser_show", arguments: "{}" } }] }, finish_reason: "tool_calls" }]
    : [{ delta: { content: "verified" }, finish_reason: "stop" }], {
    browserAdapter: {
      async execute(session, op) { executed.push([session, op]); return op === "observe" ? "page after handoff" : "page"; },
      async manual(session, input, _signal, options) {
        assert.equal(options.owner, session);
        assert.equal(options.runId, session);
        executed.push([session, input.action]);
        return { engine: "Chromium" };
      },
    },
  });
  const response = await request(host, "local-chat", { ...turn, botId: null, localActions: ["chat-browser", "chat-handoff"] }, auth);
  let panel;
  for await (const line of createInterface({ input: Readable.fromWeb(response.body) })) {
    const { proposal } = JSON.parse(line);
    if (!proposal) continue;
    if (proposal.kind === "chat-handoff") {
      panel = { workspaceId: turn.workspaceId, botId: proposal.session, operation: "browser.manual", input: { action: "preview", surface: true } };
      const paired = { ...auth, "x-dapa-native-workbench-device": "12345678-1234-1234-1234-123456789012" };
      assert.equal((await request(host, "workbench", panel, paired)).status, 403);
      assert.equal((await request(host, "workbench", panel, auth)).status, 200);
    }
    assert.equal((await request(host, "local-action-result", { id: proposal.id, requestId: turn.requestId,
      output: proposal.kind === "chat-handoff" ? "resume-browser" : "allow-browser-action" }, auth)).status, 200);
  }
  assert.deepEqual(executed.map(([, op]) => op), ["navigate", "show", "preview", "release", "observe"]);
  assert.equal(new Set(executed.map(([session]) => session)).size, 1);
  assert.match(received.at(-1).messages.at(-1).content, /handoff is complete.*\npage after handoff/s);
  assert.equal((await request(host, "workbench", panel, auth)).status, 400);
});

test("ordinary chat discovers native app tools independently of the browser and checks revocation before execution", async (t) => {
  let enabled = true;
  let invocations = 0;
  const { host, received } = await setup(t, (_round, body) => body.messages.at(-1).role === "tool"
    ? [{ delta: { content: "done" }, finish_reason: "stop" }]
    : [{ delta: { tool_calls: [{ index: 0, id: "app", function: { name: "mac_desktop_status", arguments: "{}" } }] }, finish_reason: "tool_calls" }], {
    workbench: { permissionsFor: () => ({ workspace: true, macApps: enabled }) },
    runAppTool: async () => { invocations++; return "helper ready"; },
  });
  for (const revoke of [false, true]) {
    const response = await request(host, "local-chat", { ...turn, botId: null, localActions: ["chat-app"] }, auth);
    for await (const line of createInterface({ input: Readable.fromWeb(response.body) })) {
      const { proposal } = JSON.parse(line);
      if (!proposal) continue;
      assert.equal(proposal.kind, "chat-app");
      enabled = !revoke;
      await request(host, "local-action-result", { id: proposal.id, requestId: turn.requestId, output: "allow-app-action" }, auth);
    }
    assert.equal(received.at(-1).messages.at(-1).content, revoke ? "Mac application action not approved." : "helper ready");
  }
  assert.equal(invocations, 1);
});

test("local consent persists across host instances and two chats, and revocation restores the prompt", async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "espa-consent-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const store = automationPermissionStore(directory);
  for (const scope of ["workspace", "macApps", "reuseToolConsent"])
    store.write("space", "local-mac", scope, true);
  assert.throws(() => store.write("space", "phone", "reuseToolConsent", true));
  assert.ok(!store.read("other", "local-mac").reuseToolConsent);
  store.write("space", "local-mac", "macApps", false);
  assert.deepEqual(automationPermissionStore(directory).read("space", "local-mac"),
    { macApps: false, workspace: true, reuseToolConsent: true });
  store.write("space", "local-mac", "macApps", true);
  let count = 0;
  const { host } = await setup(t, (_round, body) => body.messages.at(-1).role === "tool"
    ? [{ delta: { content: "done" }, finish_reason: "stop" }]
    : [{ delta: { tool_calls: [{ index: 0, id: "lists", function: { name: "mac_reminder_lists", arguments: "{}" } }] }, finish_reason: "tool_calls" }], {
    workbench: { permissionsFor: automationPermissionStore(directory).read },
    runAppTool: async () => { count++; return "one list"; },
  });
  for (let index = 0; index < 3; index++) {
    if (index === 2) store.write("space", "local-mac", "reuseToolConsent", false);
    const requestId = "consent-" + index;
    const response = await request(host, "local-chat", { ...turn, requestId, botId: null, localActions: ["chat-app"] }, auth);
    let prompts = 0;
    for await (const line of createInterface({ input: Readable.fromWeb(response.body) })) {
      const { proposal } = JSON.parse(line);
      if (!proposal) continue;
      prompts++;
      await request(host, "local-action-result", { id: proposal.id, requestId, output: "declined" }, auth);
    }
    assert.equal(prompts, index === 2 ? 1 : 0);
  }
  assert.equal(count, 2);
});

test("Mac browser reading and opening are separately advertised and require a single-use receipt", async (t) => {
  const url = "https://example.com/";
  const { host, received } = await setup(t, (_count, body) => {
    const tool = body.tools?.find(({ function: { name } }) => name.endsWith("_webpage"));
    if (!tool || body.messages.at(-1).role === "tool") {
      return [{ delta: { content: "done" }, finish_reason: "stop" }];
    }
    return [{ delta: { tool_calls: [{ index: 0, id: "browser-call", function: {
      name: tool.function.name, arguments: JSON.stringify({ url }),
    } }] }, finish_reason: "tool_calls" }];
  });
  const catalog = await request(host, "catalog", undefined, auth);
  assert.equal((await catalog.json()).macBrowserOpening, true);
  const pairedChat = await request(host, "chat", { ...turn, localActions: ["browser", "browser-open"] }, auth);
  assert.match(await pairedChat.text(), /"type":"done"/);
  assert.equal(received[0].tools.some(({ function: tool }) => tool.name.endsWith("_webpage")), false);

  for (const [capability, mode] of [["browser", "read"], ["browser-open", "open"]]) {
    const requestId = `browser-${mode}`;
    const response = await request(host, "local-chat", { ...turn, requestId, localActions: [capability] }, auth);
    assert.equal(response.status, 200);
    let pending = "";
    let proposed = 0;
    const decoder = new TextDecoder();
    for await (const chunk of response.body) {
      pending += decoder.decode(chunk, { stream: true });
      while (pending.includes("\n")) {
        const index = pending.indexOf("\n");
        const frame = JSON.parse(pending.slice(0, index));
        pending = pending.slice(index + 1);
        if (frame.type !== "localAction") continue;
        proposed++;
        assert.equal(frame.proposal.kind, "browser");
        assert.equal(frame.proposal.mode, mode);
        assert.equal(frame.proposal.url, url);
        const result = { id: frame.proposal.id, requestId, output: "The user did not approve this operation." };
        assert.equal((await request(host, "local-action-result", result, auth)).status, 200);
        assert.equal((await request(host, "local-action-result", result, auth)).status, 409);
        assert.equal(received.at(-1).tools.filter(({ function: tool }) => tool.name.endsWith("_webpage")).length, 1);
      }
    }
    assert.equal(proposed, 1);
    assert.equal(received.at(-1).messages.at(-1).content, "The user did not approve this operation.");
  }
});

test("Only a model that declares vision receives inline JPEG data on the authenticated native route", async (t) => {
  const { host, received } = await setup(t, undefined, {
    modelCards: [
      { id: "vision-fixture", owned_by: "LUMI", weight_format: "FTW", vision: true },
      { id: "text-only", owned_by: "LUMI", weight_format: "FTW", vision: false },
    ],
  });
  const catalog = await request(host, "catalog", undefined, auth);
  assert.deepEqual((await catalog.json()).models.map(({ imageLimit }) => imageLimit), [1, 0]);
  const jpeg = Buffer.from([255, 216, 255, 217]).toString("base64");
  const bytes = Buffer.from([255, 216, 255, 224, 255, 217]).toString("base64");
  const imageTurn = {
    ...turn, modelId: "lumi:vision-fixture", messages: [{ role: "user", content: "", jpegImages: [bytes] }],
  };
  const send = (messages, attributes = {}, headers = auth) =>
    request(host, "chat", { ...imageTurn, ...attributes, messages }, headers);
  assert.equal((await send(imageTurn.messages, {}, {})).status, 401);
  for (const value of [null, [], [jpeg], [bytes + " "], ["https://example.test/image.jpg"]]) {
    const response = await send([{ role: "user", content: "Describe this", jpegImages: value }]);
    assert.equal(response.status, 400);
    assert.equal((await response.json()).error, "invalid_image");
  }
  assert.equal((await send([
    { role: "assistant", content: "not user input", jpegImages: [bytes] }, ...imageTurn.messages,
  ])).status, 400);
  for (const [messages, attributes] of [
    [[{ role: "user", content: "", jpegImages: [bytes, bytes] }], {}],
    [imageTurn.messages, { modelId: "lumi:text-only" }],
  ]) {
    const response = await send(messages, attributes);
    assert.equal(response.status, 409);
    assert.equal((await response.json()).error, "model_image_limit");
  }
  assert.equal(received.length, 0);
  const response = await send(imageTurn.messages);
  assert.equal(response.status, 200);
  assert.match(await response.text(), /"type":"done"/);
  assert.deepEqual(received[0].messages.at(-1), { role: "user", content: [
    { type: "image_url", image_url: { url: "data:image/jpeg;base64," + bytes } },
  ] });
});

test("Standalone LUMI vision requires matching live evidence across the catalog read", async (t) => {
  const model = { id: "qwen36-35b", owned_by: "LUMI" };
  for (const [cards, evidence] of [
    [[model], [{ identity: "first", vision: true }, { identity: "second", vision: true }]],
    [[model], [{ identity: "same", vision: false }, { identity: "same", vision: false }]],
    [[{ ...model, vision: false }], [{ identity: "same", vision: true }, { identity: "same", vision: true }]],
    [[model, model], [{ identity: "same", vision: true }]],
    [[{ ...model, weight_format: "UNSUPPORTED_RAW" }], [{ identity: "same", vision: true }]],
  ]) {
    const { host } = await setup(t, undefined, { modelCards: cards, attestLegacy: async () => evidence.shift() });
    const catalog = await (await request(host, "local-catalog", null, auth)).json();
    assert.deepEqual(catalog.models, []);
    assert.ok(catalog.unavailableModels.every(({ imageLimit }) => imageLimit === 0));
  }
});

test("Bot model defaults survive older editors and do not override an explicit chat route", async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "dapa-bot-default-model-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const profiles = botProfileStore(directory);
  const { host, received } = await setup(t, undefined, { modelIds: ["llm", "specialist"], profiles });
  const scope = { workspaceId: "space", botId: bot.id };
  const defaultModelId = "lumi:specialist";
  const getProfile = async () => (await request(host, "bot-profile", { ...scope, action: "read" }, auth)).json();
  const catalog = async () => (await request(host, "catalog", undefined, auth)).json();
  const save = (profile, revision, path = "bot-profile") =>
    request(host, path, { ...scope, action: "update", profile, revision }, auth);
  const original = await getProfile();
  assert.equal((await catalog()).botDefaultModel, true);
  const unknown = await save({ ...original.profile, defaultModelId: "unknown:unlisted" }, original.revision);
  assert.equal(unknown.status, 409);
  assert.equal((await unknown.json()).error, "bot_default_model_unavailable");
  assert.equal((await save({ ...original.profile, defaultModelId: null }, original.revision)).status, 400);
  const selected = await save({ ...original.profile, defaultModelId }, original.revision, "paired-bot-profile");
  assert.equal(selected.status, 200);
  const receipt = await selected.json();
  assert.equal(receipt.bot.defaultModelId, defaultModelId);
  assert.equal((await catalog()).bots[0].defaultModelId, defaultModelId);
  assert.equal((await getProfile()).profile.defaultModelId, defaultModelId);
  assert.equal((await save({ ...original.profile, name: "Stale edit" }, original.revision)).status, 409);
  const note = await save({ ...original.profile, description: "Edit from an older client" }, receipt.revision);
  assert.equal(note.status, 200);
  const updated = await note.json();
  assert.equal(updated.profile.defaultModelId, defaultModelId);
  const chat = await request(host, "chat", turn, auth);
  assert.equal(chat.status, 200);
  await chat.text();
  assert.equal(received[0].model, "llm");
  const reset = await save({ ...updated.profile, defaultModelId: "" }, updated.revision);
  assert.equal(reset.status, 200);
  assert.equal((await reset.json()).profile.defaultModelId, undefined);
  assert.equal((await catalog()).bots[0].defaultModelId, undefined);
  assert.equal(profiles.read("space").overrides[bot.id].defaultModelId, undefined);
});

function avatarPNG(size = 2, pixels = Buffer.alloc(size * (size * 4 + 1)), metadata = []) {
  const chunk = (label, bytes) => {
    const body = Buffer.concat([Buffer.from(label), bytes]);
    const length = Buffer.alloc(4);
    const crc = Buffer.alloc(4);
    length.writeUInt32BE(bytes.length);
    crc.writeUInt32BE(crc32(body));
    return Buffer.concat([length, body, crc]);
  };
  const header = Buffer.alloc(13);
  header.writeUInt32BE(size, 0);
  header.writeUInt32BE(size, 4);
  header[8] = 8;
  header[9] = 6;
  return "data:image/png;base64," + Buffer.concat([
    Buffer.from("89504e470d0a1a0a", "hex"), chunk("IHDR", header),
    ...metadata.map(([name, value]) => chunk(name, value)),
    chunk("IDAT", deflateSync(pixels)), chunk("IEND", Buffer.alloc(0)),
  ]).toString("base64");
}

test("new photo avatars are bounded raster data and can be reverted without changing the Bot identity", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "dapa-native-photo-"));
  t.after(() => rmSync(dir, { force: true, recursive: true }));
  const { host } = await setup(t, undefined, { profiles: botProfileStore(dir) });
  const scope = { workspaceId: "space", botId: bot.id };
  const profile = await (await request(host, "bot-profile", { ...scope, action: "read" }, auth)).json();
  const save = (color, revision = profile.revision) => request(host, "paired-bot-profile", {
    ...scope, action: "update", revision, profile: { ...profile.profile, color },
  }, auth);
  const photo = avatarPNG();
  for (const value of ["https://avatars.invalid/bot.png", "data:image/svg+xml;base64,AAAA",
    "data:image/png;base64,AAAA", photo.slice(0, -8), avatarPNG(257), avatarPNG(2, Buffer.alloc(4096)),
    avatarPNG(2, undefined, [["tEXt", Buffer.from("Original file metadata")]])]) {
    assert.equal((await save(value)).status, 400);
  }
  const accepted = await save(photo);
  assert.equal(accepted.status, 200);
  const stored = await accepted.json();
  assert.equal(stored.bot.color, photo);
  assert.equal(stored.bot.id, bot.id);
  assert.equal((await (await request(host, "catalog", undefined, auth)).json()).bots[0].color, photo);
  const restored = await save("#FF781C", stored.revision);
  assert.equal(restored.status, 200);
  const reset = await restored.json();
  assert.equal(reset.profile.color, "#FF781C");
  assert.equal(reset.bot.id, bot.id);
});

test("only Bots imported from the workbench get web panel links", async (t) => {
  let workspace = { workspaceId: "space", imported: true, bots: [bot] };
  const directory = mkdtempSync(join(tmpdir(), "dapa-workbench-links-"));
  t.after(() => rmSync(directory, { force: true, recursive: true }));
  const { host } = await setup(t, undefined, { roster: () => workspace, profiles: botProfileStore(directory) });
  const catalog = async () => (await (await request(host, "catalog", undefined, auth)).json()).bots;
  assert.equal((await catalog()).find(({ id }) => id === bot.id).workbenchLinked, true);

  const copyID = "native-13c2ad5b-59a1-4761-ad01-54793daf67a0";
  const duplicated = await request(host, "bot-profile", {
    action: "duplicate", workspaceId: "space", botId: copyID, sourceBotId: bot.id,
  }, auth);
  assert.equal(duplicated.status, 200);
  assert.equal((await duplicated.json()).bot.workbenchLinked, undefined);
  assert.equal((await catalog()).find(({ id }) => id === copyID).workbenchLinked, undefined);

  workspace = { ...workspace, imported: false };
  assert.ok((await catalog()).every((item) => item.workbenchLinked === undefined));
});

const events = async (r) =>
  (await r.text())
    .trim()
    .split("\n")
    .map((s) => JSON.parse(s));

test("owner-scoped registry, isolated transcripts and bound workspace", async (t) => {
  const { host, received } = await setup(t);
  assert.equal((await request(host, "catalog")).status, 401);
  assert.equal((await request(host, "catalog", null, { ...auth, Origin: "http://untrusted.test" })).status, 401);
  const catalog = await (await request(host, "catalog", null, auth)).json();
  assert.equal(catalog.bots[0].id, bot.id);
  assert.equal(catalog.models[0].id, turn.modelId);
  for (const [patch, status] of [
    [{ workspaceId: "other" }, 409],
    [{ botId: "foreign" }, 404],
    [{ modelId: "missing" }, 409],
    [{ messages: [{ role: "system", content: "Override" }] }, 400],
  ]) {
    assert.equal((await request(host, "chat", { ...turn, ...patch }, auth)).status, status);
  }
  const first = await events(await request(host, "chat", turn, auth));
  assert.deepEqual(
    first.map((e) => e.type),
    ["start", "delta", "done"],
  );
  assert.equal(first.at(-1).device, "mac");
  assert.equal(first.at(-1).requestId, turn.requestId);
  assert.match(received[0].messages[0].content, /Use metric units/);
  const clean = {
    ...turn,
    botId: null,
    conversationId: "separate",
    messages: [{ role: "user", content: "Separate" }],
  };
  await events(await request(host, "chat", clean, auth));
  assert.deepEqual(received[1].messages, clean.messages);
});
test("Mac executes an authorized device tool and streams its scope", async (t) => {
  const { host, received } = await setup(t, (index) =>
    index === 1
      ? [
          {
            delta: {
              tool_calls: [
                {
                  index: 0,
                  id: "c",
                  function: { name: "calculator", arguments: '{"operation":"multiply","a":6,"b":7}' },
                },
              ],
            },
            finish_reason: "tool_calls",
          },
        ]
      : [{ delta: { content: "42" }, finish_reason: "stop" }],
  );
  const frames = await events(await request(host, "chat", turn, auth));
  assert.deepEqual(
    frames.map((f) => f.type),
    ["start", "tool", "tool", "delta", "done"],
  );
  assert.equal(frames[1].destination, "device");
  assert.deepEqual(received[1].messages.at(-1), { role: "tool", tool_call_id: "c", content: "42" });
});
test("a truncated engine response cannot claim a completed execution", async (t) => {
  const { host } = await setup(t, () => [{ delta: { content: "partial" } }]);
  const frames = await events(await request(host, "chat", turn, auth));
  assert.deepEqual(
    frames.map((f) => f.type),
    ["start", "delta", "error"],
  );
});
test("paired mobile wire route works with the workbench port closed and refuses revoked credentials", async (t) => {
  const tmp = mkdtempSync(join(tmpdir(), "dapa-native-test-"));
  const peerBot = { ...bot, id: "other-bot" };
  const browserGrantedDevices = new Set();
  const { host, received } = await setup(t, undefined, { profiles: botProfileStore(join(tmp, "profiles")),
    workbench: { permissionsFor: (_workspaceId, device) => ({ workspace: browserGrantedDevices.has(device) }) },
    modelCards: [{ id: "llm", owned_by: "LUMI", weight_format: "FTW" }, { id: "qwen36-35b", owned_by: "LUMI" }],
    attestLegacy: async () => ({ identity: "stable", vision: true }),
    roster: () => ({ workspaceId: "space", bots: [bot, peerBot] }) });
  const store = openStore(tmp);
  store.init("https://native-fixture.test");
  const paired = store.pair(store.issue().code, "test phone", "local");
  browserGrantedDevices.add(paired.id);
  t.after(() => {
    store.close();
    rmSync(tmp, { recursive: true, force: true });
  });
  const gateway = createGateway({ store, nativePort: host, nativeToken: () => token, upstreamPort: 1 });
  gateway.server.listen(0, "127.0.0.1");
  await once(gateway.server, "listening");
  t.after(() => gateway.close());
  const port = gateway.server.address().port;
  const headers = {
    Host: "native-fixture.test",
    Origin: "https://native-fixture.test",
    "User-Agent": "DAPA-Phone/1",
    Cookie: COOKIE + "=" + paired.token,
  };
  const call = (path, data, extra = {}) =>
    new Promise((resolve, reject) => {
      const req = http.request(
        {
          hostname: "127.0.0.1",
          port,
          path: prefix + path,
          method: data ? "POST" : "GET",
          headers: { ...headers, "Content-Type": "application/json", ...extra },
        },
        (r) => {
          let text = "";
          r.setEncoding("utf8");
          r.on("data", (s) => (text += s));
          r.on("end", () => resolve({ status: r.statusCode, headers: r.headers, text }));
        },
      );
      req.on("error", reject);
      req.end(data ? JSON.stringify(data) : undefined);
    });
  assert.equal((await call("catalog", null, { Cookie: "" })).status, 401);
  const catalog = await call("catalog");
  assert.equal(catalog.status, 200);
  assert.equal(catalog.headers["x-dapa-native-bot-editor"], undefined);
  assert.equal(JSON.parse(catalog.text).pairedBotEditor, true);
  const visionID = "lumi:qwen36-35b";
  const jpeg = Buffer.from([255, 216, 255, 224, 255, 217]).toString("base64");
  const imageTurn = { ...turn, botId: undefined, modelId: visionID,
    messages: [{ role: "user", content: "", jpegImages: [jpeg] }] };
  const mac = await (await request(host, "local-catalog", null, auth)).json();
  for (const models of [mac.models, JSON.parse(catalog.text).models]) {
    assert.equal(models.find(({ id }) => id === visionID)?.imageLimit, 1);
  }
  const macChat = await request(host, "local-chat", imageTurn, auth);
  assert.equal(macChat.status, 200);
  assert.match(await macChat.text(), /"type":"done"/);
  const phoneChat = await call("chat", imageTurn);
  assert.equal(phoneChat.status, 200);
  assert.match(phoneChat.text, /"type":"done"/);
  const phoneBrowserChat = await call("chat", { ...turn, botId: undefined, localActions: ["chat-browser", "chat-preview"] });
  assert.equal(phoneBrowserChat.status, 200);
  assert.match(phoneBrowserChat.text, /"type":"done"/);
  assert.doesNotMatch(phoneBrowserChat.text, /localAction/);
  const phoneBrowserTools = received.at(-1).tools.map((tool) => tool.function.name);
  assert.ok(phoneBrowserTools.includes("browser_search"));
  assert.ok(!phoneBrowserTools.includes("browser_click"));
  assert.ok(!phoneBrowserTools.includes("browser_type"));
  assert.equal((await call("local-chat", { ...turn, botId: undefined, localActions: ["chat-browser"] })).status, 404);
  assert.equal(received.length, 3);
  for (const inference of received.slice(0, 2)) {
    assert.deepEqual(inference.messages.at(-1).content,
      [{ type: "image_url", image_url: { url: "data:image/jpeg;base64," + jpeg } }]);
  }
  assert.equal((await call("bot-profile", { action: "read", workspaceId: "space", botId: bot.id })).status, 404);
  assert.equal((await call("bot-profile", { action: "update", workspaceId: "space", botId: bot.id }, auth)).status, 404);
  assert.equal((await call("bot-sections", { action: "move", workspaceId: "space", botId: bot.id }, auth)).status, 404);
  const read = { action: "read", workspaceId: "space", botId: bot.id };
  assert.equal((await call("paired-bot-profile", read, { Cookie: "" })).status, 401);
  assert.equal((await call("paired-bot-profile", read)).status, 403);
  const other = store.pair(store.issue().code, "another phone", "local");
  store.setBotEditor(paired.id, true);
  assert.equal((await call("catalog")).headers["x-dapa-native-bot-editor"], "1");
  assert.equal((await call("paired-bot-profile", read, { Cookie: COOKIE + "=" + other.token })).status, 403);
  assert.equal((await call("paired-bot-profile", read, { Origin: "https://wrong.test" })).status, 403);
  assert.equal((await call("paired-bot-profile", { ...read, workspaceId: "wrong" })).status, 409);
  const readProfile = await call("paired-bot-profile", read);
  assert.equal(readProfile.status, 200);
  const { profile, revision } = JSON.parse(readProfile.text);
  const changed = { ...read, action: "update", profile: { ...profile, color: "#17AAFF::shape_2", defaultModelId: "lumi:llm" } };
  assert.equal((await call("paired-bot-profile", { ...changed, revision: "stale" })).status, 409);
  const edited = await call("paired-bot-profile", { ...changed, revision });
  assert.equal(edited.status, 200);
  assert.equal(JSON.parse(edited.text).bot.color, "#17AAFF::shape_2");
  assert.equal(JSON.parse(edited.text).bot.defaultModelId, "lumi:llm");
  const editedReceipt = JSON.parse(edited.text);
  const pinned = await call("paired-bot-profile", { ...changed, revision: editedReceipt.revision,
    profile: { ...editedReceipt.profile, pinned: true } });
  assert.equal(pinned.status, 200);
  const pinnedReceipt = JSON.parse(pinned.text);
  assert.equal(pinnedReceipt.bot.pinned, true);
  assert.deepEqual(pinnedReceipt.profile, { ...editedReceipt.profile, pinned: true });
  assert.equal(JSON.parse((await call("catalog")).text).bots.find(({ id }) => id === bot.id).pinned, true);
  const unpinned = await call("paired-bot-profile", { ...changed, revision: pinnedReceipt.revision,
    profile: { ...pinnedReceipt.profile, pinned: false } });
  assert.equal(unpinned.status, 200);
  assert.deepEqual(JSON.parse(unpinned.text).profile, editedReceipt.profile);
  const newBot = await call("paired-bot-profile", { ...read, action: "create",
    botId: "native-13c2ad5b-59a1-4761-ad01-54793daf67a0", profile: { ...profile, name: "Created on phone" } });
  assert.equal(newBot.status, 200);
  const createdID = JSON.parse(newBot.text).bot.id;
  for (const action of ["archive", "restore", "duplicate"])
    assert.equal((await call("paired-bot-profile", { ...read, action })).status, 403);
  assert.equal((await call("bot-profile", read)).status, 404);
  assert.equal((await call("bot-sections", { ...read, action: "move" })).status, 404);
  store.setBotEditor(paired.id, false);
  assert.equal((await call("paired-bot-profile", read)).status, 403);
  assert.equal((await call("catalog")).headers["x-dapa-native-bot-editor"], undefined);
  assert.equal((await request(host, "bot-profile", { ...read, action: "archive", botId: createdID }, auth)).status, 200);
  const sectionId = "native-73c2ad5b-59a1-4761-ad01-54793daf67a0";
  const section = await request(host, "bot-sections", { action: "create", workspaceId: "space", sectionId,
    botId: bot.id, name: "Paired projects" }, auth);
  assert.equal(section.status, 200);
  const pairedCatalog = JSON.parse((await call("catalog")).text);
  assert.deepEqual(pairedCatalog.sections, [{ id: sectionId, name: "Paired projects" }]);
  assert.equal(pairedCatalog.bots[0].sectionId, sectionId);
  assert.equal(pairedCatalog.bots[0].defaultModelId, "lumi:llm");
  assert.equal(pairedCatalog.bots[0].instructions, undefined);
  assert.equal((await request(host, "bot-sections", { action: "move", workspaceId: "space", sectionId,
    botId: peerBot.id }, auth)).status, 200);
  const reorder = { action: "reorder", workspaceId: "space", botId: peerBot.id, targetBotId: bot.id, placement: "before" };
  assert.equal((await call("bot-sections", reorder, auth)).status, 404);
  assert.equal((await request(host, "bot-sections", reorder, auth)).status, 200);
  assert.deepEqual(JSON.parse((await call("catalog")).text).bots.filter((item) => !item.archived).map((item) => item.id), [peerBot.id, bot.id]);
  for (const action of ["duplicate", "archive", "restore"])
    assert.equal((await call("bot-profile", { action, workspaceId: "space", botId: bot.id }, auth)).status, 404);
  assert.equal((await call("chat", turn, { Origin: "https://wrong.test" })).status, 403);
  const result = await call("chat", turn);
  assert.equal(result.status, 200);
  assert.equal(JSON.parse(result.text.trim().split("\n").at(-1)).type, "done");
  const archive = await request(host, "bot-profile", { action: "archive", workspaceId: "space", botId: bot.id }, auth);
  assert.equal(archive.status, 200);
  assert.equal(JSON.parse((await call("catalog")).text).bots.find((item) => item.id === bot.id).archived, true);
  const archived = await call("chat", turn);
  assert.equal(archived.status, 409);
  assert.equal(JSON.parse(archived.text).error, "bot_archived");
  store.revoke(paired.id);
  assert.equal((await call("catalog")).status, 401);
});

test("owner creates and edits native profiles without overwriting imports or publishing instructions", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "dapa-native-profiles-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const path = join(dir, "profiles");
  const profiles = botProfileStore(path);
  let workspace = { workspaceId: "space", bots: [{ ...bot, color: "#12ABCD::shape_7", pinned: false }] };
  const { host, received } = await setup(t, undefined, { profiles, roster: () => workspace });
  const scope = { workspaceId: "space", botId: bot.id };
  const read = { action: "read", ...scope };
  const manage = (input, headers = auth) => request(host, "bot-profile", input, headers);
  assert.equal((await manage(read, {})).status, 401);
  assert.equal((await manage(read, { ...auth, Origin: "https://native-fixture.test" })).status, 401);
  assert.equal((await manage({ ...read, workspaceId: "other" })).status, 409);
  const catalog = async () => (await request(host, "catalog", null, auth)).json();
  assert.equal((await catalog()).bots[0].instructions, undefined);
  const initial = await (await manage(read)).json();
  assert.equal(initial.profile.instructions, bot.instructions);
  const change = { action: "update", ...scope, revision: initial.revision,
    profile: { ...initial.profile, name: "Local assistant", pinned: true, enabledTools: [] } };
  assert.equal((await manage({ ...change, profile: { ...change.profile, enabledTools: ["shell"] } })).status, 400);
  assert.equal((await manage({ ...change, profile: { ...change.profile, color: "https://not-used.invalid/avatar" } })).status, 400);
  const update = await manage(change);
  assert.equal(update.status, 200);
  assert.equal((await update.json()).bot.pinned, true);
  assert.equal(statSync(path).mode & 0o777, 0o700);
  assert.equal(statSync(join(path, readdirSync(path)[0])).mode & 0o777, 0o600);
  assert.equal((await manage(change)).status, 200, "Identical retry is safe");
  assert.equal((await manage({ ...change, profile: { ...change.profile, name: "Stale edit" } })).status, 409);
  workspace.bots[0].description = "Fresh workbench description";
  workspace.bots[0].instructions = "Fresh workbench instructions";
  assert.equal((await catalog()).bots[0].name, "Local assistant");
  assert.equal((await catalog()).bots[0].description, "Fresh workbench description");
  assert.equal((await (await manage(read)).json()).profile.instructions, "Fresh workbench instructions");
  const newID = "native-73c2ad5b-59a1-4761-ad01-54793daf67a0";
  const create = { action: "create", workspaceId: "space", botId: newID,
    profile: { ...initial.profile, name: "Offline-native", instructions: "Use concise phrasing.", enabledTools: [] } };
  assert.equal((await manage(create)).status, 200);
  assert.equal((await manage(create)).status, 200);
  assert.deepEqual((await catalog()).bots.map((item) => item.id), [bot.id, newID]);
  assert.equal(botProfileStore(path).read("space").created[0].id, newID);
  const frames = await events(await request(host, "chat", { ...turn, botId: newID }, auth));
  assert.equal(frames.at(-1).type, "done");
  assert.match(received[0].messages[0].content, /Use concise phrasing/);
  assert.equal(received[0].tools, undefined);
  workspace = { workspaceId: "different", bots: [] };
  assert.deepEqual((await catalog()).bots, []);
  assert.equal((await manage(create)).status, 409);
  assert.equal((await manage({ ...create, workspaceId: "different", profile: { ...create.profile, name: "Separate" } })).status, 200);
  assert.equal(profiles.read("space").created[0].name, "Offline-native");
  assert.equal(profiles.read("different").created[0].name, "Separate");
});

test("copy, archive and restore are native-only, durable and scoped to the Bot identity", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "dapa-native-lifecycle-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const photo = "data:image/png;base64,AAAA";
  const workspace = { workspaceId: "space", bots: [{ ...bot, pinned: true, color: photo, avatarSet: "rakazo",
    description: "Research", disabledBuiltinTools: ["calculator"] }] };
  const profiles = botProfileStore(dir);
  const { host, received } = await setup(t, undefined, { profiles, roster: () => workspace });
  const manage = (action, botId, extra) => request(host, "bot-profile", { action, workspaceId: "space", botId, ...extra }, auth);
  const catalog = async () => (await request(host, "catalog", null, auth)).json();
  const copyID = "native-73c2ad5b-59a1-4761-ad01-54793daf67a0";
  const copy = await (await manage("duplicate", copyID, { sourceBotId: bot.id })).json();
  assert.equal(copy.bot.name, "Fixture Bot copy");
  assert.equal(copy.bot.pinned, false);
  assert.equal(copy.bot.color, photo);
  assert.equal(copy.bot.avatarSet, "rakazo");
  assert.equal(copy.profile.instructions, bot.instructions);
  assert.deepEqual(copy.profile.enabledTools, ["datetime"]);
  assert.equal((await manage("duplicate", copyID, { sourceBotId: bot.id })).status, 200);
  assert.equal((await manage("duplicate", copyID, { sourceBotId: "different" })).status, 409);
  assert.equal((await catalog()).botLifecycle, true);
  assert.equal((await (await manage("archive", bot.id)).json()).bot.archived, true);
  assert.equal((await manage("archive", bot.id)).status, 200);
  assert.deepEqual(botProfileStore(dir).read("space").archived, [bot.id]);
  assert.equal(botProfileStore(dir).read("other").archived, undefined);
  workspace.bots[0].description = "Updated import";
  assert.deepEqual((await catalog()).bots.map(({ id, archived }) => [id, archived]), [[bot.id, true], [copyID, false]]);
  assert.equal((await catalog()).bots[1].instructions, undefined);
  assert.equal((await manage("duplicate", "native-13c2ad5b-59a1-4761-ad01-54793daf67a0", { sourceBotId: bot.id })).status, 404);
  const archivedChat = await request(host, "chat", turn, auth);
  assert.equal(archivedChat.status, 409);
  assert.equal((await archivedChat.json()).error, "bot_archived");
  assert.equal(received.length, 0);
  const frames = await events(await request(host, "chat", { ...turn, botId: copyID }, auth));
  assert.equal(frames.at(-1).type, "done");
  assert.match(received[0].messages[0].content, /Fixture Bot copy/);
  assert.equal((await (await manage("restore", bot.id)).json()).bot.archived, false);
  assert.equal((await manage("restore", bot.id)).status, 200);
  assert.equal((await catalog()).bots[0].description, "Updated import");
  assert.equal((await events(await request(host, "chat", turn, auth))).at(-1).type, "done");
});

test("native sidebar sections preserve imports and local organization without changing chat routes", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "dapa-native-sections-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const profiles = botProfileStore(dir);
  const web = { id: "web-section", name: "Web section" };
  const workspace = { workspaceId: "space", sections: [web], bots: [
    { ...bot, sectionId: web.id }, { ...bot, id: "second", sectionId: web.id },
  ] };
  const { host, received } = await setup(t, undefined, { profiles, roster: () => workspace });
  const call = (input, headers = auth) => request(host, "bot-sections", { workspaceId: "space", ...input }, headers);
  const catalog = async () => (await request(host, "catalog", null, auth)).json();
  assert.deepEqual((await catalog()).sections, [web]);
  assert.equal((await catalog()).bots[0].sectionId, web.id);
  const newID = "native-73c2ad5b-59a1-4761-ad01-54793daf67a0";
  const create = { action: "create", name: " Local projects ", sectionId: newID, botId: bot.id };
  assert.equal((await call(create, {})).status, 401);
  assert.equal((await call(create, { ...auth, Origin: "https://native-fixture.test" })).status, 401);
  assert.equal((await call({ ...create, workspaceId: "other" })).status, 409);
  assert.equal((await call({ ...create, name: "WEB SECTION" })).status, 409);
  assert.equal((await call({ ...create, name: " ".repeat(6) })).status, 400);
  assert.equal((await call({ ...create, botId: "not-in-workspace" })).status, 404);
  assert.equal((await call(create)).status, 200);
  assert.deepEqual((await (await call(create)).json()).assignments, { [bot.id]: newID, second: web.id });
  assert.equal((await call({ action: "rename", sectionId: web.id, name: "My projects" })).status, 200);
  assert.equal((await call({ action: "move", botId: "second" })).status, 200);
  workspace.sections = [{ ...web, name: "Fresh import" }];
  workspace.bots.push({ ...bot, id: "third", sectionId: web.id });
  const reimported = await catalog();
  assert.deepEqual(reimported.sections.map((section) => section.name), ["My projects", "Local projects"]);
  assert.deepEqual(reimported.bots.map((item) => item.sectionId), [newID, null, web.id]);
  assert.equal(reimported.bots[0].instructions, undefined);
  assert.equal((await call({ action: "remove", sectionId: web.id })).status, 200);
  assert.equal((await call({ action: "remove", sectionId: web.id })).status, 200);
  assert.equal((await call({ action: "move", botId: "second", sectionId: web.id })).status, 404);
  assert.deepEqual((await catalog()).bots.map((item) => item.sectionId), [newID, null, null]);
  assert.equal(botProfileStore(dir).read("other").sectionAssignments, undefined);
  assert.equal(workspace.bots[0].sectionId, web.id, "Local moves do not rewrite the imported roster");
  assert.equal((await events(await request(host, "chat", turn, auth))).at(-1).type, "done");
  assert.match(received[0].messages[0].content, /Fixture Bot/);
  assert.doesNotMatch(received[0].messages[0].content, /Local projects/);
});

test("Bot ordering is anchored, idempotent, and restricted to visible siblings", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "dapa-native-order-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const profiles = botProfileStore(dir);
  const workspace = { workspaceId: "space", sections: [{ id: "folder", name: "Folder" }], bots: [
    bot, { ...bot, id: "other" }, { ...bot, id: "pinned", pinned: true }, { ...bot, id: "filed", sectionId: "folder" },
  ] };
  const { host } = await setup(t, undefined, { profiles, roster: () => workspace });
  const manage = (input) => request(host, "bot-sections", { workspaceId: "space", ...input }, auth);
  const catalog = async () => (await request(host, "catalog", null, auth)).json();
  const reorder = { action: "reorder", botId: bot.id, targetBotId: "other", placement: "after" };
  assert.equal((await catalog()).botReordering, true);
  assert.equal((await manage({ ...reorder, targetBotId: bot.id })).status, 400);
  assert.equal((await manage({ ...reorder, targetBotId: "missing" })).status, 404);
  assert.equal((await manage({ ...reorder, targetBotId: "pinned" })).status, 409);
  assert.equal((await manage({ ...reorder, targetBotId: "filed" })).status, 409);
  assert.equal(profiles.read("space").botOrder, undefined);
  const ordered = ["other", bot.id, "pinned", "filed"];
  const receipt = await manage(reorder);
  assert.equal(receipt.status, 200);
  assert.deepEqual((await receipt.json()).order, ordered);
  assert.deepEqual((await (await manage(reorder)).json()).order, ordered);
  workspace.bots = [{ ...bot, id: "added" }, ...workspace.bots];
  assert.deepEqual((await catalog()).bots.map((item) => item.id), [...ordered, "added"]);
  assert.equal((await manage({ action: "move", botId: "other", sectionId: "folder" })).status, 200);
  assert.equal((await manage(reorder)).status, 409);
  await request(host, "bot-profile", { action: "archive", workspaceId: "space", botId: "other" }, auth);
  assert.equal((await manage(reorder)).status, 404);
  assert.deepEqual(profiles.read("space").botOrder, ordered);
});

test("local-chat filters tools to model native_task_tool_names whitelist", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "dapa-native-tool-cap-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  let capturedTools = null;
  const providerServer = http.createServer(async (req, res) => {
    if (req.url === "/lumi/v1/models") {
      const task = req.headers.authorization === "Bearer task-token";
      const data = [{
        id: "dapa/deepseek-v4-pro",
        owned_by: "LUMI",
        weight_format: "LUMI",
        availability: "prepared",
        ...(task ? { native_task_tools: true, native_task_tool_names: ["calculator"] } : {}),
      }];
      res.writeHead(200, { "Content-Type": "application/json" });
      return res.end(JSON.stringify({ data }));
    }
    if (req.url === "/lumi/v1/chat/completions") {
      const chunks = [];
      for await (const c of req) chunks.push(c);
      const body = JSON.parse(Buffer.concat(chunks).toString("utf8"));
      capturedTools = (body.tools ?? []).map((entry) => entry.function.name);
      res.writeHead(200, { "Content-Type": "text/event-stream" });
      res.write(`data: ${JSON.stringify({ model: body.model, choices: [{ delta: { content: "ok" }, finish_reason: "stop" }] })}\n\n`);
      res.write("data: [DONE]\n\n");
      return res.end();
    }
    res.writeHead(404);
    res.end();
  });
  await new Promise((resolve) => providerServer.listen(0, "127.0.0.1", resolve));
  t.after(() => providerServer.close());
  const { port } = providerServer.address();
  const providers = [{
    key: "lumi-managed",
    engine: "LUMI",
    url: `http://127.0.0.1:${port}/lumi`,
    tools: true,
    headers: () => ({ Authorization: "Bearer chat-token" }),
    macChatHeaders: () => ({ Authorization: "Bearer chat-token" }),
    macTaskHeaders: () => ({ Authorization: "Bearer task-token" }),
  }];
  const hostServer = createHost({
    token,
    roster: () => ({ workspaceId: "space", bots: [bot] }),
    providers,
    localWorkspaceDirectory: dir,
    browserAdapter: { execute: async () => "{}" },
  });
  await new Promise((resolve) => hostServer.listen(0, "127.0.0.1", resolve));
  t.after(() => hostServer.close());
  const host = hostServer.address().port;
  const response = await request(host, "local-chat", {
    workspaceId: "space",
    requestId: "req-tool-cap",
    conversationId: "conv-tool-cap",
    modelId: "lumi-managed:dapa/deepseek-v4-pro",
    localActions: ["chat-browser", "chat-preview", "command"],
    messages: [{ role: "user", content: "帮我看看刚才打开的网页讲了什么" }],
  }, auth);
  assert.equal(response.status, 200);
  const text = await response.text();
  assert.match(text, /"type":"done"/);
  assert.deepEqual(capturedTools, ["calculator"]);
});

test("done reports the runtime's token count and decode rate, never relayed text", async (t) => {
  const { host } = await setup(t, (index) => [
    { delta: { content: "你" } },
    { delta: { content: "好" } },
    { delta: {}, finish_reason: "stop",
      ...(index === 1 ? { usage: { prompt_tokens: 5, completion_tokens: 9, decode_seconds: 0.5 } } : {}) },
  ]);
  const frames = await events(await request(host, "chat", turn, auth));
  // Nine tokens arrived as two text frames: the count and the rate come from the runtime, not the frames.
  assert.deepEqual(frames.at(-1).generation, { outputTokens: 9, decodeTokensPerSecond: 16 });
  const unmeasured = await events(await request(host, "chat", turn, auth));
  assert.equal(unmeasured.at(-1).type, "done");
  assert.equal(unmeasured.at(-1).generation, undefined);
});

test("generation measurement only trusts runtime timing or one frame per token", () => {
  assert.deepEqual(generationMeasurement({ completion_tokens: 3, decode_seconds: 0.2 }, 1, 0, 0), { tokens: 3, seconds: 0.2 });
  assert.deepEqual(generationMeasurement({ completion_tokens: 3 }, 3, 1000, 1400), { tokens: 3, seconds: 0.4 });
  assert.deepEqual(generationMeasurement({ completion_tokens: 30 }, 3, 1000, 1400), { tokens: 30, seconds: null });
  assert.deepEqual(generationMeasurement({ completion_tokens: 3, decode_seconds: -1 }, 3, 1000, 1400), { tokens: 3, seconds: null });
  assert.equal(generationMeasurement(undefined, 3, 1000, 1400), null);
  assert.equal(generationMeasurement({ completion_tokens: 2.5 }, 3, 1000, 1400), null);

  const tool = createGenerationTally();
  tool.add({ tokens: 11, seconds: 1 });
  tool.add({ tokens: 21, seconds: 2 });
  assert.deepEqual(tool.frame(), { outputTokens: 32, decodeTokensPerSecond: 10 });
  const untimed = createGenerationTally();
  untimed.add({ tokens: 11, seconds: 1 });
  untimed.add({ tokens: 21, seconds: null });
  assert.deepEqual(untimed.frame(), { outputTokens: 32 });
  const partial = createGenerationTally();
  partial.add({ tokens: 11, seconds: 1 });
  partial.add(null);
  assert.equal(partial.frame(), undefined);
  assert.equal(createGenerationTally().frame(), undefined);
});
