// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { test } from "node:test";
import assert from "node:assert/strict";
import { parseBingRSS, parse360, parseBaidu, isPublicAddress, htmlToText, search, fetchPage, formatSearch, callTool } from "./web-tools.mjs";
import { webTraffic, webSummary, toolLabel, toolKind, webTool } from "./chat.mjs";
import { buildConfig } from "./harness.mjs";

test("parsers read Bing RSS, 360 HTML and the Baidu API", () => {
  const rss = "<rss><channel><item><title>A &amp; B</title><link>https://a.example/x</link><description>d</description></item></channel></rss>";
  assert.deepEqual(parseBingRSS(rss)[0], { title: "A & B", url: "https://a.example/x", excerpt: "d", date: undefined });
  const html = '<li class="res-list"><h3 class="res-title"><a href="https://www.so.com/link?m=1" data-mdurl="https://b.example/">B <em>t</em></a></h3><p class="res-desc">e</p></li>';
  assert.deepEqual(parse360(html)[0], { title: "B t", url: "https://b.example/", excerpt: "e" });
  assert.equal(parseBaidu(JSON.stringify({ references: [{ title: "C", url: "https://c.example", content: "x", date: "2026-12-05 10:00:00" }] }))[0].date, "2026-12-05");
});

test("search merges sources, dedupes and reports every request", async () => {
  const net = async (url) => ({ ok: true, status: 200, contentType: "text/html", sent: 300, received: 9000,
    body: Buffer.from(url.includes("bing") ? "<rss><item><title>X</title><link>https://x.example/</link></item><item><title>Y</title><link>https://y.example/</link></item></rss>"
      : url.includes("so.com") ? '<li class="res-list"><h3><a data-mdurl="https://x.example">X</a></h3></li>' : "{}") });
  const result = await search("q", { net, first: ["bing", "so360"], fallback: [] });
  assert.deepEqual(result.rows.map((r) => r.url), ["https://x.example/", "https://y.example/"]);
  assert.equal(result.traffic.length, 2);
  const text = formatSearch("q", result);
  assert.deepEqual(webTraffic(text).map((r) => [r.site, r.sent, r.received]), [["cn.bing.com", 300, 9000], ["www.so.com", 300, 9000]]);
  assert.match(webSummary("search", text), /^找到 2 条：X；Y$/);
});

test("web_fetch refuses local and private addresses, including after DNS and redirects", async () => {
  for (const ip of ["127.0.0.1", "10.0.0.2", "192.168.1.1", "172.20.0.1", "169.254.1.1", "::1", "fd00::1", "::ffff:127.0.0.1"]) assert.equal(isPublicAddress(ip), false, ip);
  assert.equal(isPublicAddress("110.242.68.66"), true);
  assert.match((await callTool("web_fetch", { url: "http://localhost:8771/" })).text, /本机或局域网/);
  const resolveHost = async (host) => [{ address: host === "evil.example" ? "192.168.0.10" : "93.184.216.34" }];
  assert.match((await fetchPage("https://evil.example/", { resolveHost, upstreamProxy: () => null, net: async () => assert.fail("must not connect") })).error, /本机或局域网/);
  const net = async () => ({ ok: false, status: 302, redirect: "http://127.0.0.1/admin", sent: 10, received: 20, body: Buffer.alloc(0) });
  assert.match((await fetchPage("https://ok.example/", { resolveHost, upstreamProxy: () => null, net })).error, /本机或局域网/);
});

test("with the Mac's proxy on, web_fetch resolves through it (DoH) and dials the checked address through it", async () => {
  const seen = [];
  const page = { ok: true, status: 200, contentType: "text/html", sent: 10, received: 20, body: Buffer.from("<title>Daily Papers</title><p>论文</p>") };
  const net = async (url, options) => { seen.push(options); return page; };
  const poisoned = async () => [{ address: "103.252.115.169" }];
  const result = await fetchPage("https://huggingface.co/papers", { net, resolveHost: poisoned, upstreamProxy: async () => "http://127.0.0.1:7897",
    resolveViaProxy: async (proxy, host) => { assert.equal(host, "huggingface.co"); return [{ address: "108.138.246.79", family: 4, ttl: 60 }]; } });
  assert.equal(result.title, "Daily Papers");
  assert.equal(seen[0].proxy, "http://127.0.0.1:7897");
  assert.equal(seen[0].resolve, "huggingface.co:443:108.138.246.79", "pins the address resolved through the proxy, not local DNS");
  // The proxy's DNS answer is checked like any other: a private address is refused.
  assert.match((await fetchPage("https://evil.example/", { net: async () => assert.fail("must not connect"), resolveHost: poisoned,
    upstreamProxy: async () => "http://127.0.0.1:7897", resolveViaProxy: async () => [{ address: "127.0.0.1", family: 4, ttl: 60 }] })).error, /本机或局域网/);
  // No proxy: local DNS and a direct connection, as before.
  seen.length = 0;
  await fetchPage("https://example.com/", { net, resolveHost: async () => [{ address: "93.184.216.34" }], upstreamProxy: async () => null });
  assert.equal(seen[0].proxy, undefined);
  assert.equal(seen[0].resolve, "example.com:443:93.184.216.34");
});

test("html to text keeps the readable content", () => {
  const page = htmlToText("<html><head><title>T</title><script>x()</script></head><body><h1>Head</h1><p>One &amp; two</p><ul><li>a</li></ul></body></html>");
  assert.equal(page.title, "T");
  assert.match(page.text, /Head\nOne & two\n• a/);
});

test("reading an anchored section keeps it inside a bounded excerpt", async () => {
  const html = '<head><title>Manual</title></head><p>' + 'intro '.repeat(3000) + '</p><h2 id="api.home">Home directory</h2><p>Returns a path.</p>';
  const url = "https://docs.example.org/manual#api%2Ehome";
  const page = await fetchPage(url, {resolveHost:async () => [{address:"93.184.216.34"}],
    net:async () => ({ok:true,status:200,contentType:"text/html",body:Buffer.from(html)})});
  assert.equal(page.title,"Manual");
  assert.equal(page.url,url);
  assert.match(page.text,/^Home directory/);
  assert.match(htmlToText(html,"missing").text,/^intro /);
});

test("gateway labels web steps in ESPA's words and config registers the web tools", () => {
  assert.equal(webTool("espa-web_web_search"), "search");
  assert.equal(toolLabel("espa-web_web_search"), "联网搜索");
  assert.equal(toolLabel("espa-web_web_fetch"), "网页读取");
  assert.equal(toolKind("espa-web_web_fetch"), "search");
  const config = buildConfig([{ id: "dapa/q", context_length: 8192 }], "/x");
  assert.equal(config.mcp["espa-web"].type, "local");
  assert.equal(config.mcp["espa-web"].codemode, false);
  assert.equal(config.permission.websearch, "deny");
});

test("the browser dials sites in mainland China directly even with a local proxy, and the rest through it", async () => {
  const { domesticHost } = await import("./chromium-browser.mjs");
  for (const host of ["mail.126.com", "dl.reg.163.com", "meeting.tencent.com", "res.wx.qq.com", "mail.qq.com",
    "static.ws.126.net", "img.alicdn.com", "www.gov.cn", "MAIL.126.COM."]) assert.equal(domesticHost(host), true, host);
  for (const host of ["mail.google.com", "huggingface.co", "github.com", "qq.com.evil.example", "not126.com", "x.cn.example"])
    assert.equal(domesticHost(host), false, host);
});

test("Exa's MCP answer (server-sent events) becomes rows with page text", async () => {
  const { parseExa } = await import("./web-tools.mjs");
  const text = "Title: OpenCode\nURL: https://github.com/anomalyco/opencode\nPublished: 2026-12-01T00:00:00Z\nAuthor: N/A\nHighlights:\n# OpenCode\nThe open source coding agent. License: MIT.\n\n---\n\n" +
    "Title: N/A\nURL: https://raw.githubusercontent.com/anomalyco/opencode/dev/LICENSE\nPublished: N/A\nHighlights:\nMIT License\n";
  const sse = "event: message\ndata: " + JSON.stringify({ result: { content: [{ type: "text", text }] }, jsonrpc: "2.0", id: 1 }) + "\n\n";
  const rows = parseExa(sse);
  assert.equal(rows.length, 2);
  assert.deepEqual([rows[0].title, rows[0].url, rows[0].date], ["OpenCode", "https://github.com/anomalyco/opencode", "2026-12-01"]);
  assert.match(rows[0].content, /License: MIT/);
  assert.equal(rows[1].title, "raw.githubusercontent.com");
  assert.deepEqual(parseExa("not json"), []);
});

test("search returns at the soft deadline without waiting for a slow source, and says which one was skipped", async () => {
  const { search } = await import("./web-tools.mjs");
  const rss = (n) => "<rss>" + Array.from({ length: n }, (_, i) => `<item><title>B${i}</title><link>https://b${i}.example/</link></item>`).join("") + "</rss>";
  const slowAborted = [];
  const net = (url, { signal }) => new Promise((resolve) => {
    if (url.includes("so.com")) {
      // Never answers on its own: only the search's cancellation ends it.
      signal.addEventListener("abort", () => { slowAborted.push(url); resolve({ ok: false, status: 0, body: Buffer.alloc(0), sent: 0, received: 0, error: "aborted" }); });
      return;
    }
    const body = url.includes("bing") ? rss(4) : "event: message\ndata: " + JSON.stringify({ result: { content: [{ type: "text",
      text: "Title: E\nURL: https://e.example/\nHighlights:\nhello world" }] } });
    setTimeout(() => resolve({ ok: true, status: 200, contentType: "text/plain", body: Buffer.from(body), sent: 1, received: 2 }), 5);
  });
  const started = Date.now();
  const result = await search("q", { net, upstreamProxy: () => null, first: ["bing", "so360", "exa"], fallback: [], softDeadline: 60, hardDeadline: 2000, limit: 4 });
  assert.ok(Date.now() - started < 1000, "did not wait for the slow source");
  assert.equal(slowAborted.length, 1, "the slow request was cancelled");
  assert.deepEqual(result.rows.map((r) => r.url).slice(0, 2), ["https://b0.example/", "https://e.example/"]);
  const skipped = result.traffic.find((t) => t.site === "www.so.com");
  assert.equal(skipped.slow, true);
  assert.match(formatSearch("q", result), /www\.so\.com .*太慢，已跳过/);
});

test("relevantPassages keeps the paragraphs that match the query and drops menus", async () => {
  const { relevantPassages, queryTerms } = await import("./web-tools.mjs");
  assert.ok(queryTerms("北京今天天气").includes("天气"));
  assert.ok(!queryTerms("北京今天天气").includes("今天"));
  assert.deepEqual(queryTerms("What is the OpenCode license?"), ["opencode", "license"]);
  const page = ["[首页](https://a/) [新闻](https://a/n) [体育](https://a/s) [财经](https://a/f)", "这是一段与问题无关的很长的介绍文字，讲的是网站的历史和团队成员。",
    "北京市气象台发布：今天白天阴转小雪，最高气温零下1摄氏度。", "Copyright © 2026 Example 版权所有"].join("\n");
  const out = relevantPassages(page, "北京今天天气");
  assert.match(out, /北京市气象台发布/);
  assert.doesNotMatch(out, /首页|Copyright/);
  // No paragraph mentions the query: the page's lead is used.
  assert.match(relevantPassages("第一段内容足够长的开头文字。\n第二段内容也足够长的文字。", "量子计算"), /^第一段/);
});

test("web_search reads the top results in parallel and quotes their matching passages", async () => {
  const { searchWithPages } = await import("./web-tools.mjs");
  const rss = "<rss><item><title>Weather</title><link>https://w.example/today</link></item><item><title>Slow</title><link>https://slow.example/</link></item>" +
    "<item><title>Zhihu</title><link>https://www.zhihu.com/question/1</link></item></rss>";
  const fetched = [];
  const net = (url, { signal } = {}) => new Promise((resolve) => {
    if (url.includes("bing")) return resolve({ ok: true, status: 200, contentType: "application/rss+xml", body: Buffer.from(rss), sent: 1, received: 2 });
    fetched.push(url);
    if (url.includes("slow.example")) {
      signal?.addEventListener("abort", () => resolve({ ok: false, status: 0, body: Buffer.alloc(0), sent: 0, received: 0, error: "aborted" }));
      return;
    }
    resolve({ ok: true, status: 200, contentType: "text/html", sent: 3, received: 400,
      body: Buffer.from("<html><title>W</title><body><main><p>菜单</p><p>北京今天白天阴转小雪，最高气温零下1摄氏度，夜间有小雪。</p></main></body></html>") });
  });
  const started = Date.now();
  const result = await searchWithPages("北京天气", { net, upstreamProxy: () => null, resolveHost: async () => [{ address: "93.184.216.34" }],
    first: ["bing"], fallback: [], read: 3, budget: 300 });
  assert.ok(Date.now() - started < 4500);
  assert.ok(!fetched.some((u) => u.includes("zhihu")), "login-walled sites are not read");
  assert.match(result.rows[0].passage, /阴转小雪/);
  assert.equal(result.rows[1].passage, undefined, "a page that did not answer in time is left out");
  const text = formatSearch("北京天气", result);
  assert.match(text, /网页正文摘录：\n   北京今天白天阴转小雪/);
  assert.equal(webSummary("search", text), "找到 3 条：Weather；Slow；Zhihu");
  assert.match(text, /w\.example .*网页读取 · 已读取/);
});

test("web_fetch marks redirects as redirects, not failures", async () => {
  const { formatPage } = await import("./web-tools.mjs");
  let n = 0;
  const net = async () => (n++ === 0 ? { ok: false, status: 301, redirect: "https://ok.example/b", sent: 1, received: 2, body: Buffer.alloc(0) }
    : { ok: true, status: 200, contentType: "text/html", sent: 1, received: 2, body: Buffer.from("<title>B</title><p>" + "正文".repeat(200) + "</p>") });
  const page = await fetchPage("https://ok.example/a", { net, upstreamProxy: () => null, resolveHost: async () => [{ address: "93.184.216.34" }] });
  const text = formatPage(page);
  assert.match(text, /ok\.example .*重定向\n.*ok\.example .*已读取/);
});

test("search puts results that share no word with the query last", async () => {
  const { search } = await import("./web-tools.mjs");
  const net = async () => ({ ok: true, status: 200, sent: 1, received: 2, body: Buffer.from("<rss><item><title>SSMS language pack</title><link>https://x.example/</link></item>" +
    "<item><title>ResearchBoost-Agent README</title><link>https://y.example/</link></item></rss>") });
  const { rows } = await search("researchboost-agent 是什么", { net, upstreamProxy: () => null, first: ["bing"], fallback: [] });
  assert.deepEqual(rows.map((r) => r.url), ["https://y.example/", "https://x.example/"]);
});

test("a flight question between two known cities gets Ctrip's live fares first in the search result", async () => {
  const { flightQuery, parseCtripFlights, searchWithPages } = await import("./web-tools.mjs");
  const now = new Date(2026, 11, 9, 10);
  assert.deepEqual(flightQuery("查一下今天北京飞慕尼黑的机票，经济舱一人", now), { from: "BJS", to: "MUC", day: 1 });
  assert.deepEqual(flightQuery("明天上海到东京的航班", now), { from: "SHA", to: "TYO", day: 2 });
  assert.deepEqual(flightQuery("12月20日 广州 飞 新加坡 机票", now), { from: "CAN", to: "SIN", day: 12 });
  assert.deepEqual(flightQuery("2026年12月9日 北京飞慕尼黑 机票 经济舱 低价", now).day, 1);
  assert.equal(flightQuery("北京天气", now), null);
  assert.equal(flightQuery("北京机票", now), null, "one city is not a route");
  const page = "北京 ⇀ 慕尼黑\n12/09\n星期三\n更多\n日期\n11:15\n大兴\n⇀\n转3次\n19:00\n慕尼黑T1\n¥2571\n经济舱\n" +
    "20:00\n大兴\n中转1小时20分\n⇀\n转扎耶德1次\n06:00\n慕尼黑T1\n¥3334\n经济舱\n";
  assert.deepEqual(parseCtripFlights(page), [
    { depart: "11:15", from: "大兴", arrive: "19:00", to: "慕尼黑T1", stops: "转3次", via: "", price: 2571 },
    { depart: "20:00", from: "大兴", arrive: "06:00", to: "慕尼黑T1", stops: "转扎耶德1次", via: "中转1小时20分", price: 3334 }]);
  const net = async (url) => url.includes("m.ctrip.com")
    ? { ok: true, status: 200, contentType: "text/html", sent: 1, received: 2, body: Buffer.from("<html><title>携程</title><body>" + page.split("\n").map((l) => `<div>${l}</div>`).join("") + "</body></html>") }
    : { ok: true, status: 200, contentType: "application/rss+xml", sent: 1, received: 2, body: Buffer.from("<rss></rss>") };
  const tomorrow = await searchWithPages("明天北京飞慕尼黑机票", { net, upstreamProxy: () => null, resolveHost: async () => [{ address: "101.226.1.1" }], first: ["bing"], fallback: [], read: 0 });
  const next = new Date(); next.setDate(next.getDate() + 1);
  assert.equal(tomorrow.fares.date, `${String(next.getMonth() + 1).padStart(2, "0")}/${String(next.getDate()).padStart(2, "0")}`, "labelled with the day asked for");
  assert.match(tomorrow.fares.url, /BJS-MUC-day-2\.html$/);
  const result = await searchWithPages("今天北京飞慕尼黑机票", { net, upstreamProxy: () => null, resolveHost: async () => [{ address: "101.226.1.1" }], first: ["bing"], fallback: [], read: 0 });
  const text = formatSearch("今天北京飞慕尼黑机票", result);
  assert.match(text, /实时航班报价（携程，\d{2}\/\d{2}，/);
  assert.match(text, /- ¥2571：11:15 大兴 → 19:00 慕尼黑T1，转3次/);
  assert.match(text, /m\.ctrip\.com\/html5\/flight\/BJS-MUC-day-1\.html/);
});
