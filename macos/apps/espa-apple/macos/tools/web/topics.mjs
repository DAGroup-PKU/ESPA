// SPDX-License-Identifier: MIT
import { createHash } from "node:crypto";
import { isDeepStrictEqual } from "node:util";
import { fields, instant } from "./contracts.mjs";
import { providers } from "./providers.mjs";

const beijing = "Asia/Shanghai", eastern = "America/New_York";
const exchanges = [["000001.SS", beijing], ["^HSI", "Asia/Hong_Kong"], ["^GSPC", eastern]];
const chart = "https://query1.finance.yahoo.com/v8/finance/chart/";
const scoreboard = "https://site.api.espn.com/apis/site/v2/sports/basketball/nba/scoreboard?dates=";
const zones = new Map();
function dayAt(ms, timeZone) {
  if (!zones.has(timeZone)) zones.set(timeZone, new Intl.DateTimeFormat("en-CA", {
    timeZone, year: "numeric", month: "2-digit", day: "2-digit",
  }));
  return zones.get(timeZone).format(ms);
}

function requireValue(ok) {
  if (!ok) throw Error("Unverified topic material");
}

function time(value, zone, seconds = false) {
  const ms = seconds ? value * 1000 : instant(value);
  requireValue(Number.isFinite(ms));
  return { at: new Date(ms).toISOString().replace(".000Z", "Z"), day: dayAt(ms, zone) };
}

function label(text) {
  requireValue(typeof text === "string" && text.trim() && text.length <= 512 && text.isWellFormed() &&
    !/[\p{Cc}\p{Bidi_Control}<>]/u.test(text) && !text.trim().startsWith("[ESPA网络]"));
  return text.trim();
}

function plan(request) {
  requireValue(fields(request, ["lane", "day", "asOf", "symbol"]));
  const { lane, day, asOf, symbol } = request;
  const now = instant(asOf);
  const start = instant(day + "T00:00:00+08:00");
  requireValue(typeof day === "string" && Number.isFinite(start) && Number.isFinite(now) &&
    day <= dayAt(now, lane === "papers" ? "UTC" : lane === "stock" ? eastern : beijing));
  requireValue(lane === "stock" ? typeof symbol === "string" && /^[A-Z][A-Z0-9.-]{0,9}$/.test(symbol) :
    !Object.hasOwn(request, "symbol"));
  switch (lane) {
    case "news": return ["https://www.chinanews.com.cn/rss/importnews.xml"];
    case "papers": return ["https://huggingface.co/api/daily_papers?date=" + day];
    case "index":
      // Today's daily bar can still be moving, even after another exchange has closed.
      requireValue(exchanges.every(([, zone]) => day < dayAt(now, zone)));
      return exchanges.map(([id]) => chart + encodeURIComponent(id) + "?range=1mo&interval=1d");
    case "stock": return [chart + symbol + "?range=5d&interval=1d"];
    case "scores": {
      // A Beijing calendar day intersects two New York scoreboard days, including across DST changes.
      const dates = [start, start + 86400000 - 1].map(ms => dayAt(ms, eastern).replaceAll("-", ""));
      return [...new Set(dates)].map(date => scoreboard + date);
    }
    default: throw Error("Unsupported topic");
  }
}

export function topicFeeds(request) {
  try { return plan(request); }
  catch { return []; }
}

// Use only complete, re-authorized v1 captures. An endpoint or a search snippet alone proves no value.
function material(receipt, url, xml) {
  const { web, isError } = receipt;
  const { execution, evidence } = web;
  const { sources, documents, passages, truncated } = evidence;
  requireValue(web.version === 1 && web.operation === "web_fetch" && isError === false &&
    execution.outcome === "completed" && execution.matches === "hits" && execution.coverage === "complete" &&
    truncated === false && sources.length === 1 && documents.length === 1 && passages.length === 1);
  const [source] = sources, [doc] = documents, [p] = passages;
  requireValue(source.url === url && doc.final_url === url && doc.requested_url === url &&
    doc.capture_complete === true && doc.quality === "readable" && doc.parser_version === "document-1" &&
    (xml ? ["application/xml", "text/xml"].includes(doc.content_type) : doc.content_type === "application/json"));
  const { source_id, snapshot_id, evidence_id, text } = p;
  requireValue(source_id && snapshot_id && evidence_id && source_id === source.source_id &&
    source_id === doc.source_id && snapshot_id === doc.snapshot_id && p.kind === "document_excerpt" &&
    p.locator.block === 0 && p.locator.start === 0 && text.length <= 24000 &&
    p.locator.end === [...text].length && p.locator.end <= 12000 &&
    createHash("sha256").update(text).digest("hex") === doc.content_hash);
  return { data: xml ? text : JSON.parse(text),
    citation: { url, source_id, snapshot_id, evidence_id, hash: doc.content_hash } };
}

function news(body) {
  requireValue(/<channel>[\s\S]*<\/channel>/i.test(body));
  const feed = providers.bing.parse({ body });
  requireValue(!feed.reason);
  return feed.rows.map(({ title, publishedAt, url }) => {
    const link = new URL(url);
    const published = time(publishedAt, beijing);
    const path = /^\/[a-z]+\/(\d{4})\/(\d\d-\d\d)\/\d+\.shtml$/.exec(link.pathname);
    requireValue(link.origin === "https://www.chinanews.com.cn" && !link.username && !link.password &&
      !link.search && !link.hash && path && path[1] + "-" + path[2] === published.day);
    return { title: label(title), url, ...published, status: "published" };
  });
}

function papers(rows) {
  requireValue(Array.isArray(rows));
  return rows.map(({ title, paper }) => {
    const { id, upvotes, submittedOnDailyAt } = paper;
    const listed = time(submittedOnDailyAt, "UTC");
    requireValue(typeof id === "string" && /^\d{2}(?:0[1-9]|1[0-2])\.\d{4,5}$/.test(id) &&
      "20" + id.slice(0, 4) <= listed.day.slice(0, 7).replace("-", "") &&
      Number.isSafeInteger(upvotes) && upvotes >= 0);
    return { title: label(title), url: "https://huggingface.co/papers/" + id, ...listed,
      status: "listed", value: upvotes, unit: "votes" };
  }).sort((a, b) => b.value - a.value);
}

function market(data, request, index) {
  const stock = request.lane === "stock";
  const [symbol, zone] = stock ? [request.symbol, eastern] : exchanges[index];
  const { result, error } = data.chart;
  requireValue(!error && Array.isArray(result) && result.length === 1);
  const [{ meta, indicators, timestamp }] = result;
  requireValue(meta.symbol === symbol && meta.exchangeTimezoneName === zone);
  const base = "https://finance.yahoo.com/quote/" + encodeURIComponent(symbol) + "/";
  function observation(value, stamp) {
    requireValue(Number.isFinite(value) && value > 0 && Number.isSafeInteger(stamp) && stamp > 0);
    return { symbol, ...time(stamp, zone, true), status: stock ? "regular" : "close", value,
      unit: stock ? "USD" : "points", url: stock ? base : base + "history/" };
  }
  if (stock) {
    requireValue(meta.currency === "USD");
    if (meta.regularMarketTime === null && meta.regularMarketPrice === null) return [];
    const quote = observation(meta.regularMarketPrice, meta.regularMarketTime);
    requireValue(quote.day <= request.day);
    return [quote];
  }
  const { close } = indicators.quote[0];
  requireValue(Array.isArray(timestamp) && Array.isArray(close) && close.length === timestamp.length);
  return close.map((value, i) => observation(value, timestamp[i]));
}

function scores({ events }) {
  requireValue(Array.isArray(events));
  return events.map(event => {
    const when = time(event.date, beijing);
    const { id, competitions, links } = event;
    requireValue(typeof id === "string" && /^\d+$/.test(id) && competitions.length === 1);
    const { status, competitors } = competitions[0];
    const { state, completed } = status.type;
    const url = "https://www.espn.com/nba/game/_/gameId/" + id;
    requireValue(Array.isArray(competitors) && competitors.length === 2);
    const home = competitors.find(t => t.homeAway === "home");
    const away = competitors.find(t => t.homeAway === "away");
    requireValue(links.some(link => link.href === url));
    const names = [home, away].map(t => label(t.team.displayName));
    requireValue(names[0] !== names[1]);
    if (["pre", "in"].includes(state) && completed === false) {
      return { ...when, home: names[0], away: names[1], url, status: "pending" };
    }
    requireValue(state === "post" && completed === true);
    const value = [away, home].map(t => {
      requireValue(typeof t.score === "string" && /^(?:0|[1-9]\d{0,2})$/.test(t.score));
      return Number(t.score);
    });
    requireValue(value[0] !== value[1]);
    return { ...when, home: names[0], away: names[1], status: "final", value, unit: "points", url };
  });
}

function project(request, receipts) {
  const feeds = plan(request);
  const { lane, day, asOf } = request;
  requireValue(Array.isArray(receipts) && receipts.length === feeds.length);
  const citations = [], older = new Set(), unique = new Map();
  const now = instant(asOf);
  let pending = false;
  for (const [index, url] of feeds.entries()) {
    const { data, citation } = material(receipts[index], url, lane === "news");
    citations.push(citation);
    const items = lane === "news" ? news(data) : lane === "papers" ? papers(data) :
      lane === "scores" ? scores(data) : market(data, request, index);
    for (const item of items) {
      requireValue(instant(item.at) <= now);
      // Resolve conflicts before the date filter can hide a second identity for the same paper or game.
      const key = lane === "index" ? item.url + item.day : item.url;
      const existing = unique.get(key);
      if (existing) {
        requireValue(isDeepStrictEqual(existing.item, item));
        existing.refs.add(index);
      } else unique.set(key, { item, refs: new Set([index]) });
    }
  }
  const items = [], references = [];
  for (const entry of unique.values()) {
    const { item } = entry;
    if (item.day < day) { older.add(item.day); continue; }
    if (item.day > day) continue;
    if (item.status === "pending") { pending = true; continue; }
    items.push(item);
    references.push([...entry.refs]);
  }
  const partial = pending || lane === "index" && items.length !== feeds.length;
  const state = items.length ? (partial ? "partial" : "hits") :
    pending ? "pending" : older.size ? "stale" : "empty";
  return { state, items, older: [...older].sort(), citations, references };
}

export function projectTopic(request, receipts) {
  try { return project(request, receipts); }
  catch { return { state: "unavailable", items: [], older: [], citations: [], references: [] }; }
}
