// SPDX-License-Identifier: MIT
import { citationChars, usefulResult } from "./search-policy.mjs";
import { strictInstant } from "./time-window.mjs";

const limit = 6;
const failure = (reason = "parse_error") => ({ rows: [], reason });
const object = value => value !== null && typeof value === "object" && !Array.isArray(value);

// Classify error envelopes only. A news snippet can itself be about API quotas.
function errorReason(message, fallback = "http_error") {
  const text = (Array.isArray(message) ? message : [message]).flatMap(field =>
    object(field) ? [field.code, field.message, field.error, field.detail] : [field]
  ).filter(value => typeof value === "string" || typeof value === "number").join(" ");
  if (/\b429\b|rate[ _-]?limit|too many requests|quota|(?:usage|search|request|daily|monthly|keyless)[ _-]?limit|limit (?:reached|exceeded)|insufficient credits|out of credits/i.test(text)) return "rate_limited";
  if (/captcha|verify you are human|人机验证|安全验证/i.test(text)) return "challenge";
  return fallback;
}

function parseJSON(text) {
  try { return JSON.parse(text); } catch { return null; }
}

function apiError(data) {
  const { error, error_code, code, status, detail, message, success } = data;
  const failed = error || error_code || detail || success === false || status === "error" || status === "failed" ||
    [code, status].some(value => (typeof value === "number" || typeof value === "string") && value >= 400);
  return errorReason([error, error_code, code, status, detail, message], failed ? "http_error" : null);
}

function rpcReply(text, contentType) {
  if (!/^text\/event-stream\b/i.test(contentType) && !/^(?:event:|data:|:)/.test(text)) return parseJSON(text);
  let response;
  for (const event of text.replace(/\r\n?/g, "\n").split(/\n\n+/)) {
    const data = event.split("\n").filter(line => line.startsWith("data:")).map(line => line.slice(5).replace(/^ /, "")).join("\n");
    if (!data) continue;
    const reply = parseJSON(data);
    if (reply?.jsonrpc === "2.0" && reply.method && reply.id === undefined) continue;
    if (!object(reply) || response) return;
    response = reply;
  }
  return response;
}

function exaResults(parts) {
  if (!parts.length) return failure();
  if (parts.length === 1 && /^No results found\.?$/i.test(parts[0])) return { rows: [] };
  const rows = [];
  for (const part of parts) {
    // An unframed error can contain example titles. Do not turn those examples into results.
    if (!/^Title:/.test(part)) return failure(errorReason(part, "parse_error"));
    for (const block of part.replace(/\r\n?/g, "\n").split(/\n\n---\n\n/)) {
      const match = /^Title:([^\n]+)\nURL:[ \t]*(\S+)[ \t]*(?:\n|$)/.exec(block.trim());
      if (!match) {
        const reason = !/^Title:/.test(block.trim()) && errorReason(block, null);
        if (reason) return failure(reason);
        rows.push(null);
        continue;
      }
      const [, title, url] = match;
      const [header, excerpt] = block.split(/^(?:Highlights|Text):/m, 2);
      const dates = header.match(/^[ \t]*Published[ \t]*:[^\n]*/gmi);
      const date = dates?.length === 1 ? /^Published:(.*)$/.exec(dates[0])?.[1].trim() : undefined;
      rows.push({ title, url, excerpt, date });
    }
  }
  return { rows };
}

function unpack(text, contentType, tool) {
  const type = contentType?.split(";", 1)[0].trim().toLowerCase();
  if (type && !/^(?:application\/(?:[\w.-]+\+)?json|text\/json)$/.test(type) && !(tool && type === "text/event-stream"))
    return failure(errorReason(text, "parse_error"));
  let payload;
  if (tool) {
    const reply = rpcReply(text, contentType);
    if (reply?.jsonrpc !== "2.0" || reply.id !== 1) return failure(errorReason(text, "parse_error"));
    const rpcError = apiError(reply);
    if (rpcError) return failure(rpcError);
    const result = reply.result;
    if (!object(result)) return failure();
    const content = Array.isArray(result.content) ? result.content : [];
    const parts = content.filter(c => c?.type === "text" && typeof c.text === "string" && c.text.trim())
      .map(c => c.text.trim());
    text = parts.join("\n");
    if (result.isError === true) return failure(errorReason(text));
    if (result.isError !== undefined && result.isError !== false) return failure();
    const reason = apiError(result);
    if (reason) return failure(reason);
    if (tool === "web_search_exa") return exaResults(parts);
    payload = result.structuredContent === undefined ? parseJSON(text) : result.structuredContent;
  } else payload = parseJSON(text);
  if (!object(payload)) return failure(errorReason(text, "parse_error"));
  const reason = apiError(payload);
  if (reason) return failure(reason);
  const rows = tool === "firecrawl_search" ? payload.data?.web : payload.results;
  if (!Array.isArray(rows)) return failure();
  return { rows };
}

function tavilyDate(raw) {
  if (typeof raw !== "string") return;
  const match = /^(?:([a-z]{3}),[ \t]*)?(\d{1,2}) ([a-z]{3}) (\d{4}) (\d\d:\d\d(?::\d\d)?) (GMT|UTC|[+-]\d{4})$/i.exec(raw);
  if (!match) return raw;
  const [, weekday, day, name, year, time, offset] = match;
  const month = "jan feb mar apr may jun jul aug sep oct nov dec".split(" ").indexOf(name.toLowerCase()) + 1;
  const date = [year, String(month).padStart(2, "0"), day.padStart(2, "0")].join("-");
  const zone = offset.length === 3 ? "Z" : offset.slice(0, 3) + ":" + offset.slice(3);
  const ms = strictInstant(date + "T" + time + zone);
  if (!Number.isFinite(ms)) return;
  // The stated weekday belongs to the source's calendar, even when UTC crosses midnight.
  if (weekday && new Date(date).toUTCString().slice(0, 3).toLowerCase() !== weekday.toLowerCase()) return;
  return new Date(ms).toISOString();
}

function publicationFields(raw) {
  if (typeof raw !== "string") return {};
  const value = raw.replace(" ", "T");
  const date = value.slice(0, 10);
  if (Number.isFinite(strictInstant(value))) return { date, publishedAt: value };
  // Validate the wall clock without assigning an instant to an unzoned source.
  const dayOnly = value.length === 10;
  const clock = strictInstant(value + (dayOnly ? "T00:00Z" : "Z"));
  if (!Number.isFinite(clock)) return {};
  if (dayOnly) return { date, publishedAt: date };
  const localPublishedAt = new Date(clock).toISOString().slice(0, value.includes(".") ? 23 : 19);
  return { date, publishedAt: date, localPublishedAt };
}

// Parallel includes inline Markdown in some excerpts. Render simple links back
// to the same HTTPS publisher as visible text. Never follow, cite or promote
// embedded targets. Leave ambiguous markup for the existing rejection checks.
const identifiers = text => new Set(text.match(/\b(?:\d{3,}|\d+(?:\.\d+)+)\b/g));
function visibleLinks(text, page) {
  if (!text.includes("](") || !page.startsWith("https://")) return text;
  const origin = new URL(page).origin;
  const links = /(?<![!\\\[])\[([^\[\]\\]{1,160})\]\((https:\/\/[^\s()<>\\]{1,2048})\)/gu;
  return text.replace(links, (raw, label, target) => {
    const url = URL.parse(target);
    if (!url || url.origin !== origin || url.username || url.password || !label.trim() ||
        /\p{Bidi_Control}|https?:|www\.|\b[\w-]+\.[a-z]{2,}\b/iu.test(label) || /\p{Bidi_Control}/u.test(target)) return raw;
    return label;
  });
}

export function searchAPIs({ defaults, publicURL, stripTags, decodeBody }) {
  function provider(name, url, tool, args, fields) {
    return {
      ...defaults, name, site: new URL(url).hostname, keyless: true, maxResults: tool === "web_search" ? null : limit,
      request(query, options = {}) {
        const headers = ["Content-Type: application/json", "User-Agent: ESPA-Web-Tool/1.0"];
        if (tool) headers.push("Accept: application/json, text/event-stream");
        else headers.push("Accept: application/json", "X-Tavily-Access-Mode: keyless");
        const payload = tool ? { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: tool, arguments: args(query) } } : args(query, options);
        return { url, method: "POST", headers, body: JSON.stringify(payload) };
      },
      parse({ body, contentType, excerptQuery }) {
        const text = decodeBody(body ?? "", contentType).trim();
        const result = unpack(text, contentType, tool);
        if (result.reason) return result;
        const choose = tool === "web_search" && excerptQuery && usefulResult(excerptQuery, false);
        const requested = choose && identifiers(excerptQuery);
        const rows = [];
        for (const [index, item] of result.rows.entries()) {
          if (!object(item) || typeof item.title !== "string" || typeof item.url !== "string" ||
              /[\x00-\x1f\x7f]/.test(item.url)) continue;
          const title = stripTags(item.title);
          const url = publicURL(item.url);
          const detail = fields(item);
          if (!title || !url || !detail || (detail.excerpt != null && typeof detail.excerpt !== "string")) continue;
          // A related page may mention the requested identifier only in a
          // cross-reference. Do not promote it when the heading names another.
          const heading = requested?.size && identifiers(title);
          const conflict = heading?.size && heading.isDisjointFrom(requested);
          const render = choose && !conflict ? value => visibleLinks(stripTags(value), url) : stripTags;
          let excerpt = render(detail.excerpt);
          // Parallel returns separate passages. If joining them would lose the whole
          // citation, keep one intact, relevant passage, never a clipped prefix.
          if (choose && excerpt.length > citationChars && item.excerpts.length > 1) {
            for (const part of item.excerpts) {
              const snippet = render(part);
              if (choose({ url, snippet }, "")) { excerpt = snippet; break; }
            }
          }
          rows.push({ title, url, excerpt, ...publicationFields(detail.date),
            ...(rows.length !== index && { rank: index + 1 }) });
        }
        const discarded = result.rows.length - rows.length;
        if (discarded && !rows.length) return failure();
        return discarded ? { rows, discarded } : { rows };
      },
    };
  }
  return {
    tavily: provider("Tavily", "https://api.tavily.com/search", null,
      (query, { todayNews }) => ({ query, search_depth: "basic", max_results: limit, include_published_date: true,
        ...(todayNews && { topic: "news", time_range: "day", filter_by_published_date: true }) }),
      item => ({ excerpt: item.content, date: tavilyDate(item.published_date) })),
    exa: provider("Exa", "https://mcp.exa.ai/mcp", "web_search_exa",
      query => ({ query, numResults: limit }), item => item),
    parallel: provider("Parallel", "https://search.parallel.ai/mcp", "web_search",
      query => ({ objective: query, search_queries: [query] }),
      item => Array.isArray(item.excerpts) && item.excerpts.every(s => typeof s === "string")
        ? { date: item.publish_date, excerpt: item.excerpts.join(" ") } : null),
    firecrawl: provider("Firecrawl", "https://mcp.firecrawl.dev/v2/mcp", "firecrawl_search",
      query => ({ query, limit }), item => ({ excerpt: item.description })),
  };
}
