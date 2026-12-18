// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import test from "node:test";
import {withToolTraffic} from "./tool-traffic.mjs";
import { dailyPaperDate, dailyPaperTurnDate, normalizeWebSearchQuery, publicWebSearchProvider, searchDailyPapers, searchPublicWeb, validWebSearchQuery } from "./public-web-search.mjs";

test("yesterday's Hugging Face papers follow Shanghai midnight and the collection date", async () => {
  const date=dailyPaperDate("搜索昨日 hugging face 论文",new Date("2026-11-28T17:00:00Z"));
  assert.equal(date,"2026-11-28");
  assert.equal(dailyPaperDate("搜索昨日股市"),null);
  const paper={id:"2502.08910",title:"Entry",submittedOnDailyAt:date+"T00:00:00Z",publishedAt:"2026-11-21"};
  const result=await searchDailyPapers(date,{fetchImpl:async url=>{
    assert.equal(new URL(url).searchParams.get("date"),date);
    return Response.json([{paper},{paper:{...paper,submittedOnDailyAt:"2026-11-27"}},{paper:{...paper,id:"../settings"}}]);
  }});
  assert.equal(result.sources.length,1);
  assert.equal(result.sources[0].url,"https://huggingface.co/papers/2502.08910");
});

const source = { title: "Voyager mission", url: "https://science.nasa.gov/mission/voyager/", content: "NASA\tmission\n overview" };

test("paper lookup counts all downloaded response bodies, including empty dated editions", async () => {
  const date = "2026-11-28";
  const rows = JSON.stringify([{paper:{id:"2611.10000",title:"测试论文"}}]);
  const traffic = [];
  await withToolTraffic((up,down) => traffic.push([up,down]), () => searchDailyPapers(date, {
    fetchImpl: async url => new Response(new URL(url).searchParams.get("date") === date ? "[]" : rows,
      {headers:{"content-type":"application/json"}}),
  }));
  assert.deepEqual(traffic, [[0,2],[0,Buffer.byteLength(rows)]]);
});

test("paper weekdays follow Monday-based weeks in Shanghai", () => {
  const sunday = new Date("2026-11-29T08:01:00Z");
  for (const [when, expected] of [["这周四","2026-11-26"],["上星期四","2026-11-19"],["下周四","2026-12-03"],
    ["本周日","2026-11-29"],["this Thursday","2026-11-26"],["last Thursday","2026-11-19"]]) {
    assert.equal(dailyPaperDate(when + " HF daily papers", sunday), expected);
  }
  assert.equal(dailyPaperDate("本周四的 HF 论文", new Date("2026-11-29T16:01:00Z")), "2026-12-03");
});

test("paper corrections and repeated lookups use user requests up to the last topic change", () => {
  const now = new Date("2026-11-29T08:01:00Z");
  const user = content => ({role:"user",content});
  const wrong = {role:"assistant",content:"这周四是 2026-12-03。上周四返回 0 篇。"};
  const history = [user("今天有哪些 Hugging Face Daily Papers?"),wrong,user("我是说这周四的")];
  assert.equal(dailyPaperTurnDate(history,now),"2026-11-26");
  history.push(wrong,user("抱歉，上周四的"),wrong,user("你再查一次"));
  assert.equal(dailyPaperTurnDate(history,now),"2026-11-19");
  assert.equal(dailyPaperTurnDate([...history,wrong,user("查一下这周四的天气"),wrong,user("你再查一次")],now),null);
  assert.equal(dailyPaperTurnDate([user("这周四的会议呢？"),wrong,user("你再查一次")],now),null);
  assert.equal(dailyPaperTurnDate([user("2026-11-26 的 HF papers"),wrong,user("重新查一下")],now),"2026-11-26");
});

test("the day before yesterday uses the dated feed, including singular English paper", () => {
  const now = new Date("2026-11-29T05:29:00Z");
  for (const query of ["前天的 hugging face daily paper", "HF papers from the day before yesterday"]) {
    assert.equal(dailyPaperDate(query, now), "2026-11-27");
  }
});

test("an empty weekend edition links to a separately dated preceding issue", async () => {
  const dates = [];
  const result = await searchDailyPapers("2026-11-29", {fetchImpl: async url => {
    const day = new URL(url).searchParams.get("date");
    dates.push(day);
    return Response.json(day.endsWith("27") ? [{paper:{id:"2611.34051",title:"Friday entry"}}] : []);
  }});
  assert.deepEqual(dates, ["2026-11-29","2026-11-28","2026-11-27"]);
  assert.equal(result.date, "2026-11-29");
  assert.deepEqual(result.sources, []);
  assert.equal(result.previous.date, "2026-11-27");
  assert.equal(result.previous.sources[0].title, "Friday entry");
});

test("malformed nonempty editions are reported as errors rather than empty issues", async () => {
  await assert.rejects(searchDailyPapers("2026-11-27", {fetchImpl:async () => Response.json([{}])}),
    {code:"native_web_search_unavailable"});
});
test("a dated issue retains more than eight papers and flags a full provider page", async () => {
  for (const count of [22, 100]) {
    const result = await searchDailyPapers("2026-11-27", {fetchImpl:async url => {
      const limit = Number(new URL(url).searchParams.get("limit"));
      return Response.json(Array.from({length:Math.min(limit, count)}, (_,i) => ({paper:{id:"2611."+String(34000+i),title:"Entry "+i}})));
    }});
    assert.equal(result.sources.length, count);
    assert.equal(result.mayHaveMore, count === 100);
  }
});
const json = (value, options = {}) => Response.json(value, options);
const cappedBytes = 256 * 1024;
const noResults = { code: "native_web_search_no_results" };
const unavailable = { code: "native_web_search_unavailable" };

test("Chinese web search returns publisher URLs and dated excerpts from organic results", async () => {
  const row=(url,title) => '<li class="res-list" data-result-type="normal"><h3 class="res-title "><a href="https://www.so.com/link?m=123" data-mdurl="'+url+'">'+title+'</a></h3><p class="res-desc">2026年11月 · <span data-result-summary>11月29日举行闭幕式</span></p></li>';
  const page='<h3>相关搜索</h3>'+row("https://news.example.org/schedule?a=1&amp;b=2","数学<em>竞赛</em>日程")+row("https://localhost/a","local")+row("https://news.example.org/schedule?a=1&amp;b=2","duplicate");
  const query="2026 中国数学奥林匹克 决赛日程";
  const result=await searchPublicWeb(query,{provider:"so360",fetchImpl:async (url,opts)=>{
    assert.equal(url.origin,"https://www.so.com");
    assert.deepEqual([...url.searchParams],[["q",query]]);
    assert.equal(opts.credentials,"omit");
    return new Response(page,{headers:{"content-type":"text/html; charset=utf-8"}});
  }});
  assert.equal(result.provider,"360搜索");
  assert.deepEqual(result.sources,[{title:"数学竞赛日程",url:"https://news.example.org/schedule?a=1&b=2",excerpt:"2026年11月 · 11月29日举行闭幕式"}]);
  await assert.rejects(searchPublicWeb(query,{provider:"so360",fetchImpl:async()=>new Response("<title>安全验证</title>",{headers:{"content-type":"text/html"}})}),unavailable);
});

test("Chinese search keeps dated publisher cards and direct encyclopedia definitions, excluding search and answer-page links", async () => {
  const rich = (attributes,summary) => `<li data-result-type="richsum"><h3 class="res-title"><a ${attributes}>物理竞赛</a></h3>
    <div class="res-comm-con"><span class="g-c-gray">2026年2月&nbsp;-&nbsp;</span><span data-result-summary>${summary}</span></div></li>`;
  const page = rich('href="https://www.so.com/link?q=1" data-mdurl="https://news.example.org/contest"', "预赛在<em>9月</em>进行") +
    rich('href="https://baike.so.com/doc/123.html"', "竞赛全称") +
    rich('href="https://ai.so.com/search/generated"', "未核实的机器回答") +
    rich('href="https://www.so.com/link?q=1"', "中间跳转") +
    rich('href="https://www.so.com/link?q=2" data-mdurl="https://localhost/private"', "非公开网址");
  const result = await searchPublicWeb("2026 CPhO 日程", {provider:"so360",fetchImpl:async () =>
    new Response(page,{headers:{"content-type":"text/html"}})});
  assert.deepEqual(result.sources,[
    {title:"物理竞赛",url:"https://news.example.org/contest",excerpt:"2026年2月 - 预赛在9月进行"},
    {title:"物理竞赛",url:"https://baike.so.com/doc/123.html",excerpt:"2026年2月 - 竞赛全称"},
  ]);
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

test("a transient lookup failure recovers within one approved search", async () => {
  for (const failure of [() => { throw new TypeError("network reset"); }, () => new Response(null, { status: 503 })]) {
    let calls = 0;
    const result = await searchPublicWeb("Voyager", { fetchImpl: async () => ++calls === 1 ? failure() : json({ results: [source] }) });
    assert.equal(calls, 2);
    assert.equal(result.sources[0].url, source.url);
  }
  let calls = 0;
  await assert.rejects(searchPublicWeb("no matches", { fetchImpl: async () => { calls++; return json({ results: [] }); } }), noResults);
  assert.equal(calls, 1);
});

test("cancelling during retry backoff prevents the second request", async () => {
  const controller = new AbortController();
  const failed = Promise.withResolvers();
  let calls = 0;
  const result = searchPublicWeb("Voyager", { signal: controller.signal, fetchImpl: async () => {
    calls++;
    failed.resolve();
    return new Response(null, { status: 502 });
  } });
  await failed.promise;
  await new Promise(resolve => setImmediate(resolve));
  const reason = new Error("cancelled during retry");
  controller.abort(reason);
  await assert.rejects(result, reason);
  assert.equal(calls, 1);
});
