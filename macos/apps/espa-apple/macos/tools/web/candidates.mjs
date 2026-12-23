// SPDX-License-Identifier: MIT
import { combine, failure } from "./contracts.mjs";
import { usefulResult } from "./search-policy.mjs";
import { rankSources } from "./rank.mjs";
import { canonicalUrl, groupSources } from "./identity.mjs";
import { providers } from "./providers.mjs";
import { isPublicAddress } from "./transport.mjs";
import { isIP } from "node:net";

function matches(host, list) {
  return list?.some(domain => host === domain || host.endsWith("." + domain));
}

function excluded(entry, input) {
  const url = new URL(entry.source.url);
  const host = url.hostname.replace(/^\[|\]$/g, "").replace(/\.$/, "");
  if (/^(localhost|.*\.local|.*\.localhost|.*\.internal)$/.test(host) ||
      isIP(host) && !isPublicAddress(host) || url.port && !["80", "443", "8080", "8443"].includes(url.port) ||
      matches(host, ["so.com"]) || matches(host, input.excluded_domains) ||
      input.allowed_domains && !matches(host, input.allowed_domains)) return "domain";
  if (input.languages) {
    if (entry.languages.size !== 1) return "language_unknown";
    const [lang] = entry.languages;
    if (!input.languages.some(tag => lang === tag || lang.startsWith(tag + "-"))) return "language";
  }
  if (input.from !== undefined) {
    if (entry.source.date_precision !== "instant") return "date_unknown";
    const time = Date.parse(entry.source.published_at);
    if (!(time >= input.from && time < input.before)) return "outside_window";
  }
  return null;
}

function publication(entry) {
  // Different feeds can carry the same instant with different UTC offsets.
  if (entry.instants.size === 1) {
    const [time, value] = entry.instants.entries().next().value;
    for (const clock of entry.clocks ?? []) {
      if (!(Math.abs(time - clock) <= 14 * 3600000)) return [null, null];
    }
    // A date-only feed has no timezone. Reject days impossible even at the UTC offset extremes.
    for (const day of entry.days) {
      const distance = time - Date.parse(day);
      if (distance < -14 * 3600000 || distance >= (entry.keyless ? 38 : 36) * 3600000) return [null, null];
    }
    return [value, "instant"];
  }
  if (!entry.instants.size && entry.days.size === 1) return [entry.days.values().next().value, "day"];
  return [null, null];
}

function selectOrigin(entry, origin) {
  const { source } = entry;
  const title = origin.title ?? source.title;
  if (title !== source.title) {
    for (const item of source.origins) item.title ??= source.title;
    source.title = title;
  }
  if (source.origins[0] !== origin) {
    source.origins.splice(source.origins.indexOf(origin), 1);
    source.origins.unshift(origin);
  }
  source.url = origin.url;
  if (entry.dated) {
    source.published_at = entry.dates.get(origin);
    entry.originalDay = source.published_at.slice(0, 10);
  }
}

function entryFor(row, id, canonical) {
  return { source: {
    source_id: id, url: row.url, canonical_url: canonical, title: row.title,
    publisher: null, content_group_id: id, origins: [],
  }, originalDay: row.publishedAt?.slice(0, 10), instants: new Map(), days: new Set(), languages: new Set() };
}

export function buildPool(jobs, input, prefix, quality) {
  const entries = new Map(), canonical = new Map();
  const collectDates = quality || jobs.some(job => providers[job.attempt.provider]?.keyless);
  function include(job, rank) {
    const row = job.rows[rank];
    if (!row?.url || !row.title) return;
    const { attempt_id, query_id, provider } = job.attempt;
    const key = canonicalUrl(row.url);
    if (!canonical.has(key)) canonical.set(key, entryFor(row, prefix + "s" + canonical.size, key));
    const entry = canonical.get(key);
    entries.set(row.url, entry);
    const origin = { attempt_id, query_id, provider, rank: row.rank ?? rank + 1, snippet: row.excerpt,
      url: row.url, ...(row.title !== entry.source.title && { title: row.title }) };
    entry.source.origins.push(origin);
    if (providers[provider]?.keyless) {
      entry.keyless = true;
      origin.published_at = row.publishedAt ?? null;
      origin.date_precision = !row.publishedAt ? null : row.publishedAt.length === 10 ? "day" : "instant";
      if (row.localPublishedAt) (entry.clocks ??= new Set()).add(Date.parse(row.localPublishedAt + "Z"));
    }
    if (collectDates && row.publishedAt) (entry.dates ??= new Map()).set(origin, row.publishedAt);
    if (row.language) entry.languages.add(row.language.toLowerCase());
    if (row.publishedAt?.length === 10) entry.days.add(row.publishedAt);
    else if (row.publishedAt) entry.instants.set(Date.parse(row.publishedAt), row.publishedAt);
  }

  // Scheduling order must not choose the winner of duplicate hits.
  const first = jobs.filter(j => !j.fallback);
  const depth = Math.max(0, ...first.map(job => job.rows.length));
  for (let rank = 0; rank < depth; rank++) for (const job of first) include(job, rank);
  for (const job of jobs) if (job.fallback) job.rows.forEach((_, rank) => include(job, rank));
  const sources = [];
  for (const entry of canonical.values()) {
    const { source } = entry;
    [source.published_at, source.date_precision] = publication(entry);
    if ((quality || entry.keyless) && source.date_precision) {
      const day = source.date_precision === "day";
      entry.dated = source.origins.filter(origin => entry.dates.has(origin) && (entry.dates.get(origin).length === 10) === day);
      selectOrigin(entry, entry.dated[0]);
    }
    entry.filter = excluded(entry, input);
    if (!entry.filter) sources.push(source);
  }
  return { entries, sources };
}

export function queryState(jobs, pool) {
  const filtered = new Map(), eligible = new Set();
  let unknown = 0;
  const states = [];
  for (const { attempt, rows } of jobs) {
    if (attempt.state === "skipped") continue;
    if (attempt.state !== "completed") {
      states.push(failure(attempt.reason));
      continue;
    }
    attempt.usable_count = 0;
    for (const row of rows) {
      const entry = pool.entries.get(row.url);
      if (!entry || !row.title) continue;
      if (entry.filter) filtered.set(entry.source.canonical_url, entry.filter);
      else {
        attempt.usable_count++;
        eligible.add(entry.source.source_id);
      }
    }
    states.push({ outcome: "completed", matches: attempt.usable_count ? "hits" : "empty",
      coverage: attempt.discarded_count ? "partial" : "complete", reasons: attempt.discarded_count ? ["parse_error"] : [] });
  }
  const filters = new Map();
  for (const reason of filtered.values()) {
    filters.set(reason, (filters.get(reason) ?? 0) + 1);
    if (reason.endsWith("_unknown")) unknown++;
  }
  let state = states.length ? combine(states) : failure("not_configured");
  if (!eligible.size && filtered.size) {
    state.reasons.push("no_usable_source");
    if (unknown === filtered.size && !jobs.some(j => j.attempt.raw_count === 0)) {
      state = { ...failure("no_usable_source"), reasons: state.reasons };
    } else if (unknown) state.coverage = "partial";
  }
  return { ...state, eligible, filtered_count: filtered.size,
    filters: Array.from(filters, ([reason, count]) => ({ reason, count })) };
}

export function preparePool({ jobs, input, prefix, queries, timezone, legacy, preview, quality, allowSitePair }) {
  const pool = buildPool(jobs, input, prefix, quality);
  const states = new Map();
  for (const query of queries) {
    const id = query.alias_of ?? query.query_id;
    if (!states.has(id)) states.set(id, queryState(jobs.filter(j => j.attempt.query_id === id), pool));
  }
  // A URL can appear with different snippets in different feeds. Count it once
  // per query, and retain the exact origin whose title or snippet we can show.
  if (quality) {
    const tests = new Map(queries.map(q => [q.query_id, usefulResult(input.terms[q.input_index], quality === "titles")]));
    if (preview) for (const state of states.values()) state.ready = new Set();
    const substantial = preview && allowSitePair && usefulResult(input.terms[0], false, true);
    let first;
    for (const source of pool.sources) {
      const entry = pool.entries.get(source.url);
      const useful = (entry.dated ?? source.origins).filter(origin =>
        tests.get(origin.query_id)(origin, origin.title ?? source.title));
      if (!useful.length) continue;
      if (preview) {
        for (const origin of useful) states.get(origin.query_id).ready.add(source.source_id);
        // Two distinct canonical URLs alone are insufficient. Both bodies must
        // match the query and come from different hosts with different text.
        const match = substantial && useful.find(o => substantial(o, ""));
        if (match) {
          const host = new URL(match.url).hostname.replace(/^www\./, "");
          const text = match.snippet.toLowerCase().replace(/\s+/g, " ").trim();
          if (!first) first = { host, text };
          else if (first.host !== host && first.text !== text) states.get(match.query_id).sitePair = true;
        }
      } else entry.preferred = useful;
    }
  }
  if (preview) return { states };
  if (pool.sources.length) {
    groupSources(pool.sources);
    // An undated listing can corroborate a URL, but its headline cannot earn a dated listing's rank.
    const candidates = pool.sources.map(source => {
      const { preferred, dated } = pool.entries.get(source.url);
      const origins = preferred ?? dated;
      return origins ? { ...source, origins } : source;
    });
    pool.sources = rankSources(candidates, input, queries, timezone).map(source => {
      const entry = pool.entries.get(source.url);
      if (entry.dated || entry.preferred) selectOrigin(entry, source.origins[0]);
      return entry.source;
    });
    if (quality) {
      // Preserve relevance and diversity order within each group. A weak lead
      // must not crowd a usable fallback out of a small max_results window.
      const preferred = s => Boolean(pool.entries.get(s.url).preferred);
      pool.sources = pool.sources.filter(preferred).concat(pool.sources.filter(s => !preferred(s)));
    }
  }
  // Only the portable adapter uses the unnormalised publication day.
  const entries = legacy && new Map(pool.sources.slice(0, input.limit).map(({ url }) =>
    [url, { originalDay: pool.entries.get(url).originalDay }]));
  return { states, pool: { sources: pool.sources, entries }, counts: jobs.map(j => j.attempt.usable_count) };
}
