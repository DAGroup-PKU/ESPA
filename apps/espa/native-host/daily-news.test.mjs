// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import test from "node:test";
import { isDailyNewsRequest, isWeChatNewsRequest, readDailyNews } from "./daily-news.mjs";

test("only a current general news request selects the daily feeds", () => {
  for (const prompt of ["用中文总结一下今日 breaking news", "今日有哪些 breaking news", "今日Breaking news", "今天的新闻头条有哪些？",
    "请简要总结今日要闻", "查一下最近的 breaking news", "查找一下今日 breaking news", "帮我搜一搜今天的头条",
    "搜索一下最新要闻", "Please summarize today's breaking news in Chinese.", "What are the latest headlines?"]) {
    assert.equal(isDailyNewsRequest(prompt), true, prompt);
  }
  for (const prompt of ["帮我用百度搜索今天的新闻", "今日 AI 芯片新闻", "yesterday's breaking news",
    "查 2025-01-01 的今日要闻", "把 breaking news 翻译成中文", "Why is breaking news stressful?",
    "苹果公司今天发布了什么新闻？", "今日股市行情", null, []]) {
    assert.equal(isDailyNewsRequest(prompt), false, String(prompt));
  }
});

test("a WeChat delivery clause leaves the original news topic and publisher constraints intact", () => {
  for (const prompt of ["查一下最近的 breaking news，发送给我微信的“文件传输助手”",
    "查找一下今日 breaking news，并发送到我微信好友 Studio",
    "整理今日头条并通过微信发给小李", "Check the latest headlines and send them to File Transfer on WeChat."]) {
    assert.equal(isWeChatNewsRequest(prompt),true,prompt);
  }
  for (const prompt of ["请用百度查今日要闻，发送到微信", "今日 AI 芯片新闻，发送给我微信的文件传输助手",
    "查找一下今日 AI 芯片新闻，并发送到我微信好友 Studio",
    "把昨天的 breaking news 发送到微信", "查一下最近的 breaking news，不要发送到微信", "什么是微信新闻？"]) {
    assert.equal(isWeChatNewsRequest(prompt),false,prompt);
  }
});

const now = new Date("2026-11-26T16:30:00Z");
const day = "Fri, 27 Nov 2026 00:10:00 +0800";
const cnLink = "https://www.chinanews.com.cn/gn/2026/11-27/12345.shtml";
const tvLink = "https://news.cctv.com/2026/11/27/ARTIab123.shtml";
const item = (title, date = day, url = cnLink) => `<item><title>${title}</title><link>${url}</link><description><![CDATA[Article <b>summary</b>]]></description><pubDate>${date}</pubDate></item>`;
const rss = (...items) => new Response("<rss><channel>" + items.join("") + "</channel></rss>", { headers: { "content-type": "text/xml" } });
const tv = (rows) => new Response("world(" + JSON.stringify({ data: { list: rows } }) + ");", { headers: { "content-type": "text/javascript" } });

test("a Shanghai-day roundup cites individual reports, with dates, removing duplicates, older items and future items", async () => {
  const visited = [];
  const data = await readDailyNews({ now, fetchImpl: async (url, options) => {
    visited.push(url.href);
    assert.equal(options.credentials, "omit");
    assert.equal(url.search, "");
    if (url.hostname === "www.chinanews.com.cn") return rss(item("Headline &amp; details"), item("duplicate"),
      item("old", "Thu, 26 Nov 2026 23:59:59 +0800"), item("future", "Fri, 27 Nov 2026 00:31:00 +0800"),
      item("channel page", day, "https://www.chinanews.com.cn/rss/"), item("unrelated", day, "https://example.org/article.shtml"));
    return tv([{ title: "World headline", url: tvLink, brief: "World summary", focus_date: "2026-11-27 00:12:00" },
      { title: "Bad timestamp", url: tvLink, brief: "text", focus_date: "yesterday" }]);
  } });
  assert.equal(visited.length, 2);
  assert.deepEqual(data.sources.map(x=>x.url), [cnLink,tvLink]);
  assert.equal(data.sources[0].title, "Headline & details");
  assert.match(data.sources[0].excerpt, /中国新闻网.*2026-11-27 00:10.*Article summary/);
  assert.match(data.sources[1].excerpt, /央视新闻.*00:12/);
});

test("one broken feed does not hide current news from the other, or turn old news into headlines", async () => {
  const fetchImpl = async url => url.hostname === "news.cctv.com" ? new Response("<html>offline</html>") : rss(item("Available"));
  assert.equal((await readDailyNews({ now, fetchImpl })).sources.length, 1);
  await assert.rejects(readDailyNews({ now, fetchImpl: async url => url.hostname === "news.cctv.com" ? tv([]) : rss(item("Old", "Thu, 26 Nov 2026 23:59:59 +0800")) }),
    { code: "native_news_no_current_articles" });
  await assert.rejects(readDailyNews({ now, fetchImpl: async () => new Response("<html/>", { headers: { "content-type": "text/xml" } }) }),
    { code: "native_web_search_unavailable" });
  const signal = AbortSignal.abort(new Error("user stopped"));
  await assert.rejects(readDailyNews({ now, signal, fetchImpl: () => assert.fail("cancelled") }), /user stopped/);
});
