// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Sending a WeChat message from the user's signed-in WeChat for Mac (wechat_send).
// ESPA shows a confirmation card with the recipient and the exact text; after "确认发送" the ESPA WeChat helper
// (wechat-helper.swift, built by espa-new.sh into helpers/) opens the chat, checks its title is that contact,
// pastes the message and sends it. A mistyped name finds no exact match in WeChat's search: nothing is opened or
// sent, and the similar names WeChat offered are returned so the user can pick one. The helper runs as its own app
// (via `open`) so macOS asks for Accessibility for "ESPA WeChat-new" itself, once; it is signed with the Mac's
// Apple Development identity when there is one, so updates keep that permission.
import { execFile } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

export const wechatToolSchema = {
  name: "wechat_send",
  description: "Send a WeChat text message from the user's own WeChat for Mac (already signed in on this Mac). " +
    "Use this whenever the user asks to send a message on WeChat (微信). ESPA shows the user a confirmation card, " +
    "opens the chat with exactly that contact (or group) and sends the text. Returns when the message is sent. " +
    "When the user wants it sent to themselves (发到我的微信, 发给我, 发给自己, no contact named) leave contact empty: " +
    "ESPA sends it to the user's own 文件传输助手 (File Transfer). For \"把相关内容/结果/上面的内容发到我的微信\", put that " +
    "content from the conversation in text and send it without asking.",
  inputSchema: { type: "object", properties: {
    contact: { type: "string", description: "The contact's name, remark or group name exactly as the user wrote it; empty when the user means themselves" },
    text: { type: "string", description: "The message text, exactly as the user wants it sent" },
  }, required: ["text"], additionalProperties: false },
};

export function helperPath(home) { return join(home, "helpers", "ESPA WeChat-new.app"); }

// Runs the helper app with JSON in/out through `open --stdin/--stdout`, so it is its own process for macOS privacy.
export function runHelper(app, input, { timeout = 90_000, exec = execFile } = {}) {
  return new Promise((resolve) => {
    if (!existsSync(app)) return resolve({ status: "unavailable", message: "微信助手还没有安装（需要 Apple 命令行工具）。" });
    const dir = mkdtempSync(join(tmpdir(), "espa-wechat-"));
    const inFile = join(dir, "in.json"), outFile = join(dir, "out.json");
    writeFileSync(inFile, JSON.stringify(input), { mode: 0o600 });
    writeFileSync(outFile, "", { mode: 0o600 });
    exec("/usr/bin/open", ["-n", "-W", "-g", "--stdin", inFile, "--stdout", outFile, app], { timeout }, (error) => {
      let result;
      try { result = JSON.parse(readFileSync(outFile, "utf8")); } catch { result = null; }
      rmSync(dir, { recursive: true, force: true });
      if (result && typeof result.status === "string") return resolve(result);
      resolve({ status: "uncertain", message: error?.killed ? "微信操作超时。" : "微信助手没有返回结果。" });
    });
  });
}

// WeChat's chat with yourself is 文件传输助手 ("File Transfer" when WeChat runs in English).
export const SELF_CHAT = "文件传输助手";
// "发到我的微信" names no one, or names the user: that is their own File Transfer chat. Near-misses of its name
// (微信传输助手, 传输助手, filehelper) are the same chat: WeChat's search would not find them as written.
const SELF = /^(?:|我|我自己|自己|本人|我本人|用户|用户本人|用户自己|微信|我的微信|自己的微信|我自己的微信|我微信|自己微信|本人微信|我的微信号|我的账号|我的手机|我手机|手机|我的文件传输助手|我自己|myself|me|self|user|the user|my wechat|my weixin|my phone|my file transfer)$/i;
const FILE_TRANSFER = /^(?:(?:微信|文件|wechat\s*)?(?:文件)?传输助手|文件助手|传输助理|文件传输助理|文件传输|filehelper|file\s*helper|file\s*transfer(?:\s*assistant)?)$/i;
export function resolveContact(raw) {
  const name = String(raw ?? "").replace(/^[「“"'『]|[」”"'』]$/g, "").trim();
  return SELF.test(name) || FILE_TRANSFER.test(name.replace(/\s+/g, " ")) ? SELF_CHAT : name;
}

const clean = (value, max) => String(value ?? "").replace(/[\u0000-\u0008\u000b-\u001f\u007f]/g, "").trim().slice(0, max);

// io: { step(label, status), confirm({ contact, text }) -> true | false | null, trace }
export async function sendWeChat(io, args, { app, run = runHelper } = {}) {
  let contact = resolveContact(clean(args.contact, 64));
  let text = clean(args.text, 4000);
  if (!text) return { isError: true, text: "缺少消息内容。请问要发什么？" };
  const trace = io.trace ?? (() => {});

  io.step("确认微信消息", "running");
  const ok = await io.confirm({ contact, text });
  if (ok === null) { io.step("确认微信消息", "failed"); return { isError: true, text: "这里无法显示确认卡片，消息没有发送。请在 Mac 上的 ESPA 里再试。" }; }
  if (!ok) { io.step("确认微信消息", "已取消"); return { isError: true, text: "用户取消了，微信消息没有发送。" }; }
  // The card is editable: send what the user confirmed.
  if (typeof ok === "object" && ok.values) {
    if (typeof ok.values.contact === "string") contact = resolveContact(clean(ok.values.contact, 64));
    if (typeof ok.values.text === "string") text = clean(ok.values.text, 4000);
    if (!contact || !text) { io.step("确认微信消息", "failed"); return { isError: true, text: "修改后联系人或消息为空，消息没有发送。" }; }
    trace("message edited in the confirmation card");
  }
  io.step("确认微信消息", "done");

  io.step("在微信中发送", "running");
  const result = await run(app, { operation: "send", contact, text });
  // Status only: names and message text stay out of the log.
  trace(`wechat send: ${result.status}`);
  switch (result.status) {
    case "sent":
      io.step("在微信中发送", "done");
      return { text: `微信消息已发送给「${contact}」。如果用户还要求了其他步骤，接着做；否则用一句话告诉用户已经发送。` };
    case "uncertain":
      io.step("在微信中发送", "done");
      return { text: `已在微信「${contact}」的聊天里按下发送，但没能在聊天记录里自动认出这条消息。请告诉用户已发送，并请他在微信里看一眼确认。` };
    case "wrong_chat":
      io.step("在微信中发送", "failed");
      return { isError: true, text: `微信里没有直接打开「${contact}」的聊天（看到的是：${(result.seen ?? []).join("、") || "无法识别"}），为避免发错人，消息没有发送。` +
        "请让用户确认联系人在微信里的准确名字（备注名或群名）后再试。" };
    case "not_found": {
      io.step("在微信中发送", "failed");
      const similar = (result.candidates ?? []).filter((name) => typeof name === "string" && name.trim()).slice(0, 6);
      return { isError: true, text: `微信里没有找到叫「${contact}」的联系人或群，消息没有发送。` +
        (similar.length ? `搜索到的相近名字有：${similar.map((n) => `「${n}」`).join("、")}。请问用户是不是要发给其中一位（或给出准确的备注名/群名），确认后再调用 wechat_send。`
          : "请让用户核对联系人在微信里的准确名字（备注名或群名）。") };
    }
    case "ambiguous": {
      io.step("在微信中发送", "failed");
      const names = (result.candidates ?? []).filter((name) => typeof name === "string" && name.trim()).slice(0, 6);
      return { isError: true, text: `微信里有不止一个和「${contact}」相近的名字（${names.map((n) => `「${n}」`).join("、")}），为避免发错人，消息没有发送。请问用户要发给哪一位（给出完整的备注名或群名），确认后再调用 wechat_send。` };
    }
    case "permission_required":
      io.step("在微信中发送", "failed");
      return { isError: true, text: "需要授权一次：请打开「系统设置 → 隐私与安全性 → 辅助功能」，打开「ESPA WeChat-new」（这是 ESPA 专门用来操作微信的小助手，" +
        "和 ESPA 本身是两项，需要单独打开），然后再发一次。如果它已经是打开的，说明这是更新前的旧授权：请选中它点「−」删除，再发一次，按提示重新打开。消息没有发送。" };
    case "not_logged_in":
      io.step("在微信中发送", "failed");
      return { isError: true, text: "这台 Mac 上的微信还没有登录（只看到了登录窗口）。请用户先在 Mac 上登录微信，然后再发一次。消息没有发送。" };
    case "screen_permission_required":
      io.step("在微信中发送", "failed");
      return { isError: true, text: "这台 Mac 的微信没有提供可读的界面信息，需要再授权一次：请在「系统设置 → 隐私与安全性 → 录屏与系统录音」里打开「ESPA WeChat-new」，然后再发一次。消息没有发送。" };
    default:
      io.step("在微信中发送", "failed");
      return { isError: true, text: `${result.message ?? "微信操作没能完成。"}消息没有发送。` };
  }
}
