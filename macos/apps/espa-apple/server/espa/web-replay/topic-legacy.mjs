// SPDX-License-Identifier: MIT
import { fetchDailyNews, isDailyNewsRequest } from "../../shared/daily-news.mjs";
import {
  extractSportsQuery, extractStockQuery, huggingFaceDailyPapersRequest, marketOverviewPeriod,
  searchHuggingFaceDailyPapers, searchMarkets, searchSports, searchStockQuote,
} from "../../shared/public-web-search.mjs";

// Only the older host has a Daily Papers shortcut. The other selectors follow browser_search order.
function select(query, now) {
  const papers = huggingFaceDailyPapersRequest(query, now);
  if (papers) return { lane: "papers", run: options => searchHuggingFaceDailyPapers(papers.date,
    { ...options, fallbackToCurrent: papers.fallbackToCurrent }) };
  const period = marketOverviewPeriod(query);
  if (period) return { lane: "index", run: options => searchMarkets({ ...options, preferLatest: period !== "yesterday" }) };
  if (isDailyNewsRequest(query)) return { lane: "news", run: fetchDailyNews };
  const stock = extractStockQuery(query);
  if (stock) return { lane: "stock", run: options => searchStockQuote(stock, options) };
  const sports = extractSportsQuery(query, now);
  if (sports) return { lane: "scores", run: options => searchSports(sports, options) };
}

export async function legacyTopic({ lane, query, clock, routes }, { allowed = true } = {}) {
  const requests = [];
  const report = (status, evidence = null, error = null) => ({ status, evidence, error, requests });
  // The caller blocks dispatch. This does not establish that old providers enforce an ACL.
  if (allowed !== true) return report("blocked");
  const now = new Date(clock);
  const selected = select(query, now);
  if (!selected || selected.lane !== lane) return report("unmatched");

  const byURL = new Map(routes.map(route => [route.url, route]));
  if (byURL.size !== routes.length) throw Error("Duplicate legacy fixture URL");
  const read = (url, redirect = false) => {
    const route = byURL.get(url);
    const status = route?.status ?? 503;
    requests.push({ url, status });
    if (status < 200 || status >= (redirect ? 400 : 300)) throw Error("fixture_http_error");
    return route.body;
  };

  try {
    const evidence = await selected.run({
      now, signal: new AbortController().signal,
      fetchText: async url => read(url),
      fetchJSON: async url => JSON.parse(read(url)),
      fetchHomepageRedirect: async () => read("https://huggingface.co/papers", true),
      searchBaidu: async () => {
        requests.push({ url: "baidu:disabled", status: 503 });
        throw Error("fixture_http_error");
      },
    });
    return report("returned", evidence);
  } catch (err) {
    if (err instanceof SyntaxError) return report("error", null, "invalid_json");
    if (/^(?:native_web_search_\w+|fixture_http_error|(?:empty|invalid)_daily_papers(?:_homepage)?)$/.test(err.message)) {
      return report("error", null, err.message);
    }
    throw err;
  }
}
