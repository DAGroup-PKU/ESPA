// SPDX-License-Identifier: MIT
import { searchAPIs } from "./search-apis.mjs";

const entities = { amp: "&", quot: '"', apos: "'", lt: "<", gt: ">", nbsp: " ", "#39": "'", ensp: " ", emsp: " ", middot: "·", hellip: "…", mdash: "—", ldquo: "“", rdquo: "”" };
export function decodeEntities(text) {
  return text.replace(/&(#x[0-9a-f]+|#\d+|[a-z]+\d*);/gi, (all, key) => {
    if (key[0] === "#") {
      const code = key[1] === "x" || key[1] === "X" ? parseInt(key.slice(2), 16) : parseInt(key.slice(1), 10);
      return Number.isFinite(code) && code > 0 && code < 0x110000 ? String.fromCodePoint(code) : "";
    }
    return Object.hasOwn(entities, key.toLowerCase()) ? entities[key.toLowerCase()] : all;
  });
}
export const stripTags = (html) => decodeEntities(String(html ?? "").replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, "$1").replace(/<[^<>]+>/g, ""))
  .replace(/\s+/g, " ").trim();

export function publicURL(raw) {
  try {
    const url = new URL(String(raw).trim());
    if (!["http:", "https:"].includes(url.protocol) || url.username || url.password || !url.hostname) return null;
    return url.href;
  } catch { return null; }
}

export function decodeBody(buffer, contentType = "") {
  if (typeof buffer === "string") return buffer;
  let charset = /charset\s*=\s*["']?([\w-]+)/i.exec(contentType)?.[1];
  if (!charset) charset = /<meta[^>]+charset=["']?([\w-]+)/i.exec(buffer.subarray(0, 4096).toString("latin1"))?.[1];
  try { return new TextDecoder((charset || "utf-8").toLowerCase().replace(/^gb2312$/, "gbk"), { fatal: false }).decode(buffer); }
  catch { return buffer.toString("utf8"); }
}

function publication(value) {
  if (typeof value !== "string") return;
  const match = /^(\d{4}-\d\d-\d\d)(?:[T ](?:[01]\d|2[0-3]):[0-5]\d(?::[0-5]\d(?:\.\d+)?)?(Z|[+-]\d\d:\d\d)?)?$/.exec(value);
  if (!match) return;
  const [, day, zone] = match;
  const date = new Date(day);
  if (!Number.isFinite(date.valueOf()) || date.toISOString().slice(0, 10) !== day) return;
  if (!zone) return day;
  const instant = value.replace(" ", "T");
  return Number.isFinite(Date.parse(instant)) ? instant : undefined;
}

function languageOf({ language, excerpt }) {
  const tag = language ?? /(?:^|\s)lang=([a-z]{2,8}(?:-[\da-z]{1,8})*)(?=\s|$)/i.exec(excerpt)?.[1];
  if (typeof tag !== "string") return;
  try { return Intl.getCanonicalLocales(tag)[0]; } catch { return; }
}

function jsonRows(text, baidu) {
  let data;
  try { data = JSON.parse(text); } catch { return null; }
  if (data?.error || data?.error_code || data?.error_msg || data?.success === false) return null;
  const list = baidu ? data?.references ?? data?.results ?? data?.data?.references
    : Array.isArray(data) ? data : data?.results;
  if (!Array.isArray(list) || list.some(row => !row || typeof row !== "object" || Array.isArray(row))) return null;
  const string = value => typeof value === "string" ? value : "";
  const tokens = value => Array.isArray(value) ? value.map(t => string(t?.value)).join("") : string(value);
  return list.map(row => ({
    title: stripTags(baidu ? string(row.title) : tokens(row.title)),
    url: publicURL(string(row.url)),
    excerpt: stripTags(baidu ? string(row.content || row.snippet || row.summary) : tokens(row.extract)),
    language: row.language ?? row.lang,
    ...(baidu && { date: typeof row.date === "string" ? row.date.slice(0, 10) : undefined,
      publishedAt: publication(row.date) }),
  }));
}

function rssDate(raw) {
  const match = /^(?:[a-z]{3},\s*)?(\d{1,2}) ([a-z]{3}) (\d{4}) (\d\d:\d\d(?::\d\d)?) (GMT|UTC|[+-]\d{4})$/i.exec(raw);
  if (!match) return publication(raw);
  const [, day, name, year, time, offset] = match;
  const month = "jan feb mar apr may jun jul aug sep oct nov dec".split(" ").indexOf(name.toLowerCase()) + 1;
  const zone = offset.length === 3 ? "Z" : offset.slice(0, 3) + ":" + offset.slice(3);
  const iso = [year, String(month).padStart(2, "0"), day.padStart(2, "0")].join("-") + "T" + time + zone;
  if (publication(iso)) return new Date(iso).toISOString();
}

// Validate nesting before counting items. A truncated feed is not an empty channel.
function bingRows(text) {
  const xml = text.replace(/<!--[\s\S]*?-->/g, "").trim().replace(/^<\?xml[^>]*\?>\s*/i, "");
  if (!/^<rss[\s>]/i.test(xml) || !/<\/rss>$/i.test(xml)) return null;
  const stack = [];
  let channels = 0, count = 0;
  for (const [token, closing, tag, single] of xml.matchAll(/<!\[CDATA\[[\s\S]*?\]\]>|<(\/?)([\w:.-]+)(?:\s+[^<>]*?)?(\/?)>|</g)) {
    if (token === "<") return null;
    if (!tag) continue;
    const name = tag.toLowerCase();
    if (closing) {
      if (stack.pop() !== name) return null;
      continue;
    }
    if (name === "error" || (name === "channel" && (single || stack.length !== 1))) return null;
    if (name === "channel") channels++;
    if (name === "item") count++;
    if (!single) stack.push(name);
  }
  if (stack.length || channels > 1 || (!count && channels !== 1)) return null;
  const rows = [];
  for (const [, item] of xml.matchAll(/<item(?:\s[^>]*)?>([\s\S]*?)<\/item>/gi)) {
    const field = name => stripTags(item.match(new RegExp("<" + name + ">([\\s\\S]*?)</" + name + ">", "i"))?.[1]);
    const publishedAt = rssDate(field("pubDate"));
    rows.push({ title: field("title"), url: publicURL(field("link")), excerpt: field("description"),
      date: publishedAt?.slice(0, 10), publishedAt, language: field("language") || undefined });
  }
  return rows.length === count ? rows : null;
}

// 360 can put the date in a span before the actual text of the description.
// A date label on its own is a lead, not an excerpt that can stop fallback.
function description360(block) {
  const html = /<(p|div|span)\b[^>]*\sclass=["'][^"']*res-desc[^"']*["'][^>]*>([\s\S]*?)<\/\1>/i.exec(block)?.[2]
    ?? /<div\b[^>]*\sclass=["'][^"']*res-rich[^"']*["'][^>]*>([\s\S]*?)<\/div>/i.exec(block)?.[1];
  const text = stripTags(html);
  return /^(?:\d+(?:秒|分钟|小时|天|周|个月|年)前|(?:\d{4}年)?\d{1,2}月\d{1,2}日|今天|昨天)\s*[-–—]?$/.test(text) ? "" : text;
}

function htmlRows(text, so360) {
  const html = text.replace(/<!--[\s\S]*?(?:-->|$)|<(script|style|template)\b[^>]*>[\s\S]*?(?:<\/\1>|$)/gi, "");
  const blocks = html.split(so360 ? /<li\b[^>]*\sclass=["'][^"']*\bres-list\b[^"']*["']/i
    : /<div\b[^>]*\sclass=["'][^"']*\b(?:vrwrap|rb)\b[^"']*["']/i).slice(1);
  if (!blocks.length) {
    const empty = so360 ? /<div\b[^>]*\sclass=["']no-result["'][^>]*>\s*未找到相关结果\s*<\/div>/i
      : /<div\b[^>]*\sclass=["']no-results["'][^>]*>\s*没有找到相关结果\s*<\/div>/i;
    return empty.test(html) ? [] : null;
  }
  const rows = [];
  for (const block of blocks) {
    const anchor = /<h3\b[^>]*>[\s\S]*?<a\b([^>]*)>([\s\S]*?)<\/a>/i.exec(block);
    if (!anchor) return null;
    const real = so360 ? /\sdata-mdurl=["']([^"']+)["']/i.exec(anchor[1])?.[1] : undefined;
    let href = decodeEntities(real ?? /\shref=["']([^"']+)["']/i.exec(anchor[1])?.[1] ?? "");
    if (!so360 && href.startsWith("/")) href = "https://www.sogou.com" + href;
    const excerpt = so360 ? description360(block) :
      stripTags(/<(?:p|div)\b[^>]*\sclass=["'][^"']*(?:str_info|space-txt|str-text|text-layout)[^"']*["'][^>]*>([\s\S]*?)<\/(?:p|div)>/i.exec(block)?.[1]);
    rows.push({ title: stripTags(anchor[2]), url: publicURL(href), excerpt,
      language: /\slang=["']([^"']+)["']/i.exec(anchor[1])?.[1] });
  }
  return rows;
}

function parseResponse({ body, contentType }, read) {
  const text = decodeBody(body ?? "", contentType);
  if (/^\s*</.test(text) && !/^\s*(?:<\?xml[^>]*>\s*)?<rss\b/i.test(text) &&
      /<(?:form|input|iframe)\b[^>]*(?:captcha|challenge)|<title>\s*(?:安全验证|人机验证|验证码|captcha|verify you are human)\s*<\/title>/i.test(text)) {
    return { rows: [], reason: "challenge" };
  }
  const rows = read(text);
  if (!rows || (rows.length && rows.every(row => !row.title && !row.url))) return { rows: [], reason: "parse_error" };
  for (const row of rows) row.language = languageOf(row);
  return { rows };
}

// A requested result count is separate from the hard filters enforced locally.
const defaults = { nativeFilters: Object.freeze([]), requiresKey: false, maxResults: null, content: "snippet", costMethod: null };
const baiduLimit = 8;
export const providers = {
  ...searchAPIs({ defaults, publicURL, stripTags, publication, rssDate, decodeBody }),
  baidu: {
    ...defaults, name: "百度搜索", site: "qianfan.baidubce.com", requiresKey: true, maxResults: baiduLimit,
    request(query, { baiduKey } = {}) {
      if (typeof baiduKey !== "string" || !baiduKey.trim() || /[\x00-\x1f\x7f]/.test(baiduKey)) return null;
      return {
        url: "https://qianfan.baidubce.com/v2/ai_search/web_search", method: "POST",
        headers: ["Authorization: Bearer " + baiduKey.trim(), "Content-Type: application/json", "Accept: application/json"],
        body: JSON.stringify({ messages: [{ role: "user", content: query }], search_source: "baidu_search_v2",
          resource_type_filter: [{ type: "web", top_k: baiduLimit }] }),
      };
    },
    parse: response => parseResponse(response, text => jsonRows(text, true)),
  },
  bing: {
    ...defaults, name: "必应中国", site: "cn.bing.com",
    request: query => ({ url: "https://cn.bing.com/search?format=rss&ensearch=0&mkt=zh-CN&q=" + encodeURIComponent(query) }),
    parse: response => parseResponse(response, bingRows),
  },
  so360: {
    ...defaults, name: "360 搜索", site: "www.so.com",
    request: query => ({ url: "https://www.so.com/s?q=" + encodeURIComponent(query) }),
    parse: response => parseResponse(response, text => htmlRows(text, true)),
  },
  sogou: {
    ...defaults, name: "搜狗搜索", site: "www.sogou.com",
    request: query => ({ url: "https://www.sogou.com/web?query=" + encodeURIComponent(query) }),
    parse: response => parseResponse(response, text => htmlRows(text, false)),
  },
  mwmbl: {
    ...defaults, name: "Mwmbl", site: "api.mwmbl.org",
    request: query => ({ url: "https://api.mwmbl.org/search?s=" + encodeURIComponent(query), headers: ["Accept: application/json"] }),
    parse: response => parseResponse(response, text => jsonRows(text, false)),
  },
};

function legacyRows(provider, body) {
  return provider.parse({ body }).rows.map(({ publishedAt, language, ...row }) => row);
}
export const parseBaidu = json => legacyRows(providers.baidu, json);
export const parseBingRSS = xml => legacyRows(providers.bing, xml);
export const parse360 = html => legacyRows(providers.so360, html);
export const parseSogou = html => legacyRows(providers.sogou, html);
export const parseMwmbl = json => legacyRows(providers.mwmbl, json);
