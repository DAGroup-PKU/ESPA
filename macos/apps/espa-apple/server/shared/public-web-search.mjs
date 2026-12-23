// SPDX-License-Identifier: MIT

import { execFile } from "node:child_process";
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);
const curlProxy = proxy => proxy ? ["--proxy", proxy, "--noproxy", ""] : [];

export function marketOverviewPeriod(query) {
  if (typeof query !== "string") return null;
  const match = query.match(/^\s*(?:(?:请问|请|帮我|麻烦|能否|能不能|可以|在网上|网上|联网|上网)\s*)*(?:(?:搜索|查询|查查|查|搜搜|搜|找找|找|看看|看|查看|了解)(?:一?下|一搜|一看)?\s*)?[:：]?\s*(今天|今日|昨天|昨日|最新|目前|当前|实时|最近|近期)?(?:的)?(?:全球|整体|主要市场)?(?:股票|股市|大盘)(?:的)?(?:收盘情况|收盘行情|信息|情况|行情|表现|走势|收盘)?(?:如何|怎么样|咋样|好不好)?[？?。！!]?\s*$/u);
  if (!match || !match[1] && !/(?:搜索|搜|找|查询|查|看|行情|走势|表现|情况|信息|收盘)/u.test(query)) return null;
  if (["昨天", "昨日"].includes(match[1])) return "yesterday";
  if (["最近", "近期"].includes(match[1])) return "recent";
  return "latest";
}

export function isYesterdayMarketOverview(query) {
  return marketOverviewPeriod(query) === "yesterday";
}

export function isMarketOverview(query) {
  return marketOverviewPeriod(query) !== null;
}

export function wikipediaFallback(query) {
  return !newsPublicationDays(query) && !/(?:今天|今日|昨天|昨日|最新|实时|行情|股价|天气|新闻)/u.test(query);
}

export async function chineseWorkspaceSources(query, search, signal, readText) {
  if (isMarketOverview(query)) {
    try {
      return await searchMarkets({ signal, preferLatest: !isYesterdayMarketOverview(query) });
    } catch { signal?.throwIfAborted(); }
  }
  const words = query.toLowerCase().match(/[\p{Script=Han}]+|[a-z0-9]+/gu) ?? [];
  const terms = words.flatMap(word => /\p{Script=Han}/u.test(word) && word.length > 1
    ? Array.from({ length: word.length - 1 }, (_, i) => word.slice(i, i + 2)) : [word]);
  const relevant = evidence => evidence.sources.filter(row =>
    terms.some(term => (row.title + " " + row.excerpt).toLowerCase().includes(term)));
  let failure;
  try {
    const evidence = await search(query, { signal });
    if (evidence.provider === "百度搜索 API" && evidence.sources?.length) return evidence;
    const sources = relevant(evidence);
    if (sources.length) return { ...evidence, sources };
    if (evidence.sources.length) throw searchError("native_web_search_no_results");
  } catch (error) { signal?.throwIfAborted(); failure = error; }
  // Time-sensitive queries should not silently return static Wikipedia stubs.
  if (!wikipediaFallback(query)) {
    throw failure ?? searchError("native_web_search_no_results");
  }
  const url = new URL("https://zh.wikipedia.org/w/api.php");
  url.search = new URLSearchParams({ action: "query", list: "search", format: "json", srlimit: "5", srsearch: query });
  const stdout = readText ? await readText(url.href) : (await execFileAsync("/usr/bin/curl", ["--disable", "--fail", "--silent", "--show-error",
    "--proto", "=https", "--max-time", "15", "--max-filesize", String(maxResponseBytes), url.href],
    { signal, maxBuffer: maxResponseBytes, encoding: "utf8" })).stdout;
  const sources = relevant({ sources: sourcesFrom(JSON.parse(stdout).query.search.filter(row =>
    Number.isSafeInteger(row.pageid) && row.pageid > 0).map(row => ({ title: row.title,
    url: "https://zh.wikipedia.org/?curid=" + row.pageid, content: row.snippet.replace(/<[^>]+>/g, "") }))) });
  if (!sources.length) throw searchError("native_web_search_no_results");
  return { provider: "Wikipedia", sources };
}

const formatDay = (value, timeZone) => new Intl.DateTimeFormat("en-CA",
  { year: "numeric", month: "2-digit", day: "2-digit", timeZone }).format(value);

export function newsPublicationDays(query, now = new Date()) {
  if (!/(?:新闻|要闻|头条|热搜|\b(?:news|headlines)\b)/iu.test(query)) return null;
  const explicit = query.match(/\b\d{4}-\d{2}-\d{2}\b/u)?.[0];
  if (explicit && new Date(explicit + "T00:00:00Z").toJSON()?.slice(0, 10) === explicit) return [explicit];
  const today = formatDay(now, "Asia/Shanghai");
  const yesterday = formatDay(new Date(Date.parse(today + "T00:00:00Z") - 86_400_000), "UTC");
  if (/今天|今日|\btoday\b/iu.test(query)) return [today];
  if (/昨天|昨日|\byesterday\b/iu.test(query)) return [yesterday];
  return /最新|热点|热门|实时|\b(?:latest|top|breaking)\b/iu.test(query) ? [today, yesterday] : null;
}

export function datedNewsSources(evidence, query, day) {
  const aiTopic = /人工智能|(?<![A-Z0-9])AI(?![A-Z0-9])/iu;
  return (evidence?.sources ?? []).filter(row => row.publishedDay === day &&
    (!aiTopic.test(query) || aiTopic.test(row.title + " " + row.excerpt) ||
      /artificial intelligence/iu.test(row.title + " " + row.excerpt)));
}

export function yesterdayMarketDate(now = new Date(), zone) {
  const today = formatDay(now, zone);
  const targetDate = new Date(today + "T00:00:00Z");
  targetDate.setUTCDate(targetDate.getUTCDate() - 1);
  return formatDay(targetDate, "UTC");
}

const huggingFaceOrigin = "https://huggingface.co";
const huggingFacePapersAPI = huggingFaceOrigin + "/api/daily_papers";
const validPaperDate = day => typeof day === "string" && /^\d{4}-\d{2}-\d{2}$/u.test(day)
  && new Date(day + "T00:00:00Z").toJSON()?.slice(0, 10) === day;

export function huggingFaceDailyPapersRequest(query, now = new Date()) {
  if (typeof query !== "string" || query.length > 180 ||
      !/\bhugging\s*face\b/iu.test(query) || !/\bdaily\s+papers?\b|每日论文|热门论文|(?:今天|今日|昨日|昨天|前天).{0,30}论文/iu.test(query) ||
      /本周|本月|每周|每月|发送|订阅|登录|\b(?:weekly|monthly|send|subscribe|login)\b/iu.test(query)) return null;
  const today = formatDay(now, "Asia/Shanghai");
  const localDate = query.match(/(?:(\d{4})\s*年\s*)?(\d{1,2})\s*月\s*(\d{1,2})\s*[日号]/u);
  const explicit = query.match(/\b\d{4}-\d{2}-\d{2}\b/u)?.[0] ?? (localDate &&
    [localDate[1] ?? today.slice(0, 4), localDate[2].padStart(2, "0"), localDate[3].padStart(2, "0")].join("-"));
  if (explicit) return validPaperDate(explicit) ? { date: explicit, fallbackToCurrent: false } : null;
  const offset = /前天|\bday before yesterday\b/iu.test(query) ? 2 : /昨天|昨日|\byesterday\b/iu.test(query) ? 1 : 0;
  const date = formatDay(new Date(Date.parse(today + "T00:00:00Z") - offset * 86_400_000), "UTC");
  const todayOnly = /(?:只要|只看|仅限|仅查|只查|只整理)\s*(?:北京时间\s*)?(?:今天|今日)|\btoday only\b|\bonly today(?:'s)?\b/iu.test(query);
  return { date, fallbackToCurrent: offset === 0 && !todayOnly };
}

async function huggingFaceHomepageRedirect(signal, proxy) {
  // Read only the redirect target. The caller validates it before requesting any papers.
  const { stdout } = await execFileAsync("/usr/bin/curl", ["--disable", "--fail", "--silent", "--show-error",
    "--proto", "=https", "--max-time", "8", "--output", "/dev/null", "--write-out", "%{redirect_url}",
    ...curlProxy(proxy), huggingFaceOrigin + "/papers"], { signal, maxBuffer: 4096, encoding: "utf8" });
  return stdout.trim();
}

export async function searchHuggingFaceDailyPapers(date, {
  signal, fallbackToCurrent = false, proxy,
  fetchJSON = (url, signal, timeout, limit) => marketJSON(url, signal, timeout, limit, proxy),
  fetchHomepageRedirect = signal => huggingFaceHomepageRedirect(signal, proxy),
} = {}) {
  let requested;
  try {
    requested = await fetchHuggingFacePapersOn(date, signal, fetchJSON);
  } catch (error) {
    signal?.throwIfAborted();
    if (!fallbackToCurrent) throw error;
  }
  if (!fallbackToCurrent || requested?.sources.length) return requested;

  try {
    const redirect = await fetchHomepageRedirect(signal);
    const currentDate = /^https:\/\/huggingface\.co\/papers\/date\/(\d{4}-\d{2}-\d{2})$/u.exec(redirect)?.[1];
    if (!validPaperDate(currentDate)) throw new Error("invalid_daily_papers_homepage");
    const current = currentDate === date && requested
      ? requested : await fetchHuggingFacePapersOn(currentDate, signal, fetchJSON);
    if (!current.sources.length) throw new Error("empty_daily_papers_homepage");
    return { ...current, currentListing: true };
  } catch (error) {
    signal?.throwIfAborted();
    try {
      const feed = await fetchJSON(huggingFacePapersAPI, signal, 8, 2 * 1024 * 1024);
      if (!Array.isArray(feed)) throw new Error("invalid_daily_papers");
      // The default feed includes multiple days. Use the Daily Papers submission date,
      // since a paper's original publication can predate its appearance on the list.
      const submissionDay = row => row?.paper?.submittedOnDailyAt?.match?.(/^(\d{4}-\d{2}-\d{2})T/u)?.[1];
      const dates = [...new Set(feed.map(submissionDay).filter(day => validPaperDate(day) && day <= date))].sort().reverse();
      for (const recent of dates) {
        const evidence = huggingFacePaperEvidence(feed.filter(row => submissionDay(row) === recent), recent);
        if (evidence.sources.length) return { ...evidence, recentListing: true };
      }
    } catch {
      signal?.throwIfAborted();
    }
    if (!requested) throw error;
    return { ...requested, currentListingUnavailable: true };
  }
}

async function fetchHuggingFacePapersOn(date, signal, fetchJSON) {
  const api = new URL(huggingFacePapersAPI);
  api.searchParams.set("date", date);
  const rows = await fetchJSON(api.href, signal, 12, 2 * 1024 * 1024);
  if (!Array.isArray(rows)) throw new Error("invalid_daily_papers");
  const evidence = huggingFacePaperEvidence(rows, date);
  if (rows.length && !evidence.sources.length) throw new Error("invalid_daily_papers");
  return evidence;
}

function huggingFacePaperEvidence(rows, date) {
  const sources = new Map();
  for (const row of rows) {
    const paper = row?.paper;
    if (typeof paper?.id !== "string" || !/^\d{4}\.\d{4,5}$/u.test(paper.id) || sources.has(paper.id)) continue;
    const title = typeof row.title === "string" ? row.title.replace(/[\p{Cc}\p{Bidi_Control}<>]/gu, " ").trim() : "";
    if (!title) continue;
    const upvotes = Number.isSafeInteger(paper.upvotes) && paper.upvotes >= 0 ? paper.upvotes : null;
    const summary = typeof row.summary === "string"
      ? row.summary.replace(/[\p{Cc}\p{Bidi_Control}<>]/gu, " ").trim().slice(0, 520) : "";
    const excerpt = [upvotes !== null && upvotes + " 票", summary].filter(Boolean).join(" · ");
    sources.set(paper.id, { title: title.slice(0, 240), url: huggingFaceOrigin + "/papers/" + paper.id, excerpt, upvotes });
  }
  return {
    provider: "Hugging Face Daily Papers", date,
    sources: [...sources.values()].sort((a, b) => (b.upvotes ?? -1) - (a.upvotes ?? -1)).slice(0, 5),
  };
}

async function marketJSON(url, signal, timeoutSeconds = 5, maxBytes = maxResponseBytes, proxy) {
  const { stdout } = await execFileAsync("/usr/bin/curl", ["--disable", "--fail", "--silent", "--show-error",
    "--proto", "=https", "--max-time", String(timeoutSeconds), "--max-filesize", String(maxBytes),
    "-A", "Mozilla/5.0", ...curlProxy(proxy), url],
    { signal, maxBuffer: maxBytes, encoding: "utf8" });
  return JSON.parse(stdout);
}

async function easternMoneyBars(secid, end, signal, fetchJSON) {
  const url = new URL("https://push2his.eastmoney.com/api/qt/stock/kline/get");
  url.search = new URLSearchParams({ secid, end: end.replaceAll("-", ""), klt: "101", fqt: "0", lmt: "8",
    fields1: "f1,f2,f3,f4", fields2: "f51,f52,f53,f54,f55,f56,f57,f59" });
  const response = await fetchJSON(url.href, signal);
  return response.data?.klines?.map(row => {
    const [date, , close, , , , , change] = row.split(",");
    return [date, Number(close), Number(change)];
  }).filter(([date, close]) => /^\d{4}-\d{2}-\d{2}$/u.test(date) && close > 0) ?? [];
}

async function tencentMarketBars(symbol, end, signal, fetchJSON) {
  const url = new URL("https://web.ifzq.gtimg.cn/appstock/app/fqkline/get");
  const start = new Date(end + "T00:00:00Z");
  start.setUTCDate(start.getUTCDate() - 12);
  url.searchParams.set("param", [symbol, "day", formatDay(start, "UTC"), end, "10", "qfq"].join(","));
  const response = await fetchJSON(url.href, signal);
  const bars = (response.data?.[symbol]?.day ?? []).map(([date, , close]) => [date, Number(close)])
    .filter(([date, close]) => /^\d{4}-\d{2}-\d{2}$/u.test(date) && Number.isFinite(close) && close > 0);
  return { bars, url: url.href };
}

export async function searchMarkets({ signal, now = new Date(), preferLatest = true, fetchJSON = marketJSON, workspace } = {}) {
  const target = yesterdayMarketDate(now, workspace ? "Asia/Shanghai" : undefined);
  const targetDate = new Date(target + "T00:00:00Z");
  const indices = [
    ["000001.SS", "A股 上证指数", "1.000001", "https://quote.eastmoney.com/zs000001.html", "sh000001"],
    ["^HSI", "港股 恒生指数", "100.HSI", "https://quote.eastmoney.com/100.HSI.html", "hkHSI"],
    ["^GSPC", "美股 标普500"],
  ];
  const results = await Promise.allSettled(indices.map(async ([symbol, name, secid, eastmoneyURL, tencentSymbol]) => {
    const zone = symbol === "^GSPC" ? "America/New_York" : symbol === "^HSI" ? "Asia/Hong_Kong" : "Asia/Shanghai";
    const today = formatDay(now, workspace ? zone : undefined);
    if (workspace && !preferLatest && target >= today) throw searchError("native_web_search_unavailable");
    const code = encodeURIComponent(symbol);
    let bars = [];
    let url = "https://finance.yahoo.com/quote/" + code + "/history/";
    let provider = "Yahoo Finance";
    if (secid) {
      try {
        bars = await easternMoneyBars(secid, preferLatest ? today : target, signal, fetchJSON);
        if (bars.length) {
          url = eastmoneyURL;
          provider = "东方财富";
        }
      } catch { signal?.throwIfAborted(); }
    }
    if (tencentSymbol && (!bars.length || !preferLatest && !bars.some(([date]) => date === target))) {
      try {
        const alternate = await tencentMarketBars(tencentSymbol, preferLatest ? today : target, signal, fetchJSON);
        if (alternate.bars.length && (!bars.length || alternate.bars.some(([date]) => date === target))) {
          bars = alternate.bars;
          url = alternate.url;
          provider = "腾讯财经";
        }
      } catch { signal?.throwIfAborted(); }
    }
    if (!bars.length || !preferLatest && !bars.some(([date]) => date === target)) {
      try {
        const payload = await fetchJSON("https://query1.finance.yahoo.com/v8/finance/chart/" + code + "?range=1mo&interval=1d", signal);
        const series = payload.chart.result[0];
        const closes = series.indicators.quote[0].close;
        const yahooBars = series.timestamp.map((stamp, i) =>
          [formatDay(new Date(stamp * 1000), series.meta.exchangeTimezoneName), closes[i]]).filter(([, value]) => value > 0);
        if (yahooBars.length && (!bars.length || yahooBars.some(([date]) => date === target))) {
          bars = yahooBars;
          url = "https://finance.yahoo.com/quote/" + code + "/history/";
          provider = "Yahoo Finance";
        }
      } catch { signal?.throwIfAborted(); }
    }
    const thanksgiving = !workspace && symbol === "^GSPC" && targetDate.getUTCMonth() === 10
      && targetDate.getUTCDay() === 4 && targetDate.getUTCDate() >= 22 && targetDate.getUTCDate() <= 28;
    if (!bars.length && (preferLatest || !thanksgiving)) throw searchError("native_web_search_no_results");
    if (workspace) bars = bars.filter(([date]) => date <= today && Number.isFinite(Date.parse(date + "T00:00:00Z")));
    const bar = preferLatest ? bars.at(-1) : bars.find(([date]) => date === target);
    const barDate = bar?.[0] ?? target;
    const previous = bars.findLast(([date]) => date < barDate);
    const change = bar && (Number.isFinite(bar[2]) ? bar[2] : previous && (bar[1] / previous[1] - 1) * 100);
    let excerpt;
    if (bar) {
      const label = workspace && preferLatest ? (barDate < today ? " 旧值 " : " 当日行情 ") : preferLatest ? " 最新行情 " : " 收盘 ";
      excerpt = barDate + label + bar[1].toFixed(2) + " 点";
      if (Number.isFinite(change)) excerpt += "，较前一交易日 " + (change > 0 ? "+" : "") + change.toFixed(2) + "%";
      excerpt += "。";
    } else {
      excerpt = thanksgiving ? target + " 感恩节休市。" : target + " 未取得当日收盘数据。";
      if (previous) excerpt += " 最近可核对收盘为 " + previous[0] + " 的 " + previous[1].toFixed(2) + " 点。";
    }
    return { title: name + " · " + barDate, url, excerpt, provider,
      ...(bar ? { date: barDate } : {}),
      ...(!bar && thanksgiving ? { calendarURL: "https://www.nyse.com/trade/hours-calendars" } : {}) };
  }));
  signal?.throwIfAborted();
  if (!results.some(result => result.status === "fulfilled" && (result.value.date || result.value.calendarURL))) {
    throw searchError("native_web_search_unavailable");
  }
  const providers = new Set();
  const sources = results.map((result, index) => {
    if (result.status === "fulfilled") {
      providers.add(result.value.provider);
      return result.value;
    }
    const [symbol, name, , url] = indices[index];
    return { title: name, url: url ?? "https://finance.yahoo.com/quote/" + encodeURIComponent(symbol) + "/history/",
      excerpt: "行情来源暂不可用。" };
  });
  const provider = Array.from(providers).join(" / ");
  if (workspace) return { provider, sources: sources.filter(item => item.date),
    missing: sources.filter(item => !item.date).map(item => item.title) };
  return { provider, ...(preferLatest ? {} : { date: target }), sources };
}

export function marketAnswer(evidence) {
  const title = evidence.date ? evidence.date + " 股市概览" : "主要股指最近行情";
  const rows = evidence.sources.map(({ title, excerpt, url, calendarURL }) =>
    "- " + title.split(" · ")[0] + "：" + excerpt + " [行情来源](" + url + ")" +
    (calendarURL ? " · [纽交所交易日历](" + calendarURL + ")" : ""));
  return title + "\n\n" + rows.join("\n");
}

export async function searchYesterdayMarkets({ signal, now = new Date() } = {}) {
  return searchMarkets({ signal, now, preferLatest: false });
}

// Fast vertical stock / asset quote resolver (Eastmoney + Yahoo Finance, zero browser/vision).
const knownStockInstruments = [
  { aliases: ["英伟达", "nvidia", "nvda"], name: "英伟达 (NVDA)", secid: "105.NVDA", yahoo: "NVDA", currency: "USD", url: "https://quote.eastmoney.com/us/NVDA.html" },
  { aliases: ["苹果", "apple", "aapl"], name: "苹果 (AAPL)", secid: "105.AAPL", yahoo: "AAPL", currency: "USD", url: "https://quote.eastmoney.com/us/AAPL.html" },
  { aliases: ["特斯拉", "tesla", "tsla"], name: "特斯拉 (TSLA)", secid: "105.TSLA", yahoo: "TSLA", currency: "USD", url: "https://quote.eastmoney.com/us/TSLA.html" },
  { aliases: ["微软", "microsoft", "msft"], name: "微软 (MSFT)", secid: "105.MSFT", yahoo: "MSFT", currency: "USD", url: "https://quote.eastmoney.com/us/MSFT.html" },
  { aliases: ["谷歌", "google", "alphabet", "googl", "goog"], name: "Alphabet (GOOGL)", secid: "105.GOOGL", yahoo: "GOOGL", currency: "USD", url: "https://quote.eastmoney.com/us/GOOGL.html" },
  { aliases: ["亚马逊", "amazon", "amzn"], name: "亚马逊 (AMZN)", secid: "105.AMZN", yahoo: "AMZN", currency: "USD", url: "https://quote.eastmoney.com/us/AMZN.html" },
  { aliases: ["meta", "脸书", "facebook"], name: "Meta (META)", secid: "105.META", yahoo: "META", currency: "USD", url: "https://quote.eastmoney.com/us/META.html" },
  { aliases: ["台积电", "tsmc", "tsm"], name: "台积电 (TSM)", secid: "106.TSM", yahoo: "TSM", currency: "USD", url: "https://quote.eastmoney.com/us/TSM.html" },
  { aliases: ["amd", "超威半导体"], name: "AMD (AMD)", secid: "105.AMD", yahoo: "AMD", currency: "USD", url: "https://quote.eastmoney.com/us/AMD.html" },
  { aliases: ["英特尔", "intel", "intc"], name: "英特尔 (INTC)", secid: "105.INTC", yahoo: "INTC", currency: "USD", url: "https://quote.eastmoney.com/us/INTC.html" },
  { aliases: ["博通", "broadcom", "avgo"], name: "博通 (AVGO)", secid: "105.AVGO", yahoo: "AVGO", currency: "USD", url: "https://quote.eastmoney.com/us/AVGO.html" },
  { aliases: ["阿里巴巴", "阿里", "alibaba", "baba"], name: "阿里巴巴 (BABA)", secid: "106.BABA", yahoo: "BABA", currency: "USD", url: "https://quote.eastmoney.com/us/BABA.html" },
  { aliases: ["拼多多", "pdd"], name: "拼多多 (PDD)", secid: "105.PDD", yahoo: "PDD", currency: "USD", url: "https://quote.eastmoney.com/us/PDD.html" },
  { aliases: ["腾讯", "腾讯控股", "00700", "0700"], name: "腾讯控股 (00700.HK)", secid: "116.00700", yahoo: "0700.HK", currency: "HKD", url: "https://quote.eastmoney.com/hk/00700.html" },
  { aliases: ["美团", "03690", "3690"], name: "美团 (03690.HK)", secid: "116.03690", yahoo: "3690.HK", currency: "HKD", url: "https://quote.eastmoney.com/hk/03690.html" },
  { aliases: ["小米", "小米集团", "01810", "1810"], name: "小米集团 (01810.HK)", secid: "116.01810", yahoo: "1810.HK", currency: "HKD", url: "https://quote.eastmoney.com/hk/01810.html" },
  { aliases: ["京东", "jd", "09618"], name: "京东集团 (09618.HK)", secid: "116.09618", yahoo: "9618.HK", currency: "HKD", url: "https://quote.eastmoney.com/hk/09618.html" },
  { aliases: ["百度", "bidu", "09888"], name: "百度集团 (09888.HK)", secid: "116.09888", yahoo: "9888.HK", currency: "HKD", url: "https://quote.eastmoney.com/hk/09888.html" },
  { aliases: ["贵州茅台", "茅台", "600519"], name: "贵州茅台 (600519.SH)", secid: "1.600519", yahoo: "600519.SS", currency: "CNY", url: "https://quote.eastmoney.com/sh600519.html" },
  { aliases: ["比亚迪", "byd", "002594"], name: "比亚迪 (002594.SZ)", secid: "0.002594", yahoo: "002594.SZ", currency: "CNY", url: "https://quote.eastmoney.com/sz002594.html" },
  { aliases: ["宁德时代", "catl", "300750"], name: "宁德时代 (300750.SZ)", secid: "0.300750", yahoo: "300750.SZ", currency: "CNY", url: "https://quote.eastmoney.com/sz300750.html" },
  { aliases: ["中芯国际", "smic", "688981"], name: "中芯国际 (688981.SH)", secid: "1.688981", yahoo: "688981.SS", currency: "CNY", url: "https://quote.eastmoney.com/sh688981.html" },
  { aliases: ["寒武纪", "688256"], name: "寒武纪 (688256.SH)", secid: "1.688256", yahoo: "688256.SS", currency: "CNY", url: "https://quote.eastmoney.com/sh688256.html" },
  { aliases: ["中国平安", "601318"], name: "中国平安 (601318.SH)", secid: "1.601318", yahoo: "601318.SS", currency: "CNY", url: "https://quote.eastmoney.com/sh601318.html" },
  { aliases: ["工商银行", "601398"], name: "工商银行 (601398.SH)", secid: "1.601398", yahoo: "601398.SS", currency: "CNY", url: "https://quote.eastmoney.com/sh601398.html" },
  { aliases: ["上证指数", "上证", "沪指", "大盘"], name: "上证指数", secid: "1.000001", yahoo: "000001.SS", currency: "点", url: "https://quote.eastmoney.com/zs000001.html" },
  { aliases: ["深证成指", "深成指"], name: "深证成指", secid: "0.399001", yahoo: "399001.SZ", currency: "点", url: "https://quote.eastmoney.com/zs399001.html" },
  { aliases: ["创业板指", "创业板"], name: "创业板指", secid: "0.399006", yahoo: "399006.SZ", currency: "点", url: "https://quote.eastmoney.com/zs399006.html" },
  { aliases: ["沪深300", "csi300"], name: "沪深300", secid: "1.000300", yahoo: "000300.SS", currency: "点", url: "https://quote.eastmoney.com/zs000300.html" },
  { aliases: ["恒生指数", "恒指", "hsi"], name: "恒生指数", secid: "100.HSI", yahoo: "^HSI", currency: "点", url: "https://quote.eastmoney.com/100.HSI.html" },
  { aliases: ["恒生科技", "恒生科技指数", "hstech"], name: "恒生科技指数", secid: "124.HSTECH", yahoo: "HSTECH.HK", currency: "点", url: "https://quote.eastmoney.com/hk/HSTECH.html" },
  { aliases: ["纳斯达克", "纳指", "nasdaq", "ndx", "ixic"], name: "纳斯达克综合指数", secid: "100.NDX", yahoo: "^IXIC", currency: "点", url: "https://finance.yahoo.com/quote/%5EIXIC/" },
  { aliases: ["标普500", "标普", "s&p500", "spx"], name: "标普500", secid: "100.SPX", yahoo: "^GSPC", currency: "点", url: "https://finance.yahoo.com/quote/%5EGSPC/" },
  { aliases: ["道琼斯", "道指", "dow"], name: "道琼斯工业平均指数", secid: "100.DJIA", yahoo: "^DJI", currency: "点", url: "https://finance.yahoo.com/quote/%5EDJI/" },
  { aliases: ["比特币", "bitcoin", "btc"], name: "比特币 (BTC-USD)", secid: null, yahoo: "BTC-USD", currency: "USD", url: "https://finance.yahoo.com/quote/BTC-USD/" },
  { aliases: ["以太坊", "ethereum", "eth"], name: "以太坊 (ETH-USD)", secid: null, yahoo: "ETH-USD", currency: "USD", url: "https://finance.yahoo.com/quote/ETH-USD/" },
  { aliases: ["黄金", "金价", "国际金价", "gold"], name: "COMEX 黄金期货 (GC=F)", secid: null, yahoo: "GC=F", currency: "USD", url: "https://finance.yahoo.com/quote/GC%3DF/" },
];

export function extractStockQuery(text) {
  if (typeof text !== "string") return null;
  const trimmed = text.trim();
  if (!trimmed || trimmed.length > 96 || marketOverviewPeriod(trimmed)) return null;
  if (/https?:\/\/|发送|下单|购买|买入|卖出|登录|我的(?:邮箱|邮件|账号)|\b(?:send|buy|sell|login)\b/iu.test(trimmed)) return null;

  const zh = trimmed.match(
    /^\s*(?:(?:请问|请|帮我|麻烦|能否|能不能|可以|在网上|网上|联网|上网)\s*)*(?:(?:搜索|查询|查查|查|搜搜|搜|找找|找|看看|看|查看|了解)(?:一?下|一搜|一看)?\s*)?[:：]?\s*(?:今天|今日|昨天|昨日|最新|目前|当前|实时)?(?:的)?([^\s，。！？?：:]{1,24}?)(?:的)?(?:今天|今日|最新|实时|目前|当前)?(?:的)?(?:股价|股票价格|股票行情|股票走势|股票表现|股票怎么样|股票|市值|涨跌|行情|报价|价格|金价|指数)(?:怎么样|多少|是多少|表现如何|走势如何|情况|信息)?[？?。！!]?\s*$/u,
  );
  if (zh) {
    const subject = zh[1].replace(/^(?:今天|今日|昨天|昨日|最新|目前|当前|实时|一下|下)+/u, "").trim();
    if (subject && !/^(?:今天|今日|昨天|昨日|最新|实时|全球|整体|主要市场|中国|美国|今日的|市场|什么|哪些)$/u.test(subject)) {
      return { raw: trimmed, subject };
    }
  }
  const en = trimmed.match(
    /^\s*(?:(?:what(?:'s| is)|check|search|get|show)\s+)?(?:the\s+)?(?:latest\s+|current\s+|today(?:'s)?\s+)?([A-Za-z0-9.^& -]{1,24}?)\s+(?:stock\s+price|share\s+price|stock|price|quote|index)(?:\s+today)?[?!.]?\s*$/i,
  );
  if (en) {
    const subject = en[1].trim();
    if (subject && !/^(?:today|latest|current|market|stock|stocks)$/i.test(subject)) {
      return { raw: trimmed, subject };
    }
  }
  return null;
}

export function matchKnownInstrument(subject) {
  const key = subject.toLowerCase().replace(/\s+/g, "");
  return knownStockInstruments.find((item) => item.aliases.some((alias) => alias === key)) ?? null;
}

function eastmoneyQuoteURL(secid, code) {
  if (!secid) return "https://quote.eastmoney.com/";
  const [market, sym] = secid.split(".");
  if (market === "1") return `https://quote.eastmoney.com/sh${sym}.html`;
  if (market === "0") return `https://quote.eastmoney.com/sz${sym}.html`;
  if (market === "116") return `https://quote.eastmoney.com/hk/${sym}.html`;
  if (market === "105" || market === "106" || market === "107") return `https://quote.eastmoney.com/us/${sym}.html`;
  return `https://quote.eastmoney.com/unify/r/${secid || code}`;
}

async function resolveEastmoneyInstrument(subject, signal, fetchJSON = marketJSON) {
  const url = new URL("https://searchapi.eastmoney.com/api/suggest/get");
  url.search = new URLSearchParams({
    input: subject,
    type: "14",
    token: "D43BF722C8E33BDC906FB84D85E326E8",
    count: "5",
  });
  const payload = await fetchJSON(url.href, signal);
  const rows = payload?.QuotationCodeTable?.Data ?? [];
  const best = rows.find((row) => typeof row?.QuoteID === "string" && /^\d+\.[A-Za-z0-9]+$/.test(row.QuoteID));
  if (!best) return null;
  const market = best.QuoteID.split(".")[0];
  const currency = market === "116" ? "HKD" : ["105", "106", "107"].includes(market) ? "USD" : "CNY";
  return {
    name: `${best.Name || subject} (${best.Code || best.QuoteID})`,
    secid: best.QuoteID,
    yahoo: null,
    currency,
    url: eastmoneyQuoteURL(best.QuoteID, best.Code),
  };
}

function stockZone(instrument) {
  if (instrument.currency === "HKD" || instrument.yahoo?.endsWith(".HK") || instrument.yahoo === "^HSI") return "Asia/Hong_Kong";
  if (instrument.currency === "CNY" || instrument.yahoo?.match(/\.(SS|SZ)$/)) return "Asia/Shanghai";
  if (instrument.yahoo?.endsWith("-USD")) return "UTC";
  return "America/New_York";
}

function quoteTime(instant, zone, now) {
  const date = new Date(instant * 1000);
  const day = formatDay(date, zone);
  const clock = new Intl.DateTimeFormat("en-GB", { timeZone: zone, timeStyle: "medium" }).format(date);
  return day + " " + clock + " " + zone + (day < formatDay(now, zone) ? " 旧值" : " 报价");
}

async function fetchEastmoneySpot(instrument, signal, fetchJSON = marketJSON, workspace) {
  if (!instrument?.secid) return null;
  const url = new URL("https://push2.eastmoney.com/api/qt/stock/get");
  url.search = new URLSearchParams({
    secid: instrument.secid,
    fields: "f43,f44,f45,f46,f57,f58,f59,f60,f169,f170" + (workspace ? ",f86" : ""),
  });
  const payload = await fetchJSON(url.href, signal);
  const d = payload?.data;
  if (!d || typeof d.f43 !== "number" || d.f43 <= 0) return null;
  const decimals = Number.isInteger(d.f59) && d.f59 >= 0 && d.f59 <= 4 ? d.f59 : 2;
  const divisor = 10 ** decimals;
  const price = d.f43 / divisor;
  const prevClose = typeof d.f60 === "number" && d.f60 > 0 ? d.f60 / divisor : null;
  const high = typeof d.f44 === "number" && d.f44 > 0 ? d.f44 / divisor : null;
  const low = typeof d.f45 === "number" && d.f45 > 0 ? d.f45 / divisor : null;
  const open = typeof d.f46 === "number" && d.f46 > 0 ? d.f46 / divisor : null;
  const changePct = typeof d.f170 === "number" ? d.f170 / 100 : (prevClose ? ((price / prevClose) - 1) * 100 : null);
  const changeAmt = typeof d.f169 === "number" ? d.f169 / divisor : (prevClose ? price - prevClose : null);
  const name = d.f58 ? `${d.f58}${d.f57 ? ` (${d.f57})` : ""}` : instrument.name;
  const unit = instrument.currency || "";
  if (workspace && (!Number.isSafeInteger(d.f86) || d.f86 <= 0 || d.f86 * 1000 > +workspace.now)) return null;
  const label = workspace ? quoteTime(d.f86, stockZone(instrument), workspace.now) : "最新价";
  const parts = [
    label + " " + price.toFixed(decimals) + (unit ? " " + unit : ""),
    Number.isFinite(changePct) ? `涨跌幅 ${changePct > 0 ? "+" : ""}${changePct.toFixed(2)}%` : null,
    Number.isFinite(changeAmt) ? `涨跌额 ${changeAmt > 0 ? "+" : ""}${changeAmt.toFixed(decimals)}` : null,
    open ? `今开 ${open.toFixed(decimals)}` : null,
    high && low ? `区间 ${low.toFixed(decimals)} - ${high.toFixed(decimals)}` : null,
    prevClose ? `昨收 ${prevClose.toFixed(decimals)}` : null,
  ].filter(Boolean);
  return {
    provider: "东方财富",
    title: name,
    url: workspace ? eastmoneyQuoteURL(instrument.secid, d.f57) : instrument.url || eastmoneyQuoteURL(instrument.secid, d.f57),
    excerpt: parts.join("，") + "。",
  };
}

async function fetchYahooSpot(instrument, signal, fetchJSON = marketJSON, workspace) {
  if (!instrument?.yahoo) return null;
  const code = encodeURIComponent(instrument.yahoo);
  const payload = await fetchJSON(`https://query1.finance.yahoo.com/v8/finance/chart/${code}?range=5d&interval=1d`, signal);
  const series = payload?.chart?.result?.[0];
  const meta = series?.meta;
  const price = Number(meta?.regularMarketPrice);
  if (!Number.isFinite(price) || price <= 0) return null;
  // The five-day chart baseline and undated bars cannot establish the previous session's close.
  const dailyCloses = (series?.indicators?.quote?.[0]?.close ?? []).filter((v) => typeof v === "number" && Number.isFinite(v) && v > 0);
  const barPrev = dailyCloses.length >= 2 ? dailyCloses.at(-2) : null;
  const prevClose = Number(meta?.regularMarketPreviousClose ?? meta?.previousClose ?? (workspace ? null : barPrev ?? meta?.chartPreviousClose));
  const changeAmt = Number.isFinite(prevClose) && prevClose > 0 ? price - prevClose : null;
  const changePct = Number.isFinite(prevClose) && prevClose > 0 ? (price / prevClose - 1) * 100 : null;
  const high = Number(meta?.regularMarketDayHigh);
  const low = Number(meta?.regularMarketDayLow);
  const unit = meta?.currency || instrument.currency || "";
  const day = meta?.regularMarketTime
    ? formatDay(new Date(meta.regularMarketTime * 1000), meta.exchangeTimezoneName || "UTC")
    : null;
  if (workspace && (!day || !Number.isSafeInteger(meta.regularMarketTime) || meta.regularMarketTime <= 0 ||
      meta.regularMarketTime * 1000 > +workspace.now || meta.symbol !== instrument.yahoo ||
      meta.exchangeTimezoneName !== stockZone(instrument) || (instrument.currency !== "点" && meta.currency !== instrument.currency)))
    return null;
  const label = workspace ? quoteTime(meta.regularMarketTime, meta.exchangeTimezoneName, workspace.now) : "最新价";
  const parts = [
    !workspace && day,
    label + " " + price.toFixed(2) + (unit ? " " + unit : ""),
    Number.isFinite(changePct) ? `涨跌幅 ${changePct > 0 ? "+" : ""}${changePct.toFixed(2)}%` : null,
    Number.isFinite(changeAmt) ? `涨跌额 ${changeAmt > 0 ? "+" : ""}${changeAmt.toFixed(2)}` : null,
    Number.isFinite(high) && Number.isFinite(low) && high > 0 ? `日内区间 ${low.toFixed(2)} - ${high.toFixed(2)}` : null,
    Number.isFinite(prevClose) && prevClose > 0 ? `昨收 ${prevClose.toFixed(2)}` : null,
  ].filter(Boolean);
  return {
    provider: "Yahoo Finance",
    title: instrument.name,
    url: !workspace && instrument.url || "https://finance.yahoo.com/quote/" + code + "/",
    excerpt: parts.join("，") + "。",
  };
}

export async function searchStockQuote(queryOrInfo, { signal, fetchJSON = marketJSON, searchBaidu = searchBaiduAPI, workspace } = {}) {
  const info = typeof queryOrInfo === "string" ? (extractStockQuery(queryOrInfo) ?? { raw: queryOrInfo, subject: queryOrInfo }) : queryOrInfo;
  let instrument = matchKnownInstrument(info.subject);
  if (!instrument) {
    try { instrument = await resolveEastmoneyInstrument(info.subject, signal, fetchJSON); }
    catch { signal?.throwIfAborted(); }
  }
  if (!instrument && /^[A-Za-z][A-Za-z0-9.-]{0,6}$/.test(info.subject)) {
    const ticker = info.subject.toUpperCase();
    instrument = { name: ticker, secid: null, yahoo: ticker, currency: "USD", url: `https://finance.yahoo.com/quote/${encodeURIComponent(ticker)}/` };
  }
  const quotePromise = (async () => {
    if (!instrument) return null;
    // Race Eastmoney + Yahoo Finance in parallel when both exist so an Eastmoney stall on US tickers never adds 8s latency.
    const candidates = [];
    if (instrument.secid) {
      candidates.push(fetchEastmoneySpot(instrument, signal, fetchJSON, workspace).then((res) => { if (!res) throw new Error("empty"); return res; }));
    }
    if (instrument.yahoo) {
      candidates.push(fetchYahooSpot(instrument, signal, fetchJSON, workspace).then((res) => { if (!res) throw new Error("empty"); return res; }));
    }
    if (!candidates.length) return null;
    try {
      if (workspace) {
        const quotes = (await Promise.allSettled(candidates)).map(row => row.value).filter(Boolean);
        return quotes.find(item => !item.excerpt.includes("旧值")) ?? quotes[0];
      }
      return await Promise.any(candidates);
    } catch {
      signal?.throwIfAborted();
      return null;
    }
  })();
  const newsPromise = typeof searchBaidu === "function"
    ? searchBaidu(`${info.subject} 股价 最新行情`, { signal }).catch(() => null)
    : Promise.resolve(null);

  const [quote, news] = await Promise.all([quotePromise, newsPromise]);
  signal?.throwIfAborted();
  const sources = [];
  const providers = new Set();
  if (quote) {
    providers.add(quote.provider);
    sources.push({ title: quote.title, url: quote.url, excerpt: quote.excerpt });
  }
  if (news?.sources?.length) {
    providers.add(news.provider);
    for (const row of news.sources.slice(0, quote ? 3 : 5)) {
      if (!sources.some((existing) => existing.url === row.url)) sources.push(row);
    }
  }
  if (!sources.length) throw searchError("native_web_search_no_results");
  return { provider: [...providers].join(" / "), kind: "stock", sources };
}

// Fast vertical sports scores & news resolver (ESPN public JSON API + Baidu Search API, zero browser/vision).
const sportsLeagues = [
  { key: "nba", label: "NBA", path: "basketball/nba", pattern: /\bNBA\b|湖人|勇士|凯尔特人|掘金|快船|太阳|独行侠|火箭|雄鹿|雷霆|热火|尼克斯|76人|森林狼|马刺|灰熊|骑士/iu },
  { key: "epl", label: "英超", path: "soccer/eng.1", pattern: /英超|Premier\s*League|曼联|曼城|阿森纳|利物浦|切尔西|热刺|纽卡/iu },
  { key: "ucl", label: "欧冠", path: "soccer/uefa.champions", pattern: /欧冠|Champions\s*League/iu },
  { key: "laliga", label: "西甲", path: "soccer/esp.1", pattern: /西甲|La\s*Liga|皇马|皇家马德里|巴萨|巴塞罗那|马竞/iu },
  { key: "seriea", label: "意甲", path: "soccer/ita.1", pattern: /意甲|Serie\s*A|国米|国际米兰|AC米兰|尤文|那不勒斯/iu },
  { key: "bundesliga", label: "德甲", path: "soccer/ger.1", pattern: /德甲|Bundesliga|拜仁|多特/iu },
  { key: "nfl", label: "NFL", path: "football/nfl", pattern: /\bNFL\b|超级碗/iu },
  { key: "mlb", label: "MLB", path: "baseball/mlb", pattern: /\bMLB\b/iu },
  { key: "nhl", label: "NHL", path: "hockey/nhl", pattern: /\bNHL\b/iu },
];

const chineseSportsTeamFilter = [
  ["湖人", "lakers"], ["勇士", "warriors"], ["凯尔特人", "celtics"], ["掘金", "nuggets"],
  ["快船", "clippers"], ["太阳", "suns"], ["独行侠", "mavericks"], ["火箭", "rockets"],
  ["雄鹿", "bucks"], ["雷霆", "thunder"], ["热火", "heat"], ["尼克斯", "knicks"],
  ["骑士", "cavaliers"], ["森林狼", "timberwolves"], ["马刺", "spurs"], ["灰熊", "grizzlies"],
  ["曼联", "manchester united"], ["曼城", "manchester city"], ["阿森纳", "arsenal"],
  ["利物浦", "liverpool"], ["切尔西", "chelsea"], ["热刺", "tottenham"],
  ["皇马", "real madrid"], ["巴萨", "barcelona"], ["拜仁", "bayern"], ["国米", "inter"],
];

const sportsDatePattern = /\b\d{4}-\d{2}-\d{2}\b|前天|前日|昨天|昨日|今天|今日|\b(?:day before yesterday|yesterday|today)\b/iu;
const sportsScoreRequest = /比分|赛果|战报|比赛结果|\b(?:scores?|results?|recaps?)\b/iu;

export function extractSportsQuery(text, now = new Date()) {
  if (typeof text !== "string") return null;
  const trimmed = text.trim();
  if (!trimmed || trimmed.length > 120) return null;
  if (/https?:\/\/|发送|下单|购买|登录|我的(?:邮箱|邮件|账号)|\b(?:send|buy|login)\b/iu.test(trimmed)) return null;
  const league = sportsLeagues.find((entry) => entry.pattern.test(trimmed)) ?? null;
  const generalSports = /(?:CBA|中超|亚冠|世界杯|欧洲杯|网球|WTT|乒乓球|羽毛球|F1|斯诺克|UFC|女排|男篮|国足)/iu.test(trimmed);
  const sportsAction = /(?:比分|赛果|比赛|战绩|赛程|积分榜|排名|赢了吗|输了吗|结果|最新|今天|今日|昨天|昨日|直播|新闻|资讯|\b(?:score|scores|result|results|standings|schedule|game|match|vs)\b)/iu.test(trimmed);
  if (!league && !(generalSports && sportsAction)) return null;
  const team = chineseSportsTeamFilter.find(([zh, en]) => trimmed.includes(zh) || trimmed.toLowerCase().includes(en)) ?? null;
  const requestedDate = trimmed.match(sportsDatePattern)?.[0]?.toLowerCase();
  let date = requestedDate?.match(/^\d{4}-\d{2}-\d{2}$/u)?.[0] ?? null;
  if (requestedDate && !date) {
    const previousDays = /前天|前日|day before yesterday/u.test(requestedDate) ? 2 : /昨天|昨日|yesterday/u.test(requestedDate) ? 1 : 0;
    const beijingToday = new Date(formatDay(now, "Asia/Shanghai") + "T00:00:00Z");
    beijingToday.setUTCDate(beijingToday.getUTCDate() - previousDays);
    date = formatDay(beijingToday, "UTC");
  }
  if (date && new Date(date + "T00:00:00Z").toJSON()?.slice(0, 10) !== date) return null;
  const wantsScores = sportsScoreRequest.test(trimmed);
  const completedOnly = wantsScores && (date !== null && date < formatDay(now, "Asia/Shanghai") || /战报|赛果|比赛结果|\brecaps?\b/iu.test(trimmed));
  return { raw: trimmed, league, team, date, completedOnly };
}

export function sportsQueryForTurn(userTexts, now = new Date()) {
  const latest = userTexts.at(-1);
  const explicit = extractSportsQuery(latest, now);
  if (explicit) return explicit;
  const retry = /^(?:那|请|再|你|帮我|能不能|用|搜索工具|联网|去|搜(?:索|一下)?|查(?:询|一下)?|啊|吧|呢|[\s。！？，!?])+$/u;
  const followup = /^(?:那|还有|我问的是|我是问|那我想看)?\s*(?:(?:今天|今日|昨天|昨日|前天|前日|\d{4}-\d{2}-\d{2})的?)?(?:比赛(?:的)?(?:比分|结果|战报)|比分|赛果|战报|结果)(?:呢|是多少|怎么样)?[？?。！!\s]*$/u;
  if (typeof latest !== "string" || latest.length > 120 || (!followup.test(latest) && !retry.test(latest))) return null;
  let detail = followup.test(latest) ? latest : null;
  for (const text of userTexts.slice(-7, -1).reverse()) {
    if (typeof text !== "string" || text.length > 120) break;
    const prior = extractSportsQuery(text, now);
    if (prior?.league) {
      if (!detail) return retry.test(latest) ? prior : null;
      const schedule = [prior.league.label, prior.team?.[0], detail].filter(Boolean).join(" ");
      return extractSportsQuery(schedule, now);
    }
    if (followup.test(text)) detail ??= text;
    else if (!retry.test(text)) break;
  }
  return null;
}

async function fetchESPNScoreboard({ league, team, date, completedOnly }, signal, fetchJSON = marketJSON) {
  if (!league?.path) return { sources: [], noGames: false };
  const endpoint = `https://site.api.espn.com/apis/site/v2/sports/${league.path}/scoreboard`;
  let days = [null];
  if (date) {
    const start = new Date(date + "T00:00:00+08:00");
    const end = new Date(start.getTime() + 86_400_000 - 1);
    days = [...new Set([start, end].map(value => formatDay(value, "America/New_York").replaceAll("-", "")))];
  }
  const urls = days.map(day => day ? endpoint + "?dates=" + day : endpoint);
  const boards = await Promise.all(urls.map(async url => {
    try {
      const data = await fetchJSON(url, signal, 8, 2 * 1024 * 1024);
      return Array.isArray(data?.events) ? data.events : null;
    } catch {
      signal?.throwIfAborted();
      return null;
    }
  }));
  const seen = new Set();
  const parsed = [];
  let matchedGames = 0;
  for (const event of boards.flatMap(board => board ?? [])) {
    if (event?.id && seen.has(event.id)) continue;
    if (event?.id) seen.add(event.id);
    const comp = event?.competitions?.[0];
    const time = typeof event?.date === "string" ? new Date(event.date) : null;
    const gameDate = time && !Number.isNaN(time.getTime()) ? formatDay(time, "Asia/Shanghai") : null;
    if (date && gameDate !== date) continue;
    const status = comp?.status?.type;
    const competitors = Array.isArray(comp?.competitors) ? comp.competitors : [];
    if (competitors.length < 2) continue;
    const home = competitors.find((c) => c.homeAway === "home") ?? competitors[0];
    const away = competitors.find((c) => c.homeAway === "away") ?? competitors[1];
    const awayName = away?.team?.displayName || away?.team?.shortDisplayName || "";
    const homeName = home?.team?.displayName || home?.team?.shortDisplayName || "";
    const haystack = `${event.name ?? ""} ${awayName} ${homeName}`.toLowerCase();
    if (team && !haystack.includes(team[1])) continue;
    matchedGames++;
    if (completedOnly && (status?.state !== "post" || status.completed === false || away?.score == null || home?.score == null)) continue;
    const state = comp?.status?.type?.shortDetail || comp?.status?.type?.description || "";
    const scoreLine = (away?.score !== undefined && home?.score !== undefined && comp?.status?.type?.state !== "pre")
      ? `${awayName} ${away.score} - ${home.score} ${homeName}`
      : `${awayName} vs ${homeName}`;
    const link = event?.links?.find((l) => typeof l?.href === "string" && l.href.startsWith("https://"))?.href
      ?? `https://www.espn.com/${league.path.split("/")[0]}/scoreboard`;
    parsed.push({
      title: `${league.label} · ${scoreLine}`,
      url: link,
      excerpt: [gameDate ? `[${gameDate}]` : null, scoreLine, state ? `状态：${state}` : null].filter(Boolean).join(" · "),
    });
  }
  if (date && boards.every(Boolean) && matchedGames === 0) {
    return { sources: urls.map(url => ({ title: "ESPN 赛程", url })), noGames: true };
  }
  return { sources: completedOnly && date ? parsed : parsed.slice(0, 6), noGames: false };
}

export async function searchSports(queryOrInfo, { signal, fetchJSON = marketJSON, searchBaidu = searchBaiduAPI } = {}) {
  const info = typeof queryOrInfo === "string" ? (extractSportsQuery(queryOrInfo) ?? { raw: queryOrInfo, league: null, team: null }) : queryOrInfo;
  const espnPromise = fetchESPNScoreboard(info, signal, fetchJSON);
  const targeted = info.league && info.date && info.completedOnly;
  if (targeted) {
    const { sources, noGames } = await espnPromise;
    signal?.throwIfAborted();
    if (sources.length) return { provider: "ESPN", kind: "sports", date: info.date, completedOnly: true, noGames, sources };
  }
  const query = targeted ? [info.league.label, info.team?.[0], info.date, "北京时间 已完赛 最终比分 战报"].filter(Boolean).join(" ") : info.raw;
  const baiduPromise = typeof searchBaidu === "function"
    ? searchBaidu(query, { signal }).catch(() => null)
    : Promise.resolve(null);
  const [{ sources: espnRows, noGames }, baidu] = await Promise.all([espnPromise, baiduPromise]);
  signal?.throwIfAborted();
  const sources = [];
  const providers = new Set();
  if (espnRows.length && !noGames) {
    providers.add("ESPN");
    sources.push(...espnRows);
  }
  if (baidu?.sources?.length) {
    providers.add(baidu.provider);
    const remaining = Math.max(2, 6 - sources.length);
    for (const row of baidu.sources.slice(0, remaining)) {
      if (!sources.some((existing) => existing.url === row.url)) sources.push(row);
    }
  }
  if (!sources.length) throw searchError("native_web_search_no_results");
  return { provider: [...providers].join(" / "), kind: "sports", ...(targeted ? { date: info.date } : {}), sources };
}

// Tier-1 fast direct HTTP HTML/JSON-LD text reader (avoids launching Playwright Chromium for normal articles).
export async function fetchPublicPageText(rawURL, { signal, proxy } = {}) {
  const url = publicSourceURL(rawURL);
  if (!url) return null;
  let html;
  try {
    const { stdout } = await execFileAsync("/usr/bin/curl", [
      "--disable", "--fail", "--silent", "--show-error", "--location", "--max-redirs", "3",
      "--proto", "=https", "--max-time", proxy ? "12" : "6", "--max-filesize", String(maxResponseBytes),
      "-A", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36",
      ...curlProxy(proxy), url,
    ], { signal, maxBuffer: maxResponseBytes, encoding: "utf8" });
    html = stdout;
  } catch {
    signal?.throwIfAborted();
    return null;
  }
  if (!html || !/<html|<body|<article|<p[\s>]/i.test(html)) return null;
  const titleMatch = html.match(/<title[^>]*>([\s\S]*?)<\/title>/i);
  const title = cleanText((titleMatch?.[1] ?? "").replace(/<[^>]+>/g, " "), 160);
  if (/^(?:百度安全验证|just a moment|access denied|verify you are human|attention required)/i.test(title)) {
    return null;
  }
  let structuredLead = "";
  for (const [, rawJson] of html.matchAll(/<script[^>]*type\s*=\s*["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi)) {
    try {
      const parsed = JSON.parse(rawJson.trim());
      const list = Array.isArray(parsed) ? parsed : (Array.isArray(parsed?.["@graph"]) ? parsed["@graph"] : [parsed]);
      for (const item of list) {
        if (!item || typeof item !== "object") continue;
        const type = Array.isArray(item["@type"]) ? item["@type"].join(",") : String(item["@type"] || "");
        if (!/Article|NewsArticle|ReportageNewsArticle/i.test(type)) continue;
        const headline = cleanText(item.headline, 160);
        const date = typeof item.datePublished === "string" ? item.datePublished.slice(0, 10) : "";
        const desc = cleanText(item.description, 260);
        if (headline || desc) {
          structuredLead += [date ? `[${date}]` : "", headline, desc].filter(Boolean).join(" ") + "\n";
        }
      }
    } catch { /* ignore malformed JSON-LD */ }
    if (structuredLead.length >= 400) break;
  }
  let mainHTML = html;
  for (const tag of ["article", "main"]) {
    const match = html.match(new RegExp(`<${tag}[^>]*>([\\s\\S]*?)</${tag}>`, "i"));
    if (match?.[1] && match[1].length >= 300) {
      mainHTML = match[1];
      break;
    }
  }
  const stripped = mainHTML
    .replace(/<(script|style|noscript|svg|head|nav|footer|aside)[^>]*>[\s\S]*?<\/\1>/gi, " ")
    .replace(/<[^>]+>/g, " ")
    .replace(/&(nbsp|amp|lt|gt|quot|#39);/gi, (_, key) => ({ nbsp: " ", amp: "&", lt: "<", gt: ">", quot: '"', "#39": "'" }[key.toLowerCase()] ?? " "));
  const bodyText = cleanText(structuredLead + stripped, 2800);
  if (bodyText.length < 120) return null;
  return { url, title, text: bodyText };
}

// Format verified sources before the model summary. Rankings and scores share comparable fields.
export function formatEvidenceBanner(evidence, { heading, limit = 6, table = evidence?.kind === "sports" } = {}) {
  if (!evidence?.sources?.length) return "";
  const title = heading
    ?? (evidence.kind === "daily_news"
      ? `已获取今日要闻来源（${evidence.provider} · 北京时间 ${evidence.date}）`
      : evidence.kind === "stock"
        ? `已获取实时行情来源（${evidence.provider}）`
        : evidence.kind === "sports"
          ? `已获取体育赛事来源（${evidence.provider}）`
          : `已检索到实时来源（${evidence.provider}）`);
  const rows = evidence.sources.slice(0, limit).map((source, index) => {
    const safeTitle = String(source.title ?? "").replace(/[\[\]\r\n]/g, " ").trim() || source.url;
    const snippet = String(source.excerpt ?? "").replace(/[\r\n]+/g, " ").trim();
    const shortSnippet = snippet.length > 110 ? snippet.slice(0, 109) + "…" : snippet;
    if (table) {
      const cell = value => value.replaceAll("|", "｜");
      return `| ${index + 1} | [${cell(safeTitle)}](<${source.url.replaceAll("|", "%7C")}>) | ${cell(shortSnippet) || "—"} |`;
    }
    return `> ${index + 1}. [${safeTitle}](${source.url})${shortSnippet ? " — " + shortSnippet : ""}`;
  });
  const header = table ? `**${title}**\n\n| 序号 | 来源 | 要点 |\n| --- | --- | --- |\n` : `> **${title}**\n`;
  return header + rows.join("\n") + "\n\n";
}

export const publicWebSearchProvider = Object.freeze({ id: "mwmbl", name: "Mwmbl", host: "api.mwmbl.org" });

const endpoint = `https://${publicWebSearchProvider.host}/api/v2/search/`;
const maxURLBytes = 2048;
const maxResponseBytes = 256 * 1024;
const maxSources = 5;
const privateSuffixes = new Set(["localhost", "local", "internal", "intranet", "lan", "home", "corp", "invalid", "test", "example", "onion"]);
const untrustedControl = /[\p{Cc}\p{Bidi_Control}]/u;
const utf8 = new TextDecoder("utf-8", { fatal: true });

function searchError(code) {
  return Object.assign(new Error(code), { code });
}

export function normalizeWebSearchQuery(value) {
  const query = typeof value === "string" && value.isWellFormed() ? value.trim() : "";
  if (!query || untrustedControl.test(query) || Buffer.byteLength(query) > maxURLBytes ||
      endpoint.length + 1 + new URLSearchParams({ q: query }).toString().length > maxURLBytes) {
    throw searchError("native_web_search_invalid_query");
  }
  return query;
}

export function validWebSearchQuery(value) {
  try {
    normalizeWebSearchQuery(value);
    return true;
  } catch {
    return false;
  }
}

function publicSourceURL(value) {
  if (typeof value !== "string" || !value || Buffer.byteLength(value) > maxURLBytes ||
      /[\\\p{Cc}\p{Bidi_Control}]/u.test(value)) return null;
  const url = URL.parse(value);
  if (!url || url.protocol !== "https:" || url.username || url.password || url.port ||
      Buffer.byteLength(url.href) > maxURLBytes) return null;
  const host = url.hostname.toLowerCase().replace(/\.$/, "");
  const labels = host.split(".");
  if (labels.length < 2 || !/^[a-z-]+$/.test(labels.at(-1)) || privateSuffixes.has(labels.at(-1)) ||
      host.endsWith(".ts.net") || host.endsWith(".home.arpa") ||
      labels.some((label) => !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label))) return null;
  return url.href;
}

function cleanText(value, maxBytes) {
  if (typeof value !== "string") return "";
  const text = value.replace(/[\p{Cc}\p{Bidi_Control}\s]+/gu, " ").trim();
  const bytes = Buffer.from(text);
  return bytes.length <= maxBytes ? text : new TextDecoder().decode(bytes.subarray(0, maxBytes), { stream: true }).trimEnd();
}

function sourcesFrom(results) {
  const sources = [];
  const seen = new Set();
  for (const row of results) {
    const url = publicSourceURL(row?.url);
    const title = cleanText(row?.title, 160);
    if (!url || !title || seen.has(url)) continue;
    seen.add(url);
    sources.push({ title, url, excerpt: cleanText(row.content, 240) });
    if (sources.length === maxSources) break;
  }
  return sources;
}

async function boundedJSON(response) {
  const length = Number(response.headers.get("content-length"));
  if (!response.body || length > maxResponseBytes) {
    void response.body?.cancel().catch(() => {});
    throw searchError("native_web_search_unavailable");
  }
  const chunks = [];
  let bytes = 0;
  for await (const chunk of response.body) {
    bytes += chunk.byteLength;
    if (bytes > maxResponseBytes) throw searchError("native_web_search_unavailable");
    chunks.push(chunk);
  }
  return JSON.parse(utf8.decode(Buffer.concat(chunks, bytes)));
}

export async function searchPublicWeb(value, { signal, fetchImpl = globalThis.fetch } = {}) {
  const query = normalizeWebSearchQuery(value);
  signal?.throwIfAborted();
  const url = new URL(endpoint);
  url.searchParams.set("q", query);
  const timeout = AbortSignal.timeout(10_000);
  let response;
  try {
    response = await fetchImpl(url, {
      method: "GET", redirect: "error", credentials: "omit", headers: { Accept: "application/json" },
      signal: signal ? AbortSignal.any([timeout, signal]) : timeout,
    });
  } catch {
    signal?.throwIfAborted();
    throw searchError("native_web_search_unavailable");
  }
  signal?.throwIfAborted();
  const contentType = response.headers.get("content-type")?.split(";", 1)[0].trim().toLowerCase();
  if (response.status !== 200 || contentType !== "application/json") {
    void response.body?.cancel().catch(() => {});
    throw searchError(response.status === 429 ? "native_web_search_rate_limited" : "native_web_search_unavailable");
  }
  let data;
  try {
    data = await boundedJSON(response);
  } catch {
    signal?.throwIfAborted();
    throw searchError("native_web_search_unavailable");
  }
  signal?.throwIfAborted();
  if (!Array.isArray(data?.results)) throw searchError("native_web_search_unavailable");
  const sources = sourcesFrom(data.results);
  if (!sources.length) throw searchError("native_web_search_no_results");
  return { provider: publicWebSearchProvider.name, sources };
}

function matchesSpecificTerms(sources, query) {
  const words = query.toLowerCase().match(/[a-z0-9][a-z0-9_.-]{2,}/g) ?? [];
  const keywords = [...new Set(words.filter(word => !/^(?:the|for|and|with|from|about|official|documentation|website|search|latest)$/.test(word)))];
  if (!keywords.length) return sources;
  return sources.filter(({ title, excerpt, url }) => {
    const haystack = (title + " " + excerpt + " " + url).toLowerCase();
    return keywords.filter(term => haystack.includes(term)).length >= Math.ceil(keywords.length * 0.75);
  });
}

const defaultBaiduSearchEndpoint = "https://qianfan.baidubce.com/v2/ai_search/web_search";
// No key is built in: set DAPA_BAIDU_SEARCH_API_KEY or NativeHost/baidu-search.json.
const defaultBaiduSearchAPIKey = "";

function readBaiduSearchConfig() {
  const envKey = process.env.DAPA_BAIDU_SEARCH_API_KEY?.trim();
  const envEndpoint = process.env.DAPA_BAIDU_SEARCH_ENDPOINT?.trim();
  if (envKey) return { apiKey: envKey, endpoint: envEndpoint || defaultBaiduSearchEndpoint };
  try {
    const file = join(homedir(), "Library/Application Support/ESPA2-Dev/NativeHost/baidu-search.json");
    const parsed = JSON.parse(readFileSync(file, "utf8"));
    const apiKey = typeof parsed?.apiKey === "string" ? parsed.apiKey.trim() : "";
    const endpoint = typeof parsed?.endpoint === "string" && parsed.endpoint.trim()
      ? parsed.endpoint.trim() : defaultBaiduSearchEndpoint;
    if (apiKey) return { apiKey, endpoint };
  } catch {
    // No configured key: Baidu is skipped.
  }
  return { apiKey: defaultBaiduSearchAPIKey, endpoint: defaultBaiduSearchEndpoint };
}

export async function searchBaiduAPI(value, { signal, config = readBaiduSearchConfig() } = {}) {
  if (!config?.apiKey) return null;
  const query = normalizeWebSearchQuery(value);
  const target = URL.parse(config.endpoint || defaultBaiduSearchEndpoint);
  if (!target || target.protocol !== "https:") return null;
  signal?.throwIfAborted();
  const payload = JSON.stringify({
    messages: [{ role: "user", content: query }],
    search_source: "baidu_search_v2",
    resource_type_filter: [{ type: "web", top_k: 8 }],
  });
  let stdout;
  try {
    ({ stdout } = await execFileAsync("/usr/bin/curl", [
      "--disable", "--fail", "--silent", "--show-error",
      "--proto", "=https", "--max-time", "10", "--max-filesize", String(maxResponseBytes * 2),
      "-X", "POST",
      "-H", "Authorization: Bearer " + config.apiKey,
      "-H", "Content-Type: application/json",
      "-H", "Accept: application/json",
      "-d", payload,
      target.href,
    ], { signal, maxBuffer: maxResponseBytes * 2, encoding: "utf8" }));
  } catch {
    signal?.throwIfAborted();
    return null;
  }
  signal?.throwIfAborted();
  return baiduWorkspaceSources(stdout);
}

export function baiduWorkspaceSources(stdout) {
  let data;
  try {
    data = JSON.parse(stdout);
  } catch {
    return null;
  }
  const rawRows = Array.isArray(data?.references) ? data.references
    : Array.isArray(data?.results) ? data.results
    : Array.isArray(data?.data?.references) ? data.data.references : [];
  const rows = rawRows.map((row) => {
    const rawURL = typeof row?.url === "string" ? row.url.trim() : "";
    const normalizedURL = rawURL.startsWith("http://") ? "https://" + rawURL.slice(7) : rawURL;
    const timestamp = typeof row?.date === "string" ? row.date : "";
    const dateOnly = /^\d{4}-\d{2}-\d{2}(?:[ T]\d{2}:\d{2}(?::\d{2})?)?$/u.test(timestamp);
    const instant = /^\d{4}-\d{2}-\d{2}T.*(?:Z|[+-]\d{2}:?\d{2})$/u.test(timestamp) ? new Date(timestamp) : null;
    const publishedDay = instant && Number.isFinite(+instant) ? formatDay(instant, "Asia/Shanghai")
      : dateOnly && new Date(timestamp.slice(0, 10) + "T00:00:00Z").toJSON()?.slice(0, 10) === timestamp.slice(0, 10)
        ? timestamp.slice(0, 10) : null;
    const datePrefix = publishedDay ? "[" + publishedDay + "] " : "";
    const text = row?.content || row?.snippet || row?.summary || "";
    return { url: normalizedURL, title: row?.title, content: datePrefix + text, publishedDay };
  });
  const sources = [];
  const seen = new Set();
  const seenTitles = new Set();
  for (const row of rows) {
    const url = publicSourceURL(row?.url);
    const title = cleanText(row?.title, 160);
    const titleKey = title.replace(/[\s\p{P}]+/gu, "").toLowerCase();
    if (!url || !title || seen.has(url) || (titleKey && seenTitles.has(titleKey))) continue;
    seen.add(url);
    if (titleKey) seenTitles.add(titleKey);
    sources.push({ title, url, excerpt: cleanText(row.content, 600), ...(row.publishedDay ? { publishedDay: row.publishedDay } : {}) });
    if (sources.length === maxSources) break;
  }
  return sources.length ? { provider: "百度搜索 API", sources } : null;
}

export function mwmblKeywords(query) {
  const keywords = query.match(/[A-Za-z0-9][A-Za-z0-9_.-]*/g) ?? [];
  return /\p{Script=Han}/u.test(query) && keywords.length >= 2 ? keywords.join(" ") : query;
}

export function datedLookups(query, now) {
  const topic = query.replace(/\d{4}-\d{2}-\d{2}|(?:今天|今日|昨天|昨日)的?|\b(?:today|yesterday)(?:'s)?\b/giu, " ").trim();
  return newsPublicationDays(query, now)?.map(day => ({ day, lookup: day + " " + topic }));
}

// Mac workspace calls supply a single approved transport for all providers.
export async function searchWorkspaceWeb(value, { signal, now, searchBaidu = searchBaiduAPI, readText, fetchImpl } = {}) {
  const query = normalizeWebSearchQuery(value);
  const days = datedLookups(query, now);
  if (days) {
    for (const { day, lookup } of days) {
      const evidence = await searchBaidu(lookup, { signal }).catch(() => null);
      signal?.throwIfAborted();
      const sources = datedNewsSources(evidence, query, day);
      if (sources.length) return { ...evidence, sources };
    }
    throw searchError("native_web_search_no_results");
  }
  const baidu = await searchBaidu(query, { signal }).catch(() => null);
  signal?.throwIfAborted();
  if (baidu?.sources?.length) return baidu;
  for (const host of ["https://cn.bing.com/search", "https://www.bing.com/search"]) {
    const url = new URL(host);
    url.searchParams.set("format", "rss");
    url.searchParams.set("q", query);
    let feed;
    try {
      feed = readText ? await readText(url.href) : (await execFileAsync("/usr/bin/curl", ["--disable", "--fail", "--silent", "--show-error",
        "--proto", "=https", "--max-time", "12", "--max-filesize", String(maxResponseBytes), url.href],
        { signal, maxBuffer: maxResponseBytes, encoding: "utf8" })).stdout;
    } catch {
      signal?.throwIfAborted();
    }
    if (feed && /<rss[\s>]/i.test(feed) && /<\/rss>\s*$/i.test(feed)) {
      const rows = [...feed.matchAll(/<item>([\s\S]*?)<\/item>/gi)].map(([, item]) => {
        const field = (name) => (item.match(new RegExp("<" + name + ">([\\s\\S]*?)</" + name + ">","i"))?.[1] ?? "")
          .replace(/^<!\[CDATA\[([\s\S]*)\]\]>$/, "$1")
          .replace(/&(amp|quot|apos|lt|gt|#39);/g, (_, key) => ({ amp: "&", quot: '"', apos: "'", lt: "<", gt: ">", "#39": "'" })[key]);
        return { url: field("link"), title: field("title"), content: field("description") };
      });
      const sources = matchesSpecificTerms(sourcesFrom(rows), query);
      if (sources.length) return { provider: "Bing", sources };
    }
  }
  const lookup = mwmblKeywords(query);
  const evidence = await searchPublicWeb(lookup, { signal, fetchImpl });
  const sources = matchesSpecificTerms(evidence.sources, lookup);
  if (!sources.length) throw searchError("native_web_search_no_results");
  return { ...evidence, sources };
}
