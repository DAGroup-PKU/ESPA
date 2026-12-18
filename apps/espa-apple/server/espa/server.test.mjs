// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { test } from "node:test";
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createChat } from "./chat.mjs";
import { createServer, CAPABILITIES } from "./server.mjs";
import { createAgentBrowser, pageText, sharedBrowserKey } from "./agent-browser.mjs";
import { browserTool, toolLabel } from "./chat.mjs";
import { sessionStore, buildConfig } from "./harness.mjs";

const TOKEN = "t".repeat(40);
const INTERNAL = "i".repeat(64);
const auth = { Authorization: "Bearer " + TOKEN };
const MODEL = "lumi-managed:dapa/qwen3.8-flash-next";
const MODELS = [{ id: MODEL, name: "Q", engine: "LUMI", device: "mac", imageLimit: 0, location: "local", source: "lumi",
  weightFormat: "LUMI", availability: "prepared", contextWindow: 262144 }];

// A harness whose turn stays open until the test calls `h.end(sessionID)`.
function liveHarness() {
  const h = new EventEmitter();
  h.calls = [];
  h.sessions = [];
  let n = 0;
  h.api = async (method, path, body) => {
    h.calls.push({ method, path, body });
    if (method === "POST" && path === "/api/session") { const id = "ses_" + ++n; h.sessions.push(id); return { data: { id } }; }
    if (method === "GET" && path.endsWith("/permission")) return { data: [] };
    if (method === "POST" && path.endsWith("/prompt")) return { data: { id: "msg_" + n } };
    return null;
  };
  h.send = (sid, type, data = {}) => h.emit("session:" + sid, { type, data: { sessionID: sid, ...data } });
  h.end = (sid) => h.send(sid, "session.execution.succeeded");
  return h;
}

function fakeEngine() {
  const calls = [];
  const page = (title, url) => "Browser page content (untrusted)\n" + JSON.stringify({ title, url, text: "收件箱 3 封未读",
    targets: [{ target: "e1", label: "登录", kind: "button" }, { target: "e2", label: "账号", kind: "input" }] });
  return {
    calls,
    async execute(key, operation, args) {
      calls.push({ key, operation, args });
      if (operation === "navigate") return page("网易免费邮箱", args.url);
      if (operation === "observe") return page("网易邮箱 - 收件箱", "https://mail.126.com/js6/main.jsp");
      if (operation === "release") return "Browser control returned.";
      return "Browser action dispatched. Observe the page again to verify the result.";
    },
    async manual(session, input, signal, options) { calls.push({ manual: session, input, options }); return { engine: "Chromium", tabs: [] }; },
  };
}

async function boot({ harness = liveHarness(), engine = fakeEngine() } = {}) {
  const roster = () => ({ workspaceId: "w", bots: [{ id: "b1", name: "Testbot" }] });
  const profiles = { read: (workspaceId) => ({ workspaceId, overrides: {}, created: [] }), write: () => {} };
  const catalog = { inventory: async () => ({ ready: MODELS, unavailable: [] }) };
  const chat = createChat({ harness, store: sessionStore(join(mkdtempSync(join(tmpdir(), "espa-")), "s.json")),
    workspaceRoot: mkdtempSync(join(tmpdir(), "espa-ws-")), heartbeatMs: 60_000, models: async () => MODELS });
  const humanSessions = new Map();
  const browser = createAgentBrowser({ engine, currentTurn: chat.currentTurn, humanSessions });
  const server = createServer({ token: TOKEN, internalToken: INTERNAL, roster, profiles, catalog, chat, browser, engine, humanSessions });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const base = "http://127.0.0.1:" + server.address().port;
  return { base, harness, engine, humanSessions, close: () => server.close() };
}

const post = (base, path, body, headers = {}) => fetch(base + "/__dapa/native/v1/" + path,
  { method: "POST", headers: { ...auth, "Content-Type": "application/json", ...headers }, body: JSON.stringify(body) });
const internal = (base, tool, args = {}, token = INTERNAL) => fetch(base + "/__espa/internal/browser", { method: "POST",
  headers: { "Content-Type": "application/json", "X-ESPA-Internal": token }, body: JSON.stringify({ tool, args }) }).then((r) => r.json());
const turn = (over = {}) => ({ workspaceId: "w", requestId: "r1", conversationId: "c1", modelId: MODEL, botId: "b1",
  messages: [{ role: "user", content: "看看我的 126 邮箱" }], localActions: ["chat-app", "chat-browser", "chat-handoff"], ...over });

// Reads NDJSON frames as they arrive; `until(pred)` resolves with the first matching frame.
function stream(response) {
  const frames = [];
  const waiters = [];
  const done = (async () => {
    const decoder = new TextDecoder();
    let buffer = "";
    for await (const chunk of response.body) {
      buffer += decoder.decode(chunk, { stream: true });
      let i;
      while ((i = buffer.indexOf("\n")) >= 0) {
        const line = buffer.slice(0, i); buffer = buffer.slice(i + 1);
        if (!line) continue;
        const frame = JSON.parse(line);
        frames.push(frame);
        for (const w of [...waiters]) if (w.pred(frame)) { waiters.splice(waiters.indexOf(w), 1); w.resolve(frame); }
      }
    }
    return frames;
  })();
  const until = (pred) => {
    const found = frames.find(pred);
    return found ? Promise.resolve(found) : new Promise((resolve) => waiters.push({ pred, resolve }));
  };
  return { frames, until, done };
}
const tick = () => new Promise((r) => setTimeout(r, 20));

test("auth, origin and the catalog announce the OpenCode engine", async () => {
  const s = await boot();
  try {
    assert.equal((await fetch(s.base + "/__dapa/native/v1/catalog")).status, 401);
    assert.equal((await fetch(s.base + "/__dapa/native/v1/catalog", { headers: { ...auth, Origin: "https://evil.example" } })).status, 401);
    const local = await (await fetch(s.base + "/__dapa/native/v1/local-catalog", { headers: auth })).json();
    assert.deepEqual(local.models.map((m) => m.id), [MODEL]);
    assert.deepEqual(local.bots.map((b) => b.id), ["b1"]);
    assert.equal(local.agentEngine, "opencode");
    assert.equal(local.codingAgent, true);
    assert.equal(local.localTaskEngine, false);
    const phone = { ...auth, "x-dapa-native-workbench-device": "00000000-0000-4000-8000-000000000001" };
    assert.equal((await fetch(s.base + "/__dapa/native/v1/local-catalog", { headers: phone })).status, 403);
    const paired = await (await fetch(s.base + "/__dapa/native/v1/catalog", { headers: phone })).json();
    assert.equal(paired.codingAgent, undefined);
    assert.equal(CAPABILITIES.nativeWebSearch, false, "the app does not search on its own any more");
    assert.equal((await post(s.base, "local-chat", turn({ modelId: "phone:qwen" }))).status, 409);
    assert.equal((await post(s.base, "local-chat", turn({ workspaceId: "other" }))).status, 409);
  } finally { s.close(); }
});

test("auto mode answers every permission ask at once without a card", async () => {
  const s = await boot();
  try {
    const r = stream(await post(s.base, "local-chat", turn()));
    await r.until((f) => f.type === "start");
    await tick();
    const sid = s.harness.sessions[0];
    s.harness.send(sid, "permission.asked", { id: "per_1", action: "shell", resources: ["rm -rf build"] });
    await tick();
    assert.ok(s.harness.calls.some((c) => c.path === `/api/session/${sid}/permission/per_1/reply` && c.body.decision === "once"));
    s.harness.end(sid);
    const frames = await r.done;
    assert.ok(!frames.some((f) => f.type === "localAction"), "no approval card in auto mode");
    assert.equal(frames.at(-1).type, "done");
  } finally { s.close(); }
});

test("browser tools reach Chromium only during a turn and with the internal secret", async () => {
  const s = await boot();
  try {
    assert.match((await internal(s.base, "browser_open", { url: "mail.126.com" })).text, /只能在 ESPA 的对话中使用/);
    const r = stream(await post(s.base, "local-chat", turn()));
    await r.until((f) => f.type === "start");
    await tick();
    const bad = await fetch(s.base + "/__espa/internal/browser", { method: "POST",
      headers: { "Content-Type": "application/json", "X-ESPA-Internal": "wrong" }, body: "{}" });
    assert.equal(bad.status, 401);
    const opened = await internal(s.base, "browser_open", { url: "mail.126.com" });
    assert.match(opened.text, /^网页：网易免费邮箱\nhttps:\/\/mail\.126\.com\//);
    assert.match(opened.text, /e1 \[button\] 登录/);
    assert.deepEqual(s.engine.calls[0], { key: sharedBrowserKey("w"), operation: "navigate", args: { url: "https://mail.126.com/" } });
    const traffic = await r.until((f) => f.type === "webTraffic");
    assert.deepEqual([traffic.kind, traffic.site, traffic.text], ["request", "mail.126.com", "https://mail.126.com/"]);
    const clicked = await internal(s.base, "browser_click", { target: "e1" });
    assert.match(clicked.text, /dispatched[\s\S]*网页：网易邮箱 - 收件箱/);
    s.harness.end(s.harness.sessions[0]);
    await r.done;
    assert.match((await internal(s.base, "browser_observe")).text, /只能在 ESPA 的对话中使用/, "the turn has ended");
  } finally { s.close(); }
});

test("ask mode: page actions wait for ESPA's approval card", async () => {
  const s = await boot();
  try {
    const r = stream(await post(s.base, "local-chat", turn({ approvalMode: "ask" })));
    await r.until((f) => f.type === "start");
    await tick();
    const pending = internal(s.base, "browser_type", { target: "e2", text: "hello" });
    const card = await r.until((f) => f.type === "localAction");
    assert.equal(card.proposal.kind, "chat-app");
    assert.match(card.proposal.detail, /在 e2 输入「hello」/);
    assert.equal(s.engine.calls.length, 0, "nothing ran before the yes");
    assert.equal((await post(s.base, "local-action-result", { id: card.proposal.id, requestId: "r1", output: "allow-app-action" })).status, 200);
    assert.match((await pending).text, /dispatched/);
    assert.equal(s.engine.calls[0].operation, "type");
    const declined = internal(s.base, "browser_click", { target: "e1" });
    const second = await r.until((f) => f.type === "localAction" && f.proposal.id !== card.proposal.id);
    await post(s.base, "local-action-result", { id: second.proposal.id, requestId: "r1", output: "The user did not approve this operation." });
    assert.equal((await declined).isError, true);
    assert.ok(!s.engine.calls.some((c) => c.operation === "click"));
    s.harness.end(s.harness.sessions[0]);
    await r.done;
  } finally { s.close(); }
});

test("logins are handed to the user in the takeover panel and the agent resumes after", async () => {
  const s = await boot();
  try {
    const r = stream(await post(s.base, "local-chat", turn()));
    await r.until((f) => f.type === "start");
    await tick();
    const pending = internal(s.base, "browser_ask_user", { reason: "请登录 126 邮箱（输入密码或扫码）" });
    const card = await r.until((f) => f.type === "localAction");
    assert.equal(card.proposal.kind, "chat-handoff");
    assert.match(card.proposal.session, /^chat-[0-9a-f-]{36}$/);
    assert.equal(card.proposal.detail, "请登录 126 邮箱（输入密码或扫码）");
    assert.equal(s.humanSessions.get(card.proposal.session), "w");
    // The panel streams the same Chromium tab the agent uses.
    const panel = await post(s.base, "workbench", { workspaceId: "w", botId: card.proposal.session, operation: "browser.manual",
      input: { action: "show", surface: true } });
    assert.equal(panel.status, 200);
    assert.equal(s.engine.calls.at(-1).options.sharedWorkspace, sharedBrowserKey("w"));
    await post(s.base, "local-action-result", { id: card.proposal.id, requestId: "r1", output: "resume-browser" });
    const result = await pending;
    assert.match(result.text, /用户已完成操作并交还浏览器[\s\S]*网易邮箱 - 收件箱/);
    assert.ok(s.engine.calls.some((c) => c.operation === "release"));
    assert.equal(s.humanSessions.size, 0);
    s.harness.end(s.harness.sessions[0]);
    await r.done;
  } finally { s.close(); }
});

test("image turns reach the engine as files", async () => {
  const s = await boot();
  try {
    const jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0, 0x10, 0xff, 0xd9]).toString("base64");
    const r = stream(await post(s.base, "local-chat", turn({ messages: [{ role: "user", content: "这是什么", jpegImages: [jpeg] }] })));
    await r.until((f) => f.type === "start");
    await tick();
    const prompt = s.harness.calls.find((c) => c.path.endsWith("/prompt"));
    assert.deepEqual(prompt.body.files, [{ uri: "data:image/jpeg;base64," + jpeg, name: "image-1.jpg" }]);
    s.harness.end(s.harness.sessions[0]);
    await r.done;
    assert.equal((await post(s.base, "local-chat", turn({ messages: [{ role: "user", content: "x", jpegImages: ["bm90IGpwZWc="] }] }))).status, 400);
  } finally { s.close(); }
});

test("labels, page text and engine config", () => {
  assert.equal(browserTool("espa-browser_browser_open"), "browser_open");
  assert.equal(toolLabel("espa-browser_browser_ask_user"), "等你操作网页");
  assert.equal(pageText("plain"), "plain");
  const config = buildConfig([{ id: "dapa/q", context_length: 8192 }], "/x");
  assert.deepEqual(Object.keys(config.mcp), ["espa-web", "espa-browser"]);
  assert.equal(config.mcp["espa-browser"].timeout, 330_000);
  assert.equal(config.permission["*"], "allow");
  assert.equal(config.permission.shell, "ask");
});

test("a password in chat is kept out of the model and used only by mail_send", async () => {
  const { extractAccount, setMailTimeScale } = await import("./mail.mjs");
  setMailTimeScale(0.01);
  const parsed = extractAccount("我的邮箱是 Alice@126.com 我的密码是 S3cret!x，给 bob@qq.com 发邮件，主题是周会");
  assert.deepEqual(parsed.account, { email: "alice@126.com", password: "S3cret!x" });
  assert.ok(!parsed.text.includes("S3cret!x"));
  assert.match(parsed.text, /给 bob@qq\.com 发邮件/);
  assert.equal(extractAccount("密码是什么意思").account, null);

  const engine = fakeEngine();
  const seen = [];
  const fakePage = { goto: async () => {}, url: () => "https://mail.126.com/js6/main.jsp?sid=x", frames: () => [],
    context: () => ({ pages: () => [fakePage] }) };
  engine.withPage = async (key, fn) => fn(fakePage);
  const s = await boot({ engine });
  try {
    const r = stream(await post(s.base, "local-chat", turn({ messages: [{ role: "user",
      content: "我的邮箱是 alice@126.com 我的密码是 S3cret!x，给 bob@qq.com 发邮件，主题是周会" }] })));
    await r.until((f) => f.type === "start");
    await tick();
    const prompt = s.harness.calls.find((c) => c.path.endsWith("/prompt"));
    assert.ok(!JSON.stringify(prompt.body).includes("S3cret!x"), "the model never sees the password");
    // Logged in already (main.jsp): the flow reports its key steps and reaches compose, which this fake page cannot do.
    const result = internal(s.base, "mail_send", { to: "bob@qq.com", subject: "周会" });
    const step = await r.until((f) => f.type === "tool" && f.name === "登录网易邮箱" && f.status === "done");
    assert.equal(step.destination, "network");
    // The confirmation card comes first and is editable; the user changes the subject there.
    const card = await r.until((f) => f.type === "localAction" && f.proposal.kind === "chat-app");
    assert.deepEqual(card.proposal.fields.map((f) => f.key), ["to", "subject", "body"]);
    assert.equal(card.proposal.fields[1].value, "周会");
    await post(s.base, "local-action-result", { id: card.proposal.id, requestId: "r1",
      output: "allow-app-action-edited\n" + JSON.stringify({ subject: "周会改到周五" }) });
    const handoff = await r.until((f) => f.type === "localAction" && f.proposal.kind === "chat-handoff");
    assert.match(handoff.proposal.detail, /收件人 bob@qq\.com，主题「周会改到周五」/, "the edited subject is what gets written");
    await post(s.base, "local-action-result", { id: handoff.proposal.id, requestId: "r1", output: "declined" });
    assert.equal((await result).isError, true);
    s.harness.end(s.harness.sessions[0]);
    await r.done;
  } finally { s.close(); }
});

test("an unrelated message starts a clean session; a follow-up keeps it", async () => {
  const { quickRelation } = await import("./topic.mjs");
  assert.equal(quickRelation("发邮件", "好的"), true);
  assert.equal(quickRelation("发邮件", "把主题改成周报"), true);
  assert.equal(quickRelation("发邮件", "推荐几本书"), null);
  const harness = liveHarness();
  const roster = () => ({ workspaceId: "w", bots: [{ id: "b1", name: "Testbot" }] });
  const judged = [];
  const chat = createChat({ harness, store: sessionStore(join(mkdtempSync(join(tmpdir(), "espa-")), "s.json")),
    workspaceRoot: mkdtempSync(join(tmpdir(), "espa-ws-")), heartbeatMs: 60_000, models: async () => MODELS,
    relatedTo: async (q) => { judged.push(q); return !/天气/.test(q.current); } });
  const server = createServer({ token: TOKEN, internalToken: INTERNAL, roster,
    profiles: { read: (workspaceId) => ({ workspaceId, overrides: {}, created: [] }) },
    catalog: { inventory: async () => ({ ready: MODELS, unavailable: [] }) }, chat,
    browser: createAgentBrowser({ engine: null, currentTurn: chat.currentTurn, humanSessions: new Map() }), engine: null, humanSessions: new Map() });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const base = "http://127.0.0.1:" + server.address().port;
  const run = async (content, requestId) => {
    const r = stream(await post(base, "local-chat", turn({ requestId, messages: [{ role: "user", content }] })));
    await r.until((f) => f.type === "start");
    await tick();
    harness.end(harness.sessions.at(-1));
    await r.done;
  };
  try {
    await run("给 bob@qq.com 发邮件，主题是周会", "r1");
    await run("正文写明天十点开会", "r2");
    assert.equal(harness.sessions.length, 1, "a follow-up stays in the same session");
    await run("今天北京天气怎么样", "r3");
    assert.equal(harness.sessions.length, 2, "an unrelated request gets a fresh session");
    assert.equal(judged.at(-1).previous, "正文写明天十点开会");
  } finally { server.close(); }
});

test("login state: success, wrong password, slider, SMS check and the plain form are told apart", async () => {
  const { loginState, providerFor } = await import("./mail.mjs");
  const provider = providerFor("a@126.com");
  const page = (url, text, visible = []) => ({ url: () => url, frames: () => [{
    evaluate: async () => text,
    locator: (selector) => ({ first: () => ({ isVisible: async () => visible.includes(selector) }) }),
  }] });
  const login = "https://mail.126.com/";
  assert.equal(await loginState(page("https://mail.126.com/js6/main.jsp?sid=1", ""), provider), "ok");
  assert.equal(await loginState(page(login, "帐号或密码错误"), provider), "wrong_password");
  assert.equal(await loginState(page(login, "The browser you are using has disabled third-party cookies. Go to the new website"), provider), "moved");
  assert.equal(await loginState(page(login, "登录", ['[class*="yidun"]']), provider), "captcha");
  assert.equal(await loginState(page(login, "请完成安全验证 向右拖动滑块"), provider, "账号登录"), "captcha");
  assert.equal(await loginState(page(login, "登录保护：请输入短信验证码"), provider, "账号登录"), "verify");
  assert.equal(await loginState(page(login, "获取验证码 手机号登录", ['input[type="password"]']), provider, "获取验证码 手机号登录"), "form",
    "prompts already on the login page do not count as a check");
});

test("网易企业邮箱 on a company domain is found by its MX records or by the user's words", async () => {
  const { resolveProvider, setMXLookup, extractAccount, _internal } = await import("./mail.mjs");
  try {
    setMXLookup(async () => ["qiye163mx01.mxmail.netease.com.", "qiye163mx02.mxmail.netease.com."]);
    const qiye = await resolveProvider("alice@corp.example");
    assert.equal(qiye.id, "netease_qiye");
    assert.equal(qiye.domain, "corp.example");
    assert.equal(qiye.home(), "https://mail.qiye.163.com/static/login/");
    assert.ok(qiye.loggedIn("https://mailhz.qiye.163.com/js6/main.jsp?sid=x"));
    assert.equal((await resolveProvider("a@126.com")).id, "netease", "known personal domains skip DNS");
    setMXLookup(async () => ["mx.other-host.example."]);
    assert.equal(await resolveProvider("alice@corp.example"), null, "an unknown host is not guessed");
    setMXLookup(async () => { throw new Error("offline"); });
    const { account } = extractAccount("我的企业邮箱是 alice@corp.example 密码是 pw123，给 bob@qq.com 发邮件，主题是周会");
    assert.equal(account.hint, "企业邮箱");
    assert.equal((await resolveProvider(account.email, account.hint)).id, "netease_qiye", "the user's words decide when DNS fails");
    assert.equal((await resolveProvider("alice@corp.example", "netease_qiye")).id, "netease_qiye", "the model may name it");
    assert.ok(_internal.providers.find((p) => p.id === "netease_qiye").login);
  } finally {
    setMXLookup(async () => []);
  }
});

test("the mail is shown for confirmation and is sent only after 确认无误", async () => {
  const { sendMail, setMailTimeScale } = await import("./mail.mjs");
  setMailTimeScale(0.01);
  const clicks = [];
  const page = {
    goto: async () => {}, url: () => "https://mail.126.com/js6/main.jsp?sid=x", frames: () => [],
    context: () => ({ pages: () => [page] }), evaluate: async () => null,
  };
  const steps = [];
  const io = (confirmResult) => ({
    withPage: async (fn) => fn(page), step: (label, status) => steps.push(label + ":" + status),
    handoff: async () => true, account: { email: "alice@126.com", password: "x" },
    confirm: async (summary) => { clicks.push(summary); return confirmResult; },
  });
  const declined = await sendMail(io(false), { to: "bob@qq.com", subject: "周会", body: "明天十点" });
  assert.equal(declined.isError, true);
  assert.match(clicks[0], /发件人：alice@126\.com\n收件人：bob@qq\.com\n主题：周会\n\n明天十点/);
  assert.ok(!steps.some((s) => s.startsWith("发送邮件")), "nothing is sent without a yes");
  const noUI = await sendMail(io(null), { to: "bob@qq.com", subject: "周会" });
  assert.match(noUI.text, /需要在 Mac 的 ESPA 窗口里确认/);
});

test("wechat_send confirms first, sends only that contact, and never sends after a refusal or a wrong chat", async () => {
  const { sendWeChat } = await import("./wechat.mjs");
  const steps = [];
  const calls = [];
  const io = (answer) => ({ step: (label, status) => steps.push(`${label}:${status}`), confirm: async (card) => { calls.push(card); return answer; } });
  const helper = (result) => async (app, input) => { calls.push(input); return result; };

  const sent = await sendWeChat(io(true), { contact: " 张三 ", text: "明天十点开会" }, { app: "/x", run: helper({ status: "sent" }) });
  assert.ok(!sent.isError);
  assert.deepEqual(calls[0], { contact: "张三", text: "明天十点开会" }, "the card shows exactly what will be sent");
  assert.deepEqual(calls[1], { operation: "send", contact: "张三", text: "明天十点开会" });

  calls.length = 0;
  const edited = await sendWeChat(io({ values: { text: "改成明天十一点" } }), { contact: "张三", text: "明天十点开会" },
    { app: "/x", run: helper({ status: "sent" }) });
  assert.ok(!edited.isError);
  assert.deepEqual(calls[1], { operation: "send", contact: "张三", text: "改成明天十一点" }, "the edited text is sent");

  calls.length = 0;
  const declined = await sendWeChat(io(false), { contact: "张三", text: "hi" }, { app: "/x", run: helper({ status: "sent" }) });
  assert.ok(declined.isError);
  assert.equal(calls.length, 1, "nothing reaches WeChat after 取消");

  const noCard = await sendWeChat(io(null), { contact: "张三", text: "hi" }, { app: "/x", run: helper({ status: "sent" }) });
  assert.ok(noCard.isError);

  const wrong = await sendWeChat(io(true), { contact: "张三", text: "hi" }, { app: "/x", run: helper({ status: "wrong_chat", seen: ["李四"] }) });
  assert.ok(wrong.isError);
  assert.match(wrong.text, /李四/);

  const permission = await sendWeChat(io(true), { contact: "张三", text: "hi" }, { app: "/x", run: helper({ status: "permission_required" }) });
  assert.match(permission.text, /辅助功能/);

  const typo = await sendWeChat(io(true), { contact: "张散", text: "hi" }, { app: "/x", run: helper({ status: "not_found", candidates: ["张三", "张珊"] }) });
  assert.ok(typo.isError);
  assert.match(typo.text, /没有找到叫「张散」/);
  assert.match(typo.text, /「张三」、「张珊」/, "the similar names are offered so the user can pick one");

  // "发到我的微信": no contact, or the user themself, goes to their own 文件传输助手; near-misses of its name too.
  for (const contact of [undefined, "", "我", "我自己", "自己", "我的微信", "微信", "我自己的微信", "我的文件传输助手", "my wechat", "me", "微信传输助手", "传输助手", "文件助手", "File Transfer", "filehelper"]) {
    calls.length = 0;
    const self = await sendWeChat(io(true), { contact, text: "hi" }, { app: "/x", run: helper({ status: "sent" }) });
    assert.ok(!self.isError, String(contact));
    assert.deepEqual(calls[1], { operation: "send", contact: "文件传输助手", text: "hi" }, String(contact));
  }
  calls.length = 0;
  await sendWeChat(io(true), { contact: "我妈", text: "hi" }, { app: "/x", run: helper({ status: "sent" }) });
  assert.equal(calls[1].contact, "我妈", "other contacts are left as written");
  const { wechatToolSchema } = await import("./wechat.mjs");
  assert.match(wechatToolSchema.description, /相关内容/, "the model is told to send 'the related content' to itself without asking");

  const signedOut = await sendWeChat(io(true), { contact: "张三", text: "hi" }, { app: "/x", run: helper({ status: "not_logged_in" }) });
  assert.match(signedOut.text, /还没有登录/);
  const emptyText = await sendWeChat(io(true), { contact: "张三", text: " " }, { app: "/x", run: helper({ status: "sent" }) });
  assert.ok(emptyText.isError);
});

test("passwords are found however they are written, and ordinary messages are left alone", async () => {
  const { extractAccount, redactPasswords } = await import("./mail.mjs");
  const found = [
    ["用我的邮箱和密码，xxxxx@126.com，123asd456zxc", "xxxxx@126.com", "123asd456zxc"],
    ["用我的邮箱和密码，xxxxx@126.com，123asd456zxc，给b@qq.com发邮件", "xxxxx@126.com", "123asd456zxc"],
    ["邮箱 a@126.com 密码 abc123", "a@126.com", "abc123"],
    ["我的126邮箱a@126.com，pw: qwe123，发给b@qq.com", "a@126.com", "qwe123"],
    ["账号a@126.com 密码是：Ab#12x34", "a@126.com", "Ab#12x34"],
    ["a@126.com/abc123456 发邮件给b@qq.com", "a@126.com", "abc123456"],
    ["我的邮箱 a@126.com，密码“hello world 1”，发给b@qq.com", "a@126.com", "hello world 1"],
    ["Qwer1234!是我的邮箱密码，邮箱a@163.com，给b@qq.com发邮件", "a@163.com", "Qwer1234!"],
    ["邮箱a@126.com 密码就是 zz99zz99. 帮我发给b@qq.com", "a@126.com", "zz99zz99"],
    ["login: a@126.com password: S3cr3t!! send to b@qq.com", "a@126.com", "S3cr3t!!"],
    ["用 a@126.com 和密码 k8s#Pod 登录，发给 b@qq.com", "a@126.com", "k8s#Pod"],
    ["邮箱账号a@126.com 授权码 ABCDEFGH12，发信给b@qq.com", "a@126.com", "ABCDEFGH12"],
    ["我的gmail是a@gmail.com 应用专用密码 abcd efgh ijkl mnop 发给b@qq.com", "a@gmail.com", "abcd efgh ijkl mnop"],
    ["邮箱：a@126.com 密码：p@ss:w0rd 给b@qq.com发邮件", "a@126.com", "p@ss:w0rd"],
    ["发件邮箱a@126.com，登录密码=Abc_123；收件人b@qq.com", "a@126.com", "Abc_123"],
    ["a@126.com 密码123asd456zxc，给b@qq.com发", "a@126.com", "123asd456zxc"],
    ["my email a@126.com pwd=Xyz98765 mail b@qq.com", "a@126.com", "Xyz98765"],
  ];
  for (const [text, email, password] of found) {
    const { account, text: shown } = extractAccount(text);
    assert.deepEqual({ email: account?.email, password: account?.password }, { email, password }, text);
    assert.ok(!shown.includes(password), "the password never reaches the model: " + shown);
    assert.ok(shown.includes(email), "the sender address stays: " + shown);
  }
  // A password alone (the address comes in another message) is still hidden.
  const alone = extractAccount("密码是 Zx9!kk22");
  assert.equal(alone.account, null);
  assert.ok(!alone.text.includes("Zx9!kk22"));
  assert.deepEqual(alone.secrets, ["Zx9!kk22"]);
  assert.equal(redactPasswords("again Zx9!kk22", ["Zx9!kk22"]), "again [密码已由 ESPA 保管，不显示]");
  for (const text of ["密码是什么意思", "我忘了密码怎么办", "给 b@qq.com 发邮件，主题是周会", "passport 号码是 E1234",
    "pass the test to b@qq.com", "from a@126.com to b@qq.com 主题hello"]) {
    const r = extractAccount(text);
    assert.equal(r.account, null, text);
    assert.equal(r.text, text, text);
  }
});

test("an edited confirmation card returns only the card's own fields", async () => {
  const { editedAnswer } = await import("./chat.mjs");
  const fields = [{ key: "to" }, { key: "subject" }];
  assert.equal(editedAnswer("allow-app-action", fields), true);
  assert.equal(editedAnswer("declined", fields), false);
  assert.equal(editedAnswer(null, fields), false);
  assert.deepEqual(editedAnswer("allow-app-action-edited\n" + JSON.stringify({ subject: "新主题", password: "x", to: 3 }), fields),
    { values: { subject: "新主题" } });
  assert.equal(editedAnswer("allow-app-action-edited\nnot json", fields), true);
});

test("a model prepared after start is picked up by reloading the engine once", async () => {
  const { OpenCodeHarness } = await import("./harness.mjs");
  const dir = mkdtempSync(join(tmpdir(), "espa-h-"));
  writeFileSync(join(dir, "token"), "manager-token");
  let listed = [];
  const harness = new OpenCodeHarness({ binary: "/nonexistent", stateDir: dir, managerTokenFile: join(dir, "token"),
    fetchImpl: async () => ({ ok: true, json: async () => ({ data: listed }) }) });
  let starts = 0;
  harness.start = async function () { starts++; this.config = { providers: { lumi: { models: Object.fromEntries(listed.map((r) => [r.id.slice(5), {}])) } } }; };
  harness.stop = async function () { this.stopped = true; };
  await harness.start();
  assert.equal(await harness.ensureModel("qwen3.5-2b"), false, "unknown and not prepared: no reload");
  assert.equal(starts, 1);
  listed = [{ id: "dapa/qwen3.5-2b" }];
  assert.equal(await harness.ensureModel("qwen3.5-2b"), true, "prepared later: reloaded");
  assert.equal(starts, 2);
  assert.equal(await harness.ensureModel("qwen3.5-2b"), true);
  assert.equal(starts, 2, "known models do not reload again");
});

test("passwords given as '邮箱和密码 X 和 Y' are taken out too, and an address is never taken for a password", async () => {
  const { extractAccount } = await import("./mail.mjs");
  const cases = [
    ["用我的邮箱和密码 a1@stu.pku.edu.cn 和 Fake#Pw2026，给邮箱 b@qq.com 发个邮件，主题为“测试”", "a1@stu.pku.edu.cn", "Fake#Pw2026"],
    ["邮箱和密码分别是 a@126.com / x9!Kq，给 b@qq.com 发邮件", "a@126.com", "x9!Kq"],
    ["账号和密码：a@126.com、pass123 给 b@qq.com 发邮件", "a@126.com", "pass123"],
    ["我的邮箱是 a@126.com 我的密码是 S3cret!x，给 bob@qq.com 发邮件", "a@126.com", "S3cret!x"],
  ];
  for (const [text, email, password] of cases) {
    const { account, text: shown } = extractAccount(text);
    assert.deepEqual({ email: account?.email, password: account?.password }, { email, password }, text);
    assert.ok(!shown.includes(password), "the password never reaches the model: " + shown);
    assert.ok(shown.includes(email), "the sender address stays in the message");
  }
  assert.equal(extractAccount("我的密码 a@126.com").account, null, "an address alone is not a password");
});

test("a password right after the sender's address is found without the word 密码, and a recipient's words are not", async () => {
  const { extractAccount } = await import("./mail.mjs");
  const E = "a1@stu.pku.edu.cn", TO = "，给bob@126.com发邮件，主题是manmanman";
  const forms = [`我的邮箱和密码是${E}，zxcvbnmq${TO}`, `${E} zxcvbnmq${TO}`, `${E}，zxcvbnmq${TO}`, `${E}/zxcvbnmq${TO}`,
    `邮箱是${E}，pw zxcvbnmq${TO}`, `pwd zxcvbnmq，邮箱${E}${TO}`, `我的邮箱和密码是${E} zxcvbnmq${TO}`,
    `${E}的密码是zxcvbnmq${TO}`, `邮箱和密码：${E} zxcvbnmq${TO}`, `my email is ${E} and my password is zxcvbnmq${TO}`];
  for (const text of forms) {
    const { account, text: shown } = extractAccount(text);
    assert.deepEqual({ email: account?.email, password: account?.password }, { email: E, password: "zxcvbnmq" }, text);
    assert.ok(!shown.includes("zxcvbnmq"), "the password never reaches the model: " + shown);
  }
  for (const text of ["给b@qq.com发邮件，hello", "发给 b@qq.com，hello world", "我的邮箱是a@126.com please send it to b@qq.com",
    "send to b@qq.com meeting notes please", "收件人 b@qq.com abc12345，主题 test", "抄送 c@qq.com zxcvbnmq",
    "邮箱 a@126.com subject: weekly", "用a@126.com给b@qq.com发一封邮件，主题 hello，正文 thanks"]) {
    assert.deepEqual(extractAccount(text).secrets ?? [], [], "nothing taken from: " + text);
  }
});

test("frontier runners get plain chats with a text tool protocol, and text tool calls come back as real ones", async () => {
  const { toFrontier, parseReply, isTextToolModel } = await import("./text-tools.mjs");
  assert.equal(isTextToolModel({ id: "dapa/deepseek-v4.1-flash-1017", turn_limits: { max_messages: 128 } }), true);
  assert.equal(isTextToolModel({ id: "dapa/qwen36-35b-a3b-4bit" }), false);
  const { body, toolNames } = toFrontier({
    model: "dapa/deepseek-v4.1-flash-1017", stream: true, temperature: 0.3, tool_choice: "auto",
    tools: [{ type: "function", function: { name: "espa-web_web_search", description: "Search the web",
      parameters: { type: "object", properties: { query: { type: "string" } }, required: ["query"] } } }],
    messages: [
      { role: "system", content: "You are ESPA." },
      { role: "user", content: [{ type: "text", text: "今天有什么新闻？" }] },
      { role: "assistant", content: "", tool_calls: [{ id: "c1", type: "function", function: { name: "espa-web_web_search", arguments: "{\"query\":\"新闻\"}" } }] },
      { role: "tool", tool_call_id: "c1", content: "结果：A、B" },
    ],
  });
  assert.deepEqual(Object.keys(body).sort(), ["messages", "model", "stream"]);
  assert.ok(body.messages.every((m) => Object.keys(m).sort().join() === "content,role" && typeof m.content === "string" && m.content.trim()));
  assert.equal(body.messages[0].role, "system");
  assert.match(body.messages[0].content, /espa-web_web_search\(query\*:string\)/);
  assert.equal(body.messages.at(-1).role, "user");
  assert.match(body.messages.at(-1).content, /Tool result \(espa-web_web_search\):\n结果：A、B/);
  assert.match(body.messages[2].content, /\{"tool":"espa-web_web_search","args":\{"query":"新闻"\}\}/);

  assert.deepEqual(parseReply('{"tool":"espa-web_web_search","args":{"query":"x"}}', toolNames).call, { tool: "espa-web_web_search", args: { query: "x" } });
  assert.deepEqual(parseReply('```json\n{"tool":"espa-web_web_search","args":{"query":"y"}}\n```', toolNames).call.args, { query: "y" });
  assert.equal(parseReply('{"tool":"rm_rf","args":{}}', toolNames).call, null, "unknown tools are not called");
  assert.deepEqual(parseReply('{"answer":"你好"}', toolNames), { call: null, text: "你好" });
  const mixed = parseReply('我先搜一下。\n{"tool":"espa-web_web_search","args":{"query":"z"}}', toolNames);
  assert.equal(mixed.text, "我先搜一下。");
  assert.equal(mixed.call.args.query, "z");
  assert.deepEqual(parseReply("普通回答", toolNames), { call: null, text: "普通回答" });
  // A call in the middle of the text: the made-up "result" after it is dropped.
  const middle = parseReply('好的，我来打开。\n\n{"tool":"espa-web_web_search","args":{"query":"腾讯会议"}}已打开，页面显示……', toolNames);
  assert.deepEqual(middle, { call: { tool: "espa-web_web_search", args: { query: "腾讯会议" } }, text: "好的，我来打开。" });
  assert.deepEqual(parseReply('{"tool":"web_search","args":{"query":"q"}}', toolNames).call, { tool: "espa-web_web_search", args: { query: "q" } },
    "a tool named without its server prefix");
  const { safeStreamEnd } = await import("./text-tools.mjs");
  assert.equal(safeStreamEnd('先查一下。{"to'), 5, "a possible tool call is held back while streaming");
  assert.equal(safeStreamEnd("价格 {a} 元"), "价格 {a} 元".length);
});

test("DeepSeek's native DSML tool markup becomes a real tool call, and code-mode scripts unwrap to the tool", async () => {
  const { parseReply, toFrontier } = await import("./text-tools.mjs");
  const names = new Set(["espa-web_web_search"]);
  const direct = parseReply('先查一下。\n<｜DSML｜calls><｜DSML｜invoke name="espa-web_web_search"><｜DSML｜parameter name="query" string="true">北京天气</｜DSML｜parameter><｜DSML｜parameter name="max_results" string="false">3</｜DSML｜parameter></｜DSML｜invoke></｜DSML｜calls>', names);
  assert.deepEqual(direct, { call: { tool: "espa-web_web_search", args: { query: "北京天气", max_results: 3 } }, text: "先查一下。" });
  const wrapped = parseReply('<｜DSML｜calls><｜DSML｜invoke name="execute"><｜DSML｜parameter name="code" string="true">const r = await tools["espa-web"].web_search({ query: "x", max_results: 5 });</｜DSML｜parameter></｜DSML｜invoke></｜DSML｜calls>', names);
  assert.deepEqual(wrapped.call, { tool: "espa-web_web_search", args: { query: "x", max_results: 5 } });
  assert.equal(parseReply('<｜DSML｜calls><｜DSML｜invoke name="rm"></｜DSML｜invoke></｜DSML｜calls>', names).call, null);
  const { body } = toFrontier({ model: "m", messages: [{ role: "user", content: "hi" }],
    tools: [{ type: "function", function: { name: "execute", parameters: { type: "object", properties: {} } } }] });
  assert.ok(!body.messages[0]?.content?.includes("execute("), "code mode is not offered to frontier runners");
});

test("frontier requests: real context budgets, titles without the model, waiting when busy, shorter history on overflow", async () => {
  const { createTextToolHandler, realContext, toFrontier } = await import("./text-tools.mjs");
  assert.equal(realContext("dapa/deepseek-v4.1-flash-1017", 32768), 8192, "DeepSeek V4.1's engine is compiled for 8K");
  assert.equal(realContext("dapa/qwen3.8-flash-next", 32768), 32768);
  const long = Array.from({ length: 40 }, (_, i) => ({ role: i % 2 ? "assistant" : "user", content: "历史消息".repeat(200) + i }));
  const fitted = toFrontier({ model: "m", messages: [...long, { role: "user", content: "最新问题" }] }, { contextTokens: 8192 });
  const bytes = fitted.body.messages.reduce((n, m) => n + Buffer.byteLength(m.content), 0);
  assert.ok(bytes <= (8192 - 2048) * 3, "prompt leaves room for the reply: " + bytes);
  assert.match(fitted.body.messages.at(-1).content, /^最新问题\n\n（发送时间：\d{4}-\d\d-\d\d 星期. \d\d:\d\d/);

  const http = await import("node:http");
  const calls = [];
  let mode = "busy-then-ok";
  const upstream = http.createServer(async (req, res) => {
    let raw = ""; for await (const c of req) raw += c;
    const body = JSON.parse(raw); calls.push(body);
    if (mode === "busy-then-ok" && calls.length === 1) { res.writeHead(409).end('{"error":{"code":"model_busy"}}'); return; }
    if (mode === "overflow" && calls.length === 1) { res.writeHead(400).end('{"error":{"code":"context_limit"}}'); return; }
    res.writeHead(200, { "Content-Type": "text/event-stream" });
    res.end('data: {"choices":[{"delta":{"content":"你好"}}]}\n\ndata: [DONE]\n\n');
  });
  await new Promise((r) => upstream.listen(0, "127.0.0.1", r));
  const handler = createTextToolHandler({ upstream: `http://127.0.0.1:${upstream.address().port}/`, authorize: () => true,
    contextFor: () => 8192, busyDelayMs: 10 });
  const server = http.createServer(handler);
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const ask = async (body) => (await fetch(`http://127.0.0.1:${server.address().port}/`, { method: "POST", body: JSON.stringify(body) })).text();
  try {
    const title = await ask({ model: "m", messages: [{ role: "system", content: "You name conversations so the user can find them" }, { role: "user", content: "今天北京天气怎么样？" }] });
    assert.match(title, /今天北京天气怎么样/);
    assert.equal(calls.length, 0, "titles never reach the runner");
    assert.match(await ask({ model: "m", messages: [{ role: "user", content: "hi" }] }), /你好/);
    assert.equal(calls.length, 2, "waited for the busy runner, then answered");
    calls.length = 0; mode = "overflow";
    assert.match(await ask({ model: "m", messages: [...long, { role: "user", content: "最新问题" }] }), /你好/);
    assert.equal(calls.length, 2);
    const size = (b) => b.messages.reduce((n, m) => n + Buffer.byteLength(m.content), 0);
    assert.ok(size(calls[1]) < size(calls[0]), "the retry sends a shorter history");
  } finally { server.close(); upstream.close(); }
});

test("frontier prompts keep their beginning from turn to turn, so a resident runner reuses its KV cache", async () => {
  const { toFrontier } = await import("./text-tools.mjs");
  const first = [{ role: "system", content: "rules" }, { role: "user", content: "你好" }];
  const one = toFrontier({ model: "m", messages: first }).body.messages;
  await new Promise((r) => setTimeout(r, 5));
  const two = toFrontier({ model: "m", messages: [...first, { role: "assistant", content: "你好！" }, { role: "user", content: "再见" }] }).body.messages;
  assert.deepEqual(two.slice(0, one.length), one, "earlier messages, their time stamps and the system prompt are unchanged");
  assert.doesNotMatch(one[0].content, /\d\d:\d\d/, "no clock time in the system prompt");
});

test("one context per model: OpenCode gets the real window and compacts into a summary before it fills", async () => {
  const config = buildConfig([{ id: "dapa/deepseek-v4-pro", context_length: 262144, turn_limits: { max_messages: 128 } },
    { id: "dapa/glm-5.3", context_length: 4096, turn_limits: { max_messages: 64 } },
    { id: "dapa/q", context_length: 262144 }], "/x", undefined, "http://127.0.0.1:1/v1");
  const pro = config.providers.lumitext.models["deepseek-v4-pro"];
  assert.equal(pro.limit.context, 262144, "a frontier runner's real window, the same as an ordinary long-context model");
  assert.equal(config.providers.lumi.models.q.limit.context, 262144);
  // A window too small for OpenCode's own harness prompt would compact at the first message: widened for OpenCode,
  // and the translator alone fits it.
  assert.ok(config.providers.lumitext.models["glm-5.3"].limit.context >= 65536);
  assert.equal(config.providers.lumitext.models["glm-5.3"].limit.output, 1024, "replies stay within the runner's real budget");
  assert.deepEqual(config.compaction, { auto: true, background: false, buffer: "25%" },
    "summaries near the limit, never in the background (one request at a time on a local runner)");
});

test("a reply that only announces a tool call ('让我直接访问…页面看看') is asked once to make the call", async () => {
  const { createTextToolHandler, announcesAction } = await import("./text-tools.mjs");
  assert.ok(announcesAction("搜索结果显示了一些相关信息。让我直接访问 Daily Papers 页面看看。"));
  assert.ok(!announcesAction("北京今天多云，最高 3℃。如需更多信息请让我知道。"));
  const http = await import("node:http");
  const calls = [];
  let replies = [];
  const upstream = http.createServer(async (req, res) => {
    let raw = ""; for await (const c of req) raw += c;
    calls.push(JSON.parse(raw));
    res.writeHead(200, { "Content-Type": "text/event-stream" });
    res.end(`data: ${JSON.stringify({ choices: [{ delta: { content: replies.shift() } }] })}\n\ndata: [DONE]\n\n`);
  });
  await new Promise((r) => upstream.listen(0, "127.0.0.1", r));
  const handler = createTextToolHandler({ upstream: `http://127.0.0.1:${upstream.address().port}/`, authorize: () => true, contextFor: () => 32768 });
  const server = http.createServer(handler);
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const tools = [{ type: "function", function: { name: "webfetch", parameters: { type: "object", properties: { url: { type: "string" } }, required: ["url"] } } }];
  const ask = async (body) => (await fetch(`http://127.0.0.1:${server.address().port}/`, { method: "POST", body: JSON.stringify(body) })).text();
  try {
    replies = ["让我直接访问 Daily Papers 页面看看。", '{"tool":"webfetch","args":{"url":"https://huggingface.co/papers"}}'];
    const out = await ask({ model: "m", tools, messages: [{ role: "user", content: "搜索 hugging face daily paper" }] });
    assert.equal(calls.length, 2);
    assert.deepEqual(calls[1].messages.slice(0, calls[0].messages.length), calls[0].messages, "the follow-up extends the first prompt");
    assert.equal(calls[1].messages.at(-2).content, "让我直接访问 Daily Papers 页面看看。");
    assert.match(out, /让我直接访问/);
    assert.match(out, /"tool_calls"/);
    assert.match(out, /huggingface\.co\/papers/);
    assert.match(out, /"finish_reason":"tool_calls"/);

    calls.length = 0; replies = ["让我打开页面看看。", "还是让我打开页面看看。"];
    const twice = await ask({ model: "m", tools, messages: [{ role: "user", content: "hi" }] });
    assert.equal(calls.length, 2, "asks only once");
    assert.match(twice, /"finish_reason":"stop"/);

    calls.length = 0; replies = ["北京今天多云。"];
    await ask({ model: "m", tools, messages: [{ role: "user", content: "天气" }] });
    assert.equal(calls.length, 1, "a real answer is not followed up");
  } finally { server.close(); upstream.close(); }
});

test("the context ring: each frontier prompt is reported part by part, scaled to the runner's own token count", async () => {
  const { toFrontier, recordContext, contextReport } = await import("./text-tools.mjs");
  const tools = [{ type: "function", function: { name: "webfetch", parameters: { type: "object", properties: { url: { type: "string" } } } } }];
  const built = toFrontier({ model: "dapa/m", tools, messages: [{ role: "system", content: "你是助手" }, { role: "user", content: "读一下这个网页" },
    { role: "assistant", content: "", tool_calls: [{ id: "c1", function: { name: "webfetch", arguments: "{\"url\":\"https://x.example\"}" } }] },
    { role: "tool", tool_call_id: "c1", content: "页面内容".repeat(100) }] }, { contextTokens: 8192 });
  const c = built.composition;
  assert.equal(c.limit, 8192);
  assert.equal(c.reserve, 2048);
  assert.ok(c.system > 0 && c.tools > 0 && c.messages > 0);
  assert.ok(c.toolResults > 1200, "the tool result is counted as a tool result: " + c.toolResults);
  const wireBytes = built.body.messages.reduce((n, m) => n + Buffer.byteLength(m.content), 0);
  assert.ok(Math.abs(c.system + c.tools + c.messages + c.toolResults - wireBytes) < 64, "the parts add up to the prompt");
  const report = recordContext("m", c, 1000, 5);
  assert.equal(report.parts.reduce((n, p) => n + p.tokens, 0), 1000);
  assert.deepEqual(report.parts.map((p) => p.key), ["system", "tools", "messages", "toolResults"]);
  assert.equal(report.estimated, false);
  assert.equal(contextReport("dapa/m").at, 5, "found by the App's model id");
  assert.equal(recordContext("m", c, undefined).estimated, true);
});

test("a runner that fails partway returns the error, not half a tool call as the answer", async () => {
  const { createTextToolHandler } = await import("./text-tools.mjs");
  const http = await import("node:http");
  const upstream = http.createServer(async (req, res) => {
    for await (const _ of req) { /* drain */ }
    res.writeHead(200, { "Content-Type": "text/event-stream" });
    res.end('data: {"choices":[{"delta":{"content":"<{\\"tool\\":\\"espa-browser_mail"}}]}\n\ndata: {"error":{"code":"memory_headroom"}}\n\ndata: [DONE]\n\n');
  });
  await new Promise((r) => upstream.listen(0, "127.0.0.1", r));
  const logs = [];
  const handler = createTextToolHandler({ upstream: `http://127.0.0.1:${upstream.address().port}/`, authorize: () => true,
    contextFor: () => 32768, log: (line) => logs.push(line) });
  const server = http.createServer(handler);
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  try {
    const out = await (await fetch(`http://127.0.0.1:${server.address().port}/`, { method: "POST",
      body: JSON.stringify({ model: "m", tools: [{ type: "function", function: { name: "espa-browser_mail_send", parameters: { type: "object", properties: {} } } }],
        messages: [{ role: "user", content: "发邮件" }] }) })).text();
    assert.match(out, /memory_headroom/);
    assert.doesNotMatch(out, /"finish_reason":"stop"/);
    assert.ok(logs.some((l) => /failed while generating: memory_headroom after \d+ chars/.test(l)), logs.join("\n"));
  } finally { server.close(); upstream.close(); }
});

test("ordinary models: the measuring proxy forwards unchanged and records the real prompt, tools included", async () => {
  const { createMeasuredProxy, MEASURE_PREFIX, contextReport, contextBaseline } = await import("./text-tools.mjs");
  const { catalogModel } = await import("./catalog.mjs");
  const http = await import("node:http");
  const seen = [];
  const sse = 'data: {"choices":[{"delta":{"content":"好"}}]}\n\ndata: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":9000,"completion_tokens":1}}\n\ndata: [DONE]\n\n';
  const upstream = http.createServer(async (req, res) => {
    let raw = ""; for await (const c of req) raw += c;
    seen.push({ url: req.url, auth: req.headers.authorization, raw });
    res.writeHead(200, { "Content-Type": "text/event-stream" });
    res.end(sse);
  });
  await new Promise((r) => upstream.listen(0, "127.0.0.1", r));
  const handler = createMeasuredProxy({ upstream: `http://127.0.0.1:${upstream.address().port}/lumi/v1/`, contextFor: () => 262144 });
  const server = http.createServer(handler);
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const tools = Array.from({ length: 20 }, (_, i) => ({ type: "function", function: { name: "tool" + i, description: "描述".repeat(100),
    parameters: { type: "object", properties: { a: { type: "string" } } } } }));
  const body = JSON.stringify({ model: "dapa/q-measured", stream: true, tools, messages: [
    { role: "system", content: "系统提示".repeat(300) }, { role: "user", content: "你好" },
    { role: "assistant", content: "", tool_calls: [{ id: "1", type: "function", function: { name: "tool1", arguments: "{}" } }] },
    { role: "tool", tool_call_id: "1", content: "结果".repeat(200) }] });
  try {
    const out = await (await fetch(`http://127.0.0.1:${server.address().port}${MEASURE_PREFIX}chat/completions`, { method: "POST",
      headers: { Authorization: "Bearer k", "Content-Type": "application/json" }, body })).text();
    assert.equal(out, sse, "the reply passes through byte for byte");
    assert.equal(seen[0].url, "/lumi/v1/chat/completions");
    assert.equal(seen[0].auth, "Bearer k");
    assert.equal(seen[0].raw, body, "the request passes through unchanged");
    const report = contextReport("dapa/q-measured");
    assert.equal(report.limit, 262144);
    assert.equal(report.estimated, false);
    assert.equal(report.parts.reduce((n, p) => n + p.tokens, 0), 9000, "scaled to the model's own prompt_tokens");
    const part = (key) => report.parts.find((p) => p.key === key).tokens;
    assert.ok(part("tools") > part("system") && part("system") > part("toolResults") && part("toolResults") > part("messages"),
      JSON.stringify(report.parts));
    const baseline = contextBaseline("dapa/q-measured");
    assert.deepEqual([baseline.system, baseline.tools], [part("system"), part("tools")]);
    const card = catalogModel({ id: "lumi-managed:dapa/q-measured", name: "Q", contextBaseline: baseline });
    assert.deepEqual(card.contextBaseline, { system: baseline.system, tools: baseline.tools, estimated: false });
  } finally { server.close(); upstream.close(); }
});
