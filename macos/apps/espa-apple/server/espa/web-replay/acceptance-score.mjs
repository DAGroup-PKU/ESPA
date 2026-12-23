// SPDX-License-Identifier: MIT
import { isDeepStrictEqual as same } from "node:util";
import policy from "./policy-v1.json" with { type: "json" };

const sum = (rows, fn) => rows.reduce((n, row) => n + fn(row), 0);
const mean = (rows, fn) => rows.length ? sum(rows, fn) / rows.length : null;
const matches = steps => steps.filter(s => s.output && same(s.output, s.target)).length;
const total = (rows, field) => sum(rows, r => r.trace?.[field] ?? 0);

function rankings(rows, issues) {
  const regular = rows.filter(s => s.search.cohort === "regular");
  const cuts = {};
  const regressions = [];
  let improved = false, perfect = true;
  for (const [key, target] of Object.entries(policy.quality.regular)) {
    const eligible = regular.filter(s => s.expected.limit >= Number(key));
    const applicable = eligible.filter(s => [s.search.at[key], s.search.compare.at[key]].every(score =>
      ["precision", "recall", "ndcg"].every(metric => Number.isFinite(score?.[metric]))));
    if (applicable.length !== eligible.length) issues.add("missing_rank@" + key);
    const means = fn => Object.fromEntries(["precision", "recall", "ndcg"].map(metric =>
      [metric, mean(applicable, s => fn(s.search)[key][metric])]));
    const before = means(r => r.compare.at), after = means(r => r.at);
    cuts[key] = { n: applicable.length, expected: eligible.length, before, after,
      precisionCeiling: mean(applicable, s => Math.min(Number(key), s.search.directGroups) / Number(key)) };
    for (const [metric, limit] of Object.entries(target)) {
      if (after[metric] < limit) issues.add("threshold_" + metric + "@" + key);
      if (after[metric] < before[metric]) issues.add("control_" + metric + "@" + key);
      if (after[metric] > before[metric]) improved = true;
      if (before[metric] !== 1) perfect = false;
    }
    for (const { id, search } of applicable) {
      const metrics = Object.keys(after).filter(m => search.at[key][m] < search.compare.at[key][m]);
      if (metrics.length) regressions.push({ id, k: Number(key), metrics });
    }
  }
  if (!improved && !perfect) issues.add("no_control_improvement");
  const dates = rows.filter(s => s.search.dates);
  return { regular: regular.length, small: rows.filter(s => s.search.cohort === "small").length,
    ...Object.fromEntries(["directGroups", "reachable", "parsed", "eligible", "verified", "verifiedOrigins"]
      .map(k => [k, sum(rows, s => s.search[k])])),
    dates: { n: dates.length, valid: sum(dates, s => s.search.dates.valid), total: sum(dates, s => s.search.dates.total) },
    cuts, regressions };
}

function evidence(steps) {
  const required = sum(steps, s => s.expected.required);
  const retained = sum(steps, s => s.reading?.retained ?? 0);
  const ranges = steps.flatMap(s => s.reading?.ranges ?? []);
  const markers = steps.flatMap(s => s.reading?.required ?? []).filter(r => r.marker);
  return { required, retained, passages: ranges.length, verified: ranges.filter(r => r.verified).length,
    markers: markers.length, markersRetained: markers.filter(r => r.passage !== null).length };
}

export function summarize(cases) {
  const issues = new Set();
  const steps = cases.flatMap(row => row.steps.map(s => ({ ...s, id: row.id })));
  const operations = {};
  for (const op of Object.keys(policy.development.operations)) {
    const group = steps.filter(s => s.operation === op);
    operations[op] = { steps: group.length, states: matches(group), requests: total(group, "requests"),
      dns: total(group, "dns"), sent: total(group, "sent"), received: total(group, "received"),
      ...evidence(group) };
  }
  const negative = cases.map(c => c.steps.filter(s => s.expected.matches !== "hits")).filter(g => g.length);
  const docs = cases.map(c => evidence(c.steps)).filter(row => row.required);
  const reading = evidence(steps);
  reading.macro = mean(docs, r => r.retained / r.required);
  const positives = steps.filter(s => s.operation === "web_fetch" && s.expected.matches === "hits");
  reading.positive = positives.length;
  reading.readable = positives.filter(s => s.reading?.verified && s.reading.quality === "readable").length;
  const search = rankings(steps.filter(s => s.search), issues);
  const counts = { cases: cases.length, steps: steps.length, requests: total(steps, "requests"),
    evidence: reading.required, regular: search.regular };
  const failed = steps.filter(s => s.issues.length);
  if (failed.length) issues.add("step_failure");
  if (!same(counts, policy.acceptance)) issues.add("frozen_totals");
  if (matches(steps) !== steps.length) issues.add("states");
  if (reading.retained !== reading.required || reading.verified !== reading.passages ||
      reading.readable !== reading.positive || reading.macro !== 1) issues.add("evidence");
  if (search.parsed !== search.directGroups || search.reachable !== search.directGroups ||
      search.verified !== search.eligible || search.dates.valid !== search.dates.total) issues.add("pool");
  return { passed: !issues.size, issues: [...issues], counts, operations, states: matches(steps),
    failed: failed.map(s => [s.id, s.index]), search, reading,
    nonPositive: { cases: negative.length, steps: negative.flat().length, states: matches(negative.flat()),
      macro: mean(negative, rows => matches(rows) / rows.length) } };
}
