// SPDX-License-Identifier: MIT
import { domainToASCII } from "node:url";

export const TRAFFIC_PREFIX = "[ESPA网络]";
const displayBytes = n => n == null ? "未知" : n + " B";
export function trafficLine({ site, name, sent, received, ok, count, label }) {
  return TRAFFIC_PREFIX + " " + site + " · 上传 " + displayBytes(sent) + " · 下载 " + displayBytes(received) + " · " +
    name + " · " + (ok ? label ?? (count + " 条结果") : "失败");
}

const filters = ["allowed_domains", "preferred_domains", "excluded_domains"];
const searchKeys = ["query", "queries", "max_results", ...filters, "languages",
  "freshness_days", "published_from", "published_before"];

export function isRecord(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value) &&
    [Object.prototype, null].includes(Object.getPrototypeOf(value));
}

export function fields(value, allowed) {
  return isRecord(value) && Object.keys(value).every(key => allowed.includes(key));
}

const between = (n, max) => Number.isSafeInteger(n) && n >= 1 && n <= max;
const item = value => typeof value === "string" && value.isWellFormed() && value.trim() &&
  !/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/.test(value);

function normalize(value) {
  if (!item(value) || [...value].length > 1024) return null;
  // Preserve spaces in quoted phrases, including an unfinished phrase.
  return value.trim().split('"').map((part, i) => i % 2 ? part : part.replace(/\s+/gu, " ")).join('"');
}

function domain(value) {
  if (!item(value) || /[\s\\/:?#@%]/u.test(value)) return null;
  const ascii = domainToASCII(value).replace(/\.$/, "");
  if (!ascii || ascii.length > 253 || !ascii.split(".").every(s => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(s))) return null;
  return ascii;
}

export function instant(value) {
  const parts = typeof value === "string" && /^(\d{4})-(\d\d)-(\d\d)T(?:[01]\d|2[0-3]):[0-5]\d(?::[0-5]\d(?:\.\d{1,3})?)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)$/.exec(value);
  if (!parts) return NaN;
  const day = new Date(value.slice(0, 10) + "T00:00:00Z");
  if (day.getUTCDate() !== Number(parts[3])) return NaN;
  return Date.parse(value);
}

export function searchInput(args, now, legacy) {
  if (!fields(args, legacy ? ["query", "max_results"] : searchKeys)) return null;
  if (Object.hasOwn(args, "query") === Object.hasOwn(args, "queries")) return null;
  const input = Object.hasOwn(args, "query") ? [args.query] : args.queries;
  if (!Array.isArray(input) || !between(input.length, 8)) return null;
  const terms = Array.from(input, normalize);
  if (terms.some(t => !t)) return null;
  if ("max_results" in args && !between(args.max_results, 10)) return null;
  const result = { terms, limit: args.max_results ?? 6 };
  for (const key of [...filters, "languages"]) {
    if (!(key in args)) continue;
    const list = args[key];
    if (!Array.isArray(list) || !between(list.length, 32) || !Array.from(list).every(item)) return null;
    if (key === "languages") {
      try { result.languages = Intl.getCanonicalLocales(list).map(s => s.toLowerCase()); }
      catch { return null; }
    } else {
      result[key] = list.map(domain);
      if (result[key].includes(null)) return null;
    }
  }
  if ("published_from" in args || "published_before" in args) {
    result.from = instant(args.published_from);
    result.before = instant(args.published_before);
    if (!(result.from < result.before)) return null;
  }
  if ("freshness_days" in args) {
    if (result.from !== undefined || !between(args.freshness_days, 3650)) return null;
    result.from = now - args.freshness_days * 86_400_000;
    result.before = now;
  }
  return result;
}

export function limits(budget = {}) {
  const cap = (key, max) => !(key in budget) ? max :
    Number.isSafeInteger(budget[key]) ? Math.min(max, budget[key]) : 0;
  const validExternal = !("externalRequests" in budget) ||
    Number.isSafeInteger(budget.externalRequests) && budget.externalRequests >= 0;
  return {
    concurrency: cap("concurrency", 5), requests: validExternal ? cap("requestsPerCall", 16) : 0,
    duration: cap("deadlineMsPerCall", 30000), bytes: cap("searchBytes", 1048576),
    chars: cap("outputChars", 12000),
  };
}

export function failure(reason, coverage = "none") {
  return { outcome: reason === "cancelled" ? "cancelled" : "failed", matches: "unknown", coverage, reasons: [reason] };
}

// Stages refine the existing v1 reason without echoing response headers or parser exceptions.
export function documentFailure(stage, reason) {
  if (stage === "encoding" && reason === "unsupported_type") return "不支持网页使用的压缩格式";
  if (stage === "encoding" && reason === "parse_error") return "无法解压网页";
  if (stage === "media_type" && reason === "unsupported_type") return "不支持该文档的媒体类型";
  if (stage === "decode" && reason === "parse_error") return "无法按页面字符编码解码";
  if (stage === "extract" && reason === "parse_error") return "无法解析文档正文";
}

export function combine(states) {
  const reasons = [...new Set(states.flatMap(s => s.reasons))];
  const any = states.some(s => s.outcome === "completed");
  const all = states.every(s => s.coverage === "complete");
  return {
    outcome: any ? "completed" : "failed",
    matches: states.some(s => s.matches === "hits") ? "hits" : any ? "empty" : "unknown",
    coverage: !any ? "none" : all ? "complete" : "partial", reasons,
  };
}

export function isError(state) {
  return state.outcome !== "completed" || (state.matches === "empty" && state.coverage === "partial");
}
