// SPDX-License-Identifier: MIT
import { fields, instant } from "./contracts.mjs";

const dayMs = 86400000;
const firstYear = Date.parse("0001-01-01T00:00Z");
const afterLastYear = Date.parse("+010000-01-01T00:00Z");
const inRange = ms => ms >= firstYear && ms < afterLastYear;

function requireValue(ok) {
  if (!ok) throw new RangeError("invalid_time_window");
}

export function strictInstant(value) {
  const ms = instant(value);
  if (!inRange(ms) || value.startsWith("0000-") || value.endsWith("-00:00") ||
      /[+-](?:14:(?!00)|(?:1[5-9]|2\d):)/.test(value)) return NaN;
  return ms;
}

function calendar(timezone) {
  requireValue(typeof timezone === "string" && (timezone === "UTC" ||
    /^[A-Za-z][A-Za-z0-9._+-]*(?:\/[A-Za-z0-9._+-]+)+$/.test(timezone)));
  let formatter;
  try {
    formatter = new Intl.DateTimeFormat("en-US", { timeZone: timezone, calendar: "gregory",
      year: "numeric", month: "numeric", day: "numeric", era: "short" });
  } catch { throw new RangeError("invalid_time_window"); }

  // This UTC midnight is a calendar label, not an assumption about the local UTC offset.
  return ms => {
    const parts = {};
    for (const { type, value } of formatter.formatToParts(ms)) parts[type] = value;
    const date = new Date(0);
    return date.setUTCFullYear(parts.era === "AD" ? Number(parts.year) : 1 - parts.year, parts.month - 1, parts.day);
  };
}

export function localDay(value, timezone) {
  const ms = strictInstant(value);
  requireValue(inRange(ms));
  const day = calendar(timezone)(ms);
  requireValue(inRange(day));
  return new Date(day).toISOString().slice(0, 10);
}

// Search each boundary separately. A civil day can start after a skipped midnight or last 23/25 hours.
function boundary(day, project) {
  let lo = day - 2 * dayMs, hi = day + 2 * dayMs;
  while (lo < hi) {
    const mid = lo + Math.floor((hi - lo) / 2);
    if (project(mid) < day) lo = mid + 1;
    else hi = mid;
  }
  return lo;
}

export function resolveTimeWindow(request) {
  requireValue(fields(request, ["timezone", "asOf", "day", "from", "before"]));
  const { timezone, day } = request;
  const asOf = strictInstant(request.asOf);
  requireValue(inRange(asOf));
  const project = calendar(timezone);
  let from, before;
  if (Object.hasOwn(request, "day")) {
    requireValue(!("from" in request || "before" in request) && typeof day === "string");
    const target = day === "today" ? project(asOf) : day === "yesterday" ? project(asOf) - dayMs :
      strictInstant(day + "T00:00Z");
    requireValue(inRange(target));
    from = boundary(target, project);
    before = boundary(target + dayMs, project);
    requireValue(project(from) === target);
  } else {
    from = strictInstant(request.from);
    before = strictInstant(request.before);
  }
  requireValue(inRange(from) && inRange(before) && from < before);
  return Object.freeze({ timezone, asOf: new Date(asOf).toISOString(),
    from: new Date(from).toISOString(), before: new Date(before).toISOString() });
}
