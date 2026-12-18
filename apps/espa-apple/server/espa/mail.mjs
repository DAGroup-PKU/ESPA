// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Sending mail from the user's own webmail in ESPA's Chromium.
// - The user's account and password, when given in chat, are taken out of the message before the model sees it and
//   kept only in memory for that conversation (vault). The model asks for a send with mail_send; it never sees or
//   types the password.
// - Login and compose are scripted per provider (NetEase 126/163/yeah, 网易企业邮箱 on company domains via MX records,
//   QQ/Foxmail, Gmail, Outlook) with a generic
//   fallback. Any verification (slider, SMS code, QR code, device check) is handed to the user in ESPA's takeover
//   panel; if a page cannot be scripted, the user finishes that step in the same panel and the flow continues.
// - Gmail does not allow automated browsers to sign in, so it is sent over SMTP with a Google app password
//   (the official route for mail clients); see smtp.mjs.
// - Progress is reported as a few key steps only.
import { SMTPError, smtpSend } from "./smtp.mjs";

const EMAIL = /[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/g;
const OWN = /(?:我的|本人|my|own|登录|登陆|账号|帐号|账户|发件(?:人|邮箱)|from)\s*(?:邮箱|email|e-mail|mail|账号|帐号)?\s*(?:地址)?\s*(?:是|为|is|:|：|=)?\s*$/i;
const VAULT_TTL = 2 * 60 * 60 * 1000;
export const REDACTED = "[密码已由 ESPA 保管，不显示]";

// Passwords in chat, however they are phrased. Everything found is taken out of the text the model sees and kept in
// the vault; only mail_send uses it. Forms covered (keywords in Chinese or English, any separator):
//   我的密码是 xxx / 密码：xxx / pw: xxx / password=xxx / 授权码 xxx / 「xxx」是密码 / xxx 是我的密码
//   邮箱和密码，a@126.com，xxx / 账号密码分别是 a@126.com / xxx / 邮箱 a@126.com 密码 xxx
//   a@126.com/xxx  a@126.com:xxx  a@126.com xxx（the message speaks of a mailbox, login or password）
// Google shows app passwords as four groups of four letters ("abcd efgh ijkl mnop"); they are kept whole.
// English keywords must stand alone ("passport" is not "pass"); the short ones (pw, pwd, pass) need a ":" "=" or "is".
const KEYWORD = "(?:(?:邮箱|登录|登陆|账号|帐号|账户|帐户|(?<![A-Za-z])(?:email|mail|login|account)\\s*))?" +
  "(?:应用专用密码|应用密码|专用密码|独立密码|授权密码|客户端密码|授权码|密码|密碼|口令|" +
  "(?<![A-Za-z])(?:app[ -]?password|pass\\s*word|passwd|passcode)(?![A-Za-z])|" +
  "(?<![A-Za-z])(?:pwd|pw|pass)(?=\\s*(?:[:：=＝]|is\\s))|" +
  // "pw zxcvbnmq", "pwd zxcvbnmq": a short keyword standing alone, then a value.
  "(?<![A-Za-z])(?:pwd|pw)(?=\\s+[\\x21-\\x7e]))";
const SEP = "\\s*(?:分别|也|则|应该|就|即)?\\s*(?:是|为|是：|为：|叫|设为|设置为|设置成|are|is|was|:|：|=|＝|->|→|-)?\\s*(?:是|为|:|：)?\\s*";
const QUOTED = "\"([^\"\\n]{1,128})\"|“([^”\\n]{1,128})”|‘([^’\\n]{1,128})’|'([^'\\n]{1,128})'|「([^」\\n]{1,128})」|`([^`\\n]{1,128})`";
// A bare value: printable ASCII without spaces, up to Chinese text or Chinese punctuation; a trailing ASCII . , ; is
// sentence punctuation, not part of the password.
const BARE = "([\\x21-\\x7e]{1,128})";
const APP_PW = "([a-z]{4}(?:[ \\u00a0][a-z]{4}){3})(?![a-z])";
const EMAIL_SRC = "[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)*\\.[A-Za-z]{2,}";
const looksLikeAddress = (value) => /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value) || /^(?:https?:|www\.)/i.test(value);
const NOT_A_PASSWORD = /^(?:是|为|is|are|和|与|and|多少|什么|啥|呢|吗|忘了|忘记|错了|不对|找回|重置|reset|forgot|\?|？|\*+|x+|•+|已由.*)$/i;
const trimValue = (value) => value.replace(/[.,;]+$/, (tail) => (value.length - tail.length >= 4 ? "" : tail));

// Before a recipient's address: "给 b@qq.com", "发给 b@qq.com", "to b@qq.com", "收件人 b@qq.com".
const RECIPIENT_BEFORE = /(?:给|发给|发到|发往|寄给|转给|收件人|收件|抄送|密送|(?<![A-Za-z])(?:to|cc|bcc)(?![A-Za-z]))\s*(?:是|为|:|：)?\s*$/i;
// Ordinary words that follow an address in a sentence, never taken as a bare password.
const COMMON_WORD = /^(?:please|thanks|thank|hello|hi|hey|send|mail|email|subject|title|about|with|from|and|the|this|that|today|tomorrow|ok|okay|yes|no)$/i;
const STARTS_WITH_KEYWORD = new RegExp("^(?:" + KEYWORD + "|subject|to|cc|from)", "i");

function valueOf(m, from) { for (let i = from; i < m.length; i++) if (m[i] != null) return m[i]; return null; }

// Words of a message are not passwords; a password has at least two of: lowercase, uppercase, digits, symbols,
// or is long, or the user named it as a password.
function plausible(value, named) {
  if (!value || value.length < (named ? 1 : 6) || looksLikeAddress(value) || NOT_A_PASSWORD.test(value)) return false;
  if (named) return true;
  const kinds = [/[a-z]/, /[A-Z]/, /[0-9]/, /[^A-Za-z0-9]/].filter((r) => r.test(value)).length;
  return kinds >= 2 || value.length >= 12;
}

// Every password-like value in the text: [{ value, index, length }] (positions of the value itself).
function findPasswords(text) {
  const found = [];
  const add = (value, index) => {
    value = trimValue(value);
    // A value found by an earlier (more specific) rule wins over one overlapping it ("pwd=xxx" read as a value).
    if (!found.some((f) => index < f.index + f.length && f.index < index + value.length)) found.push({ value, index, length: value.length });
  };
  const run = (source, flags, from, named, pick) => {
    for (const m of text.matchAll(new RegExp(source, flags))) {
      const value = pick ? pick(m) : valueOf(m, from);
      if (!value || !plausible(trimValue(value), named)) continue;
      add(value, m.index + m[0].lastIndexOf(value));
    }
  };
  // 1. Google app passwords (four groups of four letters) after a keyword.
  run(KEYWORD + SEP + APP_PW, "gi", 1, true);
  // 2. Keyword, then the value: "密码是 xxx", "pw: xxx".
  run(KEYWORD + SEP + "(?:" + QUOTED + "|" + BARE + ")", "gi", 1, true);
  // 3. Keyword pair, then address and value: "邮箱和密码(分别是) a@x.com 和/，// xxx".
  run("(?:邮箱|账号|帐号|账户|帐户|email|account|用户名|username)(?:地址)?\\s*(?:和|与|及|跟|以及|and|/|、|&|＋|\\+)?\\s*" + KEYWORD +
    "[^@\\n]{0,12}?(" + EMAIL_SRC + ")\\s*(?:和|与|及|跟|and|,|，|、|/|;|；|:|：|\\s)+\\s*(?:" + KEYWORD + SEP + ")?(?:" + QUOTED + "|" + BARE + ")",
    "gi", 2, true);
  // 4. Value, then keyword: "xxx 是我的密码", "「xxx」是密码".
  run("(?:" + QUOTED + "|(?<![\\x21-\\x7e])([\\x21-\\x7e]{4,128}))\\s*(?:就)?(?:是|为|is)\\s*(?:我的|my)?\\s*(?:邮箱|email|mail)?\\s*" + KEYWORD,
    "gi", 1, true);
  // 5. Address glued to a value: "a@126.com/xxx", "a@126.com:xxx", "a@126.com xxx" (only when the message is about a
  //    mailbox, login or password, and the value looks like one).
  //    The sender's own address is followed by its password: "我的邮箱和密码是 a@x.com，zxcvbnmq", "a@x.com zxcvbnmq".
  //    A recipient's address ("给 b@qq.com，hello") never is, and ordinary words are not passwords.
  if (/邮箱|邮件|发信|写信|登录|登陆|密码|口令|账号|帐号|mail|login|password|pwd/i.test(text)) {
    run("(" + EMAIL_SRC + ")(?:\\s*[/:：|,，;；]\\s*|\\s+)(?:" + QUOTED + "|" + BARE + ")", "gi", 2, true,
      (m) => {
        const v = valueOf(m, 2);
        if (!v || STARTS_WITH_KEYWORD.test(v) || looksLikeAddress(v)) return null;
        if (RECIPIENT_BEFORE.test(text.slice(Math.max(0, m.index - 12), m.index))) return null;
        const value = trimValue(v);
        if (value.length < 4 || COMMON_WORD.test(value)) return null;
        // Glued with / : |, or the value looks like a password, or the message speaks of a password at all.
        const glued = /[/:：|]/.test(m[0].slice(m[1].length, m[1].length + 3));
        return glued || plausible(value, false) || /密码|口令|授权码|password|passwd|pwd/i.test(text) || value.length >= 6 ? v : null;
      });
  }
  return found.filter((f) => f.value && !looksLikeAddress(f.value)).sort((a, b) => a.index - b.index);
}

// Text with every password (and any repeat of it) replaced.
export function redactPasswords(text, passwords = findPasswords(text).map((f) => f.value)) {
  let out = text;
  for (const value of [...new Set(passwords)].filter(Boolean).sort((a, b) => b.length - a.length)) {
    out = out.split(value).join(REDACTED);
  }
  return out;
}

// "我的邮箱是 a@126.com 我的密码是 xxx，给 b@qq.com 发邮件" -> { account: { email, password }, text: <password removed> }
export function extractAccount(text) {
  if (typeof text !== "string") return { account: null, text };
  const found = findPasswords(text);
  if (!found.length) return { account: null, text };
  const redacted = redactPasswords(text, found.map((f) => f.value));
  const pw = found[0];
  const emails = [...text.matchAll(EMAIL)].filter((m) => !found.some((f) => m.index >= f.index && m.index < f.index + f.length));
  // The sender: an address the user calls their own, else the one nearest before the password, else the first one.
  const own = emails.find((m) => OWN.test(text.slice(Math.max(0, m.index - 16), m.index)))
    ?? [...emails].reverse().find((m) => m.index < pw.index) ?? emails[0] ?? null;
  // "企业邮箱" in the message helps when a company domain's MX records cannot be looked up.
  const hint = /网易企业邮|企业邮箱|qiye\.163/i.exec(text)?.[0] ?? "";
  // No address yet: the password is still hidden; mail_send asks for the account.
  return { account: own ? { email: own[0].toLowerCase(), password: pw.value, ...(hint ? { hint } : {}) } : null, text: redacted,
    secrets: found.map((f) => f.value) };
}

export function createVault(now = Date.now) {
  const accounts = new Map();
  function forget(id) {
    clearTimeout(accounts.get(id)?.timer);
    accounts.delete(id);
  }
  return {
    put(id, account) {
      forget(id);
      const timer = setTimeout(() => forget(id), VAULT_TTL);
      timer.unref?.();
      accounts.set(id, {account:{...account, at:now()}, timer});
    },
    get(id) {
      const entry = accounts.get(id);
      if (!entry) return null;
      if (now() - entry.account.at >= VAULT_TTL) { forget(id); return null; }
      return entry.account;
    },
    forget,
  };
}

// ---------- providers ----------

const providers = [
  { id:"pku-student", name:"北大学生邮箱", domains:["stu.pku.edu.cn"],
    home:() => "https://mail.stu.pku.edu.cn/", loggedIn:() => false,
    inbox:['text=/^\\s*(?:写\\s*信|写邮件|Compose)\\s*$/i','[aria-label="写信"]','[title="写信"]','[title="写邮件"]'], get composer() { return netease; },
    smtp:{host:"smtphz.qiye.163.com", port:994, passwordName:"客户端授权码", help:"https://its.pku.edu.cn/setting_10.jsp"} },
  { id: "netease", name: "网易邮箱", domains: ["126.com", "163.com", "yeah.net", "188.com", "vip.126.com", "vip.163.com"],
    home: (domain) => `https://mail.${["126.com", "163.com", "yeah.net"].includes(domain) ? domain : "163.com"}/`,
    loggedIn: (url) => /\/js6\/main\.jsp|\/js\d*\/main\.jsp/.test(url),
    login: neteaseLogin, get composer() { return netease; } },
  // 网易企业邮箱: addresses on the company's own domain, recognised by its MX records (or the user saying so).
  { id: "netease_qiye", name: "网易企业邮箱", domains: ["qiye.163.com"], home: () => "https://mail.qiye.163.com/static/login/",
    loggedIn: (url) => /\/js6\/main\.jsp|\/js\d*\/main\.jsp/.test(url),
    inbox: ['li[role=button]:text-matches("^\\s*写\\s*信\\s*$")'],
    login: qiyeLogin, get composer() { return netease; } },
  { id: "qq", name: "QQ 邮箱", domains: ["qq.com", "foxmail.com", "vip.qq.com"], home: () => "https://mail.qq.com/",
    // Classic QQ Mail only: the new web app (wx.mail.qq.com/home/index?sid=…) shows that URL for a moment even when the
    // session has expired, then switches to the QR login page. There the sidebar's "写信" button is the proof.
    loggedIn: (url) => /frame_html|mail\.qq\.com\/cgi-bin\/(?:frame|today|readmail|mail_list)/.test(url),
    inbox: ["div.frame-sidebar-compose-btn", "#composebtn"],
    // The generic composer breaks QQ's recipient field (it typed the subject into it): hand over instead.
    noGenericFallback: true,
    login: qqLogin, get composer() { return qq; } },
  { id: "gmail", name: "Gmail", domains: ["gmail.com", "googlemail.com"], home: () => "https://mail.google.com/mail/u/0/#inbox",
    loggedIn: (url) => url.startsWith("https://mail.google.com/mail/"), login: googleLogin, get composer() { return gmail; },
    smtp: { host: "smtp.gmail.com", port: 465, passwordName: "应用专用密码", help: "https://myaccount.google.com/apppasswords" },
    // Google refuses automated sign-ins: the person signs in once in a normal Chromium window (see sendWithGoogleWindow).
    googleWindow: true },
  { id: "outlook", name: "Outlook 邮箱", domains: ["outlook.com", "hotmail.com", "live.com", "msn.com"],
    home: () => "https://outlook.live.com/mail/0/", loggedIn: (url) => /outlook\.(?:live|office)\.com\/mail\//.test(url),
    login: null, get composer() { return generic; } },
];

export function providerFor(email) {
  const domain = String(email ?? "").split("@")[1]?.toLowerCase();
  if (!domain) return null;
  const provider = providers.find((p) => p.domains.includes(domain));
  return provider ? { ...provider, domain } : null;
}

// Hosted mail on a company domain: who receives its mail says which webmail to log in to.
const MX_PROVIDERS = [
  { id: "netease_qiye", pattern: /(?:^|\.)qiye\.163\.com\.?$|(?:qiye163|hz)mx\d*\.mxmail\.netease\.com\.?$|(?:^|\.)qiye\.netease\.com\.?$/i },
];
const PROVIDER_HINTS = { netease_qiye: /网易企业邮|企业邮箱|qiye\.163|netease_qiye/i };
let lookupMX = async (domain) => {
  const { resolveMx } = await import("node:dns/promises");
  return Promise.race([resolveMx(domain).then((list) => list.map((r) => r.exchange)),
    new Promise((resolve) => setTimeout(() => resolve([]), 5000))]);
};
export function setMXLookup(fn) { lookupMX = fn; }

// providerFor, then the domain's MX records, then a hint ("网易企业邮箱") from the user or the model.
export async function resolveProvider(email, hint = "") {
  const known = providerFor(email);
  if (known) return known;
  const domain = String(email ?? "").split("@")[1]?.toLowerCase();
  if (!domain || !/^[a-z0-9.-]+\.[a-z]{2,}$/.test(domain)) return null;
  const exchanges = await lookupMX(domain).catch(() => []);
  let id = MX_PROVIDERS.find((m) => exchanges.some((host) => m.pattern.test(host)))?.id;
  if (!id) id = Object.keys(PROVIDER_HINTS).find((key) => PROVIDER_HINTS[key].test(String(hint)));
  const provider = id && providers.find((p) => p.id === id);
  return provider ? { ...provider, domain } : null;
}

// ---------- page helpers (Playwright) ----------

// Tests shrink every wait; production runs at 1.
let timeScale = 1;
export function setMailTimeScale(value) { timeScale = value; }
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms * timeScale));

// First visible element matching any selector, in the page or any of its frames.
async function find(page, selectors, timeout = 8000, allowedDomains) {
  const deadline = Date.now() + timeout * timeScale;
  do {
    for (const frame of page.frames()) {
      if (allowedDomains) {
        const origin = URL.parse(frame.url());
        if (origin?.protocol !== "https:" || !allowedDomains.some(d => origin.hostname === d || origin.hostname.endsWith("." + d))) continue;
      }
      for (const selector of selectors) {
        const locator = frame.locator(selector).first();
        if (await locator.isVisible().catch(() => false)) return locator;
      }
    }
    await sleep(300);
  } while (Date.now() < deadline);
  return null;
}

async function typeInto(page, locator, text) {
  const editable = await locator.evaluate((el) => el.isContentEditable || el.tagName === "BODY").catch(() => false);
  await locator.click({ timeout: 4000 });
  if (editable) await page.keyboard.insertText(text);
  else await locator.fill(text, { timeout: 4000 });
}

async function pageHas(page, pattern) {
  for (const frame of page.frames()) {
    const text = await frame.evaluate(() => document.body?.innerText ?? "").catch(() => "");
    if (pattern.test(text)) return true;
  }
  return false;
}

// ---------- logins ----------

function pkuLoginAction(value) {
  const url = URL.parse(value);
  return ["https://mail.qiye.163.com","https://mailh.qiye.163.com"].includes(url?.origin)
    && url.pathname === "/login/domainEntLogin";
}

async function pkuLoginForm(page) {
  if (page.isClosed() || URL.parse(page.url())?.origin !== "https://mail.stu.pku.edu.cn") return;
  const form = page.locator("form#loginform");
  if (!await form.isVisible()) return;
  const action = await form.evaluate(el => el.method.toLowerCase() === "post" && el.action).catch(() => "");
  if (pkuLoginAction(action) && await form.locator("[name=domain]").inputValue() === "stu.pku.edu.cn") return form;
}

function pkuMailURL(value) {
  const url = URL.parse(value);
  return url?.protocol === "https:" && (url.origin === "https://mail.stu.pku.edu.cn" || url.hostname.endsWith(".qiye.163.com"));
}

async function pkuMailboxState(context, priorTabs, provider, timeout) {
  const deadline = Date.now() + timeout * timeScale;
  let candidate;
  do {
    candidate = undefined;
    for (const page of context.pages().reverse()) {
      if (priorTabs.has(page) || !pkuMailURL(page.url())) continue;
      if (await anyVisible(page, provider.inbox) && !await anyVisible(page, ['input[type="password"]'])) return {state:"inbox",page};
      const text = await pageText(page);
      if (WRONG_PASSWORD.test(text)) return {state:"wrong_password",page};
      if (/验证码(?:不正确|错误|有误|已失效|已过期)/.test(text)) return {state:"wrong_code",page};
      if (!candidate && (await anyVisible(page, CAPTCHA_ELEMENTS) || VERIFY.test(text) || CAPTCHA.test(text)
          || await anyVisible(page, ["#verify_code"]))) candidate = {state:"verify",page};
    }
    if (Date.now() >= deadline) break;
    await sleep(350);
  } while (true);
  return candidate || {state:"pending"};
}

async function sendPkuMail(io, provider, credentials, mail) {
  const label = "登录" + provider.name;
  io.step(label,"running");
  const {portal, priorTabs} = await io.withPage(async page => {
    const priorTabs = new Set(page.context().pages().filter(tab => tab !== page));
    await page.goto(provider.home(),{waitUntil:"domcontentloaded",timeout:30000});
    return {portal:page, priorTabs};
  });
  const context = portal.context();
  let submissions = 0;
  const posted = req => { if (req.method() === "POST" && pkuLoginAction(req.url())) submissions++; };
  context.on("request",posted);
  try {
    let state = await pkuMailboxState(context,priorTabs,provider,0);
    const initial = await pkuLoginForm(portal);
    if (initial && credentials && state.state !== "inbox") {
      await initial.locator("#account_name").fill(credentials.email.split("@")[0]);
      await initial.locator("#password").fill(credentials.password);
      if (await initial.locator("#verify_code").isVisible()) state = {state:"code",page:portal};
      else {
        await initial.locator("#submit-btn").click();
        state = await pkuMailboxState(context,priorTabs,provider,12000);
      }
    }
    const checked = new Set();
    while (["pending","verify","code"].includes(state.state)) {
      if (state.state === "pending" && checked.size) break;
      const page = state.page ?? portal;
      const form = await pkuLoginForm(page);
      const typedCode = form && await form.locator("#verify_code").isVisible();
      const stage = typedCode ? "code" : "verify";
      if (checked.has(stage)) break;
      checked.add(stage);
      const before = submissions;
      const tabs = new Set(context.pages());
      io.step("等你完成验证","running");
      const ask = typedCode ? "请在下方页面填写图形验证码，然后点「交还并允许读取当前页」。ESPA 会提交登录；如果你已点过登录，会从收件箱继续。"
        : "请在下方页面完成邮箱登录或身份验证，看到收件箱后点「交还并允许读取当前页」。";
      if (!await io.handoff(ask,page)) {
        io.step("等你完成验证","已取消");
        return {isError:true,text:"用户取消了验证，邮件没有发送。"};
      }
      io.step("等你完成验证","done");
      // A manual submit can leave the original form visible while the inbox opens in a new tab.
      if (typedCode && submissions === before && !context.pages().some(tab => !tabs.has(tab))) {
        const current = await pkuLoginForm(page);
        const code = current?.locator("#verify_code");
        if (code && await code.isVisible()) {
          if (!await code.evaluate(el => Boolean(el.value.trim()))) {
            io.step(label,"failed");
            return {isError:true,text:"验证码输入框仍为空，未提交登录，邮件没有发送。"};
          }
          const button = current.locator("#submit-btn");
          if (await button.isEnabled() && submissions === before) await button.click();
        }
      }
      state = await pkuMailboxState(context,priorTabs,provider,20000);
    }
    if (state.state !== "inbox") {
      io.step(label,"failed");
      const reason = {wrong_code:"邮箱提示验证码有误或已过期",wrong_password:"邮箱提示账号或密码有误"}[state.state] || "验证后仍未看到收件箱";
      return {isError:true,text:reason+"，邮件没有发送。"};
    }
    io.step(label,"done");
    const inbox = state.page;
    const withPage = fn => io.withPage(() => {
      if (inbox.isClosed() || !pkuMailURL(inbox.url())) throw Error("邮箱写信页已关闭或离开邮箱");
      return fn(inbox);
    });
    return await composeAndSend({...io,withPage,handoff:reason=>io.handoff(reason,inbox)},provider,mail,mail.from);
  } finally { context.off("request",posted); }
}

async function neteaseLogin(page, { email, password }) {
  const tab = await find(page, ["text=密码登录", "text=帐号密码登录", "text=账号密码登录"], 2500);
  if (tab) await tab.click().catch(() => {});
  const user = await find(page, ['input[name="email"]', 'input[data-placeholder*="邮箱"]', 'input[placeholder*="邮箱帐号"]'], 8000, ['163.com','126.com','yeah.net']);
  const pass = await find(page, ['input[name="password"]', 'input[type="password"]'], 8000, ['163.com','126.com','yeah.net']);
  if (!user || !pass) return "no_form";
  await user.fill(email.split("@")[0]);
  await pass.fill(password);
  // "30天内免登录": later sends usually skip the login (and its checks) entirely.
  const remember = await find(page, ["#un-login", 'input[type="checkbox"]'], 1500);
  if (remember && !await remember.isChecked().catch(() => true)) await remember.check({ force: true }).catch(() => {});
  const go = await find(page, ["#dologin", 'a:has-text("登 录")', 'a:has-text("登录")', 'button:has-text("登录")'], 3000);
  if (go) await go.click(); else await pass.press("Enter");
  return "submitted";
}

async function qiyeLogin(page, { email, password }) {
  // mail.qiye.163.com/static/login (2026): full address in #accname, #accpwd, a terms checkbox that must be ticked.
  // The page may open on its QR-code panel (div.js-codebox), which covers the form: switch to 密码登录 first.
  const qr = await find(page, ["div.js-codebox #appLoginTab"], 1500);
  if (qr) {
    const toPassword = page.locator("div.js-codebox").getByText(/^\s*密码登录\s*$/).first();
    if (await toPassword.isVisible().catch(() => false)) { await toPassword.click().catch(() => {}); await sleep(800); }
  }
  const user = await find(page, ["#accname", 'input[name="accname"]', 'input[placeholder*="邮箱地址"]']);
  const pass = await find(page, ["#accpwd", 'input[name="password"]', 'input[type="password"]']);
  if (!user || !pass) return "no_form";
  await user.fill(email);
  await pass.fill(password);
  for (const box of ["#accautologin", "input.js-privateRule"]) {
    const check = await find(page, [box], 1000);
    if (check && !await check.isChecked().catch(() => true)) await check.check({ force: true }).catch(() => {});
  }
  const go = await find(page, ["button.js-loginbtn", 'button[type="submit"]:has-text("登")', 'div.loginbtn'], 3000);
  if (go) await go.click(); else await pass.press("Enter");
  return "submitted";
}

async function qqLogin(page, { email, password }) {
  // mail.qq.com (2026): "QQ登录" tab -> graph.qq.com frame -> nested xui.ptlogin2 frame with "密码登录".
  const qqTab = page.getByText("QQ登录", { exact: true }).first();
  if (await qqTab.isVisible().catch(() => false)) { await qqTab.click().catch(() => {}); await sleep(2500); }
  const switcher = await find(page, ["#switcher_plogin", "text=密码登录", "text=帐号密码登录"], 8000);
  if (switcher) await switcher.click().catch(() => {});
  const user = await find(page, ["#u", 'input[name="u"]'], 8000, ['qq.com']);
  const pass = await find(page, ["#p", 'input[name="p"]', 'input[type="password"]'], 8000, ['qq.com']);
  if (!user || !pass) return "no_form";
  await user.fill(email.replace(/@(?:qq\.com|vip\.qq\.com)$/i, ""));
  await pass.fill(password);
  const go = await find(page, ["#login_button", 'input[type="submit"]', 'a:has-text("登录")'], 3000);
  if (go) await go.click(); else await pass.press("Enter");
  return "submitted";
}

async function googleLogin(page, { email, password }) {
  if (!page.url().startsWith("https://accounts.google.com/")) return "no_form";
  const user = await find(page, ['input[type="email"]'], 6000);
  if (!user) return "no_form";
  await user.fill(email);
  await user.press("Enter");
  const pass = await find(page, ['input[type="password"]'], 10000);
  if (!pass) return "submitted";
  await pass.fill(password);
  await pass.press("Enter");
  return "submitted";
}

const WRONG_PASSWORD = /帐号或密码错误|账号或密码错误|密码错误|密码不正确|Wrong password|Couldn.t find your Google Account|incorrect password/i;

// ---------- compose ----------
// Each provider fills the form (fill), reports what the page actually holds (readBack) and presses send (send).

async function typeAddress(page, locator, address) {
  await locator.click({ timeout: 4000 });
  await locator.fill(address, { timeout: 4000 }).catch(async () => { await page.keyboard.insertText(address); });
  await page.keyboard.press("Enter").catch(() => {});
  await sleep(400);
}

async function fillBody(page, selectors, text) {
  if (!text) return true;
  for (const selector of selectors) {
    const target = await find(page, [selector], 3000);
    if (!target) continue;
    const isFrame = await target.evaluate((el) => el.tagName === "IFRAME").catch(() => false);
    const box = isFrame ? (await target.contentFrame())?.locator("body") : target;
    if (!box) continue;
    await box.click({ timeout: 4000 }).catch(() => {});
    await page.keyboard.insertText(text);
    return true;
  }
  return false;
}

const netease = {
  async fill(page, mail) {
    // 126/163 (2026): the "写信" tab is li[role=button] containing span.oz0 "写信" (no space).
    const write = page.locator("li[role=button]").filter({ hasText: /^\s*写\s*信\s*$/ }).first();
    if (!await write.isVisible().catch(() => false)) {
      const fallback = await find(page, ['span.oz0:text-matches("^\\s*写\\s*信\\s*$")', 'text=/^\\s*写\\s*信\\s*$/'], 8000);
      if (!fallback) return "no_compose";
      await fallback.click();
    } else await write.click();
    const to = await find(page, ["input.nui-editableAddr-ipt", 'input[aria-label*="收件人"]'], 12000);
    if (!to) return "no_fields";
    const subject = await find(page, ['input[id$="_subjectInput"]', 'div[aria-label*="主题"] input', 'input[aria-label*="主题"]'], 5000);
    if (!subject) return "no_fields";
    await typeAddress(page, to, mail.to);
    await subject.click();
    await subject.fill(mail.subject);
    if (!await fillBody(page, ["iframe.APP-editor-iframe", '[contenteditable="true"]'], mail.body)) return "no_body";
    return "filled";
  },
  async readBack(page) {
    return page.evaluate(() => {
      const visible = (el) => el && el.getBoundingClientRect().width > 0;
      const subject = [...document.querySelectorAll('input[id$="_subjectInput"]')].find(visible)?.value ?? "";
      const addrInput = [...document.querySelectorAll("input.nui-editableAddr-ipt")].find(visible);
      const box = addrInput?.closest("div[class*='Addr'], div[class*='addr'], .nui-editableAddr") ?? addrInput?.parentElement?.parentElement;
      const to = (box?.innerText ?? "").replace(/\s+/g, " ").trim() + (addrInput?.value ? " " + addrInput.value : "");
      const frame = [...document.querySelectorAll("iframe.APP-editor-iframe")].find(visible);
      const body = frame?.contentDocument?.body?.innerText ?? "";
      return { to, subject, body };
    }).catch(() => null);
  },
  async send(page) {
    const button = await find(page, ['div[role=button].nui-mainBtn:has-text("发送")', 'div[role=button]:has(span.nui-btn-text:text-is("发送"))', 'div[role="button"]:has-text("发送")'], 5000);
    if (!button) return false;
    await button.click();
    return true;
  },
};

const gmail = {
  async fill(page, mail) {
    const write = await find(page, ['div[role="button"][gh="cm"]', 'div[role="button"]:has-text("Compose")', 'div[role="button"]:has-text("写邮件")'], 10000);
    if (!write) return "no_compose";
    await write.click();
    const to = await find(page, ['input[aria-label="To recipients"]', 'input[aria-label="收件人"]', 'textarea[name="to"]', "input[peoplekit-id]"], 8000);
    const subject = await find(page, ['input[name="subjectbox"]'], 5000);
    if (!to || !subject) return "no_fields";
    await typeAddress(page, to, mail.to);
    await subject.fill(mail.subject);
    if (!await fillBody(page, ['div[aria-label="Message Body"]', 'div[aria-label="邮件正文"]', 'div[role="textbox"][contenteditable="true"]'], mail.body)) return "no_body";
    return "filled";
  },
  async readBack(page) {
    return page.evaluate(() => ({
      to: [...document.querySelectorAll('div[role="dialog"] [email], div[role="region"] [email]')].map((e) => e.getAttribute("email")).join(", "),
      subject: document.querySelector('input[name="subjectbox"]')?.value ?? "",
      body: document.querySelector('div[aria-label="Message Body"], div[aria-label="邮件正文"]')?.innerText ?? "",
    })).catch(() => null);
  },
  async send(page) {
    const button = await find(page, ['div[role="button"][data-tooltip^="Send"]', 'div[role="button"][aria-label^="Send"]', 'div[role="button"][data-tooltip^="发送"]', 'div[role="button"]:has-text("发送")'], 5000);
    if (!button) return false;
    await button.click();
    return true;
  },
};

// The input (or editable area) that belongs to a visible label such as "收件人" / "主题", in any frame. It is marked
// with data-espa-field so it can be filled and read back. Works across webmail layouts.
async function fieldNear(page, name, label) {
  for (const frame of page.frames()) {
    const found = await frame.evaluate(({ name, source }) => {
      const pattern = new RegExp(source);
      const visible = (el) => { const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0; };
      const editable = (el) => el.matches?.('input:not([type=hidden]):not([type=checkbox]):not([type=radio]):not([type=button]):not([type=submit]), textarea, [contenteditable="true"]');
      const labels = [...document.querySelectorAll("label, span, div, td, th, p, a")]
        .filter((el) => visible(el) && el.children.length <= 2 && pattern.test((el.innerText || "").trim()) && (el.innerText || "").trim().length <= 8);
      for (const label of labels) {
        let scope = label;
        for (let up = 0; up < 5 && scope; up++, scope = scope.parentElement) {
          const field = [...scope.querySelectorAll("*")].find((el) => editable(el) && visible(el) && !/搜索|search/i.test(el.getAttribute("placeholder") || el.getAttribute("aria-label") || ""));
          if (field) { field.setAttribute("data-espa-field", name); return true; }
        }
      }
      return false;
    }, { name, source: label.source }).catch(() => false);
    if (found) return frame.locator(`[data-espa-field="${name}"]`).first();
  }
  return null;
}

async function readMarked(page) {
  const out = {};
  for (const frame of page.frames()) {
    const part = await frame.evaluate(() => {
      const read = (name) => {
        const el = document.querySelector(`[data-espa-field="${name}"]`);
        if (!el) return undefined;
        const box = name === "to" ? el.closest("div,td,li")?.parentElement ?? el : el;
        return (name === "to" ? box.innerText + " " + (el.value ?? "") : el.value ?? el.innerText ?? "").replace(/\s+/g, " ").trim();
      };
      return { to: read("to"), subject: read("subject"), body: read("body") };
    }).catch(() => ({}));
    for (const [k, v] of Object.entries(part)) if (v !== undefined && !out[k]) out[k] = v;
  }
  return out;
}

async function markBody(page, selectors) {
  for (const selector of selectors) {
    const target = await find(page, [selector], 2500);
    if (!target) continue;
    const isFrame = await target.evaluate((el) => el.tagName === "IFRAME").catch(() => false);
    const box = isFrame ? (await target.contentFrame())?.locator("body") : target;
    if (!box) continue;
    await box.evaluate((el) => el.setAttribute("data-espa-field", "body")).catch(() => {});
    return box;
  }
  // Rich editors in frames: an editable <body>, or a designMode document (classic QQ Mail).
  for (const frame of page.frames()) {
    if (frame === page.mainFrame()) continue;
    const editable = await frame.evaluate(() => document.designMode === "on" || document.body?.isContentEditable === true).catch(() => false);
    if (!editable) continue;
    const box = frame.locator("body");
    await box.evaluate((el) => el.setAttribute("data-espa-field", "body")).catch(() => {});
    return box;
  }
  return null;
}

// New QQ Mail (wx.mail.qq.com, 2026), checked on the live page:
// - the compose form takes ~8 s to appear after "写信";
// - the recipient is a React chip editor: Enter picks the FIRST autocomplete suggestion (your own address becomes
//   "发表到我的Qzone"), so the address is typed and committed with ";". The chip shows only a nickname; its real
//   address is in the chip's React props.
const QQ_NEW = {
  compose: "div.frame-sidebar-compose-btn",
  to: 'input.cmp-account-input[aria-label="收件人"]',
  chip: ".mail-compose-receivers .xmail-cmp-account",
  subject: "input.subject-input",
  body: "#contentDiv_0, div.mail-content-editor-inner[contenteditable]",
};

// The addresses held by the recipient chips (React props), in order.
function qqRecipients(page) {
  return page.evaluate((selector) => [...document.querySelectorAll(selector)].map((chip) => {
    const key = Object.keys(chip).find((k) => k.startsWith("__reactEventHandlers") || k.startsWith("__reactProps"));
    const seen = new WeakSet();
    let text = "";
    try {
      text = JSON.stringify(key ? chip[key] : null, (k, v) => {
        if (typeof v === "function") return undefined;
        if (v && typeof v === "object") { if (seen.has(v) || v instanceof Node) return undefined; seen.add(v); }
        return v;
      }) ?? "";
    } catch { text = ""; }
    const found = text.match(/[\w.+-]+@[\w-]+(?:\.[\w-]+)+/);
    const invalid = /error|invalid|warn/i.test(chip.className);
    return { address: found ? found[0].toLowerCase() : "", nick: chip.innerText.trim(), invalid };
  }), QQ_NEW.chip).catch(() => []);
}

async function qqNewFill(page, mail) {
  await page.locator(QQ_NEW.compose).first().click();
  const to = page.locator(QQ_NEW.to).first();
  if (!await to.waitFor({ state: "visible", timeout: 25000 * timeScale }).then(() => true, () => false)) return "no_fields";
  await to.click();
  await to.pressSequentially(mail.to, { delay: 15 });
  // ";" ends the address and closes the suggestion list; the chip is made when the field loses focus.
  await page.keyboard.type(";");
  await sleep(400);
  const subject = page.locator(QQ_NEW.subject).first();
  if (!await subject.isVisible().catch(() => false)) return "no_fields";
  await subject.click();
  await sleep(700);
  const chips = await qqRecipients(page);
  if (!chips.some((chip) => chip.address === mail.to.toLowerCase() && !chip.invalid)) return "bad_recipient";
  await subject.click();
  await subject.fill(mail.subject);
  if (mail.body) {
    const body = page.locator(QQ_NEW.body).first();
    if (!await body.isVisible().catch(() => false)) return "no_body";
    await body.click();
    await page.keyboard.insertText(mail.body);
  }
  return "filled";
}

// QQ Mail: the new web app (wx.mail.qq.com) and the classic one (frame_html, compose inside iframe#mainFrame).
const qq = {
  async fill(page, mail) {
    const write = await find(page, [QQ_NEW.compose, "#composebtn", 'a[id="composebtn"]', 'text=/^\\s*写\\s*信\\s*$/', '[aria-label*="写信"]'], 20000);
    if (!write) return "no_compose";
    if (await page.locator(QQ_NEW.compose).first().isVisible().catch(() => false)) return qqNewFill(page, mail);
    await write.click();
    await sleep(1500);
    const to = await find(page, ["#toAreaCtrl input", 'input[aria-label*="收件人"]', 'input[placeholder*="收件人"]'], 5000)
      ?? await fieldNear(page, "to", /^收件人[:：]?$/);
    if (!to) return "no_fields";
    await to.evaluate((el) => el.setAttribute("data-espa-field", "to")).catch(() => {});
    await typeAddress(page, to, mail.to);
    const subject = await find(page, ["input#subject", 'input[aria-label*="主题"]', 'input[placeholder*="主题"]'], 4000)
      ?? await fieldNear(page, "subject", /^主\s*题[:：]?$/);
    if (!subject) return "no_fields";
    await subject.evaluate((el) => el.setAttribute("data-espa-field", "subject")).catch(() => {});
    await subject.click();
    await subject.fill(mail.subject);
    if (mail.body) {
      const body = await markBody(page, ["#QMEditorArea iframe", "iframe.qmEditorIfrmEditArea", 'iframe[id*="editor"]', ".ProseMirror",
        'div[contenteditable="true"][class*="editor"]', 'div[contenteditable="true"]']);
      if (!body) return "no_body";
      await body.click({ timeout: 4000 }).catch(() => {});
      await page.keyboard.insertText(mail.body);
    }
    return "filled";
  },
  async readBack(page) {
    if (!await page.locator(QQ_NEW.subject).first().isVisible().catch(() => false)) return readMarked(page);
    const chips = await qqRecipients(page);
    const rest = await page.evaluate(({ subject, body }) => ({
      subject: document.querySelector(subject)?.value ?? "",
      body: document.querySelector(body)?.innerText ?? "",
    }), { subject: QQ_NEW.subject, body: QQ_NEW.body }).catch(() => ({ subject: "", body: "" }));
    return { to: chips.map((chip) => chip.address || chip.nick).join(", "), ...rest };
  },
  async send(page) {
    // New QQ Mail: the compose toolbar's button whose text is exactly "发送" (not "已发送" / "分别发送").
    const fresh = page.locator("div.xmail-ui-btn").filter({ has: page.locator(".ui-btn-text", { hasText: /^\s*发送\s*$/ }) }).first();
    if (await fresh.isVisible().catch(() => false)) { await fresh.click(); return true; }
    const button = await find(page, ['a[name="sendbtn"]', 'text="发送"', 'div:text-is("发送")', 'span:text-is("发送")', 'button:text-is("发送")', 'div[role="button"]:text-is("发送")'], 6000);
    if (!button) return false;
    await button.click();
    return true;
  },
};

// Most webmail UIs: labelled recipient / subject fields, a rich-text body and a "发送"/"Send" button.
const generic = {
  async fill(page, mail, partialDraft) {
    if (!partialDraft || partialDraft === "no_compose") {
      const write = await find(page, ['text=/^\\s*写\\s*信\\s*$/', 'text=/^\\s*写邮件\\s*$/', '[aria-label*="写信"]', 'text=/^New mail$/i', 'text=/^New message$/i', 'text=/^Compose$/i'], 10000);
      if (!write) return "no_compose";
      await write.click();
    }
    const to = await find(page, ['input[placeholder*="收件人"]', 'input[aria-label*="收件人"]', '[aria-label*="收件人"] input', 'div[aria-label*="收件人"][contenteditable="true"]',
      'input[aria-label^="To"]', 'div[aria-label^="To"][contenteditable="true"]', 'input[placeholder*="To"]'], 8000)
      ?? await fieldNear(page, "to", /^(?:收件人|To)[:：]?$/i);
    const subject = await find(page, ['input[placeholder*="主题"]', 'input[aria-label*="主题"]', 'input[placeholder*="Subject" i]', 'input[aria-label*="Subject" i]'], 5000)
      ?? await fieldNear(page, "subject", /^(?:主\s*题|Subject)[:：]?$/i);
    if (!to || !subject) return "no_fields";
    await to.evaluate((el) => el.setAttribute("data-espa-field", "to")).catch(() => {});
    await subject.evaluate((el) => el.setAttribute("data-espa-field", "subject")).catch(() => {});
    if (partialDraft !== "no_body") await typeAddress(page, to, mail.to);
    await subject.fill(mail.subject);
    if (mail.body) {
      const body = await markBody(page, ['div[aria-label*="正文"][contenteditable="true"]', 'div[aria-label*="Message body" i][contenteditable="true"]',
        'div[role="textbox"][contenteditable="true"]', 'div[contenteditable="true"]']);
      if (!body) return "no_body";
      await body.click({ timeout: 4000 }).catch(() => {});
      await page.keyboard.insertText(mail.body);
    }
    return "filled";
  },
  readBack: readMarked,
  async send(page) {
    const button = await find(page, ['button:text-is("发送")', 'div[role="button"]:text-is("发送")', 'text="发送"', 'button[aria-label^="Send"]', 'button:text-is("Send")', 'text="Send"'], 6000);
    if (!button) return false;
    await button.click();
    return true;
  },
};

// Only explicit confirmations: "已发送" alone is also the Sent folder's name in every sidebar.
const SENT = /发送成功|邮件已发送|已成功发送|Message sent|Your message has been sent/i;


// ---------- diagnostics ----------
// The page's structure for fixing selectors: interactive elements with tag, id, classes, role, name, type, placeholder,
// aria-label and a short label. No field values or message text; email addresses are masked.
export async function outline(page) {
  const frames = [];
  for (const frame of page.frames()) {
    const items = await frame.evaluate(() => {
      const mask = (t) => String(t ?? "").replace(/[\w.+-]+@[\w.-]+/g, "<email>").replace(/\d{5,}/g, "<num>").trim();
      const visible = (el) => { const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0; };
      const clickable = (el) => el.children.length <= 3 && (el.innerText || "").trim().length > 0 && (el.innerText || "").trim().length <= 8 &&
        getComputedStyle(el).cursor === "pointer" && !(el.parentElement && getComputedStyle(el.parentElement).cursor === "pointer" &&
          (el.parentElement.innerText || "").trim() === (el.innerText || "").trim());
      const nodes = [...document.querySelectorAll('input, textarea, button, a, iframe, [role="button"], [contenteditable="true"], label, div, span, li')]
        .filter((el) => visible(el) && !(el.tagName === "INPUT" && ["hidden"].includes(el.type)) &&
          (!["DIV", "SPAN", "LI"].includes(el.tagName) || el.isContentEditable || clickable(el))).slice(0, 160);
      return nodes.map((el) => {
        const attrs = ["id", "name", "type", "role", "placeholder", "aria-label", "title"].map((k) => el.getAttribute(k) ? `${k}=${mask(el.getAttribute(k)).slice(0, 40)}` : null).filter(Boolean);
        const cls = typeof el.className === "string" ? el.className.trim().split(/\s+/).slice(0, 4).join(".") : "";
        const own = el.tagName === "INPUT" || el.tagName === "TEXTAREA" ? "" : mask((el.innerText || "").replace(/\s+/g, " ")).slice(0, 12);
        return `${el.tagName.toLowerCase()}${cls ? "." + cls : ""}${el.isContentEditable ? "[editable]" : ""} ${attrs.join(" ")}${own ? " «" + own + "»" : ""}`;
      });
    }).catch(() => []);
    if (items.length) frames.push({ frame: frame.url().replace(/([?&](?:sid|token|ticket|key)=)[^&#]+/gi, "$1…").slice(0, 120), items });
  }
  return { url: page.url().replace(/([?&](?:sid|token|ticket|key)=)[^&#]+/gi, "$1…"), frames };
}

// ---------- login state ----------

const CAPTCHA = /安全验证|拖动|滑块|向右滑|拼图|请完成验证|点击按钮进行验证|请依次点击|验证码错误|请输入验证码|请输入图片中|人机验证|captcha|verify you are human/i;
const VERIFY = /短信验证|手机验证|获取验证码|发送验证码|登录保护|异地登录|安全手机|扫码验证|身份验证|二次验证|设备验证|Verify it.s you|2-Step Verification/i;
// NetEase's "please go to the new website" notice (shown when its embedded login cannot use cookies).
const MOVED = /third-party cookies|第三方\s*cookie|go to the new website|前往新(?:网站|版)|去新(?:网站|版)/i;
const MOVED_BUTTONS = ['button:has-text("Go to the new website")', 'a:has-text("Go to the new website")', 'text=/前往新(网站|版)/', 'text=/去新(网站|版)/'];
const CAPTCHA_ELEMENTS = ['[class*="yidun"]', 'iframe[src*="captcha"]', 'iframe[src*="turing"]', "#tcaptcha_iframe", "#tcaptcha_transform", '[class*="geetest"]', "#newVcodeArea"];

async function pageText(page) {
  const parts = [];
  for (const frame of page.frames()) parts.push(await frame.evaluate(() => document.body?.innerText ?? "").catch(() => ""));
  return parts.join("\n");
}

async function anyVisible(page, selectors) {
  for (const frame of page.frames()) {
    for (const selector of selectors) {
      if (await frame.locator(selector).first().isVisible().catch(() => false)) return true;
    }
  }
  return false;
}

// "ok" | "wrong_password" | "captcha" | "verify" | "form" (login form shown) | "pending"
// `baseline` is the page text before submitting, so prompts that were already on the login page do not count.
export async function loginState(page, provider, baseline = "") {
  if (provider.loggedIn(page.url())) return "ok";
  if (provider.inbox && !await anyVisible(page, ['input[type="password"]']) && await anyVisible(page, provider.inbox)) return "ok";
  const text = await pageText(page);
  const fresh = (pattern) => pattern.test(text) && !pattern.test(baseline);
  if (WRONG_PASSWORD.test(text)) return "wrong_password";
  if (MOVED.test(text)) return "moved";
  if (await anyVisible(page, CAPTCHA_ELEMENTS) || fresh(CAPTCHA)) return "captcha";
  if (baseline && fresh(VERIFY)) return "verify";
  if (await anyVisible(page, ['input[type="password"]'])) return "form";
  return "pending";
}

async function waitForLogin(page, provider, baseline, timeout) {
  const deadline = Date.now() + timeout * timeScale;
  let state = "pending";
  do {
    await sleep(800);
    state = await loginState(page, provider, baseline);
    if (state === "ok" || state === "wrong_password" || state === "captcha" || state === "verify" || state === "moved") return state;
  } while (Date.now() < deadline);
  return state;
}

// "获取验证码 / 发送验证码" on a verification page; true when the page then shows the code was sent (or a countdown).
const CODE_BUTTONS = ['button:text-matches("^\\s*(获取|发送|免费获取)(短信)?验证码\\s*$")', 'a:text-matches("^\\s*(获取|发送|免费获取)(短信)?验证码\\s*$")',
  'span:text-matches("^\\s*(获取|发送|免费获取)(短信)?验证码\\s*$")', 'div:text-matches("^\\s*(获取|发送|免费获取)(短信)?验证码\\s*$")',
  'input[type=button][value*="验证码"]'];
async function requestCode(page) {
  const button = await find(page, CODE_BUTTONS, 2000);
  if (!button) return false;
  await button.click({ timeout: 4000 }).catch(() => button.click({ force: true, timeout: 2000 }));
  await sleep(1500);
  return pageHas(page, /已发送|秒后|重新(获取|发送)|sent/i);
}

// ---------- the flow ----------

// io: { withPage(fn), step(label, status), handoff(reason) -> bool, account }
export async function sendMail(io, mail) {
  const to = String(mail.to ?? "").trim();
  const subject = String(mail.subject ?? "").trim();
  const body = String(mail.body ?? "");
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(to)) return { isError: true, text: "收件人地址无效。" };
  if (!subject) return { isError: true, text: "缺少邮件主题。" };
  const from = String(mail.from ?? io.account?.email ?? "").toLowerCase();
  const provider = await resolveProvider(from, [mail.provider, io.account?.hint].filter(Boolean).join(" "));
  if (!provider) {
    return { isError: true, text: from ? `暂不支持自动登录 ${from.split("@")[1]} 的网页邮箱（不是已知的个人邮箱，也没认出企业邮箱服务商）。如果是网易企业邮箱，请用 provider: "netease_qiye" 再调用一次；否则改用 browser_* 工具，或请用户说明。`
      : "不知道用哪个邮箱发送。请让用户提供发件邮箱（例如：我的邮箱是 xxx@126.com，密码是 …）。" };
  }
  const credentials = io.account && io.account.email === from ? io.account : null;
  if (usesMailSMTP(provider, credentials)) return sendBySMTP(io, provider, { from, to, subject, body }, credentials);
  if (provider.id === "pku-student") return sendPkuMail(io,provider,credentials,{from,to,subject,body});
  if (provider.googleWindow) return sendWithGoogleWindow(io, provider, { from, to, subject, body });

  // 1. Open the mailbox; log in if needed. Everything that can be done for the user is done here; only a check that
  //    must be passed by the person (slider, SMS code, QR scan) is handed to the takeover panel, with a precise ask.
  const trace = io.trace ?? (() => {});
  const label = `登录${provider.name}`;
  io.step(label, "running");
  await io.withPage(async (page) => {
    // One tab only: stray tabs made the panel and the flow look at different pages.
    for (const other of page.context().pages()) if (other !== page) await other.close().catch(() => {});
    await page.goto(provider.home(provider.domain), { waitUntil: "domcontentloaded", timeout: 30000 }).catch(() => {});
    for (let i = 0; i < 12 && !provider.loggedIn(page.url()); i++) await sleep(700);
  });
  let state = await io.withPage((page) => loginState(page, provider));
  trace(`opened ${provider.id}: ${state}`);
  let attempts = 0;
  let handoffs = 0;
  while (state !== "ok") {
    if (state === "wrong_password") {
      await io.snapshot?.("wrong-password");
      io.step(label, "failed");
      return { isError: true, text: `${provider.name}提示账号或密码错误，没有发送。请让用户核对账号和密码后再发一次。` };
    }
    if (state === "moved") {
      // Follow the mailbox to its stand-alone login page and log in there.
      state = await io.withPage(async (page) => {
        const button = await find(page, MOVED_BUTTONS, 4000);
        const popup = page.context().waitForEvent("page", { timeout: 6000 }).catch(() => null);
        if (button) await button.click().catch(() => {});
        const opened = await popup;
        if (opened) {
          // Keep one tab: move to the page the button opened.
          await page.goto(opened.url(), { waitUntil: "domcontentloaded", timeout: 30000 }).catch(() => {});
          await opened.close().catch(() => {});
        }
        await sleep(2500);
        const next = await loginState(page, provider);
        return next === "moved" ? "pending" : next;
      });
      trace(`after moved notice: ${state}`);
      attempts = Math.min(attempts, 1);
      continue;
    }
    // Fill in the account and password ourselves (again after a check that reset the form).
    if (credentials && provider.login && attempts < 2 && (state === "form" || state === "pending")) {
      attempts++;
      state = await io.withPage(async (page) => {
        const baseline = await pageText(page);
        const result = await provider.login(page, credentials).catch((error) => { trace("login error " + error.message); return "no_form"; });
        trace(`login attempt ${attempts}: ${result}`);
        if (result !== "submitted") return result === "no_form" ? "pending" : result;
        return waitForLogin(page, provider, baseline, 30000);
      });
      trace(`after attempt ${attempts}: ${state}`);
      continue;
    }
    // Only the person can do this part.
    if (handoffs >= 3) break;
    handoffs++;
    // A code sent by SMS: request it ourselves so the person only has to type it in.
    let codeSent = false;
    if (state === "verify") {
      codeSent = await io.withPage((page) => requestCode(page)).catch(() => false);
      trace(`verification code requested: ${codeSent}`);
    }
    await io.snapshot?.("handoff-" + state);
    const ask = state === "captcha"
      ? `${provider.name}要求安全验证：账号和密码 ESPA 已经填好并点了登录，请在下方页面完成滑块/图形验证（只需完成验证），然后点「交还并允许读取当前页」，其余的 ESPA 会继续完成。`
      : state === "verify"
        ? (await io.withPage((page) => pageHas(page, /安全设备|发送了通知|点击正确数字|邮箱大师/)).catch(() => false)
          ? `${provider.name}要求登录二次验证：请打开手机上的「网易邮箱大师」，点和下方页面一样的数字（页面上「90天内该设备不需要进行登录验证」保持勾选），通过后点「交还并允许读取当前页」，其余的 ESPA 会继续完成。`
          : codeSent
            ? `${provider.name}要求短信验证：ESPA 已替你点了「获取验证码」，请把手机收到的验证码填进下方页面并提交，然后点「交还并允许读取当前页」，其余的 ESPA 会继续完成。`
            : `${provider.name}要求验证身份：请在下方页面完成短信验证码或扫码确认，然后点「交还并允许读取当前页」，其余的 ESPA 会继续完成。`)
        : credentials
          ? `${provider.name}的登录页没有按预期响应。请在下方页面看一下是否需要验证或点击登录，完成后点「交还并允许读取当前页」。`
          : `请在下方页面登录${provider.name}（${from}），完成后点「交还并允许读取当前页」。也可以在聊天里直接告诉 ESPA 邮箱和密码，由 ESPA 代你登录。`;
    io.step("等你完成验证", "running");
    if (!await io.handoff(ask)) {
      io.step("等你完成验证", "已取消");
      return { isError: true, text: "用户取消了验证，邮件没有发送。" };
    }
    io.step("等你完成验证", "done");
    // The user may hand back right after the check; give the login time to finish on its own.
    state = await io.withPage(async (page) => waitForLogin(page, provider, "", 20000));
    trace(`after handoff ${handoffs}: ${state}`);
    if ((state === "pending" || state === "form") && credentials && provider.login) {
      // A finished check often resets the form: submit the account again ourselves.
      attempts = Math.min(attempts, 1);
      if (state === "form") continue;
    }
    if (state === "pending" || state === "form") {
      // A finished check sometimes leaves the user on the start page: open the inbox again.
      state = await io.withPage(async (page) => {
        await page.goto(provider.home(provider.domain), { waitUntil: "domcontentloaded", timeout: 30000 }).catch(() => {});
        return waitForLogin(page, provider, "", 8000);
      });
    }
  }
  if (state !== "ok") {
    await io.snapshot?.("not-logged-in");
    await io.outline?.("not-logged-in");
    io.step(label, "failed");
    return { isError: true, text: `没能登录${provider.name}（最后的页面状态：${state}），邮件没有发送。` };
  }
  io.step(label, "done");

  return composeAndSend(io, provider, { to, subject, body }, from);
}

const ADDRESS = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const mailSummary = ({ from, to, subject, body }) => [`发件人：${from}`, `收件人：${to}`, `主题：${subject}`, "", body || "（无正文）"].join("\n");

// The editable "send this mail?" card. { ok: true, mail } with what the user confirmed (possibly edited),
// or { ok: false, result } to return as is.
async function confirmMail(io, mail) {
  io.step("等你确认邮件内容", "running");
  const answer = io.confirm ? await io.confirm(mailSummary(mail), { to: mail.to, subject: mail.subject, body: mail.body }) : true;
  if (answer !== true && !(answer && typeof answer === "object" && answer.values)) {
    io.step("等你确认邮件内容", "已取消");
    return { ok: false, result: { isError: true, text: answer === null
      ? "需要在 Mac 的 ESPA 窗口里确认后才能发送，这次没有发送。" : "用户没有确认，邮件没有发送。请询问用户要修改什么。" } };
  }
  const edits = answer === true ? {} : answer.values;
  const next = { ...mail,
    to: String(edits.to ?? mail.to).trim(),
    subject: String(edits.subject ?? mail.subject).trim(),
    body: String(edits.body ?? mail.body ?? "") };
  if (!ADDRESS.test(next.to)) {
    io.step("等你确认邮件内容", "failed");
    return { ok: false, result: { isError: true, text: `修改后的收件人「${next.to}」不是有效的邮箱地址，邮件没有发送。` } };
  }
  if (!next.subject) {
    io.step("等你确认邮件内容", "failed");
    return { ok: false, result: { isError: true, text: "修改后的邮件没有主题，邮件没有发送。" } };
  }
  io.step("等你确认邮件内容", "done");
  return { ok: true, mail: next, edited: answer !== true };
}

const squash = (text) => String(text ?? "").replace(/\s+/g, "");
// Does the compose page hold what the user confirmed? (Address chips and editors add their own spacing.)
function pageMatches(actual, { to, subject, body }) {
  if (!actual) return false;
  if (!squash(actual.to).toLowerCase().includes(squash(to).toLowerCase())) return false;
  if (squash(actual.subject) !== squash(subject)) return false;
  const start = squash(body).slice(0, 40);
  return !start || squash(actual.body).includes(start);
}

// 2. Confirm (the card is editable), write exactly that, check the page holds it, then send.
// Shared by every webmail provider.
async function composeAndSend(io, provider, { to, subject, body }, from) {
  const trace = io.trace ?? (() => {});
  const confirmed = await confirmMail(io, { from, to, subject, body });
  if (!confirmed.ok) return confirmed.result;
  ({ to, subject, body } = confirmed.mail);
  if (confirmed.edited) trace("mail edited in the confirmation card");
  io.step("填写邮件", "running");
  const mailParts = { to, subject, body };
  let composer = provider.composer;
  let filled = await io.withPage((page) => composer.fill(page, mailParts).catch((error) => { trace("fill error " + error.message.split("\n")[0]); return "no_fields"; }));
  trace("fill (" + provider.id + "): " + filled);
  if (filled !== "filled" && composer !== generic && !provider.noGenericFallback) {
    composer = generic;
    filled = await io.withPage(async page => {
      if (provider.id !== "pku-student") {
        await page.goto(provider.home(provider.domain), {waitUntil:"domcontentloaded",timeout:30000}).catch(() => {});
        await sleep(2500);
      }
      return composer.fill(page, mailParts, provider.id === "pku-student" ? filled : undefined).catch(() => "no_fields");
    });
    trace("fill (generic): " + filled);
  }
  if (filled !== "filled") {
    await io.snapshot?.("fill-" + filled);
    await io.outline?.("fill-" + filled);
    // Rare: the page layout did not match at all. The user fills it in the same page; ESPA still confirms and checks.
    io.step("填写邮件", "等你补充");
    if (!await io.handoff(`ESPA 没能自动填写这封邮件。请在下方页面写好：收件人 ${to}，主题「${subject}」${body ? "，正文见聊天" : ""}，先不要点发送，填好后点「交还并允许读取当前页」。`)) {
      io.step("填写邮件", "failed");
      return { isError: true, text: "用户取消了操作，邮件没有发送。" };
    }
  }
  const actual = await io.withPage((page) => composer.readBack(page)).catch(() => null);
  io.step("填写邮件", "done");
  // Sent straight away when the page holds what was confirmed; otherwise the user checks the page's version first.
  if (!pageMatches(actual, { to, subject, body })) {
    trace(`page differs from the confirmed mail (${actual ? "read back" : "not readable"})`);
    const shown = (value, fallback) => String(value ?? "").trim() || fallback;
    const summary = [`发件人：${from}`, `收件人：${shown(actual?.to, to)}`, `主题：${shown(actual?.subject, subject)}`, "",
      shown(actual?.body, body || "（无正文）")].join("\n");
    io.step("核对页面内容", "running");
    const checked = io.confirm ? await io.confirm("写信页上的内容和你确认的不完全一样，请核对页面上的实际内容：\n\n" + summary) : true;
    if (checked !== true) {
      io.step("核对页面内容", "已取消");
      return { isError: true, text: checked === null
        ? "需要在 Mac 的 ESPA 窗口里确认后才能发送，这次没有发送。"
        : "用户没有确认，邮件没有发送（写信页仍保留草稿内容）。请询问用户要修改什么。" };
    }
    io.step("核对页面内容", "done");
  }

  io.step("发送邮件", "running");
  const pressed = await io.withPage((page) => composer.send(page).catch(() => false));
  let sent = pressed && await io.withPage(async (page) => {
    for (let i = 0; i < 20; i++) { await sleep(600); if (await pageHas(page, SENT)) return true; }
    return false;
  });
  trace(`send pressed=${pressed} sent=${sent}`);
  if (!sent) {
    await io.snapshot?.("send-unconfirmed");
    await io.outline?.("send-unconfirmed");
    io.step("发送邮件", "等你处理");
    if (!await io.handoff(pressed
      ? "已点了发送，但页面没有出现「发送成功」（可能需要验证码或确认）。请在下方页面处理后点「交还并允许读取当前页」。"
      : "没找到发送按钮。请在下方页面点「发送」，然后点「交还并允许读取当前页」。")) {
      io.step("发送邮件", "failed");
      return { isError: true, uncertain: pressed, text: "用户取消了操作，请在已发送邮件中核实结果。" };
    }
    sent = await io.withPage((page) => pageHas(page, SENT));
    if (!sent) {
      io.step("发送邮件", "结果待确认");
      return { text: `页面上没有看到「发送成功」。请告诉用户去${provider.name}的「已发送」里确认是否已发给 ${to}。` };
    }
  }
  io.step("发送邮件", "done");
  return { sent:true, text: `邮件已发送：从 ${from} 发给 ${to}，主题「${subject}」。如果用户还要求了其他步骤，接着做；否则用一句话告诉用户邮件已经完成发送。` };
}

export function usesMailSMTP(provider, account) {
  return !!(provider?.smtp && account && (provider.id === "gmail" ? isAppPassword(account.password) : account.authorizationCode));
}

export const isAppPassword = (value) => /^[a-z]{4}(?:[ \u00a0]?[a-z]{4}){3}$/i.test(String(value ?? "").trim());

// Gmail with an ordinary password: Google only accepts a sign-in made by the person in a normal browser window.
// ESPA opens one (email prefilled) and waits for "我已登录"; then it writes the mail in Gmail, confirms and sends.
async function sendWithGoogleWindow(io, provider, mail) {
  const trace = io.trace ?? (() => {});
  const label = "登录 Gmail";
  if (!io.withGooglePage || !io.googleSignIn) return { isError: true, text: "这台 Mac 的浏览器不支持 Gmail 登录窗口。" };
  const openInbox = () => io.withGooglePage(async (page) => {
    for (const other of page.context().pages()) if (other !== page) await other.close().catch(() => {});
    await page.goto(provider.home(), { waitUntil: "domcontentloaded", timeout: 45000 }).catch(() => {});
    for (let i = 0; i < 15 && !provider.loggedIn(page.url()); i++) await sleep(800);
    return page.url();
  });
  io.step(label, "running");
  let url = await openInbox();
  trace(`gmail opened: ${provider.loggedIn(url) ? "signed in" : "needs sign-in"}`);
  if (!provider.loggedIn(url)) {
    io.step("等你在 Google 窗口登录", "running");
    const signedIn = await io.googleSignIn(mail.from);
    if (signedIn !== true) {
      io.step("等你在 Google 窗口登录", "已取消");
      return { isError: true, text: signedIn === null ? "需要在 Mac 的 ESPA 窗口里完成 Gmail 登录，这次没有发送。" : "用户取消了 Gmail 登录，邮件没有发送。" };
    }
    url = await openInbox();
    trace(`gmail after sign-in: ${provider.loggedIn(url) ? "signed in" : "still signed out"}`);
    if (!provider.loggedIn(url)) {
      await (io.googleSnapshot ?? io.snapshot)?.("gmail-not-signed-in");
      io.step("等你在 Google 窗口登录", "failed");
      return { isError: true, text: "Gmail 还没有登录成功（可能在 Google 窗口里没有完成登录，或 Google 没有放行这次登录）。" +
        `可以再试一次；也可以在 ${provider.smtp.help} 生成 16 位「应用专用密码」发给 ESPA，ESPA 会直接发送。` };
    }
    io.step("等你在 Google 窗口登录", "done");
  }
  io.step(label, "done");
  return composeAndSend({ ...io, withPage: io.withGooglePage, snapshot: io.googleSnapshot ?? io.snapshot }, provider, mail, mail.from);
}

// Gmail (and any provider with `smtp`): confirm, then submit over SMTP with the app password. No browser involved.
async function sendBySMTP(io, provider, mail, credentials) {
  const trace = io.trace ?? (() => {});
  let { from, to, subject, body } = mail;
  if (!credentials) {
    return { isError: true, text: `${provider.name} 不允许自动化浏览器登录，ESPA 用 Google 官方的「${provider.smtp.passwordName}」发信。` +
      `请让用户先开启两步验证，在 ${provider.smtp.help} 生成一个应用专用密码，然后在聊天里告诉 ESPA：` +
      `我的邮箱是 ${from || "xxx@gmail.com"}，应用专用密码是 xxxx xxxx xxxx xxxx。` };
  }
  const confirmed = await confirmMail(io, { from, to, subject, body });
  if (!confirmed.ok) return confirmed.result;
  ({ to, subject, body } = confirmed.mail);
  io.step(`通过 ${provider.name} 发送邮件`, "running");
  try {
    // Routes: the Mac's proxy, then direct (a proxy may not tunnel port 465 while a TUN-mode VPN carries it directly).
    const systemProxy = await io.proxy?.().catch(() => null) ?? null;
    const routes = systemProxy ? [systemProxy, null] : [null];
    for (let i = 0; i < routes.length; i++) {
      trace(`smtp ${provider.smtp.host} via ${routes[i] ? "system proxy" : "direct"}`);
      try {
        await smtpSend({ host: provider.smtp.host, port: provider.smtp.port, user: from, pass: provider.id === "gmail" ? credentials.password.replace(/\s+/g, "") : credentials.password,
          from, to, subject, body, proxy: routes[i], timeout: 15000, ...(io.smtpOptions ?? {}) });
        break;
      } catch (error) {
        const safeToRetry = error instanceof SMTPError && ["connect", "ehlo"].includes(error.stage) && ["network", "timeout"].includes(error.code);
        if (!safeToRetry || i === routes.length - 1) throw error;
        trace(`route failed before login (${error.message.slice(0, 60)}), trying next`);
      }
    }
    io.step(`通过 ${provider.name} 发送邮件`, "done");
    trace("smtp accepted");
    return { sent:true, text: `邮件已发送：从 ${from} 发给 ${to}，主题「${subject}」。如果用户还要求了其他步骤，接着做；否则用一句话告诉用户邮件已经完成发送。` };
  } catch (error) {
    io.step(`通过 ${provider.name} 发送邮件`, "failed");
    trace(`smtp failed: ${error?.code ?? "error"}`);
    const code = error instanceof SMTPError ? error.code : "network";
    if (error.stage === "submitted" && ["network", "timeout"].includes(code))
      return {isError:true, uncertain:true, text:"邮件已提交，但连接在回执前中断。请查看已发送邮件，避免重发。"};
    if (provider.id !== "gmail" && ["auth","app_password_required"].includes(code))
      return {isError:true, text:provider.name + "未接受客户端授权码。请检查授权码，或用邮箱登录密码通过网页发送。"};
    const text = code === "app_password_required" || code === "auth"
      ? `${provider.name} 拒绝了登录：需要 Google 的「应用专用密码」（16 位字母），不是账号的登录密码。请让用户在 ${provider.smtp.help} 生成后再发一次。`
      : code === "rejected" ? `${provider.name} 拒绝了收件人 ${to}，邮件没有发送。`
      : code === "network" || code === "timeout" ? `连不上 ${provider.smtp.host}（${error.message}）。在国内需要开启代理（VPN）后再试，邮件没有发送。`
      : `发送失败：${error.message}。邮件没有发送。`;
    return { isError: true, text };
  }
}

export const mailToolSchema = {
  name: "mail_send",
  description: "Send an email from the user's own mailbox (126/163/yeah, 网易企业邮箱 on any company domain, and QQ/Foxmail in ESPA's browser; Gmail; Outlook). " +
    "ESPA logs in with the account the user gave in this chat (you never see the password) and hands any verification to the user. " +
    "Use this whenever the user asks to send an email (never the browser tools). One call per mail: do not call it again " +
    "for the same mail unless the user asks. Returns when the mail is sent.",
  inputSchema: { type: "object", properties: {
    to: { type: "string", description: "Recipient email address" },
    subject: { type: "string" },
    body: { type: "string", description: "Mail body text (may be empty)" },
    from: { type: "string", description: "Sender address if the user named one; defaults to the account given in this chat" },
    provider: { type: "string", enum: ["netease_qiye"], description: "Only for a company-domain address the user called 网易企业邮箱 / qiye.163.com; usually detected automatically" },
  }, required: ["to", "subject"], additionalProperties: false },
};
export const _internal = { find, providers };
export const _testing = { fieldNear, readMarked, markBody, qq, qqRecipients, QQ_NEW };
