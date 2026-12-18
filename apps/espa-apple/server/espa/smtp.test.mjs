// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { test } from "node:test";
import assert from "node:assert/strict";
import net from "node:net";
import tls from "node:tls";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { smtpSend, buildMessage } from "./smtp.mjs";
import { sendMail, setMailTimeScale } from "./mail.mjs";

function certificate() {
  const dir = mkdtempSync(join(tmpdir(), "espa-smtp-"));
  execFileSync(process.platform === "win32" ? "openssl" : "/usr/bin/openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=localhost",
    "-keyout", join(dir, "k.pem"), "-out", join(dir, "c.pem")], { stdio: "ignore" });
  return { key: readFileSync(join(dir, "k.pem")), cert: readFileSync(join(dir, "c.pem")) };
}

// A tiny SMTP server: records the session; `authCode` decides the AUTH reply.
async function fakeSMTP({ key, cert }, authCode = 235, mechanism = "PLAIN") {
  const log = [];
  let data = "";
  const server = tls.createServer({ key, cert }, (socket) => {
    let inData = false, buf = "", loginStep = 0;
    socket.write("220 fake ESMTP\r\n");
    socket.on("data", (chunk) => {
      buf += chunk.toString();
      let i;
      while ((i = buf.indexOf("\r\n")) >= 0) {
        const line = buf.slice(0, i); buf = buf.slice(i + 2);
        if (inData) { if (line === ".") { inData = false; socket.write("250 OK queued\r\n"); } else data += line + "\n"; continue; }
        log.push(line);
        if (line.startsWith("EHLO")) socket.write("250-fake\r\n250 AUTH " + mechanism + "\r\n");
        else if (line === "AUTH LOGIN") { loginStep = 1; socket.write("334 Username\r\n"); }
        else if (loginStep === 1) { loginStep = 2; socket.write("334 Password\r\n"); }
        else if (loginStep === 2) { loginStep = 0; socket.write("235 ok\r\n"); }
        else if (line.startsWith("AUTH")) socket.write(authCode === 235 ? "235 ok\r\n" : `${authCode} 5.7.9 Application-specific password required\r\n`);
        else if (line.startsWith("MAIL") || line.startsWith("RCPT")) socket.write("250 ok\r\n");
        else if (line === "DATA") { inData = true; socket.write("354 go\r\n"); }
        else if (line === "QUIT") socket.end("221 bye\r\n");
      }
    });
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  return { port: server.address().port, log, data: () => data, close: () => server.close() };
}

// An HTTP CONNECT proxy that records the target.
async function fakeProxy() {
  const targets = [];
  const server = net.createServer((client) => {
    client.once("data", (chunk) => {
      const m = /^CONNECT ([^:]+):(\d+)/.exec(chunk.toString());
      targets.push(m[1] + ":" + m[2]);
      const upstream = net.connect(Number(m[2]), "127.0.0.1", () => { client.write("HTTP/1.1 200 Connection established\r\n\r\n"); client.pipe(upstream).pipe(client); });
      upstream.on("error", () => client.destroy());
    });
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  return { url: "http://127.0.0.1:" + server.address().port, targets, close: () => server.close() };
}

test("submits over TLS through the local proxy with AUTH PLAIN and a UTF-8 message", async () => {
  const pair = certificate();
  const smtp = await fakeSMTP(pair);
  const proxy = await fakeProxy();
  try {
    const result = await smtpSend({ host: "localhost", port: smtp.port, user: "alice@gmail.com", pass: "abcdefghijklmnop",
      from: "alice@gmail.com", to: "bob@qq.com", subject: "周会", body: "明天十点", proxy: proxy.url, tlsOptions: { ca: pair.cert } });
    assert.equal(result.accepted, true);
    assert.deepEqual(proxy.targets, ["localhost:" + smtp.port]);
    const auth = Buffer.from(smtp.log.find((l) => l.startsWith("AUTH PLAIN")).slice(11), "base64").toString();
    assert.equal(auth, "\0alice@gmail.com\0abcdefghijklmnop");
    assert.ok(smtp.log.includes("MAIL FROM:<alice@gmail.com>") && smtp.log.includes("RCPT TO:<bob@qq.com>"));
    assert.match(smtp.data(), /Subject: =\?UTF-8\?B\?5ZGo5Lya\?=/);
    assert.match(buildMessage({ from: "a@b.c", to: "d@e.f", subject: "x", body: "y" }), /Content-Type: text\/plain; charset=UTF-8/);
  } finally { smtp.close(); proxy.close(); }
});

test("Gmail: confirm first, send by SMTP, explain an app-password rejection", async () => {
  setMailTimeScale(0.01);
  const pair = certificate();
  const steps = [];
  const io = (port, confirm = true) => ({
    withPage: async () => assert.fail("Gmail must not use the browser"), step: (l, s) => steps.push(l + ":" + s), handoff: async () => true,
    account: { email: "alice@gmail.com", password: "abcd efgh ijkl mnop" }, confirm: async () => confirm, proxy: async () => null,
    smtpOptions: { port, tlsOptions: { ca: pair.cert, checkServerIdentity: () => undefined }, connect: (h, p, proxy, t) => import("./smtp.mjs").then((m) => m.openTunnel("127.0.0.1", port, null, t)) },
  });
  const ok = await fakeSMTP(pair);
  try {
    const sent = await sendMail(io(ok.port), { to: "bob@qq.com", subject: "周会", body: "明天十点" });
    assert.match(sent.text, /^邮件已发送/);
    assert.equal(Buffer.from(ok.log.find((l) => l.startsWith("AUTH")).slice(11), "base64").toString().split("\0")[2], "abcdefghijklmnop");
    const declined = await sendMail(io(ok.port, false), { to: "bob@qq.com", subject: "周会" });
    assert.equal(declined.isError, true);
    assert.equal(ok.log.filter((l) => l.startsWith("AUTH")).length, 1, "nothing sent without a yes");
  } finally { ok.close(); }
  const rejecting = await fakeSMTP(pair, 534);
  try {
    const failed = await sendMail(io(rejecting.port), { to: "bob@qq.com", subject: "周会" });
    assert.match(failed.text, /应用专用密码/);
  } finally { rejecting.close(); }
  // An ordinary password (or none): Gmail opens the Google sign-in window instead of SMTP.
  const asked = [];
  let signedIn = false;
  const page = { goto: async () => {}, url: () => signedIn ? "https://mail.google.com/mail/u/0/#inbox" : "https://accounts.google.com/v3/signin",
    frames: () => [], context: () => ({ pages: () => [page] }), evaluate: async () => null };
  const windowIO = (answer) => ({ ...io(0), account: { email: "alice@gmail.com", password: "my-normal-password" },
    withGooglePage: async (fn) => fn(page), googleSignIn: async (email) => { asked.push(email); signedIn = answer === true; return answer; } });
  const cancelled = await sendMail(windowIO(false), { to: "bob@qq.com", subject: "周会" });
  assert.deepEqual(asked, ["alice@gmail.com"]);
  assert.match(cancelled.text, /取消了 Gmail 登录/);
  const unsupported = await sendMail({ ...io(0), account: null }, { to: "bob@qq.com", subject: "周会", from: "alice@gmail.com" });
  assert.match(unsupported.text, /Gmail 登录窗口/);
});

test("PKU client authorization code uses its TLS server and preserves spaces during AUTH LOGIN", async () => {
  const pair = certificate();
  const server = await fakeSMTP(pair,235,"LOGIN");
  try {
    const result = await sendMail({account:{email:"sample@stu.pku.edu.cn",password:"test only 123!",authorizationCode:true},
      step:()=>{}, confirm:async()=>true, proxy:async()=>null,
      smtpOptions:{port:server.port, tlsOptions:{ca:pair.cert,checkServerIdentity:()=>undefined},
        connect:async(host,port,proxy,timeout)=>{
          assert.equal(host,"smtphz.qiye.163.com");
          const {openTunnel} = await import("./smtp.mjs");
          return openTunnel("127.0.0.1",port,proxy,timeout);
        }}}, {to:"receiver@example.org",subject:"模拟主题",body:""});
    assert.equal(result.sent,true);
    const index = server.log.indexOf("AUTH LOGIN");
    assert.ok(index >= 0);
    assert.equal(Buffer.from(server.log[index+1],"base64").toString(),"sample@stu.pku.edu.cn");
    assert.equal(Buffer.from(server.log[index+2],"base64").toString(),"test only 123!");
  } finally { server.close(); }
});

test("a route that fails before login falls back to the next one; nothing is sent twice", async () => {
  setMailTimeScale(0.01);
  const pair = certificate();
  const smtp = await fakeSMTP(pair);
  const tried = [];
  try {
    const io = {
      withPage: async () => assert.fail("no browser"), step: () => {}, handoff: async () => true, confirm: async () => true,
      account: { email: "alice@gmail.com", password: "abcdefghijklmnop" }, proxy: async () => "http://127.0.0.1:1",
      smtpOptions: { port: smtp.port, tlsOptions: { ca: pair.cert, checkServerIdentity: () => undefined },
        connect: async (h, p, proxy, t) => { tried.push(proxy ? "proxy" : "direct"); const m = await import("./smtp.mjs");
          return m.openTunnel("127.0.0.1", smtp.port, proxy, t); } },
    };
    const sent = await sendMail(io, { to: "bob@qq.com", subject: "周会" });
    assert.match(sent.text, /^邮件已发送/);
    assert.deepEqual(tried, ["proxy", "direct"]);
    assert.equal(smtp.log.filter((l) => l.startsWith("DATA")).length, 1);
  } finally { smtp.close(); }
});
