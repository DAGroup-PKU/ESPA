// SPDX-License-Identifier: MIT
import { mock } from "node:test";
import { setImmediate as nextTurn } from "node:timers/promises";
import { isDeepStrictEqual as same } from "node:util";
import { createWebSession } from "../../../macos/tools/web-tools.mjs";
import { decoded, fingerprint, sha256 } from "../fixtures/web/model.mjs";
import { scoreSearchResponse } from "./search-v1.mjs";
import { scoreFetchResponse } from "./fetch-v1.mjs";
import { scoreFindResponse } from "./find-v1.mjs";
import { exchange } from "./transport.mjs";
import { summarize } from "./acceptance-score.mjs";
import policy from "./policy-v1.json" with { type: "json" };

function runtime(create) {
  let current;
  const session = create({
    baiduKey: "offline-fixture",
    get first() { return current?.step.first?.slice(); },
    get fallback() { return current?.step.fallback?.slice(); },
    net(url, options) {
      const { budget, limits } = policy;
      const search = current.step.operation === "web_search";
      current.requests.push(options.timeout * 1000 <= (search ? limits.searchMs : limits.fetchHopMs) &&
        options.maxBytes === (search ? budget.searchBytes : budget.documentBytes) &&
        options.follow === false && options.signal instanceof AbortSignal);
      return current.net(url, options);
    },
    resolveHost: (...args) => current.resolveHost(...args),
    onPool(rows) { current.pool = structuredClone(rows); },
    onParse(info) { current.parses.push(structuredClone(info)); },
    onCacheWrite() { current.writes++; },
    onSnapshot(snapshot) { current.snapshots.push(structuredClone(snapshot)); },
  });
  return { session, connect(observation) { current = observation; } };
}

function score(row, observation, parent, crossScope) {
  const { step, response, start, pool } = observation;
  if (step.operation === "web_search") return scoreSearchResponse(row, step, response, pool);
  if (step.operation === "web_fetch") return scoreFetchResponse(row, step, response, observation, start);
  if (!parent) throw Error("Missing snapshot binding");
  return scoreFindResponse(step, { ...observation, parses: observation.parses.length }, parent, crossScope);
}

function binding(observation, result, owner, index) {
  const { step, response, snapshots } = observation;
  const route = step.requests.at(-1);
  const evidence = response.result?.web?.evidence;
  const [block] = snapshots[0]?.blocks ?? [];
  const doc = evidence?.documents?.[0], source = evidence?.sources?.[0];
  return { owner, index, route, original: decoded(route), doc, source, block,
    verified: result.reading.verified && !!doc?.snapshot_id && doc.snapshot_id !== step.saveAs &&
      snapshots[0]?.blocks?.length === 1 && !result.issues.length };
}

// Run scheduled calls on the same virtual clock, including the interval after cancellation.
async function overlap(steps, invoke, epoch) {
  const queue = [], calls = [];
  const schedule = (at, run) => queue.push({ at, run });
  steps.forEach((step, index) => {
    const start = step.context?.startFromCaseMs ?? 0;
    schedule(start, () => {
      calls[index] = invoke(step, index, (ms, advance) => schedule(start + ms, advance));
    });
  });
  while (queue.length) {
    queue.sort((a, b) => a.at - b.at);
    const { at, run } = queue.shift();
    mock.timers.setTime(epoch + at);
    run();
    await nextTurn();
  }
  return Promise.all(calls);
}

export async function replayCase(row, create = createWebSession) {
  const sessions = new Map(), saved = new Map(), ids = new Set();
  const epoch = Date.parse(row.clock);
  async function invoke(step, index, schedule) {
    const { context = {}, operation } = step;
    const args = structuredClone(step.args);
    const runId = context.runId ?? (row.independentSteps ? "run-" + index : "run");
    const owner = JSON.stringify([runId, context.botId]);
    const find = operation === "find_in_page";
    const parent = find && saved.get(args.snapshot_id);
    if (find) args.snapshot_id = parent?.doc?.snapshot_id;
    // Present the original handle to its owning session, with the caller's actual identity.
    const key = parent?.owner ?? owner;
    const crossScope = key !== owner;
    if (!sessions.has(key)) sessions.set(key, runtime(create));
    const host = sessions.get(key);
    const start = Date.now();
    const obs = { step, start, requests: [], grants: [], parses: [], snapshots: [], writes: 0 };
    const target = { matches: step.expect.matches, requests: step.requests.length, dns: step.dns.length,
      required: step.expect.required.length, ...(operation === "web_search" && { limit: step.args.max_results ?? 6 }) };
    try {
      obs.response = await exchange(step, row.budget, deps => {
        host.connect(Object.assign(obs, deps));
        return host.session.call(operation, args, {
          workspaceId: "offline-" + row.id, conversationId: "synthetic", botId: context.botId,
          runId, callId: "call-" + index, signal: deps.signal, timezone: row.timezone,
          deadline: start + row.budget.deadlineMsPerCall, budget: { ...row.budget },
          allows(grant) { obs.grants.push(grant); return context.allows ?? true; },
        });
      }, ms => mock.timers.setTime(start + ms), schedule);
      const result = score(row, obs, parent, crossScope);
      const check = (ok, code) => { if (!ok) result.issues.push(code); };
      const { trace } = result;
      check(trace.requests === target.requests && trace.dns === target.dns &&
        obs.requests.length === target.requests && obs.requests.every(Boolean), "transport_limits");
      check(trace.peakConcurrency <= row.budget.concurrency && trace.elapsedMs <= row.budget.deadlineMsPerCall &&
        result.measurement.chars <= row.budget.outputChars, "budget");
      check(obs.grants.every(g => g.operation === operation) && step.requests.every(r =>
        obs.grants.some(g => g.destination === new URL(r.url).hostname)), "grant_destination");
      if (step.expect.outcome !== "completed") {
        check(!obs.writes && !obs.snapshots.length && !obs.pool?.length, "write_after_failure");
      }
      if (step.saveAs) {
        const original = binding(obs, result, owner, index);
        const id = original.doc?.snapshot_id;
        check(original.verified && !ids.has(id) && !saved.has(step.saveAs), "snapshot_binding");
        saved.set(step.saveAs, original);
        ids.add(id);
      }
      if (context.forceRefresh) {
        const prior = [...saved.values()].find(r => r.index !== index && r.route.url === step.args.url);
        check(prior?.verified && prior.owner === owner && result.reading.verified &&
          obs.response.result.web.metrics.cache_hit === false, "refresh");
      }
      if (result.search?.dates || step.args.languages || step.args.allowed_domains) {
        check(result.search?.at[6]?.hits > 0, "filtered_direct_hit");
      }
      return { index, operation, startMs: start - epoch, expected: target,
        ...(parent && { parent: parent.index, crossScope }), grants: obs.grants.length, writes: obs.writes, ...result };
    } catch {
      // Keep the frozen denominator and any observed transfers even if one assertion cannot be evaluated.
      return { index, operation, startMs: start - epoch, expected: target, trace: obs.response?.trace,
        issues: ["unscored_step"] };
    }
  }

  mock.timers.enable({ apis: ["Date"], now: epoch });
  try {
    const steps = [];
    if (row.steps.some(s => s.context?.startFromCaseMs !== undefined)) {
      steps.push(...await overlap(row.steps, invoke, epoch));
    } else {
      for (const [i, step] of row.steps.entries()) {
        if (row.independentSteps) mock.timers.setTime(epoch);
        mock.timers.setTime(Date.now() + (step.context?.advanceMs ?? 0));
        steps.push(await invoke(step, i));
      }
    }
    return { id: row.id, steps };
  } finally {
    for (const { session } of sessions.values()) session.close();
    mock.timers.reset();
  }
}

export async function runAcceptance(rows, manifest) {
  if (sha256(manifest) !== policy.baseline.acceptanceManifest ||
      rows.map(row => row.id + " " + fingerprint(row) + "\n").join("") !== manifest ||
      !rows.every(row => row.split === "acceptance" && row.version === policy.dataset && same(row.budget, policy.budget))) {
    throw Error("Frozen acceptance inputs changed");
  }
  const cases = [];
  for (const row of rows) cases.push(await replayCase(row));
  return { manifest: sha256(manifest), summary: summarize(cases), cases };
}
