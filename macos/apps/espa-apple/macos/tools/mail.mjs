// SPDX-License-Identifier: MIT
// Ordinary mail tasks receive exactly one restricted transport. Native credentials stay on the Mac.
// The separate JS SMTP caller below cannot be selected by a task.
import { SMTPError, smtpSend } from "./smtp.mjs";

const EMAIL = /[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/g;
const OWN = /(?:我的|本人|my|own|登录|登陆|账号|帐号|账户|发件(?:人|邮箱)|from)\s*(?:邮箱|email|e-mail|mail|账号|帐号)?\s*(?:地址)?\s*(?:是|为|is|:|：|=)?\s*$/i;
const VAULT_TTL = 2 * 60 * 60 * 1000;
export const REDACTED = "[密码已由 ESPA 保管，不显示]";

// Hide all detected secrets before a message reaches the model, even without a sender address.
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
  // Preserve non-ASCII credentials with an explicit delimiter rather than leaking a Unicode suffix.
  run(KEYWORD + "\\s*(?:是|为|is|:|：|=)\\s*(?:[:：]\\s*)?([^\\s,，。；;、\"“”'‘’「」\x60]{1,128})",
    "gi", 1, true, m => /[^\x21-\x7e]/.test(m[1]) && /[\x21-\x7e]/.test(m[1]) ? m[1] : null);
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
  const emails = [...text.matchAll(EMAIL)].filter((m) =>
    !found.some((f) => m.index >= f.index && m.index < f.index + f.length) &&
    !RECIPIENT_BEFORE.test(text.slice(Math.max(0, m.index - 12), m.index)));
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

function providerPage(provider, page) {
  const current = URL.parse(page.url());
  if (current?.protocol !== "https:" || current.port || current.username || current.password) return false;
  if (provider.id === "pku-student") return pkuMailURL(page.url());
  const host = new URL(provider.home(provider.domain)).hostname;
  return current.hostname === host || current.hostname.endsWith("." + host) ||
    (provider.id === "netease_qiye" && current.hostname.endsWith(".qiye.163.com")) ||
    (provider.id === "outlook" && current.hostname === "outlook.office.com");
}

function sameFrameOrigin(page, frame) {
  const url = frame.url?.() ?? page.url();
  return url === "about:blank" || url === "about:srcdoc" || URL.parse(url)?.origin === URL.parse(page.url())?.origin;
}

// ---------- page helpers (Playwright) ----------

// Tests shrink every wait; production runs at 1.
let timeScale = 1;
export function setMailTimeScale(value) { timeScale = value; }
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms * timeScale));

// Personal mailbox grants cover only an unambiguous control in the verified top page.
async function find(page, selectors, timeout = 8000, allowedDomains, current) {
  const deadline = Date.now() + timeout * timeScale;
  do {
    if (current && !await current()) return null;
    for (const frame of current ? [page] : page.frames()) {
      if (!allowedDomains && !sameFrameOrigin(page, frame)) continue;
      if (allowedDomains) {
        const origin = URL.parse(frame.url());
        if (origin?.protocol !== "https:" || !allowedDomains.some(d => origin.hostname === d || origin.hostname.endsWith("." + d))) continue;
      }
      for (const selector of selectors) {
        const locator = current ? frame.locator(selector).filter({ visible: true }) : frame.locator(selector).first();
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
      if (!permitted(io, { from: credentials.email })) return blockedMail();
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
      const ask = typedCode && !io.manualSignIn ? "请在下方页面填写图形验证码，然后点「交还并允许读取当前页」。ESPA 会提交登录；如果你已点过登录，会从收件箱继续。"
        : "请在下方页面完成邮箱登录或身份验证，看到收件箱后点「交还并允许读取当前页」。";
      if (!await io.handoff(ask,page)) {
        io.step("等你完成验证","已取消");
        return {status:"cancelled",isError:true,text:"用户取消了验证，邮件没有发送。"};
      }
      io.step("等你完成验证","done");
      // A manual submit can leave the original form visible while the inbox opens in a new tab.
      if (!io.manualSignIn && typedCode && submissions === before && !context.pages().some(tab => !tabs.has(tab))) {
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

// Runs inside a single frame. Pending To/Cc/Bcc values can become recipients when the send button blurs an input.
function readComposerFields(kind) {
  const all = selector => [...document.querySelectorAll(selector)];
  const visible = element => element.getBoundingClientRect().width > 0;
  const shown = el => visible(el) && el.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true });
  const value = element => (element?.value ?? element?.innerText ?? "").trim();
  const expected = kind?.review ?? kind?.submit;
  const email = kind?.sender ?? kind?.receipt ?? expected?.from;
  const restricted = typeof kind === "object";
  if (restricted) {
    if (location.href !== kind.url || all('input[type=password], input[autocomplete="one-time-code"]').some(visible)) return false;
    const account = all("#spnUid");
    if (kind.sender && account.length <= 1 && !account[0]?.textContent.trim()) return null;
    if (account.length !== 1 || !shown(account[0]) || value(account[0]).toLowerCase() !== email ||
        account[0].textContent.trim().toLowerCase() !== email) return false;
  }
  const senders = new Set();
  const fromControls = all('input[name="from" i], select[name="from" i], #spnUid, #useraddr, [aria-label^="发件人"], [aria-label^="From:" i], [aria-label*="Google Account:" i], [aria-label*="Google 帐号"]');
  for (const el of fromControls) {
    if (el.closest('[contenteditable="true"]')) continue;
    const raw = [value(el), el.getAttribute("aria-label"), el.getAttribute("title")].join(" ");
    for (const address of raw.match(/[\w.+-]+@[\w.-]+\.[a-z]{2,}/ig) ?? []) senders.add(address.toLowerCase());
  }
  const from = senders.size === 1 ? [...senders][0] : undefined;
  if (restricted && (!from || from !== email)) return false;
  if (senders.size > 1) return null;
  if (kind?.sender) return true;
  const accepted = () => all('#status, [role="status"], .nui-msgbox').some(el =>
    !el.closest('[contenteditable="true"]') && (!kind?.receipt || shown(el)) &&
      /^(?:发送成功|邮件已发送|已成功发送)[！!。]?$/.test(el.textContent.trim()));
  if (kind?.receipt) return accepted();
  const addressFields = all("input, textarea, select, [contenteditable=true]").filter(element => {
    if (element.matches(".nui-editableAddr-ipt, [peoplekit-id], [data-espa-field=to], input[type=email]")) return true;
    const labels = ["name", "id", "aria-label", "placeholder", "title"].map(name => element.getAttribute(name) ?? "");
    return labels.some(label => /收件人|抄送|密送|密件|(?:^|[_\s-])(?:to|cc|bcc|recipients?)(?:$|[_\s:-])/i.test(label));
  });
  const marked = name => document.querySelector('[data-espa-field="' + name + '"]');
  const pending = addressFields.some(element => value(element) && !(kind === "marked" && element === marked("to")));
  const copies = all('#ccAreaCtrl, #bccAreaCtrl, [aria-label*="抄送"], [aria-label*="密送"], [aria-label^="Cc" i], [aria-label^="Bcc" i]')
    .some(box => box.querySelector('[email], [data-email], .nui-addr') || box.textContent?.includes("@"));
  if (kind === "qq") return { from, pending, copies };
  if (kind === "gmail") {
    const chips = all('div[role="dialog"] [email], div[role="region"] [email]');
    const subjects = all('input[name="subjectbox"]');
    const bodies = all('div[aria-label="Message Body"], div[aria-label="邮件正文"]');
    if (subjects.length !== 1 || bodies.length !== 1) return null;
    return { from, to: chips.map(el => el.getAttribute("email")).join(", "), pending, copies,
      subject: subjects[0].value, body: bodies[0].innerText };
  }
  if (kind === "netease" || restricted) {
    const subjects = all(restricted ? 'input[id$="_subjectInput"], div[aria-label*="主题"] input, input[aria-label*="主题"]' :
      'input[id$="_subjectInput"]').filter(visible);
    const frames = all("iframe.APP-editor-iframe").filter(visible);
    if (subjects.length !== 1 || frames.length !== 1) return null;
    const boxes = new Set(all('input.nui-editableAddr-ipt, input[aria-label*="收件人"]').map(input =>
      input.closest(".nui-editableAddr") ?? input.closest("div[class*='Addr'], div[class*='addr']") ?? input.parentElement?.parentElement));
    const to = [...boxes].map(box => value(box)).filter(Boolean).join(", ");
    const editor = frames[0].contentDocument?.body;
    const subject = subjects[0].value, body = editor?.innerText;
    if (!restricted) return { from, to, pending, copies, subject, body };

    // A visible chip can hide a different address. Rich content is outside the plain text approval.
    const raw = [...boxes].map(box => box.textContent.trim()).filter(Boolean).join(", ");
    const aliases = [...boxes].some(box => [box, ...box.querySelectorAll("*")].some(el =>
      [...el.attributes].some(({ value }) => value.includes("@") && value.trim() !== expected.to)));
    const plain = editor && !editor.querySelector(":not(div, p, span, br)") &&
      editor.textContent.replaceAll(/[\r\n]/g, "") === body.replaceAll(/[\r\n]/g, "");
    const buttons = all('div[role="button"].nui-mainBtn, div[role="button"]:has(span.nui-btn-text)')
      .filter(el => shown(el) && value(el) === "发送" && el.textContent.trim() === "发送");
    if (pending || copies || aliases ||
        raw !== expected.to || to !== expected.to || subject !== expected.subject || !plain ||
        body.replaceAll("\r\n", "\n") !== expected.body.replaceAll("\r\n", "\n") ||
        accepted() || buttons.length !== 1 || buttons[0].matches('[disabled], [aria-disabled="true"]')) return false;
    if (kind.review) return true;
    // Keep verification and dispatch in one DOM task. Never let a locator retry the click.
    if (!Number.isSafeInteger(kind.expiresAt) || Date.now() >= kind.expiresAt) return false;
    buttons[0].click();
    return true;
  }
  const to = marked("to"), subject = marked("subject"), body = marked("body");
  const box = to?.closest("div,td,li")?.parentElement;
  const recipient = box ? (value(box) + " " + (to.value ?? "")).trim() : value(to);
  return { from, to: to ? recipient : undefined, pending, copies,
    subject: subject?.value ?? subject?.innerText, body: body?.value ?? body?.innerText };
}

const netease = {
  async fill(page, mail, current) {
    // 126/163 (2026): the "写信" tab is li[role=button] containing span.oz0 "写信" (no space).
    const tabs = page.locator("li[role=button]").filter({ hasText: /^\s*写\s*信\s*$/ });
    const write = current ? tabs.filter({ visible: true }) : tabs.first();
    if (current) await write.waitFor({ state: "visible", timeout: 8000 * timeScale });
    if (!await write.isVisible().catch(() => false)) {
      if (current) return "no_compose";
      const fallback = await find(page, ['span.oz0:text-matches("^\\s*写\\s*信\\s*$")', 'text=/^\\s*写\\s*信\\s*$/'], 8000);
      if (!fallback) return "no_compose";
      await fallback.click();
    } else {
      if (current && !await current()) return "blocked";
      await write.click();
    }
    const to = await find(page, ["input.nui-editableAddr-ipt", 'input[aria-label*="收件人"]'], 12000, undefined, current);
    if (!to) return "no_fields";
    const subject = await find(page, ['input[id$="_subjectInput"]', 'div[aria-label*="主题"] input', 'input[aria-label*="主题"]'], 5000, undefined, current);
    if (!subject) return "no_fields";
    if (current) {
      // A restricted grant cannot authorize global keystrokes or an unrelated editable surface.
      const frame = await find(page, ["iframe.APP-editor-iframe"], 5000, undefined, current);
      const editor = await frame?.evaluateHandle(el => {
        const body = el.contentDocument?.body;
        return body?.isContentEditable && !body.textContent.trim() ? body : null;
      });
      const box = editor?.asElement();
      if (!box || !await current()) return "no_body";
      await to.fill(mail.to, { timeout: 4000 });
      if (!await current()) return "blocked";
      await to.press("Enter", { timeout: 4000 });
      await sleep(400);
      if (!await current()) return "blocked";
      await subject.fill(mail.subject, { timeout: 4000 });
      if (!await current()) return "blocked";
      await box.fill(mail.body, { timeout: 4000 });
      return "filled";
    }
    await typeAddress(page, to, mail.to);
    await subject.click();
    await subject.fill(mail.subject);
    if (!await fillBody(page, ["iframe.APP-editor-iframe", '[contenteditable="true"]'], mail.body)) return "no_body";
    return "filled";
  },
  async readBack(page) {
    return page.evaluate(readComposerFields, "netease").catch(() => null);
  },
  async send(page, verify) {
    const button = await find(page, ['div[role=button].nui-mainBtn:has-text("发送")', 'div[role=button]:has(span.nui-btn-text:text-is("发送"))', 'div[role="button"]:has-text("发送")'], 5000);
    if (!button) return false;
    if (!await verify()) return null;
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
    return page.evaluate(readComposerFields, "gmail").catch(() => null);
  },
  async send(page, verify) {
    const button = await find(page, ['div[role="button"][data-tooltip^="Send"]', 'div[role="button"][aria-label^="Send"]', 'div[role="button"][data-tooltip^="发送"]', 'div[role="button"]:has-text("发送")'], 5000);
    if (!button) return false;
    if (!await verify()) return null;
    await button.click();
    return true;
  },
};

// The input (or editable area) that belongs to a visible label such as "收件人" / "主题", in any frame. It is marked
// with data-espa-field so it can be filled and read back. Works across webmail layouts.
async function fieldNear(page, name, label) {
  for (const frame of page.frames()) {
    if (!sameFrameOrigin(page, frame)) continue;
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
    if (!sameFrameOrigin(page, frame)) continue;
    const part = await frame.evaluate(readComposerFields, "marked").catch(() => null);
    if (!part || part.pending || part.copies) return null;
    for (const key of ["from", "to", "subject", "body"]) {
      if (part[key] === undefined) continue;
      if (out[key] !== undefined) return null;
      out[key] = part[key];
    }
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
    if (frame === page.mainFrame() || !sameFrameOrigin(page, frame)) continue;
    const editable = await frame.evaluate(() => document.designMode === "on" || document.body?.isContentEditable === true).catch(() => false);
    if (!editable) continue;
    const box = frame.locator("body");
    await box.evaluate((el) => el.setAttribute("data-espa-field", "body")).catch(() => {});
    return box;
  }
  return null;
}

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
    const addresses = new Set(text.toLowerCase().match(/[\w.+-]+@[\w-]+(?:\.[\w-]+)+/g));
    const invalid = /error|invalid|warn/i.test(chip.className);
    return { address: addresses.size === 1 ? [...addresses][0] : "", invalid };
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
  if (chips.length !== 1 || chips[0].address !== mail.to.toLowerCase() || chips[0].invalid) return "bad_recipient";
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
    const fields = await page.evaluate(readComposerFields, "qq").catch(() => null);
    if (!fields?.from || fields.pending || fields.copies || chips.length !== 1 || chips[0].invalid || !chips[0].address) return null;
    const draft = await page.evaluate(({ subject, body }) => {
      const subjects = document.querySelectorAll(subject);
      const bodies = document.querySelectorAll(body);
      if (subjects.length !== 1 || bodies.length !== 1) return null;
      return { subject: subjects[0].value, body: bodies[0].innerText };
    }, { subject: QQ_NEW.subject, body: QQ_NEW.body }).catch(() => null);
    return draft && { ...fields, to: chips[0].address, ...draft };
  },
  async send(page, verify) {
    // New QQ Mail: the compose toolbar's button whose text is exactly "发送" (not "已发送" / "分别发送").
    const fresh = page.locator("div.xmail-ui-btn").filter({ has: page.locator(".ui-btn-text", { hasText: /^\s*发送\s*$/ }) }).first();
    if (await fresh.isVisible().catch(() => false)) {
      if (!await verify()) return null;
      await fresh.click();
      return true;
    }
    const button = await find(page, ['a[name="sendbtn"]', 'text="发送"', 'div:text-is("发送")', 'span:text-is("发送")', 'button:text-is("发送")', 'div[role="button"]:text-is("发送")'], 6000);
    if (!button) return false;
    if (!await verify()) return null;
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
  async send(page, verify) {
    const button = await find(page, ['button:text-is("发送")', 'div[role="button"]:text-is("发送")', 'text="发送"', 'button[aria-label^="Send"]', 'button:text-is("Send")', 'text="Send"'], 6000);
    if (!button) return false;
    if (!await verify()) return null;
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
  if (io.chatMail) return sendChatMail(io, mail);
  const to = String(mail.to ?? "").trim();
  const subject = String(mail.subject ?? "").trim();
  const body = String(mail.body ?? "");
  if (!ADDRESS.test(to)) return { isError: true, text: "收件人地址无效。" };
  if (!subject) return { isError: true, text: "缺少邮件主题。" };
  const from = String(mail.from ?? io.account?.email ?? "").toLowerCase();
  if (from && (!ADDRESS.test(from) || (io.account && io.account.email !== from) || !permitted(io, { from })))
    return blockedMail();
  const provider = await resolveProvider(from, [mail.provider, io.account?.hint].filter(Boolean).join(" "));
  if (io.allowed && !io.allowed()) return blockedMail();
  if (!provider) {
    return { isError: true, text: from ? `暂不支持自动登录 ${from.split("@")[1]} 的网页邮箱（不是已知的个人邮箱，也没认出企业邮箱服务商）。如果是网易企业邮箱，请用 provider: "netease_qiye" 再调用一次；否则请用户在邮箱中手动处理。`
      : "请用户指定发件邮箱并在邮箱登录界面完成验证。" };
  }
  const credentials = !io.manualSignIn && io.account && io.account.email === from ? io.account : null;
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
    for (const other of page.context().pages()) {
      if (!permitted(io, { from })) return;
      if (other !== page) await other.close().catch(() => {});
    }
    if (!permitted(io, { from })) return;
    await page.goto(provider.home(provider.domain), { waitUntil: "domcontentloaded", timeout: 30000 }).catch(() => {});
    for (let i = 0; i < 12 && permitted(io, { from }) && !provider.loggedIn(page.url()); i++) await sleep(700);
  });
  if (!permitted(io, { from })) return blockedMail();
  let state = await io.withPage((page) => loginState(page, provider));
  trace(`opened ${provider.id}: ${state}`);
  let attempts = 0;
  let handoffs = 0;
  while (state !== "ok") {
    if (state === "wrong_password") {
      io.step(label, "failed");
      return { isError: true, text: `${provider.name}提示账号或密码错误，没有发送。请让用户核对账号和密码后再发一次。` };
    }
    if (!io.manualSignIn && state === "moved") {
      // Follow the mailbox to its stand-alone login page and log in there.
      state = await io.withPage(async (page) => {
        const button = await find(page, MOVED_BUTTONS, 4000);
        const popup = page.context().waitForEvent("page", { timeout: 6000 }).catch(() => null);
        if (button) await button.click().catch(() => {});
        const opened = await popup;
        if (opened) {
          // Keep one tab: move to the page the button opened.
          if (providerPage(provider, opened)) await page.goto(opened.url(), { waitUntil: "domcontentloaded", timeout: 30000 }).catch(() => {});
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
        if (!providerPage(provider, page) || !permitted(io, { from: credentials.email })) return "no_form";
        const result = await provider.login(page, credentials).catch(() => { trace("login failed"); return "no_form"; });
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
    if (!io.manualSignIn && state === "verify") {
      codeSent = await io.withPage((page) => requestCode(page)).catch(() => false);
      trace(`verification code requested: ${codeSent}`);
    }
    const ask = io.manualSignIn ? "请在邮箱页面亲自完成登录和验证，看到收件箱后再交还浏览器。"
      : state === "captcha"
      ? `${provider.name}要求安全验证：账号和密码 ESPA 已经填好并点了登录，请在下方页面完成滑块/图形验证（只需完成验证），然后点「交还并允许读取当前页」，其余的 ESPA 会继续完成。`
      : state === "verify"
        ? (await io.withPage((page) => pageHas(page, /安全设备|发送了通知|点击正确数字|邮箱大师/)).catch(() => false)
          ? `${provider.name}要求登录二次验证：请打开手机上的「网易邮箱大师」，点和下方页面一样的数字（页面上「90天内该设备不需要进行登录验证」保持勾选），通过后点「交还并允许读取当前页」，其余的 ESPA 会继续完成。`
          : codeSent
            ? `${provider.name}要求短信验证：ESPA 已替你点了「获取验证码」，请把手机收到的验证码填进下方页面并提交，然后点「交还并允许读取当前页」，其余的 ESPA 会继续完成。`
            : `${provider.name}要求验证身份：请在下方页面完成短信验证码或扫码确认，然后点「交还并允许读取当前页」，其余的 ESPA 会继续完成。`)
        : credentials
          ? `${provider.name}的登录页没有按预期响应。请在下方页面看一下是否需要验证或点击登录，完成后点「交还并允许读取当前页」。`
          : `请在下方页面登录${provider.name}（${from}），完成后点「交还并允许读取当前页」。`;
    io.step("等你完成验证", "running");
    if (!await io.handoff(ask)) {
      io.step("等你完成验证", "已取消");
      return { status: "cancelled", isError: true, text: "用户取消了验证，邮件没有发送。" };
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
    io.step(label, "failed");
    return { isError: true, text: `没能登录${provider.name}（最后的页面状态：${state}），邮件没有发送。` };
  }
  io.step(label, "done");

  return composeAndSend(io, provider, { to, subject, body }, from);
}

const ADDRESS = /^[^\s<>@,;]+@[^\s<>@,;]+\.[^\s<>@,;]+$/;
const blockedMail = () => ({ isError: true, status: "cancelled", text: "邮件内容或授权已变化，请核对收件人和完整正文后重新确认。未发送。" });
const permitted = (io, fields) => (!io.allowed || io.allowed()) && (!io.approved || io.approved(fields)) &&
  (!io.account?.password || !Object.values(fields).some(value => typeof value === "string" && value.includes(io.account.password)));
const mailSummary = ({ from, to, subject, body }) => [`发件人：${from}`, `收件人：${to}`, `主题：${subject}`, "", body || "（无正文）"].join("\n");

// The editable "send this mail?" card. { ok: true, mail } with what the user confirmed (possibly edited),
// or { ok: false, result } to return as is.
async function confirmMail(io, mail) {
  io.step("等你确认邮件内容", "running");
  const answer = io.confirm ? await io.confirm(mailSummary(mail), { to: mail.to, subject: mail.subject, body: mail.body }) : null;
  if (answer !== true && !(answer && typeof answer === "object" && answer.values)) {
    io.step("等你确认邮件内容", "已取消");
    return { ok: false, result: { status: answer === null ? "failed" : "cancelled", isError: true, text: answer === null
      ? "需要在 Mac 的 ESPA 窗口里确认后才能发送，这次没有发送。" : "用户没有确认，邮件没有发送。请询问用户要修改什么。" } };
  }
  const edits = answer === true ? {} : answer.values;
  const next = { ...mail,
    to: edits.to ?? mail.to, subject: edits.subject ?? mail.subject, body: edits.body ?? mail.body ?? "" };
  if (Object.values(next).some(field => typeof field !== "string") || /[\r\n]/.test(next.subject) || !permitted(io, next)) {
    io.step("等你确认邮件内容", "failed");
    return { ok: false, result: blockedMail() };
  }
  if (!ADDRESS.test(next.to)) {
    io.step("等你确认邮件内容", "failed");
    return { ok: false, result: { isError: true, text: "修改后的收件人不是有效的邮箱地址，邮件没有发送。" } };
  }
  if (!next.subject) {
    io.step("等你确认邮件内容", "failed");
    return { ok: false, result: { isError: true, text: "修改后的邮件没有主题，邮件没有发送。" } };
  }
  io.step("等你确认邮件内容", "done");
  return { ok: true, mail: next, edited: answer !== true };
}

const readable = mail => ["to", "subject", "body"].every(key => typeof mail?.[key] === "string") &&
  !mail.cc && !mail.bcc && !mail.pending && !mail.copies;
function pageMatches(actual, { to, subject, body }) {
  return readable(actual) && actual.to.trim() === to && actual.subject === subject &&
    actual.body.replaceAll("\r\n", "\n") === body.replaceAll("\r\n", "\n");
}

function acceptedMail(details) {
  const text = "邮件服务已受理提交，尚无法确认送达。" +
    (details ? `收件人：${details.to}，主题「${details.subject}」。` : "");
  return { status: "accepted", accepted: true, receiptMessage: text, text };
}

const manualMail = reason => ({ status: "failed", isError: true, retainDraft: true,
  text: reason + "未提交邮件。请本人在邮箱中处理。" });
const uncertainMail = () => ({ status: "uncertain", uncertain: true, isError: true,
  text: "邮件提交结果待核实，请在邮箱中核对。本轮不会自动重试。" });
const mailAddress = value => typeof value === "string" && /^[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}$/.test(value);
const completeMail = mail => mailAddress(mail.to) && typeof mail.subject === "string" && mail.subject.trim() &&
  !/[\p{Cc}\p{Bidi_Control}]/u.test(mail.subject) && typeof mail.body === "string" && mail.body.trim();

function personalMailbox(from) {
  if (!mailAddress(from)) return null;
  const provider = providerFor(from);
  return provider?.id === "netease" && ["126.com", "163.com", "yeah.net"].includes(provider.domain) ? provider : null;
}

function inboxPage(page, origin) {
  const url = URL.parse(page.url());
  return url?.origin === origin && !url.username && !url.password && /^\/js\d*\/main\.jsp$/.test(url.pathname) &&
    page.context().pages().length === 1;
}

// A same-origin landing page may switch to the inbox after DOMContentLoaded. Never wait out a mismatch.
async function verifyInbox(page, origin, sender, current, wait = false) {
  for (let attempt = 0; attempt < 80; attempt++) {
    if (!current() || page.context().pages().length !== 1) return false;
    const url = page.url();
    if (url !== origin + "/") {
      if (!inboxPage(page, origin)) return false;
      const verified = await page.evaluate(readComposerFields, { sender, url });
      if (verified !== null) return verified === true && page.url() === url && inboxPage(page, origin) && current();
    }
    if (!wait) return false;
    await sleep(100);
  }
  return false;
}

// The management endpoint owns these handles. They are never MCP tools or general browser sessions.
export function createMailAccounts(engine) {
  const entries = new Map();
  const id = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
  const key = ({ workspaceId, accountId, sessionId }) =>
    typeof workspaceId === "string" && workspaceId && typeof accountId === "string" && id.test(accountId) &&
    typeof sessionId === "string" && id.test(sessionId) ? JSON.stringify([workspaceId, accountId, sessionId]) : null;
  const active = ({ allowed, signal, expiresAt }) => !signal?.aborted && Number.isSafeInteger(expiresAt) &&
    Date.now() < expiresAt && typeof allowed === "function" && allowed() === true;
  async function dispose(k, entry) {
    if (!entry || entries.get(k) !== entry) return;
    entries.delete(k);
    entry.cancel.abort();
    const handle = await entry.opening;
    await handle?.close();
  }
  function binding(owner) {
    const entry = entries.get(key(owner));
    return entry?.ready && entry.handle.has() && (!owner.email || owner.email === entry.email) ? entry : null;
  }
  const api = {
    async signInMailAccount(options) {
      const k = key(options);
      const provider = personalMailbox(options.email);
      if (!k || !provider || !engine?.openMailAccount || entries.has(k) || !active(options)) return false;
      const origin = new URL(provider.home(provider.domain)).origin;
      const entry = { email: options.email, origin, cancel: new AbortController() };
      entries.set(k, entry);
      const signal = AbortSignal.any([entry.cancel.signal, options.signal].filter(Boolean));
      // A concurrent cancellation must wait for the browser to release its temporary profile.
      entry.opening = Promise.resolve().then(() => engine.openMailAccount(origin, () => active(options),
        options.expiresAt, signal)).catch(() => null);
      entry.handle = await entry.opening;
      if (entry.handle && !signal.aborted && active(options)) return true;
      await dispose(k, entry);
      return false;
    },
    async verifyMailAccount(options) {
      const k = key(options);
      const entry = entries.get(k);
      if (!entry?.handle || entry.ready || entry.verifying) return false;
      entry.verifying = true;
      const current = () => entries.get(k) === entry && options.email === entry.email && active(options);
      let handedBack = false, failure;
      const verify = async page => {
        const ok = await verifyInbox(page, entry.origin, entry.email, current, true);
        if (!handedBack && !ok) failure = inboxPage(page, entry.origin) ? "identity" : "not_inbox";
        if (ok) handedBack = true;
        return ok;
      };
      try {
        if (current() && await entry.handle.verify(verify, current, options.signal) && current()) {
          entry.ready = true;
          return true;
        }
      } catch { /* A closed window or an unreadable identity needs a new login. */ }
      if (current() && (handedBack || failure)) options.reportFailure?.(handedBack ? "not_retained" : failure);
      await dispose(k, entry);
      return false;
    },
    hasMailAccount: owner => Boolean(binding(owner)),
    closeMailAccount: owner => dispose(key(owner), entries.get(key(owner))),
  };
  function forSend(turn, allowed, signal) {
    const mail = turn.chatMail;
    const { accountId, sessionId, from } = mail;
    const owner = { workspaceId: turn.workspaceId, accountId, sessionId, email: from };
    const entry = binding(owner);
    if (!entry || turn.deviceId !== "local-mac" || !turn.conversationId || turn.botId || turn.projectKey ||
        typeof mail.current !== "function") return {};
    const current = () => turn.chatMail === mail && mail.accountId === accountId && mail.sessionId === sessionId &&
      mail.from === from && binding(owner) === entry && allowed() && mail.current();
    return {
      allowed: current,
      withMailPage: (origin, fn) => {
        if (!current() || origin !== entry.origin) throw Error("mail_account_unavailable");
        return entry.handle.withPage(current, fn, signal);
      },
      invalidate: () => dispose(key(owner), entry),
    };
  }
  return { api, forSend };
}

// Only pre-channel Webmail requests may omit the transport. A missing adapter never selects another one.
function mailTransport(io) {
  const { channel, verificationId, from } = io.chatMail;
  const provider = personalMailbox(from);
  if (!provider) return;
  if (channel === "smtp" && typeof io.submitSMTP === "function")
    return (final, expiresAt) => submitNativeSMTP(io, final, expiresAt);
  if ((channel === "webmail" || channel === undefined) && !verificationId && typeof io.withMailPage === "function")
    return (final, expiresAt) => submitWebmail(io, provider, final, expiresAt);
}

async function sendChatMail(io, mail) {
  const { from, to } = io.chatMail;
  const submit = mailTransport(io);
  if (!submit || !io.allowed || !io.approved)
    return manualMail("当前没有可安全使用的所选邮箱渠道。");
  if (!mail || mail.to !== to || (Object.hasOwn(mail, "from") && mail.from !== from) ||
      Object.keys(mail).some(key => !["from", "to", "subject", "body"].includes(key)) || !completeMail(mail))
    return manualMail("请核对本次指定的发件账号、唯一收件人、主题和正文。");
  const draft = { from, to, subject: mail.subject, body: mail.body };
  if (!io.allowed()) return blockedMail();
  const confirmed = await confirmMail(io, draft);
  if (!confirmed.ok) return confirmed.result;
  const final = confirmed.mail;
  const expiresAt = io.approvalExpiresAt?.();
  if (!Number.isSafeInteger(expiresAt) || Date.now() >= expiresAt || !completeMail(final) || !permitted(io, final))
    return blockedMail();
  return submit(Object.freeze(final), expiresAt);
}

export async function sendNativeMail(io, mail, submitSMTP) {
  if (io.chatMail?.channel !== "smtp") return blockedMail();
  return sendChatMail({ ...io, submitSMTP }, mail);
}

async function submitNativeSMTP(io, final, expiresAt) {
  io.inspect?.(final);
  if (!permitted(io, final)) return blockedMail();
  const status = await io.submitSMTP(final, expiresAt);
  if (status === "accepted") return acceptedMail();
  if (status === "cancelled") return blockedMail();
  if (status === "failed") return { status, isError: true, retainDraft: true,
    text: "未能提交邮件或网易 SMTP 已明确拒绝。请核对所选账号、网络和收件地址。" };
  return uncertainMail();
}

async function submitWebmail(io, provider, final, expiresAt) {
  const { from } = final;
  const home = provider.home(provider.domain);
  const origin = new URL(home).origin;
  let attempted = false, stale = false;
  const step = "网页邮箱提交";
  io.step(step, "running");
  let result;
  try {
    result = await io.withMailPage(origin, async page => {
      if (!permitted(io, final)) return blockedMail();
      await page.goto(home, { waitUntil: "domcontentloaded", timeout: 30000 });
      const active = () => inboxPage(page, origin) && permitted(io, final);
      const granted = () => permitted(io, final) && io.approvalExpiresAt() === expiresAt && Date.now() < expiresAt;
      const current = async (wait = false) => {
        const verified = await verifyInbox(page, origin, from, granted, wait);
        if (!granted()) return false;
        stale = !verified;
        return verified;
      };
      if (!await current(true)) return manualMail("网页邮箱尚未登录、需要验证或当前账号与发件人不符。");
      const composer = provider.composer;
      if (await composer.fill(page, final, current) !== "filled" || !await current())
        return manualMail("无法核对发件账号或写信页面。");
      const url = page.url();
      // Return only equality from the renderer, never other mailboxes' addresses or unapproved page text.
      if (await page.evaluate(readComposerFields, { review: final, url }) !== true) {
        if (io.invalidate) await current();
        return manualMail("无法核对发件账号、收件人、主题和完整正文。");
      }
      io.inspect?.({ ...final });
      if (io.reviewSources && !await io.reviewSources()) return blockedMail();
      if (!active() || io.approvalExpiresAt() !== expiresAt || Date.now() >= expiresAt) return blockedMail();
      attempted = true;
      const clicked = await page.evaluate(readComposerFields, { submit: final, url, expiresAt });
      if (!clicked) {
        attempted = false;
        if (io.invalidate) await current();
        return manualMail("发送前页面、账号或内容变化，无法安全提交。");
      }
      for (let i = 0; i < 20 && active(); i++) {
        if (await page.evaluate(readComposerFields, { receipt: from, url }) === true && page.url() === url && active()) return acceptedMail();
        if (io.invalidate && !await current()) break;
        await sleep(600);
      }
      if (io.invalidate && !inboxPage(page, origin)) stale = true;
      return uncertainMail();
    });
  } catch {
    result = attempted ? uncertainMail() : manualMail("当前会话没有可安全使用的已登录邮箱或网络条件不满足。");
  }
  if (stale) await io.invalidate?.();
  io.step(step, result.accepted ? "done" : result.uncertain ? "结果待核实" : "failed");
  return result;
}

// 2. Confirm (the card is editable), write exactly that, check the page holds it, then send.
// Shared by every webmail provider.
async function composeAndSend(io, provider, { to, subject, body }, from) {
  const trace = io.trace ?? (() => {});
  const origin = await io.withPage(page => providerPage(provider, page) && new URL(page.url()).origin);
  if (!origin) return blockedMail();
  const active = page => providerPage(provider, page) && new URL(page.url()).origin === origin;
  const confirmed = await confirmMail(io, { from, to, subject, body });
  if (!confirmed.ok) return confirmed.result;
  ({ to, subject, body } = confirmed.mail);
  if (confirmed.edited) trace("mail edited in the confirmation card");
  io.step("填写邮件", "running");
  const mailParts = { to, subject, body };
  let composer = provider.composer;
  let filled = await io.withPage(page => active(page) && permitted(io, confirmed.mail)
    ? composer.fill(page, mailParts).catch(() => "no_fields") : "blocked");
  if (filled === "blocked") return blockedMail();
  trace("fill (" + provider.id + "): " + filled);
  if (filled !== "filled" && composer !== generic && !provider.noGenericFallback) {
    composer = generic;
    filled = await io.withPage(async page => {
      if (provider.id !== "pku-student") {
        await page.goto(provider.home(provider.domain), {waitUntil:"domcontentloaded",timeout:30000}).catch(() => {});
        await sleep(2500);
      }
      if (!active(page) || !permitted(io, confirmed.mail)) return "blocked";
      return composer.fill(page, mailParts, provider.id === "pku-student" ? filled : undefined).catch(() => "no_fields");
    });
    if (filled === "blocked") return blockedMail();
    trace("fill (generic): " + filled);
  }
  if (filled !== "filled") {
    // Rare: the page layout did not match at all. The user fills it in the same page; ESPA still confirms and checks.
    io.step("填写邮件", "等你补充");
    if (!await io.handoff(`ESPA 没能自动填写这封邮件。请在下方页面写好：收件人 ${to}，主题「${subject}」${body ? "，正文见聊天" : ""}，先不要点发送，填好后点「交还并允许读取当前页」。`)) {
      io.step("填写邮件", "failed");
      return { status: "cancelled", isError: true, text: "用户取消了操作，邮件没有发送。" };
    }
  }
  const actual = await io.withPage(page => active(page) ? composer.readBack(page) : null).catch(() => null);
  io.inspect?.(actual);
  io.step("填写邮件", "done");
  if (!readable(actual) || !from || actual.from !== from || !permitted(io, actual)) return blockedMail();
  if (!pageMatches(actual, { to, subject, body })) {
    const changed = { from, to: actual.to.trim(), subject: actual.subject, body: actual.body };
    io.step("核对页面内容", "running");
    const checked = await io.confirm?.("写信页内容已改变，请重新核对：\n\n" + mailSummary(changed));
    if (checked !== true || !ADDRESS.test(changed.to) || !changed.subject || !permitted(io, changed)) {
      io.step("核对页面内容", "已取消");
      return blockedMail();
    }
    ({ to, subject, body } = changed);
    io.reviewCardFields?.({ to, subject, body });
    io.step("核对页面内容", "done");
  }

  io.step("发送邮件", "running");
  // Locate the send button first. A slow selector or another confirmation can outlive the draft.
  const pressed = await io.withPage(page => composer.send(page, async () => {
    if (!active(page)) return false;
    const final = await composer.readBack(page).catch(() => null);
    return active(page) && final?.from === from && pageMatches(final, { to, subject, body }) && permitted(io, { from, to, subject, body });
  }));
  if (pressed === null) return blockedMail();
  let sent = pressed && await io.withPage(async (page) => {
    for (let i = 0; i < 20; i++) { await sleep(600); if (await pageHas(page, SENT)) return true; }
    return false;
  });
  trace(`send pressed=${pressed} sent=${sent}`);
  if (!sent) {
    io.step("发送邮件", "等你处理");
    if (!await io.handoff(pressed
      ? "已点了发送，但页面没有出现「发送成功」（可能需要验证码或确认）。请在下方页面处理后点「交还并允许读取当前页」。"
      : "没找到发送按钮。请在下方页面点「发送」，然后点「交还并允许读取当前页」。")) {
      io.step("发送邮件", "failed");
      return { status: pressed ? "uncertain" : "cancelled", isError: true, uncertain: pressed, text: "用户取消了操作，请在已发送邮件中核实结果。" };
    }
    sent = await io.withPage((page) => pageHas(page, SENT));
    if (!sent) {
      io.step("发送邮件", "结果待确认");
      return { status: "uncertain", uncertain: true, text: `页面上没有看到「发送成功」。请告诉用户去${provider.name}的「已发送」里确认是否已发给 ${to}。` };
    }
  }
  io.step("发送邮件", "done");
  return acceptedMail({ to, subject });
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
      return { status: signedIn === null ? "failed" : "cancelled", isError: true, text: signedIn === null ? "需要在 Mac 的 ESPA 窗口里完成 Gmail 登录，这次没有发送。" : "用户取消了 Gmail 登录，邮件没有发送。" };
    }
    url = await openInbox();
    trace(`gmail after sign-in: ${provider.loggedIn(url) ? "signed in" : "still signed out"}`);
    if (!provider.loggedIn(url)) {
      io.step("等你在 Google 窗口登录", "failed");
      return { isError: true, text: "Gmail 还没有登录成功（可能在 Google 窗口里没有完成登录，或 Google 没有放行这次登录）。" +
        "请在登录界面完成验证后重试。" };
    }
    io.step("等你在 Google 窗口登录", "done");
  }
  io.step(label, "done");
  return composeAndSend({ ...io, withPage: io.withGooglePage }, provider, mail, mail.from);
}

// Gmail (and any provider with `smtp`): confirm, then submit over SMTP with the app password. No browser involved.
async function sendBySMTP(io, provider, mail, credentials) {
  const trace = io.trace ?? (() => {});
  let { from, to, subject, body } = mail;
  if (!credentials) return { isError: true, text: "请在邮箱登录界面完成授权后重新确认。" };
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
        const allowed = () => permitted(io, { from, to, subject, body });
        if (!allowed()) return blockedMail();
        await smtpSend({ allowed, host: provider.smtp.host, port: provider.smtp.port, user: from, pass: provider.id === "gmail" ? credentials.password.replace(/\s+/g, "") : credentials.password,
          from, to, subject, body, proxy: routes[i], timeout: 15000, ...(io.smtpOptions ?? {}) });
        break;
      } catch (error) {
        const safeToRetry = error instanceof SMTPError && ["connect", "ehlo"].includes(error.stage) && ["network", "timeout"].includes(error.code);
        if (!safeToRetry || i === routes.length - 1) throw error;
        trace("route failed before login, trying next");
      }
    }
    io.step(`通过 ${provider.name} 发送邮件`, "done");
    trace("smtp accepted");
    return acceptedMail({ to, subject });
  } catch (error) {
    io.step(`通过 ${provider.name} 发送邮件`, "failed");
    trace("smtp failed");
    const code = error instanceof SMTPError ? error.code : "network";
    if (error.stage === "submitted" && ["network", "timeout"].includes(code))
      return {status:"uncertain", isError:true, uncertain:true, text:"邮件提交结果待核实，连接在回执前中断。请查看已发送邮件，避免重发。"};
    if (provider.id !== "gmail" && ["auth","app_password_required"].includes(code))
      return {isError:true, text:provider.name + "未接受客户端授权码。请检查授权码，或用邮箱登录密码通过网页发送。"};
    const text = code === "app_password_required" || code === "auth"
      ? `${provider.name} 拒绝了登录：需要 Google 的「应用专用密码」（16 位字母），不是账号的登录密码。请让用户在 ${provider.smtp.help} 生成后再发一次。`
      : code === "rejected" ? `${provider.name} 拒绝了收件人 ${to}，邮件没有发送。`
      : code === "network" || code === "timeout" ? "无法连接邮件服务，邮件没有发送。"
      : "邮件服务未接受这封邮件，邮件没有发送。";
    return { isError: true, text };
  }
}

export const mailToolSchema = {
  name: "mail_send",
  description: "Request one email submission only when explicitly asked to send, never for a draft. " +
    "Use only the specified sender and recipient. Never ask for passwords or attempt login. " +
    "The user must confirm the final message. Acceptance by the mail service does not establish delivery. Never resend automatically.",
  inputSchema: { type: "object", properties: {
    to: { type: "string", description: "Recipient email address" },
    subject: { type: "string" },
    body: { type: "string", description: "Complete plain text message. A chat send requires a non-empty body." },
    from: { type: "string", description: "Sender address if the user named one; defaults to the account authorized for this turn" },
    provider: { type: "string", enum: ["netease_qiye"], description: "Only for a company-domain address the user called 网易企业邮箱 / qiye.163.com; usually detected automatically" },
  }, required: ["to", "subject"], additionalProperties: false },
};
export const _internal = { find, providers };
export const _testing = { fieldNear, readMarked, markBody, qq };
