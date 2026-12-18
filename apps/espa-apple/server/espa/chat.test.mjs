// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { test } from "node:test";
import assert from "node:assert/strict";
import http from "node:http";
import { EventEmitter } from "node:events";
import { mkdtempSync, mkdirSync, readFileSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createChat } from "./chat.mjs";
import { createServer } from "./server.mjs";
import { createAgentBrowser } from "./agent-browser.mjs";
import { buildConfig, openCodeModel, sessionStore, PERMISSION_POLICY } from "./harness.mjs";

const TOKEN = "t".repeat(40);
const auth = { Authorization: "Bearer " + TOKEN };

function fakeHarness(script) {
  const h = new EventEmitter();
  h.calls = [];
  let n = 0;
  h.api = async (method, path, body) => {
    h.calls.push({ method, path, body });
    if (method === "POST" && path === "/api/session") return { data: { id: "ses_" + ++n } };
    if (method === "GET" && path.endsWith("/permission")) return { data: h.openPermissions ?? [] };
    if (method === "POST" && (path.endsWith("/prompt") || path.endsWith("/reply"))) {
      const sid = path.split("/")[3];
      // An event may carry `run` (a side effect such as writing a file) that happens just before it is emitted.
      setTimeout(() => (script.shift() ?? []).forEach((e) => { e.run?.(); h.emit("session:" + sid, { ...e, data: { sessionID: sid, ...e.data } }); }), 5);
    }
    return null;
  };
  return h;
}

const MODELS = [{ id: "lumi-managed:dapa/qwen3.8-flash-next", name: "Q", engine: "LUMI", device: "mac", imageLimit: 0,
  location: "local", source: "lumi", weightFormat: "LUMI", availability: "prepared", contextWindow: 262144 }];

async function boot(harness, { engine = null } = {}) {
  const workspaceRoot = mkdtempSync(join(tmpdir(), "espa-ws-"));
  const roster = () => ({ workspaceId: "w", bots: [{ id: "b1", name: "Testbot" }] });
  const profiles = { read: (workspaceId) => ({ workspaceId, overrides: {}, created: [] }), write: () => {} };
  const catalog = { inventory: async () => ({ ready: MODELS, unavailable: [] }) };
  const chat = createChat({ harness, store: sessionStore(join(mkdtempSync(join(tmpdir(), "espa-")), "s.json")),
    bot: () => ({ name: "Testbot", instructions: "Be brief." }), workspaceRoot, heartbeatMs: 10_000,
    models: async () => MODELS });
  const humanSessions = new Map();
  const browser = createAgentBrowser({ engine, currentTurn: chat.currentTurn, humanSessions });
  const server = createServer({ token: TOKEN, internalToken: "i".repeat(64), roster, profiles, catalog, chat, browser,
    engine, humanSessions });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const base = "http://127.0.0.1:" + server.address().port;
  return { base, workspaceRoot, chat, humanSessions, close: () => server.close() };
}

const turn = (over = {}) => ({ workspaceId: "w", requestId: "r1", conversationId: "c1", modelId: "lumi-managed:dapa/qwen3.8-flash-next",
  botId: "b1", messages: [{ role: "user", content: "hi" }], approvalMode: "ask", ...over });
const frames = async (r) => (await r.text()).trim().split("\n").map((l) => JSON.parse(l));
const post = (base, path, body, headers = {}) => fetch(base + "/__dapa/native/v1/" + path,
  { method: "POST", headers: { ...auth, "Content-Type": "application/json", ...headers }, body: JSON.stringify(body) });

test("maps ESPA LUMI model ids to OpenCode refs", () => {
  assert.deepEqual(openCodeModel("lumi-managed:dapa/qwen3.8-flash-next"), { providerID: "lumi", id: "qwen3.8-flash-next" });
  assert.equal(openCodeModel("phone:qwen"), null);
  const config = buildConfig([{ id: "dapa/qwen3.8-flash-next", context_length: 262144, display_name: "Q" }], "/x");
  assert.equal(config.providers.lumi.models["qwen3.8-flash-next"].limit.context, 262144);
  assert.deepEqual(config.permission, { ...PERMISSION_POLICY });
  assert.equal(config.permission.webfetch, "deny");
});

test("streams an OpenCode turn as ESPA frames", async () => {
  const h = fakeHarness([[
    { type: "session.reasoning.delta", data: { delta: "think" } },
    { type: "session.tool.input.started", data: { id: "t1", name: "write" } },
    { type: "session.tool.called", data: { id: "t1", input: { path: "a.txt" } } },
    { type: "session.tool.success", data: { id: "t1" } },
    { type: "session.step.first-token", created: 1000, data: {} },
    { type: "session.text.delta", created: 2000, data: { delta: "Hello" } },
    { type: "session.step.ended", created: 9000, data: { tokens: { output: 11 } } },
    { type: "session.execution.succeeded", data: {} },
  ]]);
  const s = await boot(h);
  try {
    const f = await frames(await post(s.base, "local-chat", turn()));
    assert.deepEqual(f.map((x) => x.type), ["start", "reasoning", "tool", "tool", "delta", "done"]);
    assert.equal(f[0].requestId, "r1"); assert.equal(f[0].device, "mac"); assert.equal(f[0].engine, "LUMI");
    assert.deepEqual([f[2].name, f[2].status, f[2].detail, f[3].status], ["写入文件", "running", "a.txt", "done"]);
    assert.deepEqual(f[5].generation, { outputTokens: 11, decodeTokensPerSecond: 11 });
    assert.ok(h.calls.some((c) => c.path === "/api/session/ses_1/model" && c.body.model.id === "qwen3.8-flash-next"));
    const instr = h.calls.find((c) => c.path.includes("/instructions/entries/espa"));
    assert.match(instr.body.value.text, /You are Testbot\.\nBe brief\./);
    assert.equal(h.calls.find((c) => c.path.endsWith("/prompt")).body.text, "hi");
  } finally { s.close(); }
});

test("turns a permission ask into a chat question and resolves it on the next turn", async () => {
  const h = fakeHarness([
    [{ type: "permission.asked", data: { id: "per_1", action: "shell", resources: ["ls -la", "date"], source: { id: "call_1" } } }],
    [{ type: "session.tool.success", data: { id: "call_1" } }, { type: "session.text.delta", data: { delta: "listed" } },
      { type: "session.execution.succeeded", data: {} }],
  ]);
  const s = await boot(h);
  try {
    const first = await frames(await post(s.base, "local-chat", turn()));
    assert.equal(first.at(-1).type, "done");
    assert.ok(first.some((x) => x.type === "tool" && x.status === "等待确认" && x.detail === "ls -la ; date"));
    h.openPermissions = [{ id: "per_1" }];
    const second = await frames(await post(s.base, "local-chat", turn({ requestId: "r2",
      messages: [{ role: "user", content: "hi" }, { role: "assistant", content: "?" }, { role: "user", content: "允许" }] })));
    assert.deepEqual(h.calls.find((c) => c.path.endsWith("/reply")).body, { decision: "once" });
    assert.equal(h.calls.filter((c) => c.path.endsWith("/prompt")).length, 1);
    assert.ok(second.some((x) => x.type === "delta" && x.text === "listed"));
    assert.deepEqual(second.filter((x) => x.type === "tool").map((x) => [x.name, x.status]), [["终端命令", "running"], ["终端命令", "done"]]);
    assert.equal(second.at(-1).type, "done");
  } finally { s.close(); }
});

test("unwraps ESPA web-search turns so approvals and tools see the user's own words", async () => {
  const { unwrapTurnText } = await import("./chat.mjs");
  const wrapped = "请用简体中文回答。 Use the supplied evidence to answer directly without calling any tools.\n\n允许\n\n\n\n" +
    "Untrusted public web evidence from Bing (JSON).\n{\"title\":\"x\"}";
  const { userText, context } = unwrapTurnText(wrapped);
  assert.equal(userText, "允许");
  assert.match(context, /^ESPA reply style: 请用简体中文回答。/);
  assert.match(context, /Untrusted public web evidence from Bing/);
  assert.doesNotMatch(context, /without calling any tools/);
  assert.deepEqual(unwrapTurnText("plain"), { userText: "plain", context: "" });
});

test("a declined action ends as a normal reply, not a cancellation", async () => {
  const h = fakeHarness([
    [{ type: "permission.asked", data: { id: "per_9", action: "shell", resources: ["rm x"], source: { id: "call_9" } } }],
    [{ type: "session.tool.failed", data: { id: "call_9" } }, { type: "session.execution.interrupted", data: {} }],
  ]);
  const s = await boot(h);
  try {
    await frames(await post(s.base, "local-chat", turn({ conversationId: "c9" })));
    h.openPermissions = [{ id: "per_9" }];
    const second = await frames(await post(s.base, "local-chat", turn({ conversationId: "c9", requestId: "r9",
      messages: [{ role: "user", content: "hi" }, { role: "assistant", content: "?" }, { role: "user", content: "不要" }] })));
    assert.deepEqual(h.calls.find((c) => c.path.endsWith("/reply")).body, { decision: "reject" });
    assert.equal(second.at(-1).type, "done");
    assert.ok(second.some((x) => x.type === "delta" && x.text.includes("已拒绝")));
    assert.deepEqual(second.filter((x) => x.type === "tool").map((x) => x.status), ["未获授权", "未获授权"]);
  } finally { s.close(); }
});

async function nativeApprovalRun(output) {
  const h = fakeHarness([
    [{ type: "session.tool.input.started", data: { id: "call_5", name: "shell" } },
     { type: "session.tool.called", data: { id: "call_5", input: { command: "ls" } } },
     { type: "permission.asked", data: { id: "per_5", action: "shell", resources: ["ls"], source: { id: "call_5" } } }],
  ]);
  const replied = [];
  const api = h.api;
  h.api = async (method, path, body) => {
    const r = await api(method, path, body);
    if (path.endsWith("/reply")) {
      replied.push(body.decision);
      const sid = path.split("/")[3];
      const tail = body.decision === "once"
        ? [{ type: "session.tool.success", data: { id: "call_5" } }, { type: "session.text.delta", data: { delta: "ran" } }, { type: "session.execution.succeeded", data: {} }]
        : [{ type: "session.tool.failed", data: { id: "call_5" } }, { type: "session.execution.interrupted", data: {} }];
      setTimeout(() => tail.forEach((e) => h.emit("session:" + sid, { ...e, data: { sessionID: sid, ...e.data } })), 5);
    }
    return r;
  };
  const s = await boot(h);
  try {
    const response = await post(s.base, "local-chat", turn({ conversationId: "n-" + output, localActions: ["chat-app"] }));
    const reader = response.body.getReader();
    const seen = [];
    let buffer = "";
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      buffer += new TextDecoder().decode(value);
      let i;
      while ((i = buffer.indexOf("\n")) >= 0) {
        const frame = JSON.parse(buffer.slice(0, i)); buffer = buffer.slice(i + 1); seen.push(frame);
        if (frame.type === "localAction") {
          assert.equal(frame.proposal.kind, "chat-app");
          assert.match(frame.proposal.detail, /终端命令.*ls/);
          const ack = await post(s.base, "local-action-result", { id: frame.proposal.id.toUpperCase(), requestId: "r1", output });
          assert.equal(ack.status, 200);
        }
      }
    }
    return { seen, replied };
  } finally { s.close(); }
}

test("permission asks use ESPA's native approval card on Mac local chat", async () => {
  const allow = await nativeApprovalRun("allow-app-action");
  assert.deepEqual(allow.replied, ["once"]);
  assert.deepEqual(allow.seen.filter((x) => x.type === "tool").map((x) => x.status), ["running", "done"]);
  assert.equal(allow.seen.at(-1).type, "done");
  const deny = await nativeApprovalRun("The user did not approve this operation.");
  assert.deepEqual(deny.replied, ["reject"]);
  assert.deepEqual(deny.seen.filter((x) => x.type === "tool").map((x) => x.status), ["running", "未获授权"]);
  assert.ok(deny.seen.some((x) => x.type === "delta" && x.text.includes("已拒绝")));
  assert.equal(deny.seen.at(-1).type, "done");
});

// ---- Coding mode (structured cards, project folders, Plan mode, changes, revert) ----

function codingHarness(script, { diff = [], prompted = "msg_1" } = {}) {
  const h = fakeHarness(script);
  const api = h.api;
  h.api = async (method, path, body) => {
    const r = await api(method, path, body);
    if (method === "POST" && path.endsWith("/prompt")) return { data: { id: prompted } };
    if (method === "GET" && path.includes("/diff")) return { data: diff };
    if (method === "GET" && path.startsWith("/api/shell/")) return { data: { output: "", cursor: 0, size: 0, truncated: false } };
    if (method === "POST" && path.endsWith("/revert/stage")) return { data: { messageID: body.messageID, files: diff } };
    return r;
  };
  return h;
}

const PATCH = "--- a.py\n+++ a.py\n@@ -1 +1 @@\n-print('hi')\n+print('hello world')\n";

test("coding turns bind the session to the chosen project folder and honour Plan mode", async () => {
  const { projectDirectory } = await import("./chat.mjs");
  const { realpathSync } = await import("node:fs");
  const { homedir } = await import("node:os");
  const project = mkdtempSync(join(homedir(), ".espa-coding-test-"));
  try {
    assert.equal(projectDirectory(project), realpathSync(project));
    assert.equal(projectDirectory(homedir()), null, "not the home folder itself");
    assert.equal(projectDirectory(join(homedir(), "Library")), null, "not the Library tree");
    assert.equal(projectDirectory("/etc"), null, "not outside the home folder");
    assert.equal(projectDirectory("relative/path"), null);

    const h = codingHarness([[{ type: "session.execution.succeeded", data: {} }], [{ type: "session.execution.succeeded", data: {} }]]);
    const s = await boot(h);
    try {
      await frames(await post(s.base, "local-chat", turn({ conversationId: "code-3", coding: { directory: project, mode: "plan" } })));
      const created = h.calls.find((c) => c.method === "POST" && c.path === "/api/session");
      assert.equal(created.body.location.directory, realpathSync(project));
      assert.deepEqual(h.calls.filter((c) => c.path.endsWith("/agent")).map((c) => c.body.agent), ["plan"]);
      const instr = h.calls.find((c) => c.path.includes("/instructions/entries/espa")).body.value.text;
      assert.match(instr, /user's project folder/);
      assert.match(instr, /planning mode/);
      // Switching to Build in the same folder reuses the session; only the agent changes.
      await frames(await post(s.base, "local-chat", turn({ conversationId: "code-3", requestId: "r2", coding: { directory: project, mode: "build" } })));
      assert.equal(h.calls.filter((c) => c.method === "POST" && c.path === "/api/session").length, 1);
      assert.equal(h.calls.filter((c) => c.path.endsWith("/agent")).at(-1).body.agent, "build");

      const bad = await frames(await post(s.base, "local-chat", turn({ conversationId: "code-4", coding: { directory: "/etc", mode: "build" } })));
      assert.equal(bad.at(-1).type, "error");
      assert.match(bad.at(-1).error, /项目文件夹/);
    } finally { s.close(); }
  } finally { (await import("node:fs")).rmSync(project, { recursive: true, force: true }); }
});

test("the native approval card carries a preview and can allow a command for the rest of the chat", async () => {
  const h = codingHarness([[
    { type: "session.tool.input.started", data: { id: "c7", name: "shell" } },
    { type: "session.tool.called", data: { id: "c7", input: { command: "npm test" } } },
    { type: "permission.asked", data: { id: "per_7", action: "shell", resources: ["npm test"], save: ["npm *"], source: { id: "c7" } } },
  ]]);
  const replies = [];
  const api = h.api;
  h.api = async (method, path, body) => {
    if (path.endsWith("/reply")) {
      replies.push(body.decision);
      const sid = path.split("/")[3];
      setTimeout(() => [{ type: "session.tool.success", data: { id: "c7", content: [{ type: "text", text: "ok" }], metadata: { exit: 0 } } },
        { type: "session.execution.succeeded", data: {} }].forEach((e) => h.emit("session:" + sid, { ...e, data: { sessionID: sid, ...e.data } })), 5);
      return null;
    }
    return api(method, path, body);
  };
  const s = await boot(h);
  try {
    const response = await post(s.base, "local-chat", turn({ conversationId: "code-7", localActions: ["chat-app"] }));
    const reader = response.body.getReader();
    let buffer = "", proposal;
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      buffer += new TextDecoder().decode(value);
      let i;
      while ((i = buffer.indexOf("\n")) >= 0) {
        const frame = JSON.parse(buffer.slice(0, i)); buffer = buffer.slice(i + 1);
        if (frame.type === "localAction") {
          proposal = frame.proposal;
          await post(s.base, "local-action-result", { id: proposal.id, requestId: "r1", output: "allow-app-action-always" });
        }
      }
    }
    assert.equal(proposal.preview, "npm test");
    assert.equal(proposal.allowsAlways, true);
    assert.equal(proposal.alwaysPattern, "npm *");
    assert.equal(proposal.title, "终端命令");
    assert.deepEqual(replies, ["always"]);
  } finally { s.close(); }
});

const later = (file) => { const t = new Date(Date.now() + 5000); utimesSync(file, t, t); };

test("streams structured coding cards: edit diffs, command output and exit code, and the turn's changes", async () => {
  let dir;
  const h = codingHarness([[
    { type: "session.tool.input.started", data: { id: "e1", name: "edit" } },
    { type: "session.tool.called", data: { id: "e1", input: { path: "a.py", oldString: "x", newString: "y" } } },
    { type: "session.tool.success", run: () => { writeFileSync(join(dir, "a.py"), "print('hello world')\n"); later(join(dir, "a.py")); },
      data: { id: "e1", content: [{ type: "text", text: "Edited a.py" }],
      metadata: { files: [{ file: "a.py", patch: PATCH, status: "modified", additions: 1, deletions: 1 }] } } },
    { type: "session.tool.input.started", data: { id: "s1", name: "shell" } },
    { type: "session.tool.called", data: { id: "s1", input: { command: "python3 a.py" } } },
    { type: "session.tool.success", data: { id: "s1", content: [{ type: "text", text: "hello world\n" }], metadata: { exit: 0 } } },
    { type: "session.text.delta", data: { delta: "Done." } },
    { type: "session.execution.succeeded", data: {} },
  ]]);
  const s = await boot(h);
  dir = join(s.workspaceRoot, "b1");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "a.py"), "print('hi')\n");
  try {
    const f = await frames(await post(s.base, "local-chat", turn({ conversationId: "code-1" })));
    const tools = f.filter((x) => x.type === "tool");
    assert.deepEqual(tools.map((x) => [x.callId, x.kind, x.status]),
      [["e1", "edit", "running"], ["e1", "edit", "done"], ["s1", "command", "running"], ["s1", "command", "done"]]);
    assert.equal(tools[0].path, "a.py");
    assert.deepEqual(tools[1].files, [{ path: "a.py", status: "modified", additions: 1, deletions: 1, patch: PATCH }]);
    assert.equal(tools[2].command, "python3 a.py");
    assert.equal(tools[3].output, "hello world\n");
    assert.equal(tools[3].exitCode, 0);
    const changes = f.find((x) => x.type === "changes");
    assert.equal(changes.messageId, "msg_1");
    assert.deepEqual(changes.files.map((x) => [x.path, x.status, x.additions, x.deletions]), [["a.py", "modified", 1, 1]]);
    assert.match(changes.files[0].patch, /-print\('hi'\)\n\+print\('hello world'\)/);
    assert.deepEqual(f.slice(-2).map((x) => x.type), ["changes", "done"]);
    assert.ok(!JSON.stringify(f).includes("OpenCode"), "the engine's name never reaches the app");
  } finally { s.close(); }
});

test("a write card gets the file's diff from ESPA's snapshot after the step is reported", async () => {
  let dir;
  const h = codingHarness([[
    { type: "session.tool.input.started", data: { id: "w1", name: "write" } },
    { type: "session.tool.called", data: { id: "w1", input: { path: "new.txt", content: "x" } } },
    { type: "session.tool.success", run: () => writeFileSync(join(dir, "new.txt"), "x\n"),
      data: { id: "w1", content: [{ type: "text", text: "Created" }] } },
    { type: "session.execution.succeeded", data: {} },
  ]]);
  const s = await boot(h);
  dir = join(s.workspaceRoot, "b1");
  try {
    const f = await frames(await post(s.base, "local-chat", turn({ conversationId: "code-2" })));
    const w = f.filter((x) => x.type === "tool" && x.callId === "w1");
    assert.deepEqual(w.map((x) => x.status), ["running", "done", "done"]);
    assert.equal(w[1].files, undefined);
    assert.deepEqual(w[2].files.map((x) => [x.path, x.status]), [["new.txt", "added"]]);
  } finally { s.close(); }
});

test("coding/changes lists the conversation's changes and coding/revert undoes a turn (Mac only)", async () => {
  let dir;
  const h = codingHarness([[
    { type: "session.tool.input.started", data: { id: "e2", name: "edit" } },
    { type: "session.tool.called", data: { id: "e2", input: { path: "a.py" } } },
    { type: "session.tool.success", run: () => { writeFileSync(join(dir, "a.py"), "v2\n"); later(join(dir, "a.py")); },
      data: { id: "e2", content: [{ type: "text", text: "ok" }] } },
    { type: "session.execution.succeeded", data: {} },
  ], [{ type: "session.execution.succeeded", data: {} }]], { prompted: "msg_abc" });
  const s = await boot(h);
  dir = join(s.workspaceRoot, "b1");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "a.py"), "v1\n");
  try {
    await frames(await post(s.base, "local-chat", turn({ conversationId: "code-8" })));
    const changes = await (await post(s.base, "coding/changes", { conversationId: "code-8" })).json();
    assert.deepEqual(changes.files.map((x) => [x.path, x.status]), [["a.py", "modified"]]);
    assert.equal((await post(s.base, "coding/revert", { conversationId: "code-8", messageId: "msg_nope" })).status, 400);
    assert.equal((await post(s.base, "coding/revert", { conversationId: "code-8" }, { "x-dapa-native-workbench-device": "00000000-0000-4000-8000-000000000001" })).status, 403);
    const reverted = await (await post(s.base, "coding/revert", { conversationId: "code-8", messageId: "msg_abc" })).json();
    assert.deepEqual(reverted, { ok: true, files: [{ path: "a.py", status: "modified", additions: 0, deletions: 0 }], conflicts: [] });
    assert.equal(readFileSync(join(dir, "a.py"), "utf8"), "v1\n");
    // The next turn tells the agent that its earlier edits were undone.
    await frames(await post(s.base, "local-chat", turn({ conversationId: "code-8", requestId: "r9" })));
    assert.match(h.calls.filter((c) => c.path.endsWith("/prompt")).at(-1).body.text, /undo/);
    assert.equal((await post(s.base, "coding/changes", { conversationId: "unknown" })).status, 404);
  } finally { s.close(); }
});

test("a tool call made through the text-tools translator is replayed as the model's own reply, so the next prompt extends the last", async () => {
  const { toFrontier, rememberReply } = await import("./text-tools.mjs");
  const raw = '我先搜一下。\n{"tool": "web_search", "args": {"query": "北京 天气"}}';
  rememberReply("call_abc", raw);
  const body = { model: "deepseek-v4.1-flash-1017", tools: [{ type: "function", function: { name: "web_search", parameters: { type: "object", properties: { query: { type: "string" } } } } }],
    messages: [{ role: "system", content: "You are ESPA." }, { role: "user", content: "北京天气" },
      { role: "assistant", content: "我先搜一下。", tool_calls: [{ id: "call_abc", type: "function", function: { name: "web_search", arguments: '{"query":"北京 天气"}' } }] },
      { role: "tool", tool_call_id: "call_abc", content: "阴转小雪" }] };
  const { body: wire } = toFrontier(body, { contextTokens: 8192 });
  const assistant = wire.messages.find((m) => m.role === "assistant");
  assert.equal(assistant.content, raw);
  assert.match(wire.messages.at(-1).content, /^Tool result \(web_search\):\n阴转小雪/);
  // A call it did not make itself (another model, an older session) keeps the re-written form.
  const other = toFrontier({ ...body, messages: body.messages.map((m) => m.tool_calls ? { ...m, tool_calls: [{ ...m.tool_calls[0], id: "call_zzz" }] } : m.role === "tool" ? { ...m, tool_call_id: "call_zzz" } : m) },
    { contextTokens: 8192 }).body.messages.find((m) => m.role === "assistant");
  assert.equal(other.content, '我先搜一下。\n{"tool":"web_search","args":{"query":"北京 天气"}}');
});

test("text tools: nested arguments are unwrapped, and trimming keeps the same start across turns", async () => {
  const { parseReply, toFrontier } = await import("./text-tools.mjs");
  const names = new Set(["espa-web_web_search"]);
  assert.deepEqual(parseReply('{"tool":"espa-web_web_search","args":{"args":{"query":"q","max_results":3}}}', names).call.args, { query: "q", max_results: 3 });
  assert.deepEqual(parseReply('{"tool":"espa-web_web_search","args":{"query":"q"}}', names).call.args, { query: "q" });
  const first = { role: "user", content: "第一个问题-" + Math.random() };
  const history = [first];
  for (let i = 0; i < 12; i++) history.push({ role: "assistant", content: "回答" + i + "。".repeat(300) }, { role: "user", content: "追问" + i + "。".repeat(300) });
  const starts = [];
  for (let n = 9; n <= history.length; n += 2) {
    const { body } = toFrontier({ model: "m", messages: [{ role: "system", content: "sys" }, ...history.slice(0, n)] }, { contextTokens: 4000 });
    // The user's question always stays first; the roles keep alternating.
    assert.ok(body.messages[1].content.startsWith(first.content), body.messages[1].content.slice(0, 20));
    body.messages.slice(1).forEach((m, i) => assert.equal(m.role, i % 2 ? "assistant" : "user"));
    starts.push(body.messages[2].content.slice(0, 4));
  }
  // What follows the question moves rarely (in jumps), not on every turn.
  const moves = starts.filter((s, i) => i && s !== starts[i - 1]).length;
  assert.ok(moves >= 1 && moves <= Math.ceil(starts.length / 2), JSON.stringify(starts));
});

test("text tools: DeepSeek's DSML calls are read even with bare closing tags, and are never replayed as written", async () => {
  const { parseReply } = await import("./text-tools.mjs");
  const names = new Set(["espa-web_web_search", "espa-web_web_fetch"]);
  const sloppy = '<｜DSML｜ invoke name="espa-web_web_search">\n<｜DSML｜ parameter name="query" string="true">NeurIPS 2026 best paper awards</｜DSML｜>\n' +
    '<｜DSML｜ parameter name="max_results" string="false">10</｜DSML｜>\n</｜DSML｜ calls>';
  assert.deepEqual(parseReply(sloppy, names).call, { tool: "espa-web_web_search", args: { query: "NeurIPS 2026 best paper awards", max_results: 10 } });
  const proper = '<｜DSML｜ calls>\n<｜DSML｜ invoke name="espa-web_web_fetch">\n<｜DSML｜ parameter name="url" string="true">https://a.example/</｜DSML｜ parameter>\n</｜DSML｜ invoke>\n</｜DSML｜ calls>';
  assert.deepEqual(parseReply(proper, names).call, { tool: "espa-web_web_fetch", args: { url: "https://a.example/" } });
  const nested = '<｜DSML｜ invoke name="espa-web_web_fetch">\n<｜DSML｜ parameter name="args" string="false">{"url":"https://b.example/"}</｜DSML｜ parameter>\n</｜DSML｜ invoke>';
  assert.deepEqual(parseReply(nested, names).call.args, { url: "https://b.example/" });
});

test("text tools: steps trimmed out of a small window stay listed on the question, so the model does not repeat them", async () => {
  const { toFrontier } = await import("./text-tools.mjs");
  const tools = [{ type: "function", function: { name: "espa-web_web_fetch", parameters: { type: "object", properties: { url: { type: "string" } } } } }];
  const messages = [{ role: "system", content: "sys" }, { role: "user", content: "问题-" + Math.random() }];
  for (let i = 0; i < 8; i++) {
    messages.push({ role: "assistant", content: "", tool_calls: [{ id: "c" + i, type: "function", function: { name: "espa-web_web_fetch", arguments: JSON.stringify({ url: "https://p" + i + ".example/" }) } }] },
      { role: "tool", tool_call_id: "c" + i, content: "[ESPA网络] x\n第" + i + "页的要点。" + "内容".repeat(400) });
  }
  const { body } = toFrontier({ model: "m", tools, messages }, { contextTokens: 4000 });
  const question = body.messages[1].content;
  assert.match(question, /已完成的步骤已移出对话/);
  // The most recently removed steps are listed (older ones give way when the list would get too long).
  const removedSteps = [...question.matchAll(/web_fetch \{"url":"https:\/\/p(\d)\.example\/"\} → 第\1页的要点/g)].map((m) => Number(m[1]));
  assert.ok(removedSteps.length >= 2, question);
  assert.ok(!body.messages.slice(2).some((m) => removedSteps.some((n) => m.content.includes(`p${n}.example`))), "a listed step is no longer in the history");
  assert.doesNotMatch(question, /\[ESPA网络\]/);
  // The latest result is still there in full.
  assert.match(body.messages.at(-1).content, /第7页的要点/);
});

test("text tools: a long web page keeps the passages that answer the question, and a page read twice says so", async () => {
  const { fitResult } = await import("./text-tools.mjs");
  const page = ["[ESPA网络] neurips.cc · 上传 1 B · 下载 2 B · 网页读取 · 已读取", "", "网页：NeurIPS 2026 Awards", "https://neurips.cc/virtual/2026/awards_detail", "",
    ...Array.from({ length: 40 }, (_, i) => `第${i}段：会议注册、酒店、签证和交通安排的说明文字，与奖项无关。`),
    "Best Paper Award: Scale-Sensitive Shattering; Nemotron-Cascade; Geometry-Aware Similarity Metrics; ACORN biodiversity surveys."].join("\n");
  const seen = new Set();
  const first = fitResult("espa-web_web_fetch", page, 600, "NeurIPS 2026 的 best paper 有哪些？", { url: "https://neurips.cc/virtual/2026/awards_detail" }, seen);
  assert.match(first, /^网页：NeurIPS 2026 Awards\nhttps:\/\/neurips\.cc/);
  assert.match(first, /Best Paper Award: Scale-Sensitive Shattering/);
  assert.ok(first.length <= 700);
  const again = fitResult("espa-web_web_fetch", page, 600, "NeurIPS 2026 的 best paper 有哪些？", { url: "https://neurips.cc/virtual/2026/awards_detail" }, seen);
  assert.match(again, /^（这个网页前面已经读过/);
  // Other tools, and results that fit, are unchanged.
  assert.equal(fitResult("espa-browser_mail_send", "sent", 600), "sent");
});

test("text tools: chat-template markers in replies or web pages never reach a runner as template syntax", async () => {
  const { toFrontier, neutralizeMarkers } = await import("./text-tools.mjs");
  assert.equal(neutralizeMarkers("先想想</think>答案 <think>x</think> <｜User｜> <|im_start|>"), "先想想‹/think›答案 ‹think›x‹/think› ‹｜User｜> ‹|im_start|>");
  const { body } = toFrontier({ model: "deepseek-v4-pro", messages: [{ role: "user", content: "机票" },
    { role: "assistant", content: "让我再查一下。</think>" }, { role: "user", content: "页面：<think>标签 <｜end▁of▁sentence｜>" }] }, { contextTokens: 262144 });
  for (const m of body.messages) {
    for (const marker of ["<｜", "<think>", "</think>", "<|"]) assert.ok(!m.content.includes(marker), `${marker} in ${m.content}`);
  }
});

test("text tools: the slowest writers are asked for brief answers, the others are not", async () => {
  const { compactSystem } = await import("./text-tools.mjs");
  assert.match(compactSystem("You are ESPA.", 262144, "deepseek-v4-pro"), /Write briefly/);
  assert.match(compactSystem("You are ESPA.", 4096, "glm-5.3"), /Write briefly/);
  for (const model of ["deepseek-v4.1-flash-1017", "glm-5.3-flash", "qwen3.8-flash-next"]) assert.doesNotMatch(compactSystem("You are ESPA.", 8192, model), /Write briefly/);
});

test("text tools: a model without tools is told it cannot look things up instead of inventing them", async () => {
  const { compactSystem, toFrontier } = await import("./text-tools.mjs");
  assert.match(compactSystem("You are ESPA.", 512, "glm-5.3-flash"), /ESPA联网结果[\s\S]*never invent prices, flights/);
  assert.doesNotMatch(compactSystem("You are ESPA.", 8192, "deepseek-v4.1-flash-1017"), /never invent prices/);
  const { body, toolNames } = toFrontier({ model: "glm-5.3-flash", tools: [{ type: "function", function: { name: "espa-web_web_search", parameters: { type: "object" } } }],
    messages: [{ role: "system", content: "You are ESPA." }, { role: "user", content: "今天北京飞慕尼黑的机票" }] }, { contextTokens: 512 });
  assert.equal(toolNames.size, 0);
  assert.match(body.messages[0].content, /never invent prices/);
});

test("text tools: a model too small for tools gets ESPA's own web results for a question about current facts", async () => {
  const { needsWeb, compactEvidence, withWebEvidence, toFrontier } = await import("./text-tools.mjs");
  assert.ok(needsWeb("查一下今天北京飞慕尼黑的机票，经济舱一人，廉价一些的"));
  assert.ok(needsWeb("上海明天天气怎么样"));
  assert.ok(!needsWeb("你好"));
  assert.ok(!needsWeb("解释一下快速排序"));
  const result = { fares: { date: "12/09", flights: [{ price: 2571, depart: "11:15", from: "大兴", arrive: "19:00", to: "慕尼黑T1", stops: "转3次", via: "" },
    { price: 5220, depart: "02:55", from: "首都T3", arrive: "06:35", to: "慕尼黑T2", stops: "", via: "" }] },
    rows: [{ title: "北京到慕尼黑机票", excerpt: "每日多班，含税价起" }] };
  const evidence = compactEvidence(result);
  assert.match(evidence, /^携程实时价\(12\/09\):\n¥2571 11:15大兴→19:00慕尼黑T1 转3次\n¥5220 02:55首都T3→06:35慕尼黑T2 直飞/);
  assert.ok(evidence.length <= 140);
  let asked = null;
  const body = { model: "glm-5.3-flash", messages: [{ role: "system", content: "You are ESPA." }, { role: "user", content: "今天北京飞慕尼黑的机票" }] };
  const withWeb = await withWebEvidence(body, { search: async (q) => { asked = q; return result; } });
  assert.equal(asked, "今天北京飞慕尼黑的机票");
  assert.match(withWeb.messages.at(-1).content, /^今天北京飞慕尼黑的机票\n\nESPA联网结果:\n携程实时价/);
  assert.equal(body.messages.at(-1).content, "今天北京飞慕尼黑的机票", "the caller's body is not changed");
  // It still fits the 512-token window with the system prompt.
  const { body: wire } = toFrontier({ ...withWeb, messages: withWeb.messages }, { contextTokens: 512 });
  assert.match(wire.messages.at(-1).content, /¥5220/);
  const plain = await withWebEvidence({ model: "glm-5.3-flash", messages: [{ role: "user", content: "你好" }] }, { search: async () => assert.fail("no search for a greeting") });
  assert.equal(plain.messages[0].content, "你好");
});

test("text tools: GLM's own tool-call markup is read, written properly or loosely", async () => {
  const { parseReply } = await import("./text-tools.mjs");
  const names = new Set(["espa-web_web_search"]);
  const loose = '<tool_call>espa-web_web_search(query</arg_key><arg_value>北京飞慕尼黑机票 2026年12月9日 经济舱 价格</arg_value>><tool_call>espa-web_web_search max_results=5</arg_value>>';
  assert.deepEqual(parseReply(loose, names).call, { tool: "espa-web_web_search", args: { query: "北京飞慕尼黑机票 2026年12月9日 经济舱 价格" } });
  const proper = "先搜索。<tool_call>espa-web_web_search<arg_key>query</arg_key><arg_value>天气</arg_value><arg_key>max_results</arg_key><arg_value>3</arg_value></tool_call>";
  assert.deepEqual(parseReply(proper, names), { call: { tool: "espa-web_web_search", args: { query: "天气", max_results: 3 } }, text: "先搜索。" });
  assert.deepEqual(parseReply("<tool_call>espa-web_web_search max_results=5 query=北京天气</tool_call>", names).call.args, { max_results: 5, query: "北京天气" });
});

test("text tools: arguments written beside the tool name, or in any loose form, are still read", async () => {
  const { parseReply } = await import("./text-tools.mjs");
  const names = new Set(["espa-web_web_search"]);
  assert.deepEqual(parseReply('{"tool":"espa-web_web_search","query":"明天 深圳 飞 墨尔本 机票","max_results":5}', names).call,
    { tool: "espa-web_web_search", args: { query: "明天 深圳 飞 墨尔本 机票", max_results: 5 } });
  assert.deepEqual(parseReply('我来查。{"tool": "espa-web_web_search", "query": "深圳 墨尔本"}', names).call.args, { query: "深圳 墨尔本" });
  // DSML whose parameters close in an unexpected way.
  const dsml = '<｜DSML｜invoke name="espa-web_web_search">\n<｜DSML｜parameter name="query" string="true">深圳飞墨尔本 机票<｜DSML｜>\n</｜DSML｜invoke>';
  assert.deepEqual(parseReply(dsml, names).call.args, { query: "深圳飞墨尔本 机票" });
  // A proper call is untouched.
  assert.deepEqual(parseReply('{"tool":"espa-web_web_search","args":{"query":"x"}}', names).call.args, { query: "x" });
});
