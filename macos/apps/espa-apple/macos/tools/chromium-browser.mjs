// SPDX-License-Identifier: MIT
import { execFile, spawn } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { lookup } from "node:dns/promises";
import { createServer, request } from "node:http";
import { BlockList, createConnection, isIP } from "node:net";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { promisify } from "node:util";

const viewport = { width: 960, height: 640 };
const browserTimeout = 15_000;
const taskRenderWait = 7000;
const taskReadRetry = 1200;
const idleTimeout = 15 * 60_000;
const maxTabs = 8;
const maxSessions = 8;
const frameLifetime = 30_000;
const surfaceFrameInterval = 83;
const documentWidthExpression = `Math.max(document.documentElement?.scrollWidth ?? 0, document.body?.scrollWidth ?? 0,
  document.body?.getBoundingClientRect().width ?? 0)`;
const surfaceFallbackInterval = 125;
const surfaceFallbackTimeout = 750;
const surfaceRasterLimit = 2048;
const screenshotSize = { manual: 120_000, task: 43_996, visual: 140_000, surface: 160_000 };
const keys = new Set(["Enter", "Tab", "Escape", "Backspace", "Delete", "ArrowUp", "ArrowDown",
  "ArrowLeft", "ArrowRight", "Home", "End", "PageUp", "PageDown"]);
const surfaceKeys = new Set(["Shift+Tab", "Meta+A", "Control+A"]);
const reserved = new Set(["localhost", "local", "internal", "invalid", "test", "example", "onion"]);
const accessRestrictionStatus = new Set([401, 403, 429, 432, 451]);

const blocked = new BlockList();
for (const [address, prefix] of [["0.0.0.0", 8], ["10.0.0.0", 8], ["100.64.0.0", 10], ["127.0.0.0", 8],
  ["169.254.0.0", 16], ["172.16.0.0", 12], ["192.0.0.0", 24], ["192.0.2.0", 24], ["192.168.0.0", 16],
  ["198.18.0.0", 15], ["198.51.100.0", 24], ["203.0.113.0", 24], ["224.0.0.0", 4], ["240.0.0.0", 4]]) {
  blocked.addSubnet(address, prefix, "ipv4");
}
for (const [address, prefix] of [["2001::", 32], ["2001:db8::", 32], ["2002::", 16]]) {
  blocked.addSubnet(address, prefix, "ipv6");
}
const globalIPv6 = new BlockList();
globalIPv6.addSubnet("2000::", 3, "ipv6");

const synthetic = new BlockList();
synthetic.addSubnet("198.18.0.0", 15, "ipv4");
synthetic.addSubnet("2001:2::", 48, "ipv6");
function syntheticAddress({ address, family }) {
  return isIP(address) === family && !address.includes("%") &&
    (family === 4 ? synthetic.check(address, "ipv4") : family === 6 && synthetic.check(address, "ipv6"));
}

function publicHTTPS(value) {
  if (typeof value !== "string" || !value || Buffer.byteLength(value) > 2048 || /[\\\p{Cc}\p{Bidi_Control}]/u.test(value)) return null;
  let url;
  try { url = new URL(value); } catch { return null; }
  if (url.protocol !== "https:" || url.username || url.password || url.port) return null;
  const host = url.hostname.toLowerCase().replace(/\.$/, "");
  const domains = host.split(".");
  if (domains.length < 2 || domains.some((label) => !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label)) ||
    !/^[a-z-]+$/.test(domains.at(-1)) || reserved.has(domains.at(-1)) || host.endsWith(".ts.net")) return null;
  return url;
}

const mailImages = "https://mimg.127.net";
const mailLogin = "https://dl.reg.163.com";
const mailLoginAssets = "https://urswebzj.nosdn.127.net";
const verificationScripts = new Set(["https://cstaticdun.126.net", "https://cstaticdun1.126.net"]);

function mailboxDependency(url, request, frame, main, interactive) {
  const type = request.resourceType(), method = request.method();
  const child = frame !== main && frame.parentFrame() === main;
  const source = child && publicHTTPS(frame.url());
  const loginFrame = interactive && source?.origin === mailLogin && source.pathname.startsWith("/webzj/");
  const path = url.pathname;
  if (verificationScripts.has(url.origin))
    return loginFrame && type === "script" && method === "GET" && path === "/load.min.js";
  if (url.origin === mailLogin && interactive && path.startsWith("/dl/")) {
    if (path === "/dl/getConf" && type === "script") return (frame === main || loginFrame) && method === "GET";
    return loginFrame && ["xhr", "fetch"].includes(type) && ["GET", "POST"].includes(method);
  }
  if (url.origin === mailLogin && interactive && path.startsWith("/webzj/")) {
    if (type === "document") return child && method === "GET";
    return (frame === main || loginFrame) && type === "script" && method === "GET";
  }
  if (method !== "GET" || (frame !== main && !loginFrame)) return false;
  if (url.origin === mailLoginAssets && interactive)
    return type === "script" && /^\/webzj(?:_cdn\d+)?\/[\w.-]+\.js$/.test(path);
  if (url.origin !== mailImages) return false;
  // The 163 landing page reads this script's core object before it constructs the login frame.
  if (interactive && frame === main && type === "script" && path === "/p/tools/mailad-sdk/mailad-sdk-0.0.19.js") return true;
  if (interactive && type === "script" && /^\/p\/tools\/(?:mailscanlogin|fingerprintjs)\//.test(path)) return true;
  return ["script", "stylesheet", "font", "image"].includes(type) &&
    /^\/p\/(?:freemail|images|bjs|js6)\//.test(path);
}

function publicAddress({ address, family }) {
  if (isIP(address) !== family) return false;
  if (family === 4) return !blocked.check(address, "ipv4");
  return family === 6 && globalIPv6.check(address, "ipv6") && !blocked.check(address, "ipv6");
}

const execFileAsync = promisify(execFile);
let systemProxy;
let systemProxyExpires = 0;

export function macLoopbackHTTPProxy() {
  if (process.platform !== "darwin") return Promise.resolve(null);
  if (Date.now() >= systemProxyExpires) {
    systemProxyExpires = Date.now() + 3000;
    systemProxy = execFileAsync("/usr/sbin/scutil", ["--proxy"], { timeout: 1200, maxBuffer: 32_768 })
      .then(({ stdout }) => {
        const setting = key => stdout.match(new RegExp(`^  ${key} : ([^\\r\\n]+)$`, "m"))?.[1];
        for (const name of ["HTTPS", "HTTP"]) {
          if (setting(name + "Enable") !== "1") continue;
          const host = setting(name + "Proxy");
          const port = Number(setting(name + "Port"));
          if (host !== "127.0.0.1" && host !== "localhost" && host !== "::1") continue;
          if (!Number.isInteger(port) || port < 1 || port > 65535) continue;
          return `http://${host === "::1" ? "[::1]" : "127.0.0.1"}:${port}`;
        }
        return null;
      }).catch(() => null);
  }
  return systemProxy;
}

async function proxyDNS(proxy, hostname, signal) {
  // A local DNS interceptor can return a public but incorrect IP. Resolve over
  // verified HTTPS through the same upstream, then only tunnel to a checked IP.
  const records = await Promise.allSettled([1, 28].map(async type => {
    const url = new URL("https://1.1.1.1/dns-query");
    url.search = new URLSearchParams({ name: hostname, type: String(type) });
    const { stdout } = await execFileAsync("/usr/bin/curl", ["--disable", "--fail", "--silent", "--show-error",
      "--proxy", proxy, "--noproxy", "", "--proto", "=https", "--max-time", "5", "--max-filesize", "16384",
      "-H", "Accept: application/dns-json", url.href], { signal, maxBuffer: 16_384 });
    const answer = JSON.parse(stdout);
    if (answer.Status !== 0) throw new Error("DNS lookup failed");
    return (answer.Answer ?? []).filter(row => row.type === type)
      .map(row => ({ address: row.data, family: type === 1 ? 4 : 6, ttl: Number(row.TTL) }));
  }));
  return records.flatMap(record => record.status === "fulfilled" ? record.value : []);
}

function upstreamTunnel(proxy, { address, family }, signal, timeout) {
  const authority = `${family === 6 ? `[${address}]` : address}:443`;
  return new Promise((resolve, reject) => {
    const tunnel = request(proxy, { method: "CONNECT", path: authority, headers: { Host: authority }, agent: false });
    const abort = () => tunnel.destroy(new Error("Upstream proxy connection cancelled"));
    const timer = setTimeout(abort, timeout);
    const finish = () => {
      clearTimeout(timer);
      signal.removeEventListener("abort", abort);
    };
    tunnel.once("connect", (response, socket, head) => {
      finish();
      if (response.statusCode !== 200) {
        socket.destroy();
        return reject(new Error("Upstream proxy refused the tunnel"));
      }
      socket.pause();
      if (head.length) socket.unshift(head);
      resolve(socket);
    });
    tunnel.once("response", response => {
      finish();
      response.destroy();
      reject(new Error("Upstream proxy did not open a tunnel"));
    });
    tunnel.once("error", error => { finish(); reject(error); });
    if (signal.aborted) return abort();
    signal.addEventListener("abort", abort, { once: true });
    tunnel.end();
  });
}

// Validate and then dial the same IP. Chromium cannot independently re-resolve a hostname or
// bypass the check on redirects, subresources, or secure WebSockets.
async function openProxy(lookupHost, connectionAttemptTimeout, upstreamProxy, resolveViaProxy, canConnect = () => true,
  mailScope = false) {
  const sockets = new Set();
  const dnsCache = new Map();
  function resolvePublicAddresses(proxy, hostname) {
    const key = proxy + " " + hostname;
    const cached = dnsCache.get(key);
    if (cached?.expires > Date.now()) return cached.pending;
    const entry = { expires: Infinity, pending: null };
    if (dnsCache.size >= 256) dnsCache.delete(dnsCache.keys().next().value);
    dnsCache.set(key, entry);
    entry.pending = Promise.resolve().then(() => resolveViaProxy(proxy, hostname, AbortSignal.timeout(6000))).then(addresses => {
      const ttl = Array.isArray(addresses) && addresses.length && addresses.every(publicAddress)
        ? Math.min(30, ...addresses.map(row => row.ttl)) : 0;
      entry.expires = Date.now() + (ttl > 0 ? ttl * 1000 : 0);
      return addresses;
    }, error => { entry.expires = 0; throw error; });
    return entry.pending;
  }
  const server = createServer((_request, response) => response.writeHead(403).end());
  server.on("connection", (socket) => {
    sockets.add(socket);
    socket.once("close", () => sockets.delete(socket));
  });
  server.on("connect", async (request, client, head) => {
    const reject = () => client.end("HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n");
    client.on("error", () => client.destroy());
    if (!/^[a-z0-9.-]+:443$/i.test(request.url ?? "")) return reject();
    const url = publicHTTPS("https://" + request.url);
    if (!url || !canConnect(url)) return reject();
    const abort = new AbortController();
    const timer = setTimeout(() => client.destroy(), browserTimeout);
    client.once("close", () => { clearTimeout(timer); abort.abort(); });
    let proxy;
    let addresses;
    try {
      proxy = await upstreamProxy();
      addresses = proxy && resolveViaProxy ? await resolvePublicAddresses(proxy, url.hostname) : await lookupHost(url.hostname, { all: true });
    } catch { return reject(); }
    if (client.destroyed) return;
    if (!canConnect(url) || !Array.isArray(addresses) || !addresses.length) return reject();
    // The Mac proxy can synthesize benchmark addresses. Only it can resolve a scoped mail name.
    if (mailScope && proxy && addresses.every(syntheticAddress)) addresses = [{ address: url.hostname }];
    else if (!addresses.every(publicAddress) || (mailScope && addresses.some(syntheticAddress))) return reject();
    const relay = upstream => {
      if (client.destroyed || !canConnect(url)) return upstream.destroy();
      clearTimeout(timer);
      client.once("close", () => upstream.destroy());
      upstream.once("error", () => client.destroy());
      upstream.once("close", () => client.end());
      client.write("HTTP/1.1 200 Connection Established\r\n\r\n");
      if (head.length) upstream.write(head);
      client.pipe(upstream).pipe(client);
    };
    if (proxy) {
      for (const address of addresses) {
        if (abort.signal.aborted) return;
        const upstream = await upstreamTunnel(proxy, address, abort.signal, connectionAttemptTimeout).catch(() => null);
        if (upstream) return relay(upstream);
      }
      return reject();
    }
    const upstream = createConnection({ host: url.hostname, port: 443, autoSelectFamily: true,
      autoSelectFamilyAttemptTimeout: connectionAttemptTimeout,
      lookup: (_name, options, complete) => {
        if (options.all) complete(null, addresses);
        else complete(null, addresses[0].address, addresses[0].family);
      } });
    const aborted = () => upstream.destroy();
    const failed = () => reject();
    abort.signal.addEventListener("abort", aborted, { once: true });
    upstream.once("error", failed);
    upstream.once("connect", () => {
      abort.signal.removeEventListener("abort", aborted);
      upstream.off("error", failed);
      relay(upstream);
    });
  });
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  return {
    url: `http://127.0.0.1:${server.address().port}`,
    disconnect() {
      for (const socket of sockets) socket.destroy();
    },
    async close() {
      for (const socket of sockets) socket.destroy();
      await new Promise((resolve) => server.close(resolve));
    },
  };
}

function inspectPage(command = {}) {
  const selector = "a[href], button, input:not([type]), input[type=text], input[type=search], input[type=button], input[type=submit], summary, [role=button], [role=link], [role=tab], [role=option], [role=menuitem]";
  const elements = document.querySelectorAll(selector);
  const isVisible = (element, bounds) => {
    const style = getComputedStyle(element);
    return bounds.width > 0 && bounds.height > 0 && style.display !== "none" && style.visibility === "visible" &&
      !element.disabled && !element.closest("[inert], [aria-hidden=true]");
  };
  const inViewport = ({ top, right, bottom, left }) => bottom > 0 && right > 0 && top < innerHeight && left < innerWidth;
  const describe = (element) => ({
    label: (element.getAttribute("aria-label") || element.getAttribute("placeholder") || element.innerText ||
      element.getAttribute("title") || element.getAttribute("value") || element.tagName).trim().slice(0, 140),
    kind: element.type === "search" || element.type === "text" ? element.type : element.tagName.toLowerCase(),
    href: element.href || "", name: element.name || "", autocomplete: element.autocomplete || "",
  });
  const restricted = /\b(pay(ment)?|purchase|checkout|place order|book now|submit order|password|passport|verification|credit card|sign[ -]?in|log[ -]?in)\b|支付|付款|下单|提交订单|立即预订|证件|身份证|护照|密码|验证码|银行卡|登录/i;
  const identity = value => [value.label, value.href, value.name, value.autocomplete, location.pathname].join(" ");
  const sensitiveFields = "input[type=password], input[autocomplete^=cc-], input[autocomplete=one-time-code]";
  const pageRequiresUser = () => restricted.test(location.pathname + " " + document.title) ||
    [...document.querySelectorAll(sensitiveFields)].some(field => isVisible(field, field.getBoundingClientRect()));
  const visibleText = element => (element.innerText || element.getAttribute("value") || "").trim();
  const approvalTarget = (element, descriptor) => {
    const form = element.form ?? element.closest("form");
    const formAction = element.hasAttribute("formaction") ? element.formAction : form?.action;
    const names = [identity(descriptor), element.id, formAction, visibleText(element), document.title].join(" ");
    const requiresUser = restricted.test(names) || /\b(otp|captcha|one-time-code|passcode|checkout)\b/i.test(names) ||
      Boolean(form?.querySelector(sensitiveFields));
    return { formAction, formMethod: form?.method, type: element.type, id: element.id, requiresUser };
  };
  const documentId = performance.timeOrigin;
  if (command.pageFocus) return command.observation?.body === document.body && document.activeElement === document.body &&
    !document.body.isContentEditable && !pageRequiresUser();
  if (command.target) {
    const element = elements[command.target.index];
    if (!element || documentId !== command.target.documentId || !isVisible(element, element.getBoundingClientRect())) return false;
    const value = describe(element);
    if (JSON.stringify(value) !== JSON.stringify(command.target.descriptor)) return false;
    if (command.action === "review") return true;
    if (restricted.test(identity(value))) return false;
    if (command.chat) {
      const before = command.observation?.controls.find(item => item.index === command.target.index);
      if (before?.element !== element || before.text !== visibleText(element) ||
          (command.action !== "press" && before.value !== element.value)) return false;
      const target = approvalTarget(element, value);
      if (target.requiresUser || JSON.stringify(target) !== JSON.stringify(command.target.approval)) return false;
    }
    if (command.action === "press") return document.activeElement === element &&
      (command.expectedText === undefined || element.value === command.expectedText);
    if (command.action === "type") {
      if (!(element instanceof HTMLInputElement) || !["search", "text"].includes(value.kind) || element.readOnly ||
        (value.autocomplete && !["on", "off"].includes(value.autocomplete))) return false;
    } else if (value.href && !value.href.startsWith("https://")) return false;
    return element;
  }
  const onScreen = [];
  const offScreen = [];
  for (let index = 0; index < elements.length && onScreen.length < 20; index++) {
    const element = elements[index];
    const bounds = element.getBoundingClientRect();
    const targets = inViewport(bounds) ? onScreen : offScreen;
    if (targets.length < 20 && isVisible(element, bounds)) {
      const descriptor = describe(element);
      targets.push({ index, documentId, descriptor, ...(command.chat && { approval: approvalTarget(element, descriptor) }) });
    }
  }
  const body = document.body;
  // Structured metadata (JSON-LD NewsArticle/Article + WebMCP declarative tools) for language-first MLLM consumption.
  let structured = null;
  try {
    const articles = [];
    for (const script of document.querySelectorAll('script[type="application/ld+json"]')) {
      const parsed = JSON.parse(script.textContent || "null");
      const items = Array.isArray(parsed) ? parsed : (parsed?.["@graph"] || [parsed]);
      for (const item of items) {
        if (!item || typeof item !== "object") continue;
        const type = Array.isArray(item["@type"]) ? item["@type"].join(",") : String(item["@type"] || "");
        if (/Article|NewsArticle|ReportageNewsArticle|WebPage/i.test(type) && (item.headline || item.description)) {
          articles.push({
            ...(item.headline ? { headline: String(item.headline).slice(0, 160) } : {}),
            ...(item.datePublished ? { date: String(item.datePublished).slice(0, 32) } : {}),
            ...(item.description ? { summary: String(item.description).slice(0, 300) } : {}),
          });
          if (articles.length >= 2) break;
        }
      }
      if (articles.length >= 2) break;
    }
    const webmcpTools = [];
    for (const form of document.querySelectorAll("form[toolname], [data-webmcp-tool]")) {
      const name = (form.getAttribute("toolname") || form.getAttribute("data-webmcp-tool") || "").trim().slice(0, 64);
      const desc = (form.getAttribute("tooldescription") || form.getAttribute("aria-label") || "").trim().slice(0, 140);
      if (name) webmcpTools.push({ name, ...(desc ? { description: desc } : {}) });
      if (webmcpTools.length >= 8) break;
    }
    if (articles.length || webmcpTools.length) {
      structured = { ...(articles.length ? { articles } : {}), ...(webmcpTools.length ? { webmcpTools } : {}) };
    }
  } catch { /* ignore malformed page JSON-LD */ }
  // Prefer semantic main/article content over noisy full-page nav/footer chrome.
  let mainText = "";
  const primary = document.querySelector("article, main, [role=main]");
  if (primary) {
    const clone = primary.cloneNode(true);
    for (const noisy of clone.querySelectorAll("script, style, noscript, nav, footer, aside, [aria-hidden=true]")) noisy.remove();
    mainText = (clone.innerText || clone.textContent || "").replace(/\n{3,}/g, "\n\n").trim();
  }
  if (mainText.length < 180) {
    mainText = (body?.innerText ?? "").replace(/\n{3,}/g, "\n\n").trim();
  }
  let viewportText = "";
  if (body && command.includeViewportText && mainText.length < 400) {
    const walker = document.createTreeWalker(body, NodeFilter.SHOW_TEXT);
    const range = document.createRange();
    for (let checked = 0; checked < 6_000 && viewportText.length < 1600 && walker.nextNode(); checked++) {
      const node = walker.currentNode;
      const content = node.textContent.trim();
      if (!content || node.parentElement?.closest("script, style, template, [inert], [aria-hidden=true]")) continue;
      range.selectNodeContents(node);
      const bounds = range.getBoundingClientRect();
      if (bounds.width > 0 && bounds.height > 0 && inViewport(bounds) && getComputedStyle(node.parentElement).visibility === "visible") {
        viewportText += content + "\n";
      }
    }
  }
  const targets = onScreen.concat(offScreen).slice(0, 20);
  const focused = command.chat && targets.find(target => elements[target.index] === document.activeElement);
  const pageFocus = body && document.activeElement === body && !body.isContentEditable && (!command.chat || !pageRequiresUser());
  const focus = pageFocus ? "page" : focused?.index;
  const focusedText = focused && !focused.approval.requiresUser && ["text", "search"].includes(focused.descriptor.kind)
    ? document.activeElement.value.slice(0, 2049) : undefined;
  const snapshot = { documentId, focus, focusedText, title: document.title.slice(0, 160), text: mainText.slice(0, 2800),
    ...(structured ? { structured } : {}),
    viewportText: viewportText.slice(0, 1600), targets };
  if (!command.chat) return snapshot;
  // Keep the original nodes and pre-fill values in the renderer, outside the model and approval payloads.
  const controls = targets.map(({ index, approval }) => {
    const element = elements[index];
    return { index, element, text: visibleText(element), value: approval.requiresUser ? undefined : element.value };
  });
  return { snapshot, controls, body };
}

function visualControl({ x, y }) {
  const restricted = /\b(auth(?:enticate|entication|orization)?|log[ -]?(?:in|on|out)|sign[ -]?(?:in|up|out)|verify|verification|one[ -]?time|otp|password|passcode|passport|payment|pay|checkout|credit card|debit card|purchase|place order|submit order|confirm order|buy now|book now)\b|认证|登录|注册|校验码|验证码|支付|付款|下单|结算|提交订单|确认订单|购买|立即预订|密码|证件|护照|银行卡/i;
  const hit = document.elementFromPoint(x, y);
  if (!hit || hit.closest("iframe, input, textarea, select, [contenteditable]:not([contenteditable=false])") ||
    restricted.test(`${location.pathname} ${document.title}`)) return null;
  const target = hit.closest("canvas, button, [role=button], [role=tab], [role=option], [role=slider], [role=menuitem]");
  if (!target || target.matches(":disabled") || target.closest("[aria-disabled=true], [inert], [aria-hidden=true]")) return null;
  const describedBy = (target.getAttribute("aria-labelledby") ?? "").split(/\s+/).filter(Boolean)
    .map((id) => document.getElementById(id)?.textContent ?? "").join(" ");
  const accessible = (target.getAttribute("aria-label") || describedBy).trim();
  if (target.tagName === "CANVAS" && !accessible) return null;
  const label = (accessible || target.innerText || target.getAttribute("title") || "").trim().slice(0, 140);
  if (!label || /^(canvas|button|control|submit|continue|next|确定|继续|下一步|按钮)$/i.test(label) ||
    restricted.test([label, target.id, target.getAttribute("name"), target.getAttribute("title")].join(" "))) return null;
  const form = target.closest("form");
  if (form && (restricted.test(form.action) || form.querySelector("input[type=password], input[autocomplete^=cc-], input[autocomplete=one-time-code]"))) return null;
  const sensitiveFields = document.querySelectorAll("input[type=password], input[autocomplete^=cc-], input[autocomplete=one-time-code]");
  for (const field of sensitiveFields) {
    const bounds = field.getBoundingClientRect();
    const style = getComputedStyle(field);
    if (bounds.width > 0 && bounds.height > 0 && style.visibility === "visible" && style.display !== "none") return null;
  }
  const { left, top, width, height } = target.getBoundingClientRect();
  if (width <= 0 || height <= 0) return null;
  return { label, identity: JSON.stringify([label, target.tagName, target.getAttribute("role"), left, top, width, height, performance.timeOrigin]) };
}

async function jpeg(cdp, limit, clip) {
  for (const quality of [61, 45, 30, 16, 6]) {
    // Read the current Chromium compositor frame without waiting on page fonts or scripts.
    const { data } = await cdp.send("Page.captureScreenshot", { format: "jpeg", quality,
      captureBeyondViewport: false, fromSurface: true, clip });
    if (typeof data === "string" && data.length <= limit) return data;
  }
  return null;
}

function jpegDimensions(bytes) {
  if (bytes.length < 13 || bytes.readUInt16BE(0) !== 0xffd8 || bytes.readUInt16BE(bytes.length - 2) !== 0xffd9) return null;
  for (let offset = 2; offset + 4 < bytes.length;) {
    if (bytes[offset++] !== 0xff) return null;
    while (bytes[offset] === 0xff) offset++;
    const marker = bytes[offset++];
    if (marker === 0xda || marker === 0xd9 || offset + 2 > bytes.length) break;
    const length = bytes.readUInt16BE(offset);
    if (length < 2 || offset + length > bytes.length) return null;
    if (marker >= 0xc0 && marker <= 0xcf && ![0xc4, 0xc8, 0xcc].includes(marker)) {
      if (length < 8) return null;
      return { width: bytes.readUInt16BE(offset + 5), height: bytes.readUInt16BE(offset + 3) };
    }
    offset += length;
  }
  return null;
}

function matchesViewportSize(size, { width, height }) {
  // Both dimensions may round independently when Chromium downsamples the JPEG.
  return size !== null && size.width > 0 && size.height > 0 && size.width <= width && size.height <= height &&
    Math.abs(size.width * height - size.height * width) <= Math.max(width, height);
}

function matchesSurfaceViewport(image, viewport) {
  if (typeof image !== "string" || image.length > screenshotSize.surface || !image.startsWith("/9j/")) return false;
  const size = jpegDimensions(Buffer.from(image, "base64"));
  return size !== null && Math.max(size.width, size.height) <= surfaceRasterLimit && matchesViewportSize(size, viewport);
}

function surfaceRasterSize({ width, height }) {
  const scale = Math.min(1, surfaceRasterLimit / Math.max(width, height));
  return { width: Math.round(width * scale), height: Math.round(height * scale) };
}

function matchesScreencastViewport(metadata, { width, height }) {
  // Device geometry describes Chromium's compositor, which can differ from the
  // CSS viewport even once the page has reflowed to its new dimensions.
  return Math.round(metadata?.deviceWidth) === width && Math.round(metadata?.deviceHeight) === height &&
    Math.abs(metadata?.pageScaleFactor - 1) < 1e-6;
}

async function resizeSurfaceJPEG(encoded, { width, height }, quality) {
  const bytes = Uint8Array.from(atob(encoded), (character) => character.charCodeAt(0));
  const bitmap = await createImageBitmap(new Blob([bytes], { type: "image/jpeg" }));
  try {
    const canvas = new OffscreenCanvas(width, height);
    const graphics = canvas.getContext("2d", { alpha: false });
    if (!graphics) return null;
    graphics.drawImage(bitmap, 0, 0, width, height);
    const image = await canvas.convertToBlob({ type: "image/jpeg", quality });
    return await new Promise((resolve) => {
      const reader = new FileReader();
      reader.onload = () => resolve(reader.result.split(",", 2)[1]);
      reader.onerror = () => resolve(null);
      reader.readAsDataURL(image);
    });
  } finally {
    bitmap.close();
  }
}

async function captureSurface(page, viewport, downsample) {
  const deadline = performance.now() + surfaceFallbackTimeout;
  const raster = surfaceRasterSize(viewport);
  const resize = raster.width !== viewport.width || raster.height !== viewport.height;
  for (const quality of [55, 32, 15, 6]) {
    const remaining = Math.ceil(deadline - performance.now());
    if (remaining <= 0) break;
    // Playwright's page session owns the CSS viewport override. Capturing from
    // the separate screencast session can restore the physical window size.
    const bytes = await page.screenshot({ type: "jpeg", quality, scale: "css", timeout: remaining });
    if (bytes.length > (resize ? 2_000_000 : Math.floor(screenshotSize.surface * 3 / 4))) continue;
    let image = bytes.toString("base64");
    if (resize) {
      if (!matchesViewportSize(jpegDimensions(bytes), viewport)) continue;
      const remaining = Math.ceil(deadline - performance.now());
      if (remaining <= 0) break;
      image = await Promise.race([downsample(image, raster, quality / 100, remaining), delay(remaining, null)]);
    }
    if (matchesSurfaceViewport(image, viewport)) return image;
  }
  return null;
}

async function chatPreview(context, tab) {
  const cdp = tab.cdp ??= await context.newCDPSession(tab.page);
  const { cssVisualViewport: { pageX, pageY, clientWidth, clientHeight } } = await cdp.send("Page.getLayoutMetrics");
  if (clientWidth <= 0 || clientHeight <= 0) return null;
  // Bound the in-chat preview on Retina, with a smaller capture for image-heavy pages.
  const clip = { x: pageX, y: pageY, width: clientWidth, height: clientHeight,
    scale: Math.min(0.5, 480 / Math.max(clientWidth, clientHeight)) };
  return await jpeg(cdp, screenshotSize.task, clip) ?? await jpeg(cdp, screenshotSize.task, { ...clip, scale: clip.scale * 0.67 });
}

function imageDigest(image) {
  if (!image) return null;
  const bytes = Buffer.from(image, "base64");
  if (bytes.length < 5 || bytes.readUInt16BE(0) !== 0xffd8 || bytes.readUInt16BE(bytes.length - 2) !== 0xffd9) return null;
  return createHash("sha256").update(bytes).digest("hex");
}

function browserError(code, status = 409) {
  return Object.assign(new Error(code), { status });
}

async function browserNavigation(page, action, { waitForDOMContentLoaded = true } = {}) {
  try {
    await action();
    // Streaming pages, third-party scripts and consent widgets can keep DOMContentLoaded pending
    // after Chromium has already committed and displayed a valid public HTTPS document.
    if (waitForDOMContentLoaded) {
      await page.waitForLoadState("domcontentloaded", { timeout: 3000 }).catch((failure) => {
        if (failure?.name !== "TimeoutError") throw failure;
      });
    }
    if (!publicPage(page)) throw browserError("native_browser_navigation_rejected", 400);
  }
  catch (failure) {
    const message = String(failure?.message ?? "");
    if (failure?.name === "TimeoutError" || /ERR_(?:CONNECTION_)?TIMED_OUT/.test(message)) {
      throw browserError("native_browser_navigation_timeout", 504);
    }
    if (/ERR_(?:CERT_|SSL_)/.test(message)) throw browserError("native_browser_tls_failed", 502);
    if (/ERR_(?:TUNNEL_CONNECTION_FAILED|PROXY_CONNECTION_FAILED|NAME_NOT_RESOLVED|ADDRESS_UNREACHABLE|INTERNET_DISCONNECTED|CONNECTION_)/.test(message)) {
      throw browserError("native_browser_network_unavailable", 502);
    }
    throw failure;
  }
}

async function navigateTaskPage(tab, url) {
  const revision = tab.revision;
  try {
    await browserNavigation(tab.page, () => tab.page.goto(url, { waitUntil: "commit" }), { waitForDOMContentLoaded: false });
  } catch (failure) {
    // A client redirect can supersede goto. Only continue if this attempt already
    // committed a new main document; never accept the previous page as the result.
    if (!/is interrupted by another navigation to|net::ERR_ABORTED\b/.test(failure?.message ?? "") ||
        tab.revision === revision) throw failure;
    if (!publicHTTPS(tab.page.url())) throw browserError("native_browser_navigation_rejected", 400);
  }
}

function forgetObservation(tab) {
  void tab.observation?.dispose().catch(() => {});
  tab.observation = undefined;
  tab.focus = tab.focusedText = undefined;
  tab.targets.clear();
}

async function readPublicDocument(tab, includeViewportText, readStatus, chat = false) {
  const url = publicHTTPS(tab.page.url())?.href;
  if (!url) throw browserError("native_browser_navigation_rejected", 400);
  const revision = tab.revision;
  const observation = chat && await tab.page.evaluateHandle(inspectPage, { includeViewportText, chat });
  try {
    const read = observation ? observation.evaluate(data => data.snapshot) : tab.page.evaluate(inspectPage, { includeViewportText });
    const [snapshot, http] = await Promise.all([read, readStatus()]);
    if (tab.page.url() !== url || tab.revision !== revision) throw browserError("native_browser_frame_changed");
    if (observation) {
      forgetObservation(tab);
      tab.observation = observation;
    }
    return { url, revision, snapshot, http };
  } catch (error) {
    if (observation) await observation.dispose().catch(() => {});
    throw error;
  }
}

async function readTaskDocument(tab, includeViewportText, waitForRender, signal, readStatus, chat) {
  const deadline = performance.now() + (waitForRender ? taskRenderWait : taskReadRetry);
  for (;;) {
    signal?.throwIfAborted();
    try {
      const current = await readPublicDocument(tab, includeViewportText, readStatus, chat);
      signal?.throwIfAborted();
      if (!waitForRender || current.http.httpStatus >= 400 || current.snapshot.text.trim() || current.snapshot.targets.length ||
          performance.now() >= deadline) {
        return current;
      }
    } catch (failure) {
      if (!/native_browser_frame_changed|Execution context was destroyed|Cannot find context with specified id|Navigation interrupted the evaluation/.test(failure?.message ?? "") ||
          performance.now() >= deadline) throw failure;
    }
    await delay(Math.max(0, Math.min(150, deadline - performance.now())), undefined, { signal });
  }
}

const emptySnapshot = () => ({ engine: "Chromium", tabs: [], activeTabId: null, page: null });
const publicPage = (page) => page.url() === "about:blank" ? page.url() : publicHTTPS(page.url())?.href;
const validText = (value) => typeof value === "string" && Buffer.byteLength(value) <= 2048 && !/[\p{Cc}\p{Bidi_Control}]/u.test(value);
const pointInViewport = (x, y, { width, height } = viewport) => Number.isFinite(x) && Number.isFinite(y) &&
  x >= 0 && y >= 0 && x < width && y < height;

function resetSurface(tab) {
  const surface = tab.surface;
  tab.surface = undefined;
  clearTimeout(surface?.pendingTimer);
  if (surface?.cdp) {
    surface.cdp.off("Page.screencastFrame", surface.onFrame);
    void surface.cdp.detach().catch(() => {});
  }
}

// Webmail and SSO logins (126/163 passport iframes, QQ ptlogin, Google) need third-party cookies, which this Chromium
// blocks by default. The agent's persistent profile allows them, as a regular desktop browser does.
const COOKIE_ARGS = ["--disable-features=ThirdPartyStoragePartitioning,TrackingProtection3pcd,PartitionedCookies"];
const KEYCHAIN_ARGS = ["--use-mock-keychain", "--password-store=basic"];
export function signInWindowArgs(dir, url) {
  // An explicit place on the main screen: a restored placement can put the window off-screen.
  return [`--user-data-dir=${dir}`, ...KEYCHAIN_ARGS, ...COOKIE_ARGS, "--no-first-run", "--no-default-browser-check",
    "--window-position=160,80", "--window-size=560,780", "--new-window", url];
}
export function allowThirdPartyCookies(profileDir) {
  try {
    const dir = join(profileDir, "Default");
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    const file = join(dir, "Preferences");
    let prefs = {};
    try { prefs = JSON.parse(readFileSync(file, "utf8")); } catch { prefs = {}; }
    if (prefs?.profile?.cookie_controls_mode === 0 && prefs.profile.block_third_party_cookies === false) return;
    prefs.profile = { ...(prefs.profile ?? {}), cookie_controls_mode: 0, block_third_party_cookies: false };
    writeFileSync(file, JSON.stringify(prefs), { mode: 0o600 });
  } catch { /* a profile that cannot be adjusted still works for sites without SSO frames */ }
}

const pressKeys = new Set(["Enter", "Tab", "Escape", "Backspace", "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight",
  "PageUp", "PageDown", "Home", "End", "Space"]);

export function createChromiumBrowser({ assertPublic, loadPlaywright, executablePath, lookupHost = lookup, connectionAttemptTimeout = 3500,
  profileRoot = null, upstreamProxy = async () => null, resolveViaProxy = proxyDNS, resolveMailNetwork }) {
  const mailScopes = new Map();
  const signInWindows = new Map();
  const accountClosers = new Set();
  const sessions = new Map();
  let starting;
  let sharedProxy;
  let closed = false;
  let surfaceSequence = 0;

  function ensureProxy() {
    if (closed) throw browserError("native_browser_unavailable", 503);
    if (!sharedProxy) {
      sharedProxy = openProxy(lookupHost, connectionAttemptTimeout, upstreamProxy, resolveViaProxy).catch(() => {
        sharedProxy = undefined;
        throw browserError("native_browser_unavailable", 503);
      });
    }
    return sharedProxy;
  }

  function runtime() {
    if (!starting) {
      const pending = (async () => {
        const playwright = await Promise.resolve().then(loadPlaywright).catch(() => null);
        if (!playwright) throw browserError("native_browser_unavailable", 503);
        const chromium = playwright.chromium ?? playwright.default?.chromium;
        if (!chromium || !executablePath) throw browserError("native_browser_unavailable", 503);
        const proxy = await ensureProxy();
        try {
          const browser = await chromium.launch({ executablePath, headless: true, chromiumSandbox: true, timeout: browserTimeout,
            proxy: { server: proxy.url, bypass: "<-loopback>" },
            args: ["--disable-quic", "--force-webrtc-ip-handling-policy=disable_non_proxied_udp"] });
          browser.once("disconnected", () => {
            if (starting === pending) starting = undefined;
          });
          return browser;
        } catch {
          throw browserError("native_browser_unavailable", 503);
        }
      })();
      starting = pending;
      pending.catch(() => { if (starting === pending) starting = undefined; });
    }
    return starting;
  }

  async function launchPersistent(key, mailProxy) {
    if (!mailProxy) await signInWindows.get(key)?.close();
    const playwright = await Promise.resolve().then(loadPlaywright).catch(() => null);
    if (!playwright) throw browserError("native_browser_unavailable", 503);
    const chromium = playwright.chromium ?? playwright.default?.chromium;
    if (!chromium || typeof chromium.launchPersistentContext !== "function" || !executablePath) {
      return null;
    }
    const proxy = mailProxy ?? await ensureProxy();
    const slug = createHash("sha256").update(key).digest("hex").slice(0, 24);
    const dir = join(profileRoot, slug);
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    if (!mailProxy) allowThirdPartyCookies(dir);
    return chromium.launchPersistentContext(dir, {
      executablePath,
      headless: true,
      chromiumSandbox: true,
      timeout: browserTimeout,
      viewport,
      acceptDownloads: false,
      serviceWorkers: mailProxy ? "block" : "allow",
      permissions: [],
      proxy: { server: proxy.url, bypass: "<-loopback>" },
      args: ["--disable-quic", "--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
        ...(mailProxy ? ["--disable-background-networking", "--disable-http2"] : COOKIE_ARGS)],
    });
  }

  async function closeSession(key, session) {
    if (sessions.get(key) !== session) return;
    sessions.delete(key);
    clearTimeout(session.idle);
    for (const tab of session.tabs.values()) resetSurface(tab);
    const context = await session.context.catch(() => null);
    await context?.close().catch(() => {});
    if (!sessions.size && starting) {
      const pending = starting;
      starting = undefined;
      await (await pending.catch(() => null))?.close().catch(() => {});
    }
  }

  function canReclaim(session) {
    return !session.busy && !session.handoff && !session.taskActive && (!session.persistent || session.key.startsWith("shared:chat:"));
  }

  function touch(key, session) {
    if (sessions.get(key) !== session) return;
    clearTimeout(session.idle);
    session.used = Date.now();
    if (canReclaim(session)) session.idle = setTimeout(() => { void closeSession(key, session); }, idleTimeout).unref();
  }

  function setTaskActive(runId, owner, active) {
    const key = "task:" + runId;
    const session = sessions.get(key);
    if (!session || session.owner !== owner) return;
    session.taskActive = active;
    touch(key, session);
  }

  function attach(session, page) {
    const existing = [...session.tabs.values()].find((tab) => tab.page === page);
    if (existing) return existing;
    if (session.navigation) {
      session.navigation.blocked = true;
      void page.close().catch(() => {});
      return null;
    }
    if (session.tabs.size >= maxTabs) { void page.close().catch(() => {}); return null; }
    const id = randomUUID();
    const tab = { id, page, viewport: { ...viewport }, targets: new Map(), revision: 0 };
    for (const existingTab of session.tabs.values()) {
      existingTab.visual = undefined;
      resetSurface(existingTab);
    }
    session.tabs.set(id, tab);
    session.active = id;
    page.on("framenavigated", (frame) => {
      if (frame !== page.mainFrame()) return;
      tab.revision++;
      forgetObservation(tab);
      tab.http = undefined;
      tab.frame = undefined;
      tab.visual = undefined;
      resetSurface(tab);
    });
    page.on("domcontentloaded", () => {
      if (tab.fit && !tab.fit.applied) {
        tab.fit.checked = 0;
        tab.fit.next = 0;
      }
    });
    page.once("close", () => {
      resetSurface(tab);
      session.tabs.delete(id);
      if (session.active === id) session.active = [...session.tabs.keys()].at(-1);
      if (!session.tabs.size) void closeSession(session.key, session);
    });
    return tab;
  }

  function entry(key, owner) {
    if (closed || mailScopes.has(key)) throw browserError("native_browser_unavailable", 503);
    let session = sessions.get(key);
    if (session) return session;
    if (sessions.size >= maxSessions) {
      const oldest = [...sessions].filter(([, value]) => canReclaim(value)).sort(([, a], [, b]) => a.used - b.used)[0];
      if (!oldest) throw browserError("native_browser_busy");
      void closeSession(...oldest);
    }
    const persistent = Boolean(profileRoot && key.startsWith("shared:"));
    session = { key, owner, tabs: new Map(), tail: Promise.resolve(), used: Date.now(), busy: 0, persistent };
    session.context = (async () => {
      let context = persistent ? await launchPersistent(key).catch(() => null) : null;
      if (!context) {
        const browser = runtime();
        context = await (await browser).newContext({ viewport, acceptDownloads: false, serviceWorkers: persistent ? "allow" : "block", permissions: [] });
      }
      context.setDefaultTimeout(browserTimeout);
      if (typeof context.pages === "function") {
        for (const existingPage of context.pages()) attach(session, existingPage);
      }
      context.on("page", (page) => attach(session, page));
      context.once("close", () => { if (sessions.get(key) === session) void closeSession(key, session); });
      return context;
    })();
    sessions.set(key, session);
    return session;
  }

  function inSession(key, session, signal, operation, { closeOnAbort = true } = {}) {
    session.busy++;
    touch(key, session);
    const work = session.tail.then(async () => {
      signal?.throwIfAborted();
      const context = await session.context.catch(async (failure) => {
        await closeSession(key, session);
        throw failure;
      });
      if (sessions.get(key) !== session) throw browserError("native_browser_unavailable");
      signal?.throwIfAborted();
      const abort = () => { void closeSession(key, session); };
      if (closeOnAbort) signal?.addEventListener("abort", abort, { once: true });
      try { return await operation(context); }
      finally { if (closeOnAbort) signal?.removeEventListener("abort", abort); }
    });
    const complete = work.finally(() => { session.busy--; touch(key, session); });
    session.tail = complete.catch(() => {});
    return complete;
  }

  async function selectedTab(context, session) {
    return session.tabs.get(session.active) ?? attach(session, await context.newPage());
  }

  // A popup's first navigation precedes the page event and cannot be covered by its opener's CDP session.
  async function guardChatContext(context, session) {
    if (session.guardsChat) return;
    await context.route("**/*", route => {
      const request = route.request();
      if (session.navigation && !session.navigation.allowed) return route.abort("aborted");
      if (session.navigation && request.isNavigationRequest()) {
        let frame;
        try { frame = request.frame(); } catch { /* The new tab may not have a frame yet. */ }
        const active = session.tabs.get(session.active);
        if (!frame || (!frame.parentFrame() && frame !== active?.page.mainFrame())) {
          session.navigation.blocked = true;
          return route.abort("blockedbyclient");
        }
      }
      return route.fallback();
    });
    session.guardsChat = true;
  }

  function endChatHandoff(key) {
    const session = sessions.get(key);
    if (!session?.guardsChat || !session.tabs.size) return;
    session.navigation = {};
    for (const tab of session.tabs.values()) {
      tab.automatic = true;
      tab.navigation = session.navigation;
      forgetObservation(tab);
    }
  }

  // CDP pauses each request in the redirect chain, including hops not surfaced by page.route.
  async function protectNavigation(context, session, tab, navigation) {
    if (!assertPublic && !navigation) return;
    tab.automatic = true;
    const cdp = tab.cdp ??= await context.newCDPSession(tab.page);
    if (navigation) {
      await guardChatContext(context, session);
      tab.mainFrameId ??= (await cdp.send("Page.getFrameTree")).frameTree.frame.id;
      session.navigation = navigation;
    }
    tab.navigation = navigation;
    if (tab.guarded) return;
    cdp.on("Fetch.requestPaused", ({ requestId, request, resourceType, frameId }) => {
      const scope = tab.automatic && resourceType === "Document" && (!frameId || frameId === tab.mainFrameId)
        ? tab.navigation : undefined;
      let pending;
      try {
        if (tab.automatic && tab.navigation && !tab.navigation.allowed?.())
          throw browserError("native_browser_navigation_rejected");
        if (scope && !scope.origins.has(publicHTTPS(request.url)?.origin))
          throw browserError("native_browser_navigation_rejected");
        if (tab.automatic && assertPublic) {
          assertPublic(request.url);
          if (request.hasPostData && !request.postData) throw browserError("native_browser_navigation_rejected");
          if (request.postData) {
            const text = request.postData.trim();
            assertPublic(/^[{[]/.test(text) ? JSON.parse(text) : text);
          }
        }
        pending = cdp.send("Fetch.continueRequest", { requestId });
      } catch {
        if (scope) scope.blocked = true;
        // Abort in place so a Chromium error document cannot replace the approved page during readback.
        pending = cdp.send("Fetch.failRequest", { requestId, errorReason: scope ? "Aborted" : "BlockedByClient" });
      }
      pending.catch(() => {});
    });
    await cdp.send("Fetch.enable", { patterns: [{ urlPattern: "*", requestStage: "Request" }] });
    tab.guarded = true;
  }

  async function isolatedValue(context, tab, worldName, expression, options = {}) {
    const cdp = tab.cdp ??= await context.newCDPSession(tab.page);
    const { frameTree } = await cdp.send("Page.getFrameTree");
    const { executionContextId } = await cdp.send("Page.createIsolatedWorld", { frameId: frameTree.frame.id, worldName });
    const reply = await cdp.send("Runtime.evaluate", { expression, contextId: executionContextId, returnByValue: true, ...options });
    return reply.exceptionDetails ? null : reply.result.value;
  }

  async function documentHTTP(context, tab) {
    const url = publicHTTPS(tab.page.url())?.href;
    if (!url) return {};
    if (tab.http) return tab.http;
    const revision = tab.revision;
    // Navigation Timing belongs to the committed main document. A separate JS
    // world keeps page scripts from replacing the platform's status accessor.
    const status = await isolatedValue(context, tab, "ESPA main document response",
      'performance.getEntriesByType("navigation")[0]?.responseStatus').catch(() => null);
    if (tab.revision !== revision || tab.page.url() !== url || !Number.isInteger(status) || status < 100 || status > 599) return {};
    return tab.http = accessRestrictionStatus.has(status) ? { httpStatus: status, accessRestricted: true } : { httpStatus: status };
  }

  function visualPoint(context, tab, x, y) {
    const expression = `(${visualControl.toString()})(${JSON.stringify({ x, y })})`;
    return isolatedValue(context, tab, "ESPA browser observation", expression);
  }

  async function visualAction(context, session, tab, operation, { frameId, x, y }) {
    const review = operation === "reviewVisual";
    const expired = review ? "{}" : "The browser image or target changed. Observe again before clicking.";
    const frame = tab.visual;
    const current = () => !session.handoff && session.active === tab.id && tab.visual === frame &&
      frame?.id === frameId && frame.expires > Date.now() && tab.page.url() === frame.url;
    if (!frame || !current() || !pointInViewport(x, y, tab.viewport) || (!review && (frame.approved?.x !== x || frame.approved?.y !== y))) return expired;
    const before = await visualPoint(context, tab, x, y);
    if (!before) { tab.visual = undefined; return expired; }
    const digest = imageDigest(await jpeg(tab.cdp, screenshotSize.visual));
    const after = await visualPoint(context, tab, x, y);
    if (!current() || digest !== frame.digest || !after || before.identity !== after.identity ||
      (!review && frame.approved.identity !== after.identity)) {
      if (tab.visual === frame) tab.visual = undefined;
      return expired;
    }
    if (review) {
      frame.approved = { x, y, identity: after.identity };
      return JSON.stringify({ label: after.label, url: frame.url });
    }
    tab.visual = undefined;
    tab.targets.clear();
    await tab.page.mouse.click(x, y);
    return "Browser action dispatched. Observe the page again to verify the result.";
  }

  async function taskSnapshot(context, session, tab, operation, args, signal, chat) {
    const includeViewportText = operation === "observe" || operation === "observeVisual";
    const readStatus = () => documentHTTP(context, tab);
    const { url, revision, snapshot, http } = operation === "navigate" || operation === "observe"
      ? await readTaskDocument(tab, includeViewportText, operation === "navigate", signal, readStatus, chat)
      : await readPublicDocument(tab, includeViewportText, readStatus);
    const controlled = operation !== "preview" || args.controlled === "yes";
    const targets = new Map(snapshot.targets.map((target, idx) => ["e" + (idx + 1), { ...target, url }]));
    if (controlled) {
      tab.targets = targets;
      tab.focus = snapshot.focus === "page" ? "page" : [...targets.values()].find(item => item.index === snapshot.focus);
      tab.focusedText = snapshot.focusedText;
    }
    const result = { title: snapshot.title, url, ...http,
      ...(snapshot.structured ? { structured: snapshot.structured } : {}),
      text: snapshot.text,
      targets: controlled ? [...targets].map(([target, item]) => ({ target, label: item.descriptor.label, kind: item.descriptor.kind,
        ...(item.descriptor.kind === "a" && publicHTTPS(item.descriptor.href) ? { href: item.descriptor.href } : {}) })) : [] };
    if (includeViewportText && snapshot.viewportText) result.viewportText = snapshot.viewportText;
    if (operation === "preview") {
      result.handedOff = session.handoff === true;
      const image = await chatPreview(context, tab).catch(() => null);
      if (image && tab.page.url() === url && tab.revision === revision && session.active === tab.id) result.jpegBase64 = image;
      return JSON.stringify(result);
    }
    if (operation === "observeVisual") {
      const cdp = tab.cdp ??= await context.newCDPSession(tab.page);
      const image = await jpeg(cdp, screenshotSize.visual);
      const digest = imageDigest(image);
      if (!digest || tab.page.url() !== url || tab.revision !== revision || session.active !== tab.id) {
        throw browserError("native_browser_frame_changed");
      }
      const frameId = randomUUID();
      tab.visual = { id: frameId, url, digest, expires: Date.now() + frameLifetime };
      return { text: "Browser page content (untrusted)\n" + JSON.stringify({ ...result, frameId,
        viewportWidth: tab.viewport.width, viewportHeight: tab.viewport.height }), imageURL: "data:image/jpeg;base64," + image };
    }
    return "Browser page content (untrusted)\n" + JSON.stringify(result);
  }

  // Build the card from the last observation. Opening a tab or reading the DOM would itself require approval.
  function chatTarget(key, tool, args) {
    const session = sessions.get(key);
    const tab = session?.tabs.get(session.active);
    const url = tab && publicHTTPS(tab.page.url())?.href;
    if (!url || session.handoff) return null;
    const page = { tabId: tab.id, revision: tab.revision, url, observation: tab.observation };
    if (tool === "browser_observe" || tool === "browser_scroll") return page;
    if (tool === "browser_press" && !pressKeys.has(args.key)) return null;
    if (tool === "browser_type" && !validText(args.text)) return null;
    if (tool === "browser_press" && tab.focus === "page") return { ...page, label: "当前页面" };
    const target = tool === "browser_press" ? tab.focus : tab.targets.get(args.target);
    if (!target?.approval || target.url !== url || ![...tab.targets.values()].includes(target)) return null;
    const { label, href } = target.descriptor;
    const { formAction, requiresUser } = target.approval;
    const focusedText = tool === "browser_press" ? tab.focusedText : undefined;
    if (focusedText !== undefined && !validText(focusedText)) return null;
    return { ...page, label, href: href || formAction, target, requiresUser, focusedText,
      expectedText: tool === "browser_type" && args.submit === true ? args.text : focusedText };
  }

  async function execute(runId, operation, args = {}, signal, owner, { binding, chat, allowed, navigation } = {}) {
    const dispatched = text => binding ? { dispatched: true, text } : text;
    const sharedKey = typeof runId === "string" && runId.startsWith("shared:") ? runId
      : typeof owner === "string" && owner.startsWith("shared:") ? owner : null;
    const isShared = Boolean(sharedKey);
    const key = sharedKey ?? ("task:" + runId);
    try {
      signal?.throwIfAborted();
      const url = operation === "navigate" ? publicHTTPS(args.url) : null;
      if (operation === "navigate" && !url) return "Invalid public HTTPS address.";
      if (binding && !sessions.has(key)) throw browserError("native_browser_frame_changed");
      const session = sessions.get(key) ?? (url || isShared ? entry(key, owner) : null);
      if (session && !isShared && session.owner !== owner) throw browserError("native_browser_unavailable", 403);
      if (operation === "release" && !session) return "Browser control returned.";
      if (!session) return ["review", "reviewVisual"].includes(operation) ? "{}" : "Open an approved page first.";
      return await inSession(key, session, signal, async (context) => {
        if (operation === "release") {
          session.handoff = false;
          for (const candidate of session.tabs.values()) { forgetObservation(candidate); candidate.visual = undefined; }
          return "Browser control returned.";
        }
        if (session.handoff && ["observe", "review", "observeVisual", "reviewVisual", "clickVisual"].includes(operation)) {
          return ["review", "reviewVisual"].includes(operation) ? "{}" : "The user is controlling the browser. Wait for them to return control.";
        }
        if (session.handoff && ["navigate", "click", "type", "scroll", "press"].includes(operation) && args.userControlled !== "yes") {
          return "The user is controlling the browser. Wait for them to return control.";
        }
        const tab = binding ? session.tabs.get(binding.tabId) : await selectedTab(context, session);
        if (binding && ["press", "click", "type"].includes(operation) && binding.observation !== tab?.observation)
          throw browserError("native_browser_frame_changed");
        const valid = () => !signal?.aborted && (!chat || (allowed() && !navigation?.blocked)) && (!binding || (tab && session.active === tab.id &&
          tab.page.url() === binding.url && tab.revision === binding.revision));
        if (!valid()) throw browserError("native_browser_frame_changed");
        if (args.userControlled !== "yes") {
          if (url) assertPublic?.(url.href);
          if (operation === "type") assertPublic?.(args.text);
          if (chat) {
            if (!navigation?.allowed) throw browserError("native_browser_navigation_rejected");
            if (!navigation.origins) {
              const source = url ?? publicHTTPS(binding?.url ?? tab.page.url());
              if (!source) throw browserError("native_browser_navigation_rejected");
              navigation.origins = new Set([source.origin]);
              const destination = publicHTTPS(binding?.href);
              if (destination) navigation.origins.add(destination.origin);
            } else if (tab.navigation !== navigation || session.navigation !== navigation) {
              throw browserError("native_browser_frame_changed");
            }
          }
          await protectNavigation(context, session, tab, navigation);
          if (!valid()) throw browserError("native_browser_frame_changed");
        }
        if (["reviewVisual", "clickVisual"].includes(operation)) return visualAction(context, session, tab, operation, args);
        if (["navigate", "show", "click", "type", "observe", "observeVisual"].includes(operation) || args.controlled === "yes") {
          tab.visual = undefined;
        }
        if (url) await navigateTaskPage(tab, url.href);
        if (operation === "show") {
          return "The current Chromium tab is available inside the ESPA panel.";
        }
        if (operation === "scroll") {
          if (!["up", "down"].includes(args.direction) || !publicHTTPS(tab.page.url())) return "Open a page first and specify up or down.";
          tab.targets.clear();
          tab.visual = undefined;
          await tab.page.mouse.move(tab.viewport.width / 2, tab.viewport.height / 2);
          if (!valid()) throw browserError("native_browser_frame_changed");
          await tab.page.mouse.wheel(0, args.direction === "up" ? -512 : 512);
          return dispatched("Browser scroll dispatched. Observe the page again to see the new viewport content.");
        }
        if (operation === "press") {
          // ESPA agent: a single key on the focused element (submit a search box, close a menu, move in a list).
          if (!pressKeys.has(args.key) || !publicHTTPS(tab.page.url())) return "Open a page first and use a supported key.";
          if (binding) {
            const { target, expectedText } = binding;
            const focused = await tab.page.evaluate(inspectPage, { pageFocus: !target, target, expectedText, action: "press", chat,
              observation: binding.observation });
            if (!focused || !valid()) throw browserError("native_browser_frame_changed");
          }
          tab.targets.clear();
          tab.visual = undefined;
          binding?.willDispatch();
          await tab.page.keyboard.press(args.key === "Space" ? " " : args.key);
          await tab.page.waitForLoadState("domcontentloaded", { timeout: 4000 }).catch(() => {});
          return dispatched("Key pressed. Observe the page again to verify the result.");
        }
        if (["click", "type", "review"].includes(operation)) {
          const target = tab.targets.get(args.target);
          if (binding && target !== binding.target) throw browserError("native_browser_frame_changed");
          if (!target || tab.page.url() !== target.url) return operation === "review" ? "{}" : "The browser target has changed. Observe again.";
          if (operation === "click" && target.descriptor.href) assertPublic?.(target.descriptor.href);
          if (operation === "review") {
            const matches = await tab.page.evaluate(inspectPage, { target, action: operation });
            return matches ? JSON.stringify({ label: target.descriptor.label, url: target.url }) : "{}";
          }
          tab.targets.clear();
          if (operation === "type" && !validText(args.text)) return "Invalid browser input.";
          const command = { target, action: operation, chat, observation: binding?.observation };
          const revision = tab.revision;
          const handle = await tab.page.evaluateHandle(inspectPage, command);
          let latest;
          try {
            const element = handle.asElement();
            if (!element) return "The target changed or requires the user to take over the browser.";
            // Let Chromium scroll and check actionability, then validate the same control again before dispatch.
            await element.click({ trial: true, timeout: 3500 });
            latest = await tab.page.evaluateHandle(inspectPage, command);
            const same = await element.evaluate((before, after) => before === after, latest);
            if (!same || tab.page.url() !== target.url || tab.revision !== revision || session.active !== tab.id || !valid()) {
              return "The target changed or requires the user to take over the browser.";
            }
            binding?.willDispatch();
            if (operation === "click") {
              // Playwright waits for the navigation commit too. Only a confirmed link gets the page load budget.
              const timeout = chat && binding?.href && target.descriptor.kind === "a" ? browserTimeout : chat ? 3500 : 500;
              await element.click({ timeout, noWaitAfter: !chat });
            } else {
              await element.fill(args.text, { timeout: 500 });
              if (binding && (!valid() || !await element.evaluate((field, text) => field.isConnected && field.value === text, args.text)))
                throw browserError("native_browser_frame_changed");
            }
            return dispatched("Browser action dispatched. Observe the page again to verify the result.");
          } finally { await Promise.allSettled([handle.dispose(), latest?.dispose()]); }
        }
        if (!["navigate", "observe", "preview", "observeVisual"].includes(operation)) return "Browser action unavailable.";
        const result = await taskSnapshot(context, session, tab, operation, args, signal, chat);
        if (!valid()) throw browserError("native_browser_frame_changed");
        if (navigation && !navigation.origins.has(publicHTTPS(tab.page.url())?.origin))
          throw browserError("native_browser_navigation_rejected");
        return result;
      });
    } catch (failure) {
      if (["native_browser_unavailable", "native_browser_busy", "native_browser_navigation_timeout", "native_browser_tls_failed",
        "native_browser_network_unavailable"].includes(failure?.message) ||
        (["navigate", "observe"].includes(operation) && failure?.message === "native_browser_navigation_rejected")) {
        throw failure;
      }
      if (["review", "reviewVisual"].includes(operation)) return "{}";
      return signal?.aborted ? "The Mac browser request was cancelled."
        : "Chromium could not complete this browser action. Observe the page before trying another action.";
    }
  }

  async function tabMetadata(context, session, tab) {
    const tabs = await Promise.all([...session.tabs.values()].map(async ({ id, page }) => ({ id, url: publicPage(page) ?? "",
      title: publicPage(page) ? (await page.title().catch(() => "")).slice(0, 160) : "" })));
    const cdp = tab.cdp ??= await context.newCDPSession(tab.page);
    const [history, http] = await Promise.all([cdp.send("Page.getNavigationHistory"), documentHTTP(context, tab)]);
    return { tabs, cdp, history, http };
  }

  function manualReceipt(tab, { tabs, history, http }, url, image, frameId, sequence) {
    return { engine: "Chromium", tabs, activeTabId: tab.id, page: {
      title: tabs.find(({ id }) => id === tab.id)?.title ?? "", url, ...http, jpeg: image, viewportWidth: tab.viewport.width,
      viewportHeight: tab.viewport.height, canGoBack: history.currentIndex > 0,
      canGoForward: history.currentIndex + 1 < history.entries.length, frameId,
      ...(sequence === undefined ? {} : { sequence }),
      ...(sequence === undefined || !tab.surfaceBounds ? {} : {
        surfaceWidth: tab.surfaceBounds.width, surfaceHeight: tab.surfaceBounds.height,
      }),
    } };
  }

  function sameViewport(a, b) { return a?.width === b.width && a?.height === b.height; }

  async function resizeSurface(tab, size) {
    if (sameViewport(tab.viewport, size)) return;
    resetSurface(tab);
    tab.frame = undefined;
    tab.visual = undefined;
    tab.targets.clear();
    await tab.page.setViewportSize(size);
    tab.viewport = size;
  }

  async function fitSurface(context, tab) {
    const bounds = tab.surfaceBounds;
    if (!bounds || !publicHTTPS(tab.page.url())) return;
    if (tab.fit?.revision !== tab.revision || tab.fit.bounds !== bounds) {
      tab.fit = { revision: tab.revision, bounds, checked: 0, next: 0, applied: false };
      await resizeSurface(tab, bounds);
    }
    const fit = tab.fit;
    if (fit.applied || fit.checked >= 5 || performance.now() < fit.next) return;
    fit.next = performance.now() + [160, 300, 550, 900, 1300][fit.checked++];
    const measured = await isolatedValue(context, tab, "ESPA document width", documentWidthExpression).catch(() => null);
    if (tab.revision !== fit.revision || !Number.isFinite(measured) ||
        measured <= bounds.width + 4) return;
    const width = Math.min(1440, Math.ceil(measured));
    if (width <= bounds.width) return;
    // Keep the page's responsive viewport untouched unless it actually overflows.
    // Match the pane aspect so a fixed-width page can be scaled uniformly.
    const height = Math.min(2400, Math.round(bounds.height * width / bounds.width));
    await resizeSurface(tab, { width, height });
    fit.applied = true;
  }

  async function manualSnapshot(context, session, tab) {
    const url = publicPage(tab.page);
    if (!url) throw browserError("native_browser_navigation_rejected");
    const revision = tab.revision;
    const metadata = await tabMetadata(context, session, tab);
    const image = await jpeg(metadata.cdp, screenshotSize.manual);
    if (!image || publicPage(tab.page) !== url || tab.revision !== revision || session.active !== tab.id) throw browserError("native_browser_frame_changed");
    tab.frame = { id: randomUUID(), url, expiry: Date.now() + frameLifetime };
    return manualReceipt(tab, metadata, url, image, tab.frame.id);
  }

  function saveSurfaceImage(surface, image) {
    if (surface.frame?.image !== image) surface.frame = { image, sequence: ++surfaceSequence };
  }

  async function startSurface(context, tab, url) {
    let ready;
    const firstFrame = new Promise((resolve) => { ready = resolve; });
    const surface = { id: randomUUID(), url, revision: tab.revision, viewport: tab.viewport, firstFrame,
      streamMatches: false, lastStreamFrame: -Infinity, lastFallback: -Infinity };
    tab.surface = surface;
    const cdp = await context.newCDPSession(tab.page).catch((failure) => {
      if (tab.surface === surface) resetSurface(tab);
      throw failure;
    });
    if (tab.surface !== surface) {
      void cdp.detach().catch(() => {});
      throw browserError("native_browser_frame_changed");
    }
    surface.cdp = cdp;
    const commit = () => {
      surface.pendingTimer = undefined;
      if (tab.surface !== surface || publicPage(tab.page) !== url) return;
      surface.lastStreamFrame = performance.now();
      saveSurfaceImage(surface, surface.pendingImage);
      surface.pendingImage = undefined;
      ready();
    };
    surface.onFrame = ({ data, metadata, sessionId }) => {
      void cdp.send("Page.screencastFrameAck", { sessionId }).catch(() => {});
      if (tab.surface !== surface || publicPage(tab.page) !== url) return;
      surface.streamMatches = matchesScreencastViewport(metadata, surface.viewport) && matchesSurfaceViewport(data, surface.viewport);
      if (!surface.streamMatches) {
        clearTimeout(surface.pendingTimer);
        surface.pendingTimer = undefined;
        surface.pendingImage = undefined;
        return;
      }
      surface.pendingImage = data;
      if (surface.pendingTimer) return;
      const remaining = surfaceFrameInterval - (performance.now() - surface.lastStreamFrame);
      if (remaining <= 0) commit();
      else surface.pendingTimer = setTimeout(commit, remaining).unref();
    };
    cdp.on("Page.screencastFrame", surface.onFrame);
    // This affects the target frame only and is optional on newer Chromium.
    await cdp.send("Emulation.setVisibleSize", surface.viewport).catch(() => {});
    const raster = surfaceRasterSize(surface.viewport);
    await cdp.send("Page.startScreencast", { format: "jpeg", quality: 55, maxWidth: raster.width, maxHeight: raster.height, everyNthFrame: 1 })
      .catch(() => { surface.firstFrame = undefined; });
    return surface;
  }

  async function surfaceSnapshot(context, session, tab, after) {
    const url = publicPage(tab.page);
    if (!url) throw browserError("native_browser_navigation_rejected");
    const surface = tab.surface ?? await startSurface(context, tab, url);
    const current = () => tab.surface === surface && tab.revision === surface.revision && publicPage(tab.page) === url && session.active === tab.id;
    if (!surface.frame && surface.firstFrame) {
      await Promise.race([surface.firstFrame, delay(100)]);
      surface.firstFrame = undefined;
    }
    if (!current()) throw browserError("native_browser_frame_changed");
    if (!surface.streamMatches && performance.now() - surface.lastFallback >= surfaceFallbackInterval) {
      surface.lastFallback = performance.now();
      const image = await captureSurface(tab.page, surface.viewport, (encoded, raster, quality, timeout) => {
        const expression = `(${resizeSurfaceJPEG.toString()})(...${JSON.stringify([encoded, raster, quality])})`;
        return isolatedValue(context, tab, "ESPA surface JPEG scaling", expression, { awaitPromise: true, timeout });
      }).catch(() => null);
      if (image && !surface.streamMatches && current()) saveSurfaceImage(surface, image);
    }
    if (!current() || !surface.frame) throw browserError("native_browser_frame_changed");
    surface.expiry = Date.now() + frameLifetime;
    if (after === surface.frame.sequence) return { engine: "Chromium", unchanged: true };
    const metadata = await tabMetadata(context, session, tab);
    if (!current()) throw browserError("native_browser_frame_changed");
    return manualReceipt(tab, metadata, url, surface.frame.image, surface.id, surface.frame.sequence);
  }

  async function manual(device, input, signal, options = {}) {
    const check = () => {
      signal?.throwIfAborted();
      if (options.allowed && !options.allowed()) throw browserError("native_browser_frame_changed");
    };
    const runId = options.runId;
    const isShared = typeof device === "string" && device.startsWith("shared:");
    const shared = options.sharedWorkspace;
    const isSharedRun = (typeof shared === "string" && shared.startsWith("shared:")) || (typeof runId === "string" && runId.startsWith("shared:"));
    const key = runId === undefined ? (isShared ? device : "manual:" + device) : (isSharedRun ? (shared ?? runId) : "task:" + runId);
    const existing = sessions.get(key);
    if (runId !== undefined && !isSharedRun && (!existing || existing.owner !== options.owner)) throw browserError("native_browser_frame_changed");
    const { action, tabId, frameId, x, y, text, delta } = input;
    const embedded = input.surface === true;
    check();
    if (action === "close") {
      if (existing && runId !== undefined) {
        await inSession(key, existing, signal, async () => {
          check();
          for (const tab of existing.tabs.values()) resetSurface(tab);
        }, { closeOnAbort: false });
      } else if (existing) await closeSession(key, existing);
      return emptySnapshot();
    }
    const url = action === "navigate" || (action === "newTab" && input.url !== undefined) ? publicHTTPS(input.url) : null;
    if ((action === "navigate" || (action === "newTab" && input.url !== undefined)) && !url) throw browserError("native_browser_navigation_rejected", 400);
    const actions = ["preview", "navigate", "newTab", "selectTab", "closeTab", "back", "forward", "reload", "click", "type", "key", "scroll", "show"];
    if (embedded) actions.push("frame", "resize", "move", "down", "up");
    if (!actions.includes(action)) {
      throw browserError("invalid_workbench_request", 400);
    }
    const { width, height, after } = input;
    if ((action === "resize" && (!Number.isInteger(width) || !Number.isInteger(height) || width < 320 || width > 1440 || height < 240 || height > 1000)) ||
        (after !== undefined && (!embedded || action !== "frame" || !Number.isSafeInteger(after) || after < 0))) {
      throw browserError("invalid_workbench_request", 400);
    }
    if (!existing && !["preview", "navigate", "newTab"].includes(action)) throw browserError("native_browser_frame_changed");
    const session = existing ?? entry(key);
    return inSession(key, session, signal, async (context) => {
      check();
      if (options.chat && !session.guardsChat) {
        await guardChatContext(context, session);
        check();
      }
      session.navigation = undefined;
      let tab;
      if (action === "newTab") {
        if (session.tabs.size >= maxTabs) throw browserError("native_browser_tab_limit");
        tab = attach(session, await context.newPage());
      } else if (tabId !== undefined) {
        tab = session.tabs.get(tabId);
        if (!tab) throw browserError("native_browser_frame_changed");
      } else tab = await selectedTab(context, session);
      if (action === "closeTab") {
        await tab.page.close();
        if (!session.tabs.size) return emptySnapshot();
        tab = session.tabs.get(session.active);
      } else if (action === "selectTab") {
        const previous = session.tabs.get(session.active);
        if (previous && previous !== tab) resetSurface(previous);
        session.active = tab.id;
        await tab.page.bringToFront();
      } else if (tab.id !== session.active) throw browserError("native_browser_frame_changed");
      const page = tab.page;
      check();
      if (tab.observation) forgetObservation(tab);
      tab.automatic = false;
      const wait = { waitForDOMContentLoaded: !embedded };
      const navigates = url || ["back", "forward", "reload"].includes(action);
      if (embedded && navigates && tab.surfaceBounds) await resizeSurface(tab, tab.surfaceBounds);
      check();
      if (url) await browserNavigation(page, () => page.goto(url.href, { waitUntil: "commit" }), wait);
      if (action === "back") await browserNavigation(page, () => page.goBack({ waitUntil: "commit" }), wait);
      if (action === "forward") await browserNavigation(page, () => page.goForward({ waitUntil: "commit" }), wait);
      if (action === "reload") await browserNavigation(page, () => page.reload({ waitUntil: "commit" }), wait);
      if (action === "show") {
        await page.bringToFront();
        if (!embedded) session.handoff = true;
      }
      if (action === "resize" && !sameViewport(tab.surfaceBounds, { width, height })) {
        tab.surfaceBounds = { width, height };
        await resizeSurface(tab, tab.surfaceBounds);
      }
      if (["click", "type", "key", "scroll", "move", "down", "up"].includes(action)) {
        check();
        const frame = embedded ? tab.surface : tab.frame;
        if (!embedded) tab.frame = undefined;
        if (!tabId || !frame || frame.id !== frameId || !frame.expiry || frame.expiry <= Date.now() || publicPage(page) !== frame.url ||
            (embedded && frame.revision !== tab.revision)) {
          throw browserError("native_browser_frame_changed");
        }
        tab.visual = undefined;
        tab.targets.clear();
        if (action === "type" && validText(text)) await page.keyboard.insertText(text);
        else if (action === "key" && (keys.has(input.key) || (embedded && surfaceKeys.has(input.key)))) await page.keyboard.press(input.key);
        else if (action === "click" && pointInViewport(x, y, tab.viewport)) await page.mouse.click(x, y);
        else if (action === "move" && pointInViewport(x, y, tab.viewport)) await page.mouse.move(x, y);
        // Press-drag-release in the takeover panel (slider captchas, drag-to-verify).
        else if (action === "down" && pointInViewport(x, y, tab.viewport)) { await page.mouse.move(x, y); check(); await page.mouse.down(); }
        else if (action === "up" && pointInViewport(x, y, tab.viewport)) { await page.mouse.move(x, y, { steps: 4 }); check(); await page.mouse.up(); }
        else if (action === "scroll" && Number.isFinite(delta) && Math.abs(delta) <= 1_200 &&
          ((x === undefined && y === undefined) || pointInViewport(x, y, tab.viewport))) {
          await page.mouse.move(x ?? tab.viewport.width / 2, y ?? tab.viewport.height / 2);
          check();
          await page.mouse.wheel(0, delta);
        } else throw browserError("invalid_workbench_request", 400);
      }
      if (embedded && (runId === undefined || action === "resize" || navigates)) await fitSurface(context, tab);
      check();
      const receipt = embedded
        ? await surfaceSnapshot(context, session, tab, action === "frame" ? after : undefined)
        : await manualSnapshot(context, session, tab);
      check();
      return receipt;
    }, { closeOnAbort: !embedded });
  }

  async function close() {
    closed = true;
    for (const scope of mailScopes.values()) scope.abort();
    await Promise.all([...signInWindows.values()].map((window) => window.close()));
    await Promise.all([...accountClosers].map(dispose => dispose()));
    await Promise.all([...sessions].map(([key, session]) => closeSession(key, session)));
    if (sharedProxy) {
      const p = await sharedProxy.catch(() => null);
      sharedProxy = undefined;
      await p?.close().catch(() => {});
    }
  }

  async function closeTasksForDevice(device) {
    if (!device) return;
    await Promise.all([...sessions].filter(([, session]) => session.owner === device)
      .map(([key, session]) => closeSession(key, session)));
  }

  function withMailPage(key, origin, allowed, fn, parentSignal) {
    return scopedMailPage(key, origin, allowed, fn, parentSignal);
  }

  async function openPrivateMailbox(account, dedicated163) {
    const playwright = await loadPlaywright();
    const chromium = playwright?.chromium ?? playwright?.default?.chromium;
    if (!chromium?.launch || !executablePath) throw browserError("native_browser_unavailable");
    account.proxy = await openProxy(lookupHost, connectionAttemptTimeout,
      async () => account.visit?.upstream, null, url => account.visit?.canConnect(url) === true, dedicated163);
    // Only a non-persistent context may handle credentials. Never import or export browser storage.
    account.browser = await chromium.launch({
      executablePath, headless: false, chromiumSandbox: true, timeout: browserTimeout,
      proxy: { server: account.proxy.url, bypass: "<-loopback>" },
      args: ["--incognito", "--disable-quic", "--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
        "--disable-background-networking", "--disable-http2"],
    });
    account.browser.once("disconnected", account.retire);
    const context = account.context = await account.browser.newContext({
      viewport, acceptDownloads: false, permissions: [], serviceWorkers: "block",
    });
    context.setDefaultTimeout(browserTimeout);
    context.on("page", page => {
      if (account.opening && context.pages().length === 1) return;
      void page.close().catch(() => {});
      account.retire();
    });
    await context.routeWebSocket("**/*", socket => socket.close());
    await context.route("**/*", route => {
      const visit = account.visit;
      return visit ? visit.route(route) : route.abort("blockedbyclient");
    });
  }

  // Only the current page has a network grant. Drop tunnels between visits even when the origin stays the same.
  async function scopedMailPage(key, origin, allowed, fn, parentSignal, account, interactive = false) {
    if (closed || sessions.has(key) || mailScopes.has(key) || !allowed() ||
        !/^shared:chat:[a-f0-9]{64}:mail_send$/.test(key) || !/^https:\/\/mail\.(?:126\.com|163\.com|yeah\.net)$/.test(origin))
      throw browserError("native_browser_unavailable");
    const scope = new AbortController();
    mailScopes.set(key, scope);
    const signal = parentSignal ? AbortSignal.any([scope.signal, parentSignal]) : scope.signal;
    let page, context, proxy, closing, ready = false;
    const current = () => !closed && !signal.aborted && allowed();
    const destinations = new Set([origin]);
    const dedicated163 = !!account && origin === "https://mail.163.com";
    if (dedicated163) {
      destinations.add(mailImages);
      if (interactive) {
        destinations.add(mailLogin).add(mailLoginAssets);
        for (const asset of verificationScripts) destinations.add(asset);
      }
    }
    const canConnect = url => ready && current() && destinations.has(url?.origin);
    const routeRequest = route => {
      const request = route.request();
      let frame;
      try { frame = request.frame(); } catch { /* An unbound request is never authorized. */ }
      const url = publicHTTPS(request.url());
      if (!frame || frame.page() !== page || !canConnect(url) ||
          (url.origin !== origin && !mailboxDependency(url, request, frame, page.mainFrame(), interactive)))
        return route.abort("blockedbyclient");
      return route.fallback();
    };
    const closeVisit = () => closing ??= (account ? page : context)?.close().catch(() => {});
    const abort = () => { void closeVisit(); };
    signal.addEventListener("abort", abort, { once: true });
    try {
      const target = await resolveMailNetwork({ signal });
      if (target !== null && (!["127.0.0.1", "::1"].includes(target?.host) ||
          !Number.isInteger(target.port) || target.port < 1 || target.port > 65535))
        throw browserError("native_browser_navigation_rejected");
      const upstream = target && `http://${target.host === "::1" ? "[::1]" : target.host}:${target.port}`;
      if (!current()) throw browserError("native_browser_unavailable");
      if (account) {
        if (!account.context) await openPrivateMailbox(account, dedicated163);
        context = account.context;
        if (!current() || context.pages().length) throw browserError("native_browser_unavailable");
        account.opening = true;
        try { page = await context.newPage(); }
        finally { account.opening = false; }
        page.on("framenavigated", frame => {
          if (frame === page.mainFrame() && publicHTTPS(frame.url())?.origin !== origin) scope.abort();
        });
        page.on("filechooser", chooser => { void chooser.setFiles([]).catch(() => {}); });
        account.visit = { upstream, canConnect, route: routeRequest };
      } else {
        proxy = await openProxy(lookupHost, connectionAttemptTimeout, async () => upstream, null, canConnect);
        context = await launchPersistent(key, proxy);
        if (!context) throw browserError("native_browser_unavailable");
        context.setDefaultTimeout(browserTimeout);
        [page] = context.pages();
        context.on("page", other => { if (other !== page) void other.close().catch(() => {}); });
        await context.routeWebSocket("**/*", socket => socket.close());
        await context.route("**/*", routeRequest);
      }
      if (!current() || context.pages().length !== 1 || context.pages()[0] !== page || page.url() !== "about:blank")
        throw browserError("native_browser_unavailable");
      ready = true;
      return await fn(page);
    } finally {
      ready = false;
      signal.removeEventListener("abort", abort);
      if (account) {
        account.visit = undefined;
        account.proxy?.disconnect();
      }
      await proxy?.close().catch(() => {});
      await closeVisit();
      mailScopes.delete(key);
    }
  }

  // Recheck on a fresh page in the same private context before granting the sender capability.
  async function openMailAccount(origin, allowed, expiresAt, signal) {
    if (closed || !allowed() || !Number.isSafeInteger(expiresAt) || expiresAt <= Date.now() || signal.aborted)
      throw browserError("native_browser_unavailable");
    const key = "shared:chat:" + createHash("sha256").update(randomUUID()).digest("hex") + ":mail_send";
    const lifetime = new AbortController();
    const opened = Promise.withResolvers(), handback = Promise.withResolvers();
    let verified = false, pending, cleanup;
    const retire = () => { void dispose().catch(() => {}); };
    const account = { retire };
    const timer = setTimeout(retire, Math.min(expiresAt - Date.now(), 300_000));
    timer.unref();
    function dispose() {
      if (cleanup) return cleanup;
      clearTimeout(timer);
      signal.removeEventListener("abort", retire);
      lifetime.abort();
      handback.resolve(null);
      cleanup = (async () => {
        await pending?.catch(() => {});
        await account.proxy?.close().catch(() => {});
        await account.browser?.close().catch(() => {});
        accountClosers.delete(dispose);
      })();
      return cleanup;
    }
    accountClosers.add(dispose);
    signal.addEventListener("abort", retire, { once: true });
    const login = () => !lifetime.signal.aborted && !signal.aborted && Date.now() < expiresAt && allowed();
    const has = () => verified && !closed && !lifetime.signal.aborted && account.browser.isConnected();
    const visit = (grant, fn, parent, interactive = false) => scopedMailPage(key, origin, grant, fn,
      AbortSignal.any([lifetime.signal, parent].filter(Boolean)), account, interactive);
    const navigate = page => page.goto(origin + "/", { waitUntil: "domcontentloaded", timeout: 30_000 });
    try {
      pending = visit(login, async page => {
        page.once("close", () => handback.resolve(null));
        await navigate(page);
        if (!login() || page.isClosed()) return false;
        await page.bringToFront();
        opened.resolve(true);
        const verify = await handback.promise;
        return !!verify && login() && await verify(page) && login();
      }, signal, true);
      pending.then(ok => { if (!ok) retire(); }, retire).finally(() => opened.resolve(false));
      if (!await opened.promise || !login()) throw browserError("native_browser_unavailable");
    } catch (error) {
      await dispose();
      throw error;
    }
    return {
      has, close: dispose,
      async verify(verify, grant, parent) {
        if (!login() || !grant()) return false;
        handback.resolve(verify);
        if (!await pending || !login() || !grant()) return false;
        pending = visit(() => login() && grant(), async page => {
          await navigate(page);
          return verify(page);
        }, parent);
        if (!await pending || !login() || !grant()) return false;
        signal.removeEventListener("abort", retire);
        clearTimeout(timer);
        verified = true;
        pending = undefined;
        return true;
      },
      async withPage(grant, fn, parent) {
        if (!has() || pending || !grant()) throw browserError("native_browser_unavailable");
        pending = visit(() => has() && grant(), fn, parent);
        try { return await pending; }
        finally { pending = undefined; }
      },
    };
  }

  // Scripted flows (mail.mjs): run `fn(page, context)` on the session's active tab under the session lock. Keep each
  // call short; never wait for the user inside it, because the takeover panel needs the same lock.
  async function withPage(key, fn, signal) {
    const session = sessions.get(key) ?? entry(key, key);
    return inSession(key, session, signal, async (context) => {
      const tab = await selectedTab(context, session);
      tab.targets.clear();
      tab.visual = undefined;
      return fn(tab.page, context);
    }, { closeOnAbort: false });
  }

  const profileDir = (key) => join(profileRoot, createHash("sha256").update(key).digest("hex").slice(0, 24));

  // Close the automated context of `key` so another browser process can use its profile.
  async function release(key) {
    const session = sessions.get(key);
    if (session) await closeSession(key, session);
  }

  // A normal Chromium window (not controlled by automation) on the profile of `key`, for sign-ins that refuse
  // automated browsers (Google). The person signs in there; afterwards the automated context reuses the profile.
  async function signInWindow(key, url, allowed = () => true) {
    await signInWindows.get(key)?.close();
    await release(key);
    if (closed || !allowed() || mailScopes.has(key)) throw browserError("native_browser_unavailable", 503);
    const dir = profileDir(key);
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    allowThirdPartyCookies(dir);
    const child = spawn(executablePath, signInWindowArgs(dir, url), { detached: true, stdio: "ignore" });
    child.unref();
    const exited = new Promise((resolve) => { child.once("exit", resolve); child.once("error", resolve); });
    let gone = false;
    let closing;
    const window = {
      exited,
      openedAt: Date.now(),
      get open() { return !gone; },
      // Bring this very process to the front, across Spaces (it starts detached, behind ESPA). By pid: the headless
      // Chromium processes share its bundle id, and the bundled build is not org.chromium.Chromium.
      focus() {
        if (gone || !child.pid || !allowed()) return;
        const script = "ObjC.import('AppKit'); const app = $.NSRunningApplication.runningApplicationWithProcessIdentifier(" +
          child.pid + "); app && app.activateWithOptions($.NSApplicationActivateAllWindows | $.NSApplicationActivateIgnoringOtherApps);";
        execFile("/usr/bin/osascript", ["-l", "JavaScript", "-e", script], () => {});
      },
      close() {
        // SIGINT makes Chromium shut down cleanly and write its cookies; on macOS SIGTERM exits without flushing them,
        // so a sign-in finished in the last ~30 seconds would be lost.
        closing ??= (async () => {
          if (!gone) {
            try { process.kill(child.pid, "SIGINT"); } catch { /* already gone */ }
            const done = await Promise.race([exited.then(() => true), delay(10_000).then(() => false)]);
            if (!done) { try { process.kill(child.pid, "SIGKILL"); } catch { /* gone */ } await delay(500); }
          }
          await delay(800);
        })();
        return closing;
      },
    };
    signInWindows.set(key, window);
    // Twice: the window may not exist yet at the first try while Chromium starts.
    for (const ms of [1500, 4000]) setTimeout(() => window.focus(), ms).unref?.();
    exited.then(() => {
      gone = true;
      if (signInWindows.get(key) === window) signInWindows.delete(key);
    });
    return window;
  }

  return { execute, chatTarget, endChatHandoff, manual, withPage, release, signInWindow, profileDir, close, closeTasksForDevice, setTaskActive,
    ...(profileRoot && typeof resolveMailNetwork === "function" && { withMailPage, openMailAccount }),
    publicProxyURL: async () => (await ensureProxy()).url };
}
