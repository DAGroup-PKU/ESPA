// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import test from "node:test";
import {
  datedNewsSources, newsPublicationDays, normalizeWebSearchQuery, publicWebSearchProvider, searchPublicWeb, validWebSearchQuery,
  huggingFaceDailyPapersRequest, searchHuggingFaceDailyPapers,
} from "./public-web-search.mjs";

const source = { title: "Voyager mission", url: "https://science.nasa.gov/mission/voyager/", content: "NASA\tmission\n overview" };
const json = (value, options = {}) => Response.json(value, options);
const cappedBytes = 256 * 1024;
const noResults = { code: "native_web_search_no_results" };
const unavailable = { code: "native_web_search_unavailable" };

test("news date windows use Beijing time and dated AI news excludes stale and unrelated rows", () => {
  const now = new Date("2026-11-28T23:10:00Z");
  assert.deepEqual(newsPublicationDays("今天的 AI 热点新闻", now), ["2026-11-29"]);
  assert.deepEqual(newsPublicationDays("AI 热点新闻", now), ["2026-11-29", "2026-11-28"]);
  assert.deepEqual(newsPublicationDays("yesterday's AI news", now), ["2026-11-28"]);
  assert.deepEqual(newsPublicationDays("2026-11-27 AI 新闻", now), ["2026-11-27"]);
  assert.equal(newsPublicationDays("人工智能新闻报道史", now), null);
  const sources = [
    { title: "AI 今日热点小时报", publishedDay: "2026-11-27" },
    { title: "AI 新闻", excerpt: "[2026-11-29]" },
    { title: "足球资讯", publishedDay: "2026-11-29" },
    { title: "人工智能新闻", publishedDay: "2026-11-29" },
  ];
  assert.deepEqual(datedNewsSources({ sources }, "AI 热点新闻", "2026-11-29"), [sources[3]]);
});

test("Hugging Face paper evidence is dated, ranked by votes, and links to official paper IDs", async () => {
  const now = new Date("2026-11-28T16:01:00Z");
  assert.deepEqual(huggingFaceDailyPapersRequest("总结一下今天hugging face的热门daily paper", now),
    { date: "2026-11-29", fallbackToCurrent: true });
  assert.deepEqual(huggingFaceDailyPapersRequest("只看今天 Hugging Face 的 Daily Papers", now),
    { date: "2026-11-29", fallbackToCurrent: false });
  assert.deepEqual(huggingFaceDailyPapersRequest("HuggingFace 昨日热门论文", now),
    { date: "2026-11-28", fallbackToCurrent: false });
  assert.deepEqual(huggingFaceDailyPapersRequest("Hugging Face 11 月 28 日的 Daily Papers", now),
    { date: "2026-11-28", fallbackToCurrent: false });
  assert.equal(huggingFaceDailyPapersRequest("Hugging Face 本周热门论文", now), null);
  assert.equal(huggingFaceDailyPapersRequest("整理 Hugging Face 2026-02-30 每日论文", now), null);
  const result = await searchHuggingFaceDailyPapers("2026-11-27", { async fetchJSON(url) {
    assert.equal(url, "https://huggingface.co/api/daily_papers?date=2026-11-27");
    return [
      { paper: { id: "2611.34051", upvotes: 5 }, title: "First" },
      { paper: { id: "2611.34232", upvotes: 42 }, title: "Second", summary: "Research finding" },
      { paper: { id: "https://other.example/", upvotes: 99 }, title: "Invalid paper ID" },
    ];
  } });
  assert.deepEqual(result.sources.map(source => source.url),
    ["https://huggingface.co/papers/2611.34232", "https://huggingface.co/papers/2611.34051"]);
  assert.equal(result.sources[0].excerpt, "42 票 · Research finding");
  await assert.rejects(searchHuggingFaceDailyPapers("2026-11-27", { fetchJSON: async () => ({ error: "unavailable" }) }),
    /invalid_daily_papers/u);
});

test("empty today follows the official Daily Papers homepage date without relabeling older papers", async () => {
  const requests = [];
  const options = {
    async fetchJSON(url) {
      requests.push(url);
      return url.endsWith("2026-11-27") ? [{ paper: { id: "2611.34051", upvotes: 5 }, title: "Fixture" }] : [];
    },
    async fetchHomepageRedirect() { return "https://huggingface.co/papers/date/2026-11-27"; },
  };
  const today = "2026-11-29";
  const current = await searchHuggingFaceDailyPapers(today, { ...options, fallbackToCurrent: true });
  assert.equal(current.date, "2026-11-27");
  assert.equal(current.currentListing, true);
  assert.equal(current.sources[0].url, "https://huggingface.co/papers/2611.34051");
  assert.deepEqual(requests, ["https://huggingface.co/api/daily_papers?date=2026-11-29",
    "https://huggingface.co/api/daily_papers?date=2026-11-27"]);
  const exact = await searchHuggingFaceDailyPapers(today, {
    ...options, fetchHomepageRedirect: () => assert.fail("Exact date must not follow the homepage"),
  });
  assert.equal(exact.date, today);
  assert.deepEqual(exact.sources, []);
  const invalid = await searchHuggingFaceDailyPapers(today, {
    ...options, fallbackToCurrent: true,
    fetchHomepageRedirect: async () => "https://other.example/papers/date/2026-11-27",
  });
  assert.equal(invalid.currentListingUnavailable, true);
  assert.equal(requests.at(-1), "https://huggingface.co/api/daily_papers");
  assert.equal(requests.length, 5);
});

test("the Daily Papers feed finds the newest available date if the homepage cannot supply a dated list", async () => {
  const row = (id, submittedOnDailyAt, upvotes) => ({
    title: "Paper " + id,
    paper: { id, upvotes, submittedOnDailyAt, publishedAt: "2026-11-01T00:00:00Z" },
  });
  const result = await searchHuggingFaceDailyPapers("2026-11-29", {
    fallbackToCurrent: true,
    fetchHomepageRedirect: async () => "",
    fetchJSON: async url => url.includes("?date=") ? [] : [
      row("2611.34051", "2026-11-26T00:00:00Z", 90),
      row("2611.34232", "2026-11-27T00:00:00Z", 10),
      row("2611.34813", "2026-11-27T00:00:00Z", 25),
      row("2611.35001", "2026-11-30T00:00:00Z", 200),
    ],
  });
  assert.equal(result.recentListing, true);
  assert.equal(result.date, "2026-11-27");
  assert.deepEqual(result.sources.map(source => source.upvotes), [25, 10]);
});

test("public search sends only the exact escaped query to the documented host", async () => {
  const query = "杭州 + NASA & Voyager #2026?x=y";
  let requests = 0;
  const result = await searchPublicWeb(`  ${query}  `, { async fetchImpl(url, options) {
    requests++;
    assert.equal(url.origin, "https://api.mwmbl.org");
    assert.equal(url.pathname, "/api/v2/search/");
    assert.deepEqual([...url.searchParams], [["q", query]]);
    assert.match(url.search, /%2B.*%26.*%232026%3Fx%3Dy/);
    assert.equal(options.method, "GET");
    assert.equal(options.redirect, "error");
    assert.equal(options.credentials, "omit");
    assert.deepEqual(options.headers, { Accept: "application/json" });
    assert.ok(options.signal instanceof AbortSignal);
    return json({ query, results: [source] });
  } });
  assert.equal(requests, 1);
  assert.deepEqual(publicWebSearchProvider, { id: "mwmbl", name: "Mwmbl", host: "api.mwmbl.org" });
  assert.deepEqual(result, { provider: "Mwmbl", sources: [{ title: source.title, url: source.url, excerpt: "NASA mission overview" }] });
});

test("ranked sources retain only the first five distinct public HTTPS results and bound text", async () => {
  const blocked = ["http://example.org/", "https://user:password@example.org/", "https://example.org:8443/",
    "https://192.168.1.1/", "https://[::1]/", "https://localhost/", "https://service.internal/",
    "https://printer.lan/", "https://printer.home.arpa/", "https://machine.team.ts.net/", "https://example.org/\u202Ehidden",
    "https:\\example.org/", "javascript:alert(1)"];
  const ranked = [...blocked.map((url) => ({ ...source, url })), null, { ...source, title: "\n\u200E" },
    { ...source, title: " Voyager\u202E mission ", content: "核".repeat(130) }, source,
    ...Array.from({ length: 7 }, (_, index) => ({ ...source, url: `https://example.org/${index}`, title: `Result ${index}` }))];
  const result = await searchPublicWeb("Voyager", { fetchImpl: async () => json({ results: ranked }) });
  assert.deepEqual(result.sources.map(({ url }) => url), [source.url, ...Array.from({ length: 4 }, (_, i) => `https://example.org/${i}`)]);
  assert.equal(result.sources[0].title, "Voyager mission");
  assert.equal(result.sources[0].excerpt, "核".repeat(80));
});

test("invalid queries are rejected by validation and search before egress", async () => {
  assert.equal(normalizeWebSearchQuery("  Voyager  "), "Voyager");
  assert.equal(validWebSearchQuery("  Voyager  "), true);
  for (const value of [null, "", " \t ", "a\nb", "a\u202Eb", "\ud800NASA", "月".repeat(1024)]) {
    assert.equal(validWebSearchQuery(value), false);
    await assert.rejects(searchPublicWeb(value, { fetchImpl: () => assert.fail("requests with invalid inputs cannot leave the Mac") }),
      { code: "native_web_search_invalid_query" });
  }
});

test("the response must be complete JSON within 256 KiB regardless of declared length", async () => {
  const headers = { "Content-Type": "application/json" };
  const document = JSON.stringify({ results: [source] });
  const exact = document.padEnd(cappedBytes, " ");
  assert.equal((await searchPublicWeb("Voyager", { fetchImpl: async () => new Response(exact, { headers }) })).sources.length, 1);

  let cancelled = false;
  const streaming = new ReadableStream({
    start(controller) {
      controller.enqueue(Buffer.from(exact));
      controller.enqueue(Buffer.from(" "));
    },
    cancel() { cancelled = true; },
  });
  await assert.rejects(searchPublicWeb("Voyager", { fetchImpl: async () => new Response(streaming, { headers }) }), unavailable);
  assert.equal(cancelled, true);
  await assert.rejects(searchPublicWeb("Voyager", { fetchImpl: async () => new Response(document, {
    headers: { ...headers, "Content-Length": String(cappedBytes + 1) },
  }) }), unavailable);
  await assert.rejects(searchPublicWeb("Voyager", { fetchImpl: async () => new Response(document.slice(0, -1), { headers }) }), unavailable);
});

test("provider failures, rate limits and unusable results have explicit outcomes", async () => {
  for (const response of [json({ results: [] }), json({ results: [{ ...source, url: "https://localhost/" }] })]) {
    await assert.rejects(searchPublicWeb("Voyager", { fetchImpl: async () => response }), noResults);
  }
  for (const response of [json({ somethingElse: [] }), json({ results: [source] }, { status: 206 }), new Response("<html>Challenge</html>"),
    new Response(null, { status: 302, headers: { location: "https://unrelated.example.org/" } }), new Response(null, { status: 503 })]) {
    await assert.rejects(searchPublicWeb("Voyager", { fetchImpl: async () => response }), unavailable);
  }
  await assert.rejects(searchPublicWeb("Voyager", { fetchImpl: async () => new Response(null, { status: 429 }) }),
    { code: "native_web_search_rate_limited" });
  await assert.rejects(searchPublicWeb("Voyager", { fetchImpl: async () => { throw new Error("provider exception"); } }), unavailable);
});

test("caller cancellation is preserved without another provider request", async () => {
  const abort = new AbortController();
  const reason = new Error("Caller stopped this search");
  let calls = 0;
  const result = searchPublicWeb("Voyager", { signal: abort.signal, fetchImpl: (_url, { signal }) => {
    calls++;
    return new Promise((_, reject) => signal.addEventListener("abort", () => reject(signal.reason), { once: true }));
  } });
  abort.abort(reason);
  await assert.rejects(result, reason);
  assert.equal(calls, 1);
});
