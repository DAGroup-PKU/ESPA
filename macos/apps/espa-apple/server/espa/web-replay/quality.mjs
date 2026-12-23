// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import { isDeepStrictEqual as same } from "node:util";
import { sha256 } from "../fixtures/web/model.mjs";
import policy from "./policy-v1.json" with { type: "json" };
import { scoreSearch } from "./ranking.mjs";

const phase1Hash = "bae2039b33297fc222d68a4e36c231debec06c9a9fa2ad24bbb2a7f9635a2c53";
const sum = (rows, fn) => rows.reduce((n, row) => n + fn(row), 0);
const measures = ["recall", "precision", "ndcg"];
const cutoffs = [3, 6];

function baseline() {
  const raw = readFileSync(new URL("../../../docs/verification/macos-web-tool-phase-1.json", import.meta.url), "utf8");
  if (sha256(raw) !== phase1Hash) throw new Error("Frozen Phase 1 archive changed");
  return JSON.parse(raw);
}

// The evaluator counts annotated groups even when a snippet cannot establish independence.
function compareGroups(sources, pages, check) {
  const groups = { merged: [], inferred: [], unresolved: [], conflicts: [] };
  const ids = [...sources.keys()].sort((a, b) => a - b);
  for (const [index, i] of ids.entries()) {
    for (const j of ids.slice(index + 1)) {
      const a = sources.get(i), b = sources.get(j);
      const related = pages[i].group === pages[j].group;
      const grouped = a.content_group_id && a.content_group_id === b.content_group_id;
      if (!grouped) {
        if (related) groups.unresolved.push([i, j]);
      } else if (!related) groups.conflicts.push([i, j]);
      else if (a.content_group_basis === "identifier" && b.content_group_basis === "identifier") groups.merged.push([i, j]);
      else groups.inferred.push([i, j]);
    }
  }
  check(!groups.conflicts.length, "different_content_merged");
  return groups;
}

export function comparePool(row, step, pool, servedRoutes, displayed, check) {
  const pages = row.candidates ?? [];
  const index = new Map(pages.map((p, i) => [p.url, i]));
  const ids = rows => rows.map(s => index.get(s?.url)).filter(i => i !== undefined);
  const sources = new Map(pool.filter(s => index.has(s?.url)).map(s => [index.get(s.url), s]));
  const ranked = ids(pool);
  const terms = step.args.queries ?? [step.args.query];
  const providers = [...step.first, ...step.fallback];
  const delivered = servedRoutes.filter(r => r.status === 200 && !r.error);
  const routes = terms.map(term => providers.flatMap(provider =>
    delivered.filter(r => r.query === term && r.provider === provider)));
  // Network completion order and the new ranker's order must not affect the control.
  const ordered = new Set();
  const perQuery = terms.map(() => new Set());
  for (let rank = 0; rank < 8; rank++) {
    for (const [i, batch] of routes.entries()) {
      for (const route of batch) {
        const candidate = index.get(route.ranks[rank]);
        if (!sources.has(candidate)) continue;
        ordered.add(candidate);
        perQuery[i].add(candidate);
      }
    }
  }
  check(ordered.size === pool.length, "control_pool_mismatch");
  const control = [...ordered];
  const limit = step.args.max_results ?? 6;
  const before = control.slice(0, limit);
  const after = ids(displayed);
  function scores(order) {
    const text = order.slice(0, limit).map((id, i) => {
      const s = sources.get(id);
      return [i + 1 + ". " + s.title, "   " + s.url, "   " + s.origins?.[0]?.snippet].join("\n");
    }).join("\n\n");
    const score = scoreSearch(row, step, text, servedRoutes);
    check(!score.issues.length, "invalid_control");
    return score.at;
  }
  // Measure rank fusion alone, before text scoring and query coverage.
  function reciprocalRank(id, route) {
    const rank = route.ranks.indexOf(sources.get(id).url) + 1;
    return rank ? 1 / (3 + rank) : 0;
  }
  const weights = new Map();
  for (const id of control) {
    const votes = routes.map(batch => sum(batch, route => reciprocalRank(id, route)));
    weights.set(id, Math.max(...votes));
  }
  const fused = control.toSorted((a, b) => weights.get(b) - weights.get(a));
  const direct = new Map();
  for (const [i, p] of pages.entries()) {
    if (p.excludedBy || p.grade !== 2) continue;
    if (!direct.has(p.group)) direct.set(p.group, []);
    direct.get(p.group).push(i);
  }
  const position = (order, candidates) => order.findIndex(i => candidates.includes(i)) + 1 || null;
  const independent = order => new Set(order.map(i => pages[i].group)).size;
  return {
    at: scores(control), control, ranked, fusion: { order: fused, at: scores(fused) },
    direct: Array.from(direct.values(), candidates => ({
      candidates, before: position(control, candidates), after: position(ranked, candidates),
    })),
    queries: perQuery.map(set => ({
      before: [...set].filter(i => !before.includes(i)), after: [...set].filter(i => !after.includes(i)),
    })),
    independent: { before: independent(before), after: independent(after) },
    observedGroups: new Set(displayed.map(s => s?.content_group_id)).size,
    groups: compareGroups(sources, pages, check),
  };
}

function cohort(rows) {
  const at = {};
  for (const k of cutoffs) {
    const means = field => Object.fromEntries(measures.map(metric =>
      [metric, sum(rows, row => field(row)[k][metric]) / rows.length]));
    at[k] = { before: means(row => row.compare.at), fusion: means(row => row.compare.fusion.at),
      after: means(row => row.at) };
  }
  const totals = fn => Object.fromEntries(["before", "after"].map(side => [side, sum(rows, r => fn(r.compare, side))]));
  return { n: rows.length, at,
    independent: totals((r, side) => r.independent[side]),
    observedGroups: sum(rows, r => r.compare.observedGroups),
    omitted: totals((r, side) => sum(r.queries, q => q[side].length)) };
}

function gates(key, scores, previous, summary, issues) {
  let improved = false, perfect = true;
  for (const k of cutoffs) {
    const { before, after } = scores.at[k];
    for (const metric of measures) {
      const code = key + "_" + metric + "_at_" + k;
      if (after[metric] !== summary.at[k][metric]) issues.add("aggregate_mismatch");
      if (!(after[metric] >= previous.at[k][metric])) issues.add("phase1_" + code);
      if (key !== "regular" || metric === "precision") continue;
      if (!(after[metric] >= policy.quality.regular[k][metric])) issues.add("threshold_" + code);
      if (!(after[metric] >= before[metric])) issues.add("control_" + code);
      if (after[metric] > before[metric]) improved = true;
      if (before[metric] !== 1) perfect = false;
    }
  }
  if (key === "regular" && !improved && !perfect) issues.add("no_control_improvement");
}

export function evaluateQuality(cases, summary) {
  const previous = baseline();
  const shape = rows => rows.map(c => [c.id, c.steps.map(s => s.search.cohort)]);
  if (!same(shape(cases), shape(previous.cases)) || cases.some(c => c.steps.some(s => !s.search.compare))) {
    return { passed: false, issues: ["comparison_missing"], phase1Hash };
  }
  const issues = new Set();
  if (!summary.passed) issues.add("search_checks_failed");
  const required = {}, regressions = [], rows = [];
  const groups = { merged: 0, inferred: 0, unresolved: 0, conflicts: 0 };
  for (const [i, { id, steps }] of cases.entries()) {
    for (const [j, { search, inputs, regressions: phase03 }] of steps.entries()) {
      const { compare, at } = search;
      const prior = previous.cases[i].steps[j];
      const reference = prior.search;
      if (!same(compare.at, reference.at) ||
          !same(compare.control.slice(0, reference.display.length), reference.display.map(d => d.candidate)) ||
          compare.control.length !== reference.eligible) issues.add("control_changed");
      if (!same(compare.ranked.slice(0, search.display.length), search.display.map(d => d.candidate)) ||
          !same(compare.ranked.toSorted(), compare.control.toSorted())) issues.add("ranked_pool_mismatch");
      if (!same(compare.queries.map(q => q.before.length), prior.inputs.map(q => q.omitted)) ||
          !same(compare.queries.map(q => q.after.length), inputs.map(q => q.omitted))) issues.add("omission_mismatch");
      for (const key of Object.keys(groups)) groups[key] += compare.groups[key].length;
      if (!search.cohort) continue;
      rows.push({ id, ...search });
      const phase1 = cutoffs.flatMap(k => measures.filter(m => at[k][m] < reference.at[k][m]).map(m => m + "@" + k));
      if (phase03.length || phase1.length) regressions.push({ id, phase03, phase1 });
      if (reference.dates || ["CN07", "EN08", "VR06", "MX04", "MX08"].includes(id)) {
        const target = ["MX04", "MX08"].includes(id) ? 2 : 1;
        required[id] = { target, hits: at[6].hits };
        if (!(at[6].hits >= target)) issues.add("required_" + id);
      }
    }
  }
  if (groups.conflicts) issues.add("different_content_merged");
  if (Object.keys(required).length !== policy.development.dateCases + 5) issues.add("required_count");
  const regular = cohort(rows.filter(s => s.cohort === "regular"));
  const small = cohort(rows.filter(s => s.cohort === "small"));
  gates("regular", regular, previous.summary.regular, summary.regular, issues);
  gates("small", small, previous.summary.small, summary.small, issues);
  const topics = {};
  for (const [topic, items] of Map.groupBy(rows.filter(s => s.cohort === "regular"), r => r.id.slice(0, 2))) {
    topics[topic] = cohort(items);
  }
  return { passed: !issues.size, issues: [...issues], phase1Hash, regular, small, topics, required, groups, regressions };
}
