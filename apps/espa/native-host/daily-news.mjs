// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { fetchSearchBytes, searchError } from "./public-web-search.mjs";

const dateInShanghai = new Intl.DateTimeFormat("sv-SE", { timeZone: "Asia/Shanghai" });
const rssURL = "https://www.chinanews.com.cn/rss/importnews.xml";
const worldURL = "https://news.cctv.com/2019/07/gaiban/cmsdatainterface/page/world_1.jsonp";
const entities = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: " " };
const decoder = new TextDecoder("utf-8", { fatal: true });

export function isDailyNewsRequest(value) {
  if (typeof value !== "string" || value.length > 240) return false;
  const q = value.normalize("NFKC").toLowerCase().trim()
    .replace(/^(?:(?:请|帮我|麻烦你?)\s*)*(?:查找|查询|查阅|搜索|搜一搜|搜搜|搜|找一找|找找|找)(?:一下)?\s*/u, "");
  if (!/(?:新闻|要闻|头条|快讯|\b(?:news|headlines)\b)/u.test(q) ||
      !/(?:今天|今日|当日|最新|最近|近期|突发|快讯|要闻|头条|\b(?:today|recent|latest|breaking|headlines)\b)/u.test(q)) return false;
  // Only preselect a general roundup. Leave named topics, publishers, historical dates and translation requests intact.
  return !q.replace(/(?:请问|请|帮我|给我|用|以|中文|英文|简要|简单|简短|总结|概括|汇总|整理|播报|介绍|列出|看看|查查|查|一下|有哪些|有什么|的|今天|今日|当日|最新|最近|近期|突发|重大|热点|全球|新闻|头条|快讯|要闻)|\b(?:what['’]s|what|are|the|give|me|please|check|summari[sz]e|summary|of|in|chinese|english|today(?:['’]s)?|recent|latest|world|global|top|breaking|news|headlines|roundup)\b|[\s?!.，。！？,]/gu, "");
}

export function isWeChatNewsRequest(value) {
  if (typeof value !== "string" || value.length > 480) return false;
  // Classify the lookup alone. The delivery clause contains a private destination.
  const delivery = /(?:[，,。;；]\s*(?:然后|并且|并|再)?|然后|并且|并|再)\s*(?:(?:转发|发送|发)(?:给|到|至)\s*(?:我(?:的)?)?\s*(?:微信|WeChat)|(?:通过|用)?(?:微信|WeChat)(?:转发|发送|发)(?:给|到))|\s+(?:and|then)\s+send\b[^\n]{0,140}\bwechat\b/iu.exec(value);
  return Boolean(delivery && isDailyNewsRequest(value.slice(0,delivery.index)));
}

// For a plain request to forward headlines, copy names and article URLs from the feed to the reviewed draft.
export function weChatHeadlines(request, sources, contact) {
  if (!isWeChatNewsRequest(request) || typeof contact !== "string" || !contact ||
      /翻译|译成|英文|总结|概括|简评|摘要|summari[sz]e|english/i.test(request)) return null;
  const end = request.trim().replace(/[”’」』"'。.!！\s]+$/u, "");
  if (!end.endsWith(contact)) return null;
  const lines = [];
  for (const { title, url } of sources) {
    const line = title + " " + url;
    if ([...lines, line].join(" ｜ ").length > 1024) break;
    lines.push(line);
  }
  return lines.length ? lines.join(" ｜ ") : null;
}

function plainText(value, limit) {
  if (typeof value !== "string") return "";
  return value.replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, "$1")
    .replace(/&(amp|lt|gt|quot|apos|nbsp|#\d{1,7}|#x[\da-fA-F]{1,6});/g, (_, entity) => {
      if (entity[0] !== "#") return entities[entity];
      const code = entity[1] === "x" ? parseInt(entity.slice(2), 16) : Number(entity.slice(1));
      return code > 0 && code <= 0x10ffff && !(code >= 0xd800 && code <= 0xdfff) ? String.fromCodePoint(code) : "";
    }).replace(/<[^>]*>/g, " ").replace(/[\p{Cc}\p{Bidi_Control}\s]+/gu, " ").trim().slice(0, limit);
}

function chinaNews(rss) {
  if (!/<rss\b/i.test(rss) || !/<\/rss>\s*$/i.test(rss)) throw searchError("native_web_search_unavailable");
  return Array.from(rss.matchAll(/<item>([\s\S]*?)<\/item>/g), ([, item]) => {
    const field = tag => item.match(new RegExp("<" + tag + ">([\\s\\S]*?)</" + tag + ">"))?.[1];
    const date = field("pubDate")?.trim();
    return { title: field("title"), excerpt: field("description"), url: field("link")?.trim(),
      time: /(?:[+-]\d{4}|GMT|UTC)$/i.test(date || "") ? Date.parse(date) : NaN };
  });
}

function cctvNews(jsonp) {
  const match = /^\s*world\(([\s\S]*)\);?\s*$/.exec(jsonp);
  const data = match && JSON.parse(match[1]).data?.list;
  if (!Array.isArray(data)) throw searchError("native_web_search_unavailable");
  return data.map(item => {
    const stamp = item?.focus_date;
    return { title: item?.title, excerpt: item?.brief, url: item?.url,
      time: /^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d$/.test(stamp || "") ? Date.parse(stamp.replace(" ", "T") + "+08:00") : NaN };
  });
}

const feeds = [
  { name: "中国新闻网", url: rssURL, accept: "text/xml, application/xml, application/rss+xml", parse: chinaNews,
    article: /^https:\/\/www\.chinanews\.com\.cn\/[\w-]+\/\d{4}\/\d\d-\d\d\/\d+\.shtml$/ },
  { name: "央视新闻", url: worldURL, accept: "text/html, application/javascript, text/javascript, application/json", parse: cctvNews,
    article: /^https:\/\/news\.cctv\.com\/\d{4}\/\d\d\/\d\d\/ARTI\w+\.shtml$/ },
];

export async function readDailyNews({ signal, fetchImpl, now = new Date() } = {}) {
  const day = dateInShanghai.format(now);
  const results = await Promise.allSettled(feeds.map(async feed => {
    const bytes = await fetchSearchBytes(new URL(feed.url), feed.accept, { signal, fetchImpl });
    return feed.parse(decoder.decode(bytes)).filter(item =>
      feed.article.test(item.url) && Number.isFinite(item.time) && item.time <= now.getTime() &&
      dateInShanghai.format(item.time) === day).sort((a, b) => b.time - a.time).flatMap(item => {
      const title = plainText(item.title, 150);
      const excerpt = plainText(item.excerpt, 190);
      if (!title || !excerpt) return [];
      const time = new Date(item.time + 8 * 3600_000).toISOString().slice(11, 16);
      return [{ title, url: item.url, excerpt: `${feed.name} · 发布于 ${day} ${time}（北京时间）。${excerpt}` }];
    });
  }));
  signal?.throwIfAborted();
  const lists = results.filter(row => row.status === "fulfilled").map(row => row.value);
  if (!lists.length) throw searchError("native_web_search_unavailable");

  const sources = [];
  const titles = new Set(), urls = new Set();
  for (let i = 0; sources.length < 6 && lists.some(list => i < list.length); i++) {
    for (const list of lists) {
      const item = list[i];
      if (!item || sources.length === 6 || titles.has(item.title) || urls.has(item.url)) continue;
      titles.add(item.title);
      urls.add(item.url);
      sources.push(item);
    }
  }
  if (!sources.length) throw searchError("native_news_no_current_articles");
  return { provider: [...new Set(sources.map(source => source.excerpt.split(" · ")[0]))].join("、"), sources };
}
