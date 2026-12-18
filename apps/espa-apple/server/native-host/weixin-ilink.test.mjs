// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import test from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { setTimeout as delay } from "node:timers/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createWeixinIlinkService } from "./weixin-ilink.mjs";

function ndjsonResponse(events, status = 200) {
  const body = events.map((e) => JSON.stringify(e)).join("\n") + "\n";
  return new Response(body, {
    status,
    headers: { "Content-Type": "application/x-ndjson" },
  });
}

test("iPhone inbox persists, accepts the bound owner and separates claims by device", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "ilink-phone-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  writeFileSync(join(dir, "ilink-weixin.json"), JSON.stringify({
    bot_token: "fixture-token", ilink_user_id: "owner", config: { enabled: true, ownerOnly: false },
  }));
  const inbound = (id, from) => ({
    message_type: 1, client_id: id, from_user_id: from, context_token: "context",
    item_list: [{ type: 1, text_item: { text: "你好" } }],
  });
  const replies = [], wakes = [];
  let dispatched = false;
  const options = {
    stateDir: dir, token: "0".repeat(64), getCatalog: async () => ({}), log() {},
    notifyPhone: async (token) => { wakes.push(token); },
    fetchImpl: async (url, { body, signal }) => {
      if (url.endsWith("/getupdates")) {
        if (!dispatched) {
          dispatched = true;
          return Response.json({ get_updates_buf: "cursor",
            msgs: [inbound("1", "owner"), inbound("1", "owner"), inbound("2", "other")] });
        }
        await delay(60_000, null, { signal });
      }
      if (url.endsWith("/sendmessage")) {
        replies.push(JSON.parse(body).msg);
        return Response.json({});
      }
      throw new Error("Unexpected network request");
    },
  };
  let service = createWeixinIlinkService(options);
  t.after(() => service.close());
  const operate = (action, input = {}, model, device = "phone") =>
    service.handlePhone("workspace", device, "weixin." + action, input, model);
  const model = { id: "phone:fixture" };
  await operate("enablePhone", {}, model);
  await operate("registerPush", { token: "a".repeat(64) });
  service.start();
  for (let retry = 0; retry < 20 && !(await operate("status")).pending; retry++) await delay(5);
  assert.equal((await operate("status")).pending, 1);
  assert.equal(wakes.length, 1);
  assert.equal(await operate("next", {}, undefined, "other-phone"), null);
  await assert.rejects(operate("useMac"), /weixin_jobs_pending/);
  service.close();
  service = createWeixinIlinkService(options);
  const short = await operate("next", { short: true });
  assert.equal(short.request.max_tokens, 48);
  assert.equal(short.request.messages.at(-1).content, "你好");
  assert.equal(await operate("next"), null);
  assert.deepEqual(await operate("releaseJob", { id: short.id, lease: short.lease }), { ok: true });
  const retry = await operate("next");
  assert.equal(retry.id, short.id);
  assert.notEqual(retry.lease, short.lease);
  assert.deepEqual(await operate("complete", { id: retry.id, lease: short.lease, answer: "stale" }), { ok: false });
  const result = { id: retry.id, lease: retry.lease, answer: "iPhone 回复" };
  assert.deepEqual(await operate("complete", result), { ok: true });
  assert.deepEqual(await operate("complete", result), { ok: false });
  assert.equal(replies.length, 1);
  assert.equal(replies[0].to_user_id, "owner");
  assert.equal(replies[0].item_list[0].text_item.text, "iPhone 回复\n\n推理设备 · iPhone 本机");
  assert.equal((await operate("useMac")).phoneActive, false);
});

test("WeChat identifies actual inference and handles iPhone commands without phone polling", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "ilink-phone-commands-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  writeFileSync(join(dir, "ilink-weixin.json"), JSON.stringify({ bot_token: "token", ilink_user_id: "owner" }));
  let sequence = 0;
  const updates = [], sent = [];
  const send = (...texts) => {
    for (const text of texts) updates.push({
      message_type: 1, from_user_id: "owner", client_id: String(++sequence),
      item_list: [{ type: 1, text_item: { text } }],
    });
  };
  const service = createWeixinIlinkService({
    stateDir: dir, token: "0".repeat(64), log() {},
    getCatalog: async () => ({ workspaceId: "workspace", models: [{ id: "mac-model", name: "Mac Model" }] }),
    fetchImpl: async (url, { body, signal }) => {
      if (url.endsWith("/getupdates")) {
        await delay(5, null, { signal });
        return Response.json({ msgs: updates.splice(0) });
      }
      if (url.endsWith("/sendmessage")) sent.push(JSON.parse(body).msg.item_list[0].text_item.text);
      if (url.endsWith("/local-chat"))
        return ndjsonResponse([{ type: "delta", text: "Mac 回答" }, { type: "done" }]);
      return Response.json({});
    },
  });
  t.after(() => service.close());
  const wait = async (count) => {
    for (let retry = 0; retry < 80 && sent.length < count; retry++) await delay(5);
    assert.equal(sent.length, count);
  };
  const act = (name, input = {}, model) => service.handlePhone("workspace", "phone", "weixin." + name, input, model);
  service.start();
  send("普通问题", "/status");
  await wait(2);
  assert.match(sent[0], /Mac 回答.*推理设备 · 配对 Mac/s);
  assert.match(sent[1], /最近一次成功回复的推理设备：配对 Mac/);
  await act("enablePhone", {}, { id: "phone:fixture", name: "手机模型" });
  send("重置前的问题");
  for (let retry = 0; retry < 80 && !(await act("status")).pending; retry++) await delay(5);
  const first = await act("next");
  assert.ok(first, "first phone job was claimed before /new");
  send("/help", "/new", "/status", "/model", "/bot", "重置后的问题");
  await wait(7);
  assert.match(sent[2], /iPhone 模式指令/);
  assert.match(sent[3], /已开启新对话/);
  assert.match(sent[4], /当前推理设置：iPhone 本机.*最近一次成功回复的推理设备：配对 Mac/s);
  assert.match(sent[5], /当前模型：手机模型/);
  assert.match(sent[6], /iPhone 本机文字助手/);
  assert.deepEqual(await act("complete", { id: first.id, lease: first.lease, answer: "旧回答" }), { ok: true });
  await wait(8);
  const next = await act("next");
  assert.deepEqual(next.request.messages.map((message) => message.content).slice(1), ["重置后的问题"]);
  assert.deepEqual(await act("complete", { id: next.id, lease: next.lease, answer: "新回答" }), { ok: true });
  send("/status");
  await wait(10);
  assert.match(sent[8], /新回答.*推理设备 · iPhone 本机/s);
  assert.match(sent[9], /最近一次成功回复的推理设备：iPhone 本机/);
});

test("weixin-ilink slash commands: /help, /bot, /model, /status, /new", async () => {
  const dir = mkdtempSync(join(tmpdir(), "ilink-test-"));
  try {
    const svc = createWeixinIlinkService({
      stateDir: dir,
      token: "0".repeat(64),
      getCatalog: async () => ({
        workspaceId: "ws-1",
        bots: [
          { id: "bot-1", name: "Chief" },
          { id: "bot-2", name: "邮箱助手" },
        ],
        models: [
          { id: "model-a", name: "Qwen3.8" },
          { id: "model-b", name: "DeepSeek V4" },
        ],
      }),
    });

    const help = await svc.handleCommand("u1@im.wechat", "/help");
    assert.match(help, /\/new/);
    assert.match(help, /\/compact/);
    assert.match(help, /\/bot/);

    const botsList = await svc.handleCommand("u1@im.wechat", "/bot");
    assert.match(botsList, /1\. Chief（当前）/);
    assert.match(botsList, /2\. 邮箱助手/);

    const switchedBot = await svc.handleCommand("u1@im.wechat", "/bot 2");
    assert.match(switchedBot, /邮箱助手/);

    const switchedModel = await svc.handleCommand("u1@im.wechat", "/model DeepSeek");
    assert.match(switchedModel, /DeepSeek V4/);

    const status = await svc.handleCommand("u1@im.wechat", "/status");
    assert.match(status, /当前助手：邮箱助手/);
    assert.match(status, /当前模型：DeepSeek V4/);

    const reset = await svc.handleCommand("u1@im.wechat", "/new");
    assert.match(reset, /上下文已清空/);
    svc.close();
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("weixin-ilink auto-compacts and retries on 413 context_limit", async () => {
  const dir = mkdtempSync(join(tmpdir(), "ilink-compact-"));
  const calls = [];
  let force413Once = true;

  try {
    const svc = createWeixinIlinkService({
      stateDir: dir,
      token: "0".repeat(64),
      getCatalog: async () => ({
        workspaceId: "ws-1",
        bots: [{ id: "bot-1", name: "Chief" }],
        models: [{ id: "model-a", name: "Qwen3.8", turnLimits: { maxInputBytes: 12_000 } }],
      }),
      fetchImpl: async (url, init) => {
        const parsed = JSON.parse(init.body);
        calls.push(parsed);
        if (force413Once && parsed.messages.at(-1).content.includes("第5轮") && parsed.messages.length > 3) {
          force413Once = false;
          return new Response("context_limit", { status: 413 });
        }
        return ndjsonResponse([
          { type: "delta", text: "回复：" + parsed.messages.at(-1).content.slice(0, 20) },
          { type: "done", finishReason: "stop" },
        ]);
      },
    });

    for (let i = 0; i < 4; i++) {
      const r = await svc.askDapaWithContextProtection("u1", `第${i + 1}轮问题 ` + "x".repeat(400));
      assert.match(r, /^回复：/);
    }

    const r5 = await svc.askDapaWithContextProtection("u1", "第5轮测试自动降窗");
    assert.match(r5, /已自动裁剪早期历史后完成回答/);
    assert.ok(calls.length >= 6);

    const compactReply = await svc.handleCommand("u1", "/compact");
    assert.match(compactReply, /已完成上下文压缩/);
    svc.close();
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("weixin-ilink QR login confirmation updates status and logout clears it", async () => {
  const dir = mkdtempSync(join(tmpdir(), "ilink-qr-"));
  let statusChecks = 0;
  try {
    const svc = createWeixinIlinkService({
      stateDir: dir,
      token: "0".repeat(64),
      getCatalog: async () => ({ workspaceId: "ws-1", bots: [], models: [] }),
      fetchImpl: async (url) => {
        if (url.includes("/ilink/bot/get_bot_qrcode")) {
          return Response.json({
            ret: 0,
            qrcode: "qr123",
            qrcode_img_content: "https://liteapp.weixin.qq.com/q/7GiQu1?qrcode=qr123&bot_type=3",
          });
        }
        if (url.includes("/ilink/bot/get_qrcode_status")) {
          statusChecks++;
          if (statusChecks === 1) {
            return Response.json({
              ret: 0,
              status: "confirmed",
              bot_token: "tok-secret",
              baseurl: "https://ilinkai.weixin.qq.com",
              ilink_bot_id: "bot@im.bot",
              ilink_user_id: "user@im.wechat",
            });
          }
          return Response.json({ ret: 0, status: "wait" });
        }
        if (url.includes("/ilink/bot/getupdates")) {
          await new Promise((r) => setTimeout(r, 100));
          return Response.json({ ret: 0, msgs: [], get_updates_buf: "buf1" });
        }
        return Response.json({ ret: 0 });
      },
    });

    await svc.startLogin();
    for (let i = 0; i < 20; i++) {
      const s = await svc.statusPayload();
      if (s.connected) break;
      await new Promise((r) => setTimeout(r, 50));
    }
    const connected = await svc.statusPayload();
    assert.equal(connected.connected, true);
    assert.equal(connected.account.ilink_bot_id, "bot@im.bot");
    assert.equal(connected.qr.status, "confirmed");

    svc.logout();
    const afterLogout = await svc.statusPayload();
    assert.equal(afterLogout.connected, false);
    assert.equal(afterLogout.account.ilink_bot_id, "");
    svc.close();
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
