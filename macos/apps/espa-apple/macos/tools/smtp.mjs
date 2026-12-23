// SPDX-License-Identifier: MIT
// Minimal SMTP submission over implicit TLS (port 465), optionally through the Mac's local HTTP proxy (CONNECT).
// Used for Gmail with a Google app password, the official way for mail clients. No third-party dependencies.
import net from "node:net";
import tls from "node:tls";
import { randomUUID } from "node:crypto";

export class SMTPError extends Error {
  constructor(code, message, reply = "") { super(message); this.code = code; this.reply = reply; }
}

// A raw TCP socket to host:port, directly or through an HTTP proxy ("http://127.0.0.1:7890").
export function openTunnel(host, port, proxyURL, timeout = 20000) {
  return new Promise((resolve, reject) => {
    const fail = (error) => { socket.destroy(); reject(error); };
    let socket;
    if (!proxyURL) {
      socket = net.connect({ host, port });
      socket.setTimeout(timeout, () => fail(new SMTPError("timeout", "连接超时")));
      socket.once("connect", () => { socket.setTimeout(0); resolve(socket); });
      socket.once("error", (e) => fail(new SMTPError("network", "无法连接 " + host + "：" + e.message)));
      return;
    }
    const proxy = new URL(proxyURL);
    socket = net.connect({ host: proxy.hostname.replace(/^\[|\]$/g, ""), port: Number(proxy.port) || 80 });
    socket.setTimeout(timeout, () => fail(new SMTPError("timeout", "通过代理连接超时")));
    socket.once("error", (e) => fail(new SMTPError("network", "代理不可用：" + e.message)));
    socket.once("connect", () => socket.write(`CONNECT ${host}:${port} HTTP/1.1\r\nHost: ${host}:${port}\r\n\r\n`));
    let head = "";
    const onData = (chunk) => {
      head += chunk.toString("latin1");
      const end = head.indexOf("\r\n\r\n");
      if (end < 0) { if (head.length > 8192) fail(new SMTPError("network", "代理回复无效")); return; }
      socket.off("data", onData);
      if (!/^HTTP\/1\.[01] 200/.test(head)) return fail(new SMTPError("network", "代理拒绝连接：" + head.split("\r\n")[0]));
      socket.setTimeout(0);
      resolve(socket);
    };
    socket.on("data", onData);
  });
}

const b64 = (text) => Buffer.from(text, "utf8").toString("base64");
const encodeWord = (text) => /^[\x20-\x7e]*$/.test(text) ? text : `=?UTF-8?B?${b64(text)}?=`;

export function buildMessage({ from, fromName, to, subject, body, date = new Date(), id = randomUUID() }) {
  const lines = b64(String(body ?? "").replace(/\r?\n/g, "\r\n")).match(/.{1,76}/g) ?? [""];
  const domain = String(from).split("@")[1] ?? "localhost";
  return [
    `From: ${fromName ? encodeWord(fromName) + " " : ""}<${from}>`,
    `To: <${to}>`,
    `Subject: ${encodeWord(String(subject))}`,
    `Date: ${date.toUTCString().replace("GMT", "+0000")}`,
    `Message-ID: <${id}@${domain}>`,
    "MIME-Version: 1.0",
    "Content-Type: text/plain; charset=UTF-8",
    "Content-Transfer-Encoding: base64",
    "",
    ...lines,
  ].join("\r\n");
}

// Sends one message. Resolves { accepted: true, reply } or throws SMTPError with code
// "auth" | "app_password_required" | "rejected" | "network" | "timeout" | "protocol".
export async function smtpSend({ host, port = 465, user, pass, from, to, subject, body, proxy = null,
  timeout = 30000, connect = openTunnel, tlsOptions = {}, allowed }) {
  const raw = await connect(host, port, proxy, timeout).catch((error) => { if (error instanceof SMTPError) error.stage = "connect"; throw error; });
  const socket = tls.connect({ socket: raw, servername: host, ...tlsOptions });
  socket.setTimeout(timeout);
  let buffer = "";
  const waiters = [];
  const replies = [];
  let failure = null;
  const settle = () => {
    while (waiters.length && (replies.length || failure)) {
      const waiter = waiters.shift();
      if (replies.length) waiter.resolve(replies.shift()); else waiter.reject(failure);
    }
  };
  let current = [];
  socket.on("data", (chunk) => {
    buffer += chunk.toString("utf8");
    let index;
    while ((index = buffer.indexOf("\r\n")) >= 0) {
      const line = buffer.slice(0, index);
      buffer = buffer.slice(index + 2);
      current.push(line);
      if (/^\d{3} /.test(line) || /^\d{3}$/.test(line)) {
        replies.push({ code: Number(line.slice(0, 3)), text: current.join("\n") });
        current = [];
      }
    }
    settle();
  });
  const stop = (error) => { failure ??= error; settle(); };
  socket.on("error", (e) => stop(new SMTPError("network", "TLS 连接失败：" + e.message)));
  socket.on("timeout", () => { stop(new SMTPError("timeout", "邮件服务器响应超时")); socket.destroy(); });
  socket.on("close", () => stop(new SMTPError("network", "邮件服务器断开了连接")));
  const next = () => new Promise((resolve, reject) => { waiters.push({ resolve, reject }); settle(); });
  const expect = async (codes, step) => {
    const reply = await next();
    if (!codes.includes(reply.code)) {
      if (step === "auth" && reply.code === 534) throw new SMTPError("app_password_required", "需要应用专用密码", reply.text);
      if (step === "auth" && (reply.code === 535 || reply.code === 534)) throw new SMTPError("auth", "账号或应用专用密码不正确", reply.text);
      throw new SMTPError(step === "rcpt" ? "rejected" : "protocol", `邮件服务器拒绝了 ${step}：${reply.text.slice(0, 160)}`, reply.text);
    }
    return reply;
  };
  function check() {
    if (allowed && !allowed()) throw new SMTPError("cancelled", "本次发送已取消");
  }
  const send = line => {
    check();
    return socket.write(line + "\r\n");
  };
  // How far the session got; a failure before "auth" is safe to retry on another route (nothing was submitted).
  let stage = "connect";
  try {
    await expect([220], "greeting");
    stage = "ehlo";
    send("EHLO espa.local");
    const hello = await expect([250], "ehlo");
    stage = "auth";
    const mechanisms = /^250[- ]AUTH[= ]([^\r\n]+)/im.exec(hello.text)?.[1]?.toUpperCase().split(/\s+/) ?? [];
    if (!mechanisms.includes("PLAIN") && mechanisms.includes("LOGIN")) {
      send("AUTH LOGIN");
      await expect([334], "auth");
      send(Buffer.from(user).toString("base64"));
      await expect([334], "auth");
      send(Buffer.from(pass).toString("base64"));
    } else {
      send("AUTH PLAIN " + Buffer.from("\0"+user+"\0"+pass,"utf8").toString("base64"));
    }
    await expect([235], "auth");
    stage = "mail";
    send(`MAIL FROM:<${from}>`);
    await expect([250], "mail");
    send(`RCPT TO:<${to}>`);
    await expect([250, 251], "rcpt");
    send("DATA");
    await expect([354], "data");
    check();
    stage = "submitted";
    socket.write(buildMessage({ from, to, subject, body }) + "\r\n.\r\n");
    const accepted = await expect([250], "message");
    socket.write("QUIT\r\n");
    return { accepted: true, reply: accepted.text };
  } catch (error) {
    if (error instanceof SMTPError && !error.stage) error.stage = stage;
    throw error;
  } finally {
    socket.end();
    setTimeout(() => socket.destroy(), 1000).unref?.();
  }
}
