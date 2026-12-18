// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import { test } from "node:test";
import {
  beijingDate,
  fetchDailyNews,
  isDailyNewsRequest,
  parseCCTVNewsJSONP,
  parseChinaNewsRSS,
} from "./daily-news.mjs";
import {
  extractSportsQuery,
  extractStockQuery,
  formatEvidenceBanner,
  marketOverviewPeriod,
  searchSports,
  searchStockQuote,
} from "./public-web-search.mjs";

test("isDailyNewsRequest matches general today headlines and ignores topic/stock/sports queries", () => {
  for (const query of [
    "今天有什么新闻？",
    "今日要闻",
    "帮我看看今天的新闻",
    "查一下今日国际新闻",
    "今天发生什么大事",
    "today's news",
    "What are today's headlines?",
  ]) {
    assert.equal(isDailyNewsRequest(query), true, query);
  }
  for (const query of [
    "搜一下英伟达最近的新闻",
    "今天股市行情怎么样",
    "NBA今天比分",
    "今天上海天气",
    "打开 https://news.cctv.com",
  ]) {
    assert.equal(isDailyNewsRequest(query), false, query);
  }
});

test("daily news parsers filter strictly to Beijing Time today and interleave sources", async () => {
  const now = new Date("2026-11-28T02:00:00Z"); // 2026-11-28 10:00 Asia/Shanghai
  assert.equal(beijingDate(now), "2026-11-28");

  const rssXML = `<?xml version="1.0" encoding="utf-8"?><rss version="2.0"><channel>
    <item>
      <title><![CDATA[今日国内要闻标题]]></title>
      <link>http://www.chinanews.com.cn/gn/2026/11-28/1001.shtml</link>
      <pubDate>Sat, 28 Nov 2026 08:30:00 +0800</pubDate>
      <description><![CDATA[这是今日要闻摘要。]]></description>
    </item>
    <item>
      <title>昨日旧闻应当被过滤</title>
      <link>https://www.chinanews.com.cn/gn/2026/11-27/0999.shtml</link>
      <pubDate>Fri, 27 Nov 2026 22:15:00 +0800</pubDate>
      <description>旧闻</description>
    </item>
  </channel></rss>`;

  const cctvJSONP = `world(${JSON.stringify({
    data: {
      list: [
        {
          title: "央视国际今日报道",
          url: "http://news.cctv.com/2026/11/28/ARTI001.shtml",
          focus_date: "2026-11-28 09:10:00",
          brief: "国际新闻摘要。",
        },
        {
          title: "央视昨日旧闻",
          url: "https://news.cctv.com/2026/11/27/ARTI000.shtml",
          focus_date: "2026-11-27 23:55:00",
          brief: "旧闻。",
        },
      ],
    },
  })})`;

  assert.equal(parseChinaNewsRSS(rssXML, "2026-11-28").length, 1);
  assert.equal(parseCCTVNewsJSONP(cctvJSONP, "2026-11-28").length, 1);

  const result = await fetchDailyNews({
    now,
    fetchText: async (url) => (url.includes("chinanews") ? rssXML : cctvJSONP),
  });
  assert.equal(result.kind, "daily_news");
  assert.equal(result.date, "2026-11-28");
  assert.equal(result.sources.length, 2);
  assert.equal(result.sources[0].url, "https://www.chinanews.com.cn/gn/2026/11-28/1001.shtml");
  assert.equal(result.sources[1].url, "https://news.cctv.com/2026/11/28/ARTI001.shtml");
  const banner = formatEvidenceBanner(result);
  assert.match(banner, /已获取今日要闻来源/);
  assert.match(banner, /2026-11-28/);
  assert.match(banner, /今日国内要闻标题/);
  assert.match(banner, /央视国际今日报道/);
});

test("daily news reports emptyReason honestly when no Beijing-today items exist", async () => {
  const now = new Date("2026-11-28T02:00:00Z");
  const result = await fetchDailyNews({
    now,
    fetchText: async () => "<rss><channel></channel></rss>",
    searchBaidu: async () => ({ provider: "百度搜索 API", sources: [{ title: "旧新闻", url: "https://example.org/old", excerpt: "[2026-11-27] 昨天的报道" }] }),
  });
  assert.equal(result.sources.length, 0);
  assert.equal(result.emptyReason, "no_verified_today_news");
});

test("stock quote extractor and fast API resolver return structured quote without browser", async () => {
  assert.equal(extractStockQuery("帮我查一下英伟达股价")?.subject, "英伟达");
  assert.equal(extractStockQuery("贵州茅台今天股价多少")?.subject, "贵州茅台");
  assert.equal(extractStockQuery("NVDA stock price")?.subject, "NVDA");
  assert.equal(extractStockQuery("今天股市情况"), null);
  assert.equal(marketOverviewPeriod("今天股市行情"), "latest");
  assert.equal(marketOverviewPeriod("最近股市行情如何"), "recent");
  assert.equal(marketOverviewPeriod("近期股市表现怎么样"), "recent");

  const evidence = await searchStockQuote("英伟达股价", {
    fetchJSON: async (url) => {
      if (/push2\.eastmoney\.com/.test(url)) {
        return {
          data: {
            f43: 13825,
            f44: 14010,
            f45: 13650,
            f46: 13700,
            f57: "NVDA",
            f58: "英伟达",
            f59: 2,
            f60: 13500,
            f169: 325,
            f170: 241,
          },
        };
      }
      throw new Error("yahoo disabled in eastmoney test");
    },
    searchBaidu: async () => ({
      provider: "百度搜索 API",
      sources: [{ title: "英伟达盘中走强", url: "https://finance.example.org/nvda", excerpt: "[2026-11-28] 芯片需求强劲。" }],
    }),
  });
  assert.equal(evidence.kind, "stock");
  assert.match(evidence.sources[0].excerpt, /138\.25 USD/);
  assert.match(evidence.sources[0].excerpt, /\+2\.41%/);
  assert.equal(evidence.sources.length, 2);
});

test("Yahoo Finance quote fallback uses prior trading day close instead of 5d chartPreviousClose", async () => {
  const evidence = await searchStockQuote("英伟达今天股价多少", {
    fetchJSON: async (url) => {
      if (/query1\.finance\.yahoo\.com/.test(url)) {
        return {
          chart: {
            result: [
              {
                meta: {
                  currency: "USD",
                  regularMarketPrice: 150.49,
                  chartPreviousClose: 145.98,
                  regularMarketDayHigh: 151.1,
                  regularMarketDayLow: 148.9,
                  regularMarketTime: 1795813200,
                  exchangeTimezoneName: "America/New_York",
                },
                indicators: {
                  quote: [{ close: [145.98, 147.2, 148.5, 149.3, 150.49] }],
                },
              },
            ],
          },
        };
      }
      throw new Error("eastmoney timeout");
    },
    searchBaidu: async () => null,
  });
  assert.equal(evidence.provider, "Yahoo Finance");
  assert.match(evidence.sources[0].excerpt, /150\.49 USD/);
  assert.match(evidence.sources[0].excerpt, /\+0\.80%/);
  assert.match(evidence.sources[0].excerpt, /昨收 149\.30/);
});

test("sports extractor and ESPN scoreboard resolver return structured scores quickly", async () => {
  const parsed = extractSportsQuery("湖人今天NBA比赛比分", new Date("2026-11-28T09:00:00+08:00"));
  assert.equal(parsed?.league?.key, "nba");
  assert.deepEqual(parsed?.team, ["湖人", "lakers"]);

  const evidence = await searchSports(parsed, {
    fetchJSON: async (url) => {
      assert.match(url, /site\.api\.espn\.com\/apis\/site\/v2\/sports\/basketball\/nba\/scoreboard/);
      return {
        events: [
          {
            name: "Los Angeles Lakers at Golden State Warriors",
            date: "2026-11-28T03:00Z",
            links: [{ href: "https://www.espn.com/nba/game/_/gameId/401" }],
            competitions: [
              {
                status: { type: { state: "post", shortDetail: "Final" } },
                competitors: [
                  { homeAway: "home", score: "108", team: { displayName: "Golden State Warriors" } },
                  { homeAway: "away", score: "112", team: { displayName: "Los Angeles Lakers" } },
                ],
              },
            ],
          },
        ],
      };
    },
    searchBaidu: async () => null,
  });
  assert.equal(evidence.kind, "sports");
  assert.equal(evidence.provider, "ESPN");
  assert.match(evidence.sources[0].title, /Los Angeles Lakers 112 - 108 Golden State Warriors/);
});

test("historical scores query uses Beijing date boundaries and excludes fixtures and adjacent dates", async () => {
  const request = extractSportsQuery("NBA 前天的比赛比分呢", new Date("2026-11-29T03:00:00+08:00"));
  assert.equal(request.date, "2026-11-27");
  const game = (date, state, score) => ({ date, competitions: [{
    status: { type: { state, completed: state === "post" } },
    competitors: [{ homeAway: "home", score, team: { displayName: "Team A" } },
      { homeAway: "away", score: "89", team: { displayName: "Team B" } }],
  }] });
  const dates = [];
  const options = {
    fetchJSON: async url => {
      const date = new URL(url).searchParams.get("dates");
      dates.push(date);
      return { events: date === "20261126"
        ? [game("2026-11-26T15:00:00Z", "post", "100"), game("2026-11-27T03:00:00Z", "pre", "0")]
        : [game("2026-11-27T17:00:00Z", "post", "105"), game("2026-11-27T06:00:00Z", "post", "104")] };
    },
    searchBaidu: async () => assert.fail("a matching completed source already answers the date"),
  };
  const evidence = await searchSports(request, options);
  assert.deepEqual(dates.sort(), ["20261126", "20261127"]);
  assert.equal(evidence.completedOnly, true);
  assert.equal(evidence.sources.length, 1);
  assert.match(evidence.sources[0].title, /Team B 89 - 104 Team A/);
  const noGames = await searchSports(request, { ...options, fetchJSON: async () => ({ events: [] }) });
  assert.equal(noGames.noGames, true);
  assert.equal(noGames.sources.length, 2);
  const query = await searchSports(request, { fetchJSON: async () => { throw new Error("unavailable"); },
    searchBaidu: async text => ({ provider: "fixture", sources: [{ title: text, url: "https://example.org/game" }] }) });
  assert.match(query.sources[0].title, /NBA 2026-11-27 北京时间 已完赛 最终比分/);
});
