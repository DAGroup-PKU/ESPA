// SPDX-License-Identifier: MIT
import { beijingDate, fetchDailyNews, isDailyNewsRequest } from "../../server/shared/daily-news.mjs";
import { baiduWorkspaceSources, chineseWorkspaceSources, datedLookups, extractSportsQuery, extractStockQuery,
  isMarketOverview, isYesterdayMarketOverview, matchKnownInstrument, mwmblKeywords, searchMarkets,
  searchSports, searchStockQuote, searchWorkspaceWeb, wikipediaFallback, yesterdayMarketDate } from "../../server/shared/public-web-search.mjs";
import { providers } from "./web/providers.mjs";
import { searchInput } from "./web/contracts.mjs";
import { keylessSearch, legacySearch } from "./web/search.mjs";
import { multiSourceSearch } from "./web/search-policy.mjs";
import { resolveTimeWindow } from "./web/time-window.mjs";
import { searchTransport } from "./web/transport.mjs";

const yahoo = "query1.finance.yahoo.com", baidu = providers.baidu.site;
const unavailable = code => Object.assign(Error(code), { code });
const dates = { "000001.SS": "Asia/Shanghai", "^HSI": "Asia/Hong_Kong", "^GSPC": "America/New_York" };
const decoded = body => typeof body === "string" ? body : new TextDecoder("utf-8", { fatal: true }).decode(body);

function matchesNewsArticle(item, feed) {
  const url = new URL(item.url);
  if (url.origin !== new URL(feed.url).origin || url.search || url.hash) return false;
  const day = item.publishedAt.slice(0, 10);
  if (url.hostname === "www.chinanews.com.cn") {
    const path = /^\/[a-z]+\/(\d{4})\/(\d\d-\d\d)\/\d+\.shtml$/.exec(url.pathname);
    return !!path && path[1] + "-" + path[2] === day;
  }
  const path = /^\/(\d{4}\/\d\d\/\d\d)\/ARTI[a-zA-Z0-9]+\.shtml$/.exec(url.pathname);
  return url.hostname === "news.cctv.com" && path?.[1].replaceAll("/", "-") === day;
}

function checkGame(event, pathname, now) {
  const time = Date.parse(event.date);
  const match = event.competitions?.[0];
  const status = match?.status?.type;
  if (!Number.isFinite(time) || !/T.+(?:Z|[+-]\d\d:\d\d)$/.test(event.date) ||
      !["pre", "in", "post"].includes(status?.state) || (status.state !== "pre" && time > +now) ||
      (status.state === "post" ? status.completed !== true : status.completed === true)) throw unavailable("invalid_game_status");
  const sides = match.competitors ?? [];
  const names = sides.map(side => (side.team?.displayName || side.team?.shortDisplayName || "").trim().toLowerCase());
  if (sides.length !== 2 || !names.every(Boolean) || names[0] === names[1] ||
      !["home", "away"].every(role => sides.some(side => side.homeAway === role)) ||
      (status.state !== "pre" && !sides.every(side => /^\d+$/.test(side.score)))) throw unavailable("invalid_game_teams");
  const parts = pathname.split("/");
  const gamePath = parts.at(-3) === "soccer" ? "/soccer/match" : "/" + parts.at(-2) + "/game";
  const valid = event.links?.filter(link => {
    const url = URL.parse(link.href);
    return /^\d+$/.test(event.id) && url?.origin === "https://www.espn.com" && !url.username && !url.password &&
      url.pathname === gamePath + "/_/gameId/" + event.id && !url.search && !url.hash;
  });
  if (!valid?.length) throw unavailable("invalid_game_link");
  event.links = valid;
}

function checkFeed(url, data, lane, now) {
  const { hostname, searchParams, pathname } = new URL(url);
  if (hostname === "push2his.eastmoney.com" && data.data?.code !== searchParams.get("secid").split(".")[1])
    throw unavailable("invalid_instrument");
  if (hostname === "push2.eastmoney.com" && data.data?.f57 !== searchParams.get("secid").split(".")[1])
    throw unavailable("invalid_instrument");
  if (lane === "index" && hostname === yahoo) {
    const symbol = decodeURIComponent(pathname.split("/").at(-1));
    const result = data.chart?.result?.[0];
    if (result?.meta?.symbol !== symbol || result.meta.exchangeTimezoneName !== dates[symbol] ||
        !result.timestamp.every(t => Number.isSafeInteger(t) && t > 0 && t * 1000 <= +now)) throw unavailable("invalid_market");
  }
  if (lane === "sports" && hostname === "site.api.espn.com") {
    for (const event of data.events ?? []) checkGame(event, pathname, now);
  }
  return data;
}

function publicSearchPlan(rawQuery, dated, now, { net, resolveSearchHost, budget }, retryAfter, publication, grant) {
  const query = searchInput({ query: rawQuery }, +now, true)?.terms[0];
  if (!query) return { review: {}, configured: false };
  const timezone = "Asia/Shanghai";
  const review = { "搜索词": query };
  let publicationWindow = publication;
  if (publication) {
    const { published_from, published_before } = publication;
    review["发布时间（UTC）"] = "从 " + published_from + " 到 " + published_before + " 之前";
    if (published_from >= published_before) return { review, configured: false };
  } else if (dated) {
    const days = dated.map(({ day }) => day).sort();
    const asOf = now.toISOString();
    const window = day => resolveTimeWindow({ timezone, day, asOf });
    const { from } = window(days[0]);
    const { before } = window(days.at(-1));
    review["发布日期（北京时间）"] = days.join("、");
    if (from >= asOf) return { review, configured: false };
    publicationWindow = { published_from: from, published_before: before < asOf ? before : asOf };
  }
  const policy = grant.multiSource ? multiSourceSearch : keylessSearch;
  const parallelSearch = grant.multiSource === true && grant.parallel === true;
  const fallback = policy.fallback.filter(id => !publicationWindow || id !== "firecrawl");
  const sites = [...policy.first, ...fallback].map(id => providers[id].site);
  review["可能发送到"] = sites.join("、");
  review["顺序"] = parallelSearch ? "同时查询必应中国和 360 搜索，结果不足时按顺序补查其余服务" :
    grant.multiSource ? "按列出的顺序逐个查询，结果足够时停止" : "按列出的顺序逐个尝试，取得合格来源即停止";
  async function execute({ signal, allows, observe }) {
    const { rows, execution } = await legacySearch({ query, max_results: 6 }, {
      ...policy, parallelSearch, fallback, publicationWindow, todayNews: publication?.todayNews ?? (dated?.[0].day === beijingDate(now)),
      net, resolveSearchHost, retryAfter, signal, context: {
        timezone, budget, observeTransfer(row) { observe(row.site); },
        allows: ({ destination }) => !signal.aborted && allows() && (!destination || sites.includes(destination)),
      },
    });
    signal.throwIfAborted();
    if (!rows.length) {
      if (execution.reasons.includes("rate_limited")) throw unavailable("native_web_search_rate_limited");
      const empty = execution.matches === "empty" && execution.coverage === "complete";
      throw unavailable(empty ? "native_web_search_no_results" : "native_web_search_unavailable");
    }
    return { provider: [...new Set(rows.map(row => row.provider))].join("、"), sources: rows };
  }
  return { review, execute, configured: true };
}

// The plan displayed for one model call is also its transport allowlist. No legacy key or endpoint lookup.
export function workspaceSearchPlanner(owner, options = {}, turn = {}) {
  const { net, resolveSearchHost, baiduPrice, budget, keychain } = options;
  const retryAfter = new Map();
  const requestedDates = turn.request && !isDailyNewsRequest(turn.request) ? datedLookups(turn.request, turn.now) : null;
  let spent = 0;
  return function plan(query, adapter) {
    const now = options.now?.() ?? new Date();
    const market = isMarketOverview(query), news = isDailyNewsRequest(query);
    const marketDate = market && isYesterdayMarketOverview(query) ? yesterdayMarketDate(now, "Asia/Shanghai") : null;
    const stock = extractStockQuery(query), sports = extractSportsQuery(query, now);
    const dated = requestedDates ?? datedLookups(query, now), chinese = /\p{Script=Han}/u.test(query);
    const custom = adapter && adapter !== searchWorkspaceWeb;
    // A rewritten query cannot replace a requested publication window with today's feed.
    const constrained = requestedDates || turn.publication && !isDailyNewsRequest(turn.request);
    if (!custom && options.legacySources !== true && constrained)
      return publicSearchPlan(query, requestedDates, turn.now, options, retryAfter, turn.publication, turn);
    const lane = custom ? "custom" : market ? "index" : news ? "news" : stock ? "stock" : sports ? "sports" : "search";
    if (lane === "search" && options.legacySources !== true)
      return publicSearchPlan(query, dated, now, options, retryAfter, turn.publication ?? turn.queryPublication?.(query), turn);
    const sites = new Set();
    const review = { "搜索词": query };
    const paid = !custom && !market && typeof keychain === "function" && Number.isFinite(baiduPrice?.amount) &&
      baiduPrice.amount >= 0 && /^[A-Z]{3}$/.test(baiduPrice.currency) && budget?.currency === baiduPrice.currency &&
      Number.isFinite(budget?.maxCost) && spent + baiduPrice.amount <= budget.maxCost;
    const baiduQueries = new Set();
    if (lane === "custom") review["发送到"] = "宿主指定的检索适配器";
    else if (lane === "index") {
      sites.add("push2his.eastmoney.com").add("web.ifzq.gtimg.cn").add(yahoo);
      review["股指"] = "上证、恒生、标普 500，按交易所日期核对" +
        (marketDate ? "，目标日 " + marketDate : "");
    } else if (lane === "news") {
      sites.add("www.chinanews.com.cn").add("news.cctv.com");
      review["固定新闻源"] = "北京时间 " + beijingDate(now);
      baiduQueries.add(beijingDate(now) + " 今日要闻 国内 国际新闻");
    } else if (lane === "stock") {
      const instrument = matchKnownInstrument(stock.subject);
      if (!instrument) sites.add("searchapi.eastmoney.com");
      if (!instrument || instrument.secid) sites.add("push2.eastmoney.com");
      if (instrument?.yahoo || !instrument && /^[A-Za-z][A-Za-z0-9.-]{0,6}$/.test(stock.subject)) sites.add(yahoo);
      review["标的"] = [stock.subject, instrument?.secid, instrument?.yahoo].filter(Boolean).join(" / ");
      baiduQueries.add(stock.subject + " 股价 最新行情");
    } else if (lane === "sports") {
      if (sports.league) sites.add("site.api.espn.com");
      review["比赛"] = [sports.league?.label, sports.date && "北京时间 " + sports.date].filter(Boolean).join(" ") || query;
      baiduQueries.add(sports.league && sports.date && sports.completedOnly ?
        [sports.league.label, sports.team?.[0], sports.date, "北京时间 已完赛 最终比分 战报"].filter(Boolean).join(" ") : sports.raw);
    } else {
      if (dated) for (const { lookup } of dated) baiduQueries.add(lookup);
      else {
        baiduQueries.add(query);
        sites.add("cn.bing.com").add("www.bing.com").add("api.mwmbl.org");
        if (chinese && wikipediaFallback(query)) sites.add("zh.wikipedia.org");
        review["回退"] = "依次尝试两处必应 RSS、Mwmbl" + (sites.has("zh.wikipedia.org") ? "，必要时查询中文维基百科" : "");
        if (mwmblKeywords(query) !== query) review["Mwmbl 搜索词"] = mwmblKeywords(query);
      }
    }
    if (paid && baiduQueries.size) {
      sites.add(baidu);
      review["百度搜索"] = [...baiduQueries].join(" / ") + "，每次 " + baiduPrice.amount + " " + baiduPrice.currency +
        "，本轮剩余额度 " + (budget.maxCost - spent) + " " + budget.currency;
    }
    if (!custom) review["可能发送到"] = [...sites].join("、");

    async function execute({ signal, allows, observe }) {
      if (custom) return adapter(query, { signal });
      const start = Date.now();
      const permits = site => sites.has(site) && !signal.aborted && allows();
      const transport = searchTransport({ net, resolveSearchHost, baiduPrice, retryAfter }, {
        signal, deadline: start + 30_000, budget: budget ?? {}, allows: grant => permits(grant.destination),
        observeTransfer(row) {
          if (row.site === baidu) spent += baiduPrice.amount;
          observe(row.site);
        },
      }, { duration: 30_000, requests: 16, bytes: 2 * 1024 * 1024 }, start);
      let serial = 0, failure;
      async function send(spec) {
        const site = new URL(spec.url).hostname;
        const attempt = { attempt_id: String(++serial), provider: site === baidu ? "baidu" : site };
        const { reason, response } = await transport.send(attempt, site, spec);
        if (reason) {
          const code = reason === "rate_limited" ? "native_web_search_rate_limited" : "native_web_search_unavailable";
          failure ??= code;
          throw unavailable(code);
        }
        return response;
      }
      const readText = async url => decoded((await send({ url })).body);
      const fetchJSON = async url => checkFeed(url, JSON.parse(await readText(url)), lane, now);
      const fetchImpl = async url => {
        const response = await send({ url: url.href, headers: ["Accept: application/json"] });
        return new Response(response.body, { headers: { "content-type": response.contentType ?? "" } });
      };
      const searchBaidu = async text => {
        if (!permits(baidu) || !baiduQueries.has(text) || spent + baiduPrice.amount > budget.maxCost) return null;
        const spec = providers.baidu.request(text, { baiduKey: keychain("baidu", owner) });
        if (!spec) return null;
        const response = await send(spec);
        return baiduWorkspaceSources(decoded(response.body));
      };
      const shared = { now, signal, workspace: { now }, searchBaidu, fetchJSON };
      const search = () => searchWorkspaceWeb(query, { ...shared, readText, fetchImpl });
      let evidence;
      try {
        if (lane === "index") evidence = await searchMarkets({ ...shared, preferLatest: !marketDate });
        else if (lane === "news") evidence = await fetchDailyNews({ ...shared, fetchText: readText,
          acceptSource: matchesNewsArticle });
        else if (lane === "stock") evidence = await searchStockQuote(stock, shared);
        else if (lane === "sports") evidence = await searchSports(sports, shared);
        else evidence = await (chinese ? chineseWorkspaceSources(query, search, signal, readText) : search());
      } catch (error) {
        signal.throwIfAborted();
        if (failure || !transport.traffic.length) throw unavailable(failure ?? "native_web_search_unavailable");
        throw error;
      }
      if (!evidence.sources?.length && failure) throw unavailable(failure);
      return evidence;
    }
    return { review, execute, marketDate, configured: !!custom || sites.size > 0 };
  };
}
