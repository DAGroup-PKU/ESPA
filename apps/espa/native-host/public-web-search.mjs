// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { search, fetchPage } from "../../espa-apple/server/espa/web-tools.mjs";
import { recordToolTraffic } from "./tool-traffic.mjs";

import { setTimeout as delay } from "node:timers/promises";

export const publicWebSearchProvider = Object.freeze({ id: "mwmbl", name: "Mwmbl", host: "api.mwmbl.org" });

const endpoint = `https://${publicWebSearchProvider.host}/api/v2/search/`;
const maxURLBytes = 2048;
const maxResponseBytes = 256 * 1024;
const dailyPaperLimit = 100;
const maxSources = 5;
const privateSuffixes = new Set(["localhost", "local", "internal", "intranet", "lan", "home", "corp", "invalid", "test", "example", "onion"]);
const untrustedControl = /[\p{Cc}\p{Bidi_Control}]/u;
const utf8 = new TextDecoder("utf-8", { fatal: true });

export function searchError(code) {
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

function sourcesFrom(results, excerptBytes = 240) {
  const sources = [];
  const seen = new Set();
  for (const row of results) {
    const url = publicSourceURL(row?.url);
    const title = cleanText(row?.title, 160);
    if (!url || !title || seen.has(url)) continue;
    seen.add(url);
    sources.push({ title, url, excerpt: cleanText(row.content, excerptBytes) });
    if (sources.length === maxSources) break;
  }
  return sources;
}

async function boundedBytes(response, limit) {
  const length = Number(response.headers.get("content-length"));
  if (!response.body || length > limit) {
    void response.body?.cancel().catch(() => {});
    throw searchError("native_web_search_unavailable");
  }
  const chunks = [];
  let bytes = 0;
  try {
    for await (const chunk of response.body) {
      bytes += chunk.byteLength;
      if (bytes > limit) throw searchError("native_web_search_unavailable");
      chunks.push(chunk);
    }
  } finally {
    recordToolTraffic(0, bytes);
  }
  return Buffer.concat(chunks, bytes);
}

export async function fetchSearchBytes(url, accept, { signal, fetchImpl = globalThis.fetch } = {}, limit = maxResponseBytes) {
  // Only retry the same idempotent lookup, under the original consent and cancellation signal.
  for (let attempt = 0; ; attempt++) {
    signal?.throwIfAborted();
    const timeout = AbortSignal.timeout(7000);
    const attemptSignal = signal ? AbortSignal.any([signal, timeout]) : timeout;
    try {
      const response = await fetchImpl(url, {
        method: "GET", redirect: "error", credentials: "omit", headers: { Accept: accept }, signal: attemptSignal,
      });
      if (response.status !== 200) {
        void response.body?.cancel().catch(() => {});
        if ([408, 502, 503, 504].includes(response.status)) throw new Error("transient_status");
        throw searchError(response.status === 429 ? "native_web_search_rate_limited" : "native_web_search_unavailable");
      }
      const type = response.headers.get("content-type")?.split(";", 1)[0].trim().toLowerCase();
      if (!accept.split(", ").includes(type)) {
        void response.body?.cancel().catch(() => {});
        throw searchError("native_web_search_unavailable");
      }
      const bytes = await boundedBytes(response, limit);
      attemptSignal.throwIfAborted();
      return bytes;
    } catch (error) {
      signal?.throwIfAborted();
      if (error.code?.startsWith?.("native_web_search_")) throw error;
      if (attempt > 0 || error.cause?.message === "unexpected redirect") throw searchError("native_web_search_unavailable");
      await delay(200, undefined, { signal }).catch(err => { signal?.throwIfAborted(); throw err; });
    }
  }
}

function countRequests(traffic) {
  for (const {sent, received} of traffic) recordToolTraffic(sent, received);
}

export async function searchAcrossProviders(value, options = {}) {
  const query = normalizeWebSearchQuery(value);
  const {rows, traffic} = await search(query, options);
  countRequests(traffic);
  options.signal?.throwIfAborted();
  const sources = sourcesFrom(rows.map(row => ({...row, content:row.excerpt})), 720);
  if (!sources.length) throw searchError(traffic.some(t => t.status >= 200 && t.status < 300) ?
    "native_web_search_no_results" : "native_web_search_unavailable");
  return {provider:[...new Set(rows.map(row => row.provider))].join("、"), sources};
}

export async function readPublicPage(url, options = {}) {
  const page = await fetchPage(url, options);
  countRequests(page.traffic);
  options.signal?.throwIfAborted();
  if (page.error || !page.text) throw searchError(page.traffic.length ? "native_browser_network_unavailable" : "native_browser_navigation_rejected");
  return {url:page.url, title:page.title || page.url, text:page.text.slice(0,12000)};
}

export async function searchPublicWeb(value, options) {
  const query = normalizeWebSearchQuery(value);
  if (options?.provider === "so360") {
    const url = new URL("https://www.so.com/s");
    url.searchParams.set("q",query);
    const page = await fetchSearchBytes(url,"text/html",options,1536 * 1024);
    const html = utf8.decode(page);
    const rows = [];
    for (const block of html.split(/<li\b/i).slice(1)) {
      const head = block.slice(0, block.indexOf(">"));
      if (!/\bdata-result-type=["'](?:normal|richsum)["']/i.test(head)) continue;
      const item = block.split(/<\/li>/i,1)[0];
      const heading = /<h3\b[^>]*>\s*<a\b([^>]*)>([\s\S]*?)<\/a>\s*<\/h3>/i.exec(item);
      if (!heading) continue;
      const link = /\sdata-mdurl=["']([^"']+)["']/i.exec(heading[1]) ?? /\shref=["']([^"']+)["']/i.exec(heading[1]);
      const publisher = link && publicSourceURL(resultText(link[1]));
      if (!publisher) continue;
      const url = new URL(publisher);
      if (/(?:^|\.)so\.com$/i.test(url.hostname) &&
          !(url.hostname === "baike.so.com" && url.pathname.startsWith("/doc/"))) continue;
      const description = /<p\b[^>]*class=["']res-desc\b[^"']*["'][^>]*>([\s\S]*?)<\/p>/i.exec(item);
      let content = description?.[1];
      if (!content) {
        const date = /<span\b[^>]*class=["']g-c-gray["'][^>]*>([\s\S]*?)<\/span>/i.exec(item);
        const snippet = /<span\b[^>]*\bdata-result-summary(?=[\s=>])[^>]*>([\s\S]*?)<\/span>/i.exec(item);
        content = (date?.[1] ?? "") + (snippet?.[1] ?? "");
      }
      rows.push({title:resultText(heading[2]),url:url.href,content:resultText(content)});
    }
    const sources = sourcesFrom(rows,720);
    if (!sources.length) {
      const empty = rows.length || /未找到.{0,20}(?:结果|网页)|没有找到.{0,20}(?:结果|网页)/u.test(html);
      throw searchError(empty ? "native_web_search_no_results" : "native_web_search_unavailable");
    }
    return {provider:"360搜索",sources};
  }
  const url = new URL(endpoint);
  url.searchParams.set("q", query);
  const bytes = await fetchSearchBytes(url, "application/json", options);
  let data;
  try {
    data = JSON.parse(utf8.decode(bytes));
  } catch {
    throw searchError("native_web_search_unavailable");
  }
  if (!Array.isArray(data?.results)) throw searchError("native_web_search_unavailable");
  const sources = sourcesFrom(data.results);
  if (!sources.length) throw searchError("native_web_search_no_results");
  return { provider: publicWebSearchProvider.name, sources };
}

function resultText(fragment) {
  const entities = {amp:"&",lt:"<",gt:">",quot:'"',apos:"'",nbsp:" "};
  return fragment.replace(/<[^>]*>/g,"").replace(/&(amp|lt|gt|quot|apos|nbsp|#\d{1,7}|#x[\da-f]{1,6});/gi, (_,entity) => {
    if (entity[0] !== "#") return entities[entity.toLowerCase()];
    const code = entity[1].toLowerCase() === "x" ? parseInt(entity.slice(2),16) : Number(entity.slice(1));
    return code > 0 && code <= 0x10ffff && !(code >= 0xd800 && code <= 0xdfff) ? String.fromCodePoint(code) : "";
  });
}

const shanghaiDate = new Intl.DateTimeFormat("sv-SE", {timeZone:"Asia/Shanghai"});
const paperDateToken = /\b\d{4}-\d\d-\d\d\b|(?:这|本|上|下)?(?:周|星期|礼拜)[一二三四五六日天]|(?:(?:this|last|next)\s+)?(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b|day before yesterday|前天|前日|昨日|昨天|今日|今天|yesterday|today/i;
const englishWeekdays = ["monday","tuesday","wednesday","thursday","friday","saturday","sunday"];
const paperRetry = /^(?:你|请|麻烦你|帮我)?(?:再|重新)(?:查阅|查询|查|搜索|搜|试)(?:一[次下遍]|试)?$|^重试$|^(?:check|search|look it up|try) again$/i;

function isPaperTopic(query) {
  return /hugging\s*face|\bHF\b/i.test(query) && /论文|papers?/i.test(query);
}

function resolvePaperDate(token, now) {
  if (/^\d/.test(token)) {
    return Number.isFinite(Date.parse(token)) && new Date(token).toISOString().startsWith(token) ? token : null;
  }
  const date = new Date(shanghaiDate.format(now));
  let offset = 0;
  const cnDay = token.match(/(?:周|星期|礼拜)([一二三四五六日天])$/);
  const weekday = cnDay ? "一二三四五六日".indexOf(cnDay[1].replace("天","日")) : englishWeekdays.indexOf(token.toLowerCase().split(/\s+/).at(-1));
  if (weekday >= 0) {
    const week = /^(上|last)/i.test(token) ? -1 : /^(下|next)/i.test(token) ? 1 : 0;
    offset = week * 7 + weekday - (date.getUTCDay() + 6) % 7;
  } else if (/前天|前日|day before/i.test(token)) offset = -2;
  else if (/昨日|昨天|yesterday/i.test(token)) offset = -1;
  date.setUTCDate(date.getUTCDate() + offset);
  return date.toISOString().slice(0,10);
}

export function dailyPaperDate(query, now = new Date()) {
  if (!isPaperTopic(query)) return null;
  const token = query.match(/\b\d{4}-\d\d-\d\d\b/)?.[0] || query.match(paperDateToken)?.[0];
  if (token) return resolvePaperDate(token, now);
  return /每日|最新|latest|daily papers?/i.test(query) ? shanghaiDate.format(now) : null;
}

export function dailyPaperTurnDate(messages, now = new Date()) {
  let correction;
  for (let i = messages.length - 1; i >= 0; i--) {
    const {role,content} = messages[i];
    if (role !== "user") continue;
    const text = Array.isArray(content) ? content.find(part => part.type === "text")?.text : content;
    if (!text) return null;
    if (isPaperTopic(text)) return correction ? resolvePaperDate(correction, now) : dailyPaperDate(text, now);
    // Only a date correction or an explicit retry continues the preceding paper lookup.
    const followup = text.trim().replace(/^(?:抱歉|不好意思|sorry)[，,、\s]*/i,"")
      .replace(/^(?:我(?:是说|指的是)|查一下|请查|I meant|I mean)\s*/i,"").replace(/[。！？!?.\s]+$/u,"").replace(/(?:的|呢|的呢)$/u,"").trim();
    if (paperRetry.test(followup)) continue;
    const token = followup.match(paperDateToken)?.[0];
    if (!token || token !== followup) return null;
    correction ??= token;
  }
  return null;
}

async function dailyEdition(date, options) {
  const bytes = await fetchSearchBytes("https://huggingface.co/api/daily_papers?limit=" + dailyPaperLimit + "&date=" + date,
    "application/json", options, 2 * 1024 * 1024);
  let rows;
  try {
    rows = JSON.parse(utf8.decode(bytes));
  } catch {
    throw searchError("native_web_search_unavailable");
  }
  if (!Array.isArray(rows)) throw searchError("native_web_search_unavailable");
  const sources = rows.filter(row => /^\d{4}\.\d{4,5}$/.test(row?.paper?.id) &&
    (row.paper.submittedOnDailyAt == null || String(row.paper.submittedOnDailyAt).slice(0,10) === date))
    .map(({paper}) => ({title:cleanText(paper.title,240),url:"https://huggingface.co/papers/"+paper.id,excerpt:cleanText(paper.summary,360)}))
    .filter(item => item.title);
  if (rows.length && !sources.length) throw searchError("native_web_search_unavailable");
  return {provider:"Hugging Face Daily Papers", date, count:sources.length, mayHaveMore:rows.length >= dailyPaperLimit, sources,
    page:"https://huggingface.co/papers/date/"+date};
}

export async function searchDailyPapers(date, options) {
  const edition = await dailyEdition(date, options);
  if (edition.sources.length) return edition;
  // A weekend can have an empty dated feed while Friday's edition is available.
  for (let offset = 1; offset <= 3; offset++) {
    const priorDate = new Date(Date.parse(date) - offset * 86400000).toISOString().slice(0,10);
    try {
      const previous = await dailyEdition(priorDate, options);
      if (previous.sources.length) return {...edition, previous};
    } catch (error) {
      options?.signal?.throwIfAborted();
      return edition;
    }
  }
  return edition;
}
