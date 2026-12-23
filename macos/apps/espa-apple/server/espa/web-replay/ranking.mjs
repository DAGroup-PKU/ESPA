// SPDX-License-Identifier: MIT

function results(text) {
  const rows = [];
  const lines = text.split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const heading = /^(\d+)\. (.*)$/.exec(lines[i]);
    if (!heading && !/^\s*https?:\/\//.test(lines[i])) continue;
    const link = heading ? lines[i + 1] : lines[i];
    const url = /^   (https?:\/\/\S+)$/.exec(link ?? "")?.[1];
    if (heading && url) i++;
    let snippet = "";
    if (url && lines[i + 1]?.startsWith("   ")) {
      snippet = lines[i + 1].slice(3);
      i++;
    }
    rows.push({ number: Number(heading?.[1]), title: heading?.[2], url, snippet });
  }
  return rows;
}

function sourcesByURL(routes, terms) {
  const sources = new Map();
  for (const route of routes) {
    if (route.status !== 200 || route.error) continue;
    const query = terms.indexOf(route.query) + 1;
    if (!query) continue;
    for (const [i, url] of route.ranks.entries()) {
      if (!sources.has(url)) sources.set(url, []);
      sources.get(url).push({ query, provider: route.provider, rank: i + 1 });
    }
  }
  return sources;
}

const clipped = (s, length) => s.length > length ? s.slice(0, length - 1) + "…" : s;

// The legacy display drops the provider ID. Only attribute a date to compatible delivered feeds.
function dateMatches(date, publishedAt, sources) {
  if (!date) return true;
  if (!publishedAt) return false;
  return sources.some(({ provider }) =>
    (provider === "baidu" && date === publishedAt.slice(0, 10)) ||
    (provider === "bing" && date === new Date(publishedAt).toISOString().slice(0, 10)));
}

function checkResult(item, rank, page, sources, seen) {
  const issues = [];
  let date = null;
  if (!item.url || !item.title) issues.push("malformed_result");
  if (item.number !== rank) issues.push("invalid_rank");
  if (!page) issues.push("unknown_source");
  else {
    if (!sources.length) issues.push("unserved_source");
    const title = clipped(page.title, 140);
    if (item.title && item.title !== title) {
      date = /（(\d{4}-\d{2}-\d{2})）$/.exec(item.title)?.[1] ?? null;
      if (!date || item.title !== title + "（" + date + "）") issues.push("title_mismatch");
      if (!dateMatches(date, page.publishedAt, sources)) issues.push("date_mismatch");
    }
    if (item.snippet !== clipped(page.snippet, 300)) issues.push("snippet_mismatch");
    if (page.excludedBy) issues.push("filter_violation");
  }
  const duplicate = !!page && seen.has(page.group);
  if (page) seen.add(page.group);
  return {
    rank, ...(item.number !== rank && { reportedRank: Number.isSafeInteger(item.number) ? item.number : null }),
    url: page?.url ?? null, date, group: page?.group ?? null, grade: page?.grade ?? null,
    sources, excludedBy: page?.excludedBy ?? null, duplicate, issues,
    creditedGrade: duplicate || issues.length ? 0 : page.grade,
  };
}

function dcg(grades) {
  return grades.reduce((sum, grade, i) => sum + (2 ** grade - 1) / Math.log2(i + 2), 0);
}

function scoreAt(k, displayed, directGroups, ideal) {
  const grades = displayed.slice(0, k).map(item => item.creditedGrade);
  const hits = grades.filter(grade => grade === 2).length;
  return {
    hits, recall: hits / directGroups, precision: hits / k,
    ndcg: dcg(grades) / dcg(ideal.slice(0, k)),
  };
}

export function scoreSearch(row, step, text, servedRoutes) {
  const { args, expect } = step;
  const limit = args.max_results ?? 6;
  const pages = new Map((row.candidates ?? []).map(page => [page.url, page]));
  const origins = sourcesByURL(servedRoutes, args.queries ?? [args.query]);
  const seen = new Set();
  const displayed = results(text).map((item, i) =>
    checkResult(item, i + 1, pages.get(item.url), origins.get(item.url) ?? [], seen));
  const issues = new Set(displayed.flatMap(item => item.issues));
  if (displayed.length > limit) issues.add("limit_exceeded");

  // Keep the ideal list independent of failed requests and of the order in which copies arrived.
  const best = new Map(), covered = new Set();
  for (const page of pages.values()) {
    if (page.excludedBy) continue;
    best.set(page.group, Math.max(best.get(page.group) ?? 0, page.grade));
    if (page.grade === 2 && origins.has(page.url)) covered.add(page.group);
  }
  const ideal = [...best.values()].sort((a, b) => b - a);
  const directGroups = ideal.filter(grade => grade === 2).length;
  const eligible = expect.matches === "hits" && directGroups > 0;
  const at = {};
  for (const k of [3, 6]) {
    if (eligible && k <= limit) at[k] = scoreAt(k, displayed, directGroups, ideal);
  }
  let dates = null;
  if (args.freshness_days || args.published_from || args.published_before) {
    const before = Date.parse(args.published_before ?? row.clock);
    const from = args.published_from ? Date.parse(args.published_from) : before - 86400000 * args.freshness_days;
    const day = new Intl.DateTimeFormat("sv-SE", { timeZone: row.timezone ?? "UTC", dateStyle: "short" });
    const valid = displayed.filter(item => {
      const time = Date.parse(pages.get(item.url)?.publishedAt);
      if (!item.sources.length || !(time >= from && time < before)) return false;
      item.windowDay = !item.date ? "not_shown" : item.date === day.format(time) ? "same" : "different";
      return true;
    }).length;
    const total = displayed.length;
    dates = { valid, total, ratio: total ? valid / total : null };
  }
  return {
    cohort: eligible ? (pages.size >= 7 ? "regular" : "small") : null,
    directGroups, coveredGroups: covered.size, poolRecall: eligible ? covered.size / directGroups : null,
    at, displayed, violations: displayed.filter(item => item.excludedBy).length,
    dates, issues: [...issues],
  };
}
