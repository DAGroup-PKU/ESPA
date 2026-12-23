// SPDX-License-Identifier: MIT

import { execFile } from "node:child_process";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);
const maxFeedBytes = 512 * 1024;
const maxNewsItems = 8;

const privateSuffixes = new Set([
  "localhost", "local", "internal", "intranet", "lan", "home", "corp", "invalid", "test", "example", "onion",
]);

export function beijingDate(now = new Date()) {
  return new Intl.DateTimeFormat("en-CA", {
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    timeZone: "Asia/Shanghai",
  }).format(now);
}

export function beijingDateTime(value) {
  const date = value instanceof Date ? value : new Date(value);
  if (Number.isNaN(date.getTime())) return null;
  const parts = Object.fromEntries(
    new Intl.DateTimeFormat("en-CA", {
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      hour12: false,
      timeZone: "Asia/Shanghai",
    }).formatToParts(date).map((part) => [part.type, part.value]),
  );
  return `${parts.year}-${parts.month}-${parts.day} ${parts.hour}:${parts.minute}`;
}

export function isDailyNewsRequest(text) {
  if (typeof text !== "string") return false;
  const trimmed = text.trim();
  if (!trimmed || trimmed.length > 96) return false;
  if (/https?:\/\/|发送|下单|购买|登录|我的(?:邮箱|邮件|账号)|\b(?:send|buy|login)\b/iu.test(trimmed)) return false;
  // Do not hijack sports or stock queries into general daily news.
  if (/(?:股票|股市|大盘|股价|NBA|CBA|英超|欧冠|西甲|意甲|德甲|中超|比分|赛果|天气)/iu.test(trimmed)) return false;

  const zhMatch = trimmed.match(
    /^\s*(?:(?:请问|请|帮我|麻烦|能否|能不能|可以|在网上|网上|联网|上网)\s*)*(?:(?:搜索|查询|查查|查|搜搜|搜|找找|找|看看|看|查看|了解|总结|梳理|汇报|播报)(?:一?下|一搜|一看)?\s*)?[:：]?\s*(?:今天|今日)(?:的)?(?:国内外|国内|国际|全球|中国|热门|重要|重大|最新|主要)?(?:有什么|有哪些|发生了?什么|都有什么)?(?:的)?(?:新闻|要闻|头条|热搜|资讯|大事|热点|时事|国际新闻|国内新闻)(?:吗|呢|啊|呀|汇总|摘要|速览|播报)?[？?。！!]?\s*$/u,
  );
  if (zhMatch) return true;

  const zhShort = trimmed.match(
    /^\s*(?:今日要闻|今日新闻|今天新闻|今天要闻|每日新闻|每日要闻|今日头条新闻)[？?。！!]?\s*$/u,
  );
  if (zhShort) return true;

  const enMatch = trimmed.match(
    /^\s*(?:(?:please|can you|could you)\s+)?(?:(?:search|check|get|show|fetch|find|summarize|give me)\s+)?(?:what(?:'s| is| are)\s+)?(?:the\s+)?(?:today(?:'s)?|daily)\s+(?:top\s+|latest\s+|major\s+|breaking\s+)?(?:news|headlines)(?:\s+today)?[?!.]?\s*$/i,
  );
  return Boolean(enMatch);
}

function normalizeHTTPS(raw) {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const candidate = trimmed.startsWith("http://") ? "https://" + trimmed.slice(7) : trimmed;
  const parsed = URL.parse(candidate);
  if (!parsed || parsed.protocol !== "https:" || parsed.username || parsed.password || parsed.port) return null;
  const host = parsed.hostname.toLowerCase().replace(/\.$/, "");
  const labels = host.split(".");
  if (labels.length < 2 || privateSuffixes.has(labels.at(-1)) || host.endsWith(".ts.net")) return null;
  return parsed.href;
}

function decodeEntities(value) {
  return String(value ?? "")
    .replace(/^<!\[CDATA\[([\s\S]*?)\]\]>$/u, "$1")
    .replace(/<[^>]+>/gu, " ")
    .replace(/&(amp|quot|apos|lt|gt|nbsp|#39|#x27);/giu, (_, key) => ({
      amp: "&",
      quot: '"',
      apos: "'",
      lt: "<",
      gt: ">",
      nbsp: " ",
      "#39": "'",
      "#x27": "'",
    }[key.toLowerCase()] ?? " "))
    .replace(/\s+/gu, " ")
    .trim();
}

function parseBeijingPublishedDate(raw, asOf) {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const isoLike = trimmed.match(/^(\d{4}-\d{2}-\d{2})(?:[ T](\d{2}:\d{2})(?::\d{2})?)?$/);
  if (asOf) {
    if (isoLike ? !isoLike[2] : !/(?:Z|[+-]\d\d:?\d\d| GMT| UTC)$/i.test(trimmed)) return null;
    const at = Date.parse(isoLike ? trimmed.replace(" ", "T") + "+08:00" : trimmed);
    if (!Number.isFinite(at) || at > +asOf) return null;
  }
  if (isoLike) {
    return {
      day: isoLike[1],
      display: isoLike[2] ? `${isoLike[1]} ${isoLike[2]}` : isoLike[1],
    };
  }
  const parsed = new Date(trimmed);
  if (Number.isNaN(parsed.getTime())) return null;
  const day = beijingDate(parsed);
  return { day, display: beijingDateTime(parsed) ?? day };
}

export function parseChinaNewsRSS(xml, today, sourceName = "中国新闻网", asOf) {
  if (typeof xml !== "string" || !/<rss[\s>]/i.test(xml)) return [];
  const items = [];
  for (const [, block] of xml.matchAll(/<item>([\s\S]*?)<\/item>/gi)) {
    const field = (tag) => block.match(new RegExp(`<${tag}[^>]*>([\\s\\S]*?)</${tag}>`, "i"))?.[1] ?? "";
    const url = normalizeHTTPS(decodeEntities(field("link")));
    const title = decodeEntities(field("title")).slice(0, 140);
    const pub = parseBeijingPublishedDate(decodeEntities(field("pubDate")), asOf);
    if (!url || !title || !pub || pub.day !== today) continue;
    const excerpt = decodeEntities(field("description")).slice(0, 220);
    items.push({
      title,
      url,
      excerpt: excerpt && excerpt !== title ? excerpt : "",
      publishedAt: pub.display,
      sourceName,
    });
  }
  return items;
}

export function parseCCTVNewsJSONP(text, today, sourceName = "央视新闻", asOf) {
  if (typeof text !== "string" || !text.trim()) return [];
  const start = text.indexOf("{");
  const end = text.lastIndexOf("}");
  if (start === -1 || end <= start) return [];
  let payload;
  try {
    payload = JSON.parse(text.slice(start, end + 1));
  } catch {
    return [];
  }
  const list = Array.isArray(payload?.data?.list) ? payload.data.list : [];
  const items = [];
  for (const row of list) {
    const url = normalizeHTTPS(row?.url);
    const title = decodeEntities(row?.title).slice(0, 140);
    const pub = parseBeijingPublishedDate(row?.focus_date, asOf);
    if (!url || !title || !pub || pub.day !== today) continue;
    const brief = decodeEntities(row?.brief).slice(0, 220);
    items.push({
      title,
      url,
      excerpt: brief && brief !== title ? brief : "",
      publishedAt: pub.display,
      sourceName,
    });
  }
  return items;
}

async function curlText(url, signal) {
  const { stdout } = await execFileAsync("/usr/bin/curl", [
    "--disable", "--fail", "--silent", "--show-error", "--location", "--max-redirs", "3",
    "--proto", "=https", "--max-time", "7", "--max-filesize", String(maxFeedBytes),
    "-A", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36",
    url,
  ], { signal, maxBuffer: maxFeedBytes, encoding: "utf8" });
  return stdout;
}

function dedupeAndInterleave(groups, limit = maxNewsItems) {
  const seenURLs = new Set();
  const seenTitles = new Set();
  const out = [];
  const queues = groups.map((group) => [...group]);
  let progressed = true;
  while (out.length < limit && progressed) {
    progressed = false;
    for (const queue of queues) {
      while (queue.length) {
        const item = queue.shift();
        const titleKey = item.title.replace(/[\s\p{P}]+/gu, "").toLowerCase();
        if (seenURLs.has(item.url) || !titleKey || seenTitles.has(titleKey)) continue;
        seenURLs.add(item.url);
        seenTitles.add(titleKey);
        out.push(item);
        progressed = true;
        break;
      }
      if (out.length >= limit) break;
    }
  }
  return out;
}

const defaultFeeds = [
  { name: "中国新闻网", url: "https://www.chinanews.com.cn/rss/importnews.xml", parser: parseChinaNewsRSS },
  { name: "央视新闻", url: "https://news.cctv.com/2019/07/gaiban/cmsdatainterface/page/world_1.jsonp?cb=world", parser: parseCCTVNewsJSONP },
  { name: "央视新闻", url: "https://news.cctv.com/2019/07/gaiban/cmsdatainterface/page/china_1.jsonp?cb=china", parser: parseCCTVNewsJSONP },
  { name: "中国新闻网", url: "https://www.chinanews.com.cn/rss/scroll-news.xml", parser: parseChinaNewsRSS },
];

export async function fetchDailyNews({ signal, now = new Date(), fetchText = curlText, searchBaidu, acceptSource } = {}) {
  const today = beijingDate(now);
  const settled = await Promise.allSettled(
    defaultFeeds.map(async (feed) => {
      const raw = await fetchText(feed.url, signal);
      const items = feed.parser(raw, today, feed.name, acceptSource ? now : undefined);
      return acceptSource ? items.filter(item => acceptSource(item, feed)) : items;
    }),
  );
  signal?.throwIfAborted();
  const groups = settled
    .filter((entry) => entry.status === "fulfilled" && entry.value.length > 0)
    .map((entry) => entry.value);
  let items = dedupeAndInterleave(groups, maxNewsItems);
  const providerSet = new Set(items.map((item) => item.sourceName));

  // If fixed feeds returned no verifiable today items, try Baidu Search API filtered strictly to today's Beijing date.
  if (!items.length && typeof searchBaidu === "function") {
    try {
      const baidu = await searchBaidu(`${today} 今日要闻 国内 国际新闻`, { signal });
      const matched = (baidu?.sources ?? [])
        .filter((row) => typeof row.excerpt === "string" && row.excerpt.startsWith(`[${today}]`))
        .slice(0, maxNewsItems)
        .map((row) => ({
          title: row.title,
          url: row.url,
          excerpt: row.excerpt.replace(new RegExp(`^\\[${today}\\]\\s*`), "").slice(0, 220),
          publishedAt: today,
          sourceName: "百度搜索 API",
        }));
      if (matched.length) {
        items = matched;
        providerSet.add("百度搜索 API");
      }
    } catch {
      signal?.throwIfAborted();
    }
  }

  const provider = providerSet.size ? [...providerSet].join(" / ") : "中国新闻网 / 央视新闻";
  const sources = items.map((item) => ({
    title: item.title,
    url: item.url,
    excerpt: `[${item.publishedAt} · ${item.sourceName}] ${item.excerpt || item.title}`.trim(),
    publishedAt: item.publishedAt,
    sourceName: item.sourceName,
  }));
  return {
    provider,
    kind: "daily_news",
    date: today,
    timezone: "Asia/Shanghai",
    sources,
    ...(sources.length ? {} : { emptyReason: "no_verified_today_news" }),
  };
}
