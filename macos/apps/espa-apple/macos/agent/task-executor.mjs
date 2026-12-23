// SPDX-License-Identifier: MIT
import { randomUUID } from "node:crypto";
import { isDeepStrictEqual } from "node:util";
import { approvalDecision } from "./chat-approval.mjs";

const identifier = s => typeof s === "string" && /^[a-zA-Z][a-zA-Z0-9_.:-]{0,63}$/.test(s) &&
  !Object.hasOwn(Object.prototype, s);
const record = o => o && typeof o === "object" && [Object.prototype, null].includes(Object.getPrototypeOf(o));
const exact = (o, keys) => record(o) && Object.keys(o).length === keys.length && keys.every(k => Object.hasOwn(o, k));
const check = (ok, code = "invalid_task_plan") => { if (!ok) throw Error(code); };
const success = status => status === "succeeded" || status === "accepted";
const failures = new Set(["declined", "failed", "cancelled", "uncertain", "clarify", "blocked", "revoked", "expired", "budget"]);

// Only immutable data crosses a dependency edge. Tool handles and grants stay in the host.
function snapshot(value, depth = 0) {
  check(depth < 48);
  if (Array.isArray(value)) return Object.freeze(value.map(v => snapshot(v, depth + 1)));
  if (record(value)) return Object.freeze(Object.fromEntries(Object.entries(value).map(([k, v]) => [k, snapshot(v, depth + 1)])));
  check(value === null || typeof value === "string" || typeof value === "boolean" || Number.isFinite(value));
  return value;
}

function register(capabilities) {
  const registry = new Map();
  for (const [name, cap] of Object.entries(capabilities)) {
    check(identifier(name) && ["local", "read", "write"].includes(cap.effect) && identifier(cap.output) &&
      record(cap.inputs) && typeof cap.execute === "function" &&
      (cap.effect === "local" || typeof cap.verify === "function"), "invalid_task_capability");
    if (cap.each !== undefined)
      check(cap.effect === "read" && Number.isSafeInteger(cap.each) && cap.each > 0 && cap.each <= 8 &&
        Object.keys(cap.inputs).length === 1, "invalid_task_batch");
    registry.set(name, { ...cap, inputs: snapshot(cap.inputs) });
  }
  return registry;
}

// Resolve and type-check the entire graph before any step can have external effects.
function compile(steps, sources, registry, maxSteps) {
  check(Array.isArray(steps) && steps.length > 0 && steps.length <= maxSteps && record(sources));
  const graph = new Map(), order = [], visiting = new Set();
  for (const step of steps) {
    check(exact(step, ["id", "operation", "inputs"]) && identifier(step.id) && !graph.has(step.id));
    const cap = registry.get(step.operation);
    check(cap && exact(step.inputs, Object.keys(cap.inputs)));
    graph.set(step.id, { step, cap, refs: [] });
  }
  function visit(id) {
    const node = graph.get(id);
    check(node);
    if (node.sorted) return node;
    check(!visiting.has(id), "task_cycle");
    visiting.add(id);
    for (const [name, spec] of Object.entries(node.cap.inputs)) {
      const ref = node.step.inputs[name];
      const type = typeof spec === "string" ? spec : spec.type;
      check(identifier(name) && identifier(type));
      if (exact(ref, ["source"])) {
        check(identifier(ref.source) && Object.hasOwn(sources, ref.source) && !spec.operation && (!spec.source || spec.source === ref.source));
        const source = sources[ref.source];
        check(record(source) && source.type === type && Object.hasOwn(source, "value") &&
          (source.expiresAt === undefined || Number.isSafeInteger(source.expiresAt)));
        node.refs.push({ name, source });
      } else {
        check(exact(ref, ["step"]) && identifier(ref.step) && !spec.source);
        const parent = visit(ref.step);
        check(parent.cap.output === type && (!spec.operation || spec.operation === parent.step.operation));
        node.refs.push({ name, parent });
      }
    }
    node.sorted = true;
    order.push(node);
    visiting.delete(id);
    return node;
  }
  for (const id of graph.keys()) visit(id);
  return order;
}

async function untilAbort(action, signal) {
  signal.throwIfAborted();
  let stop;
  const aborted = new Promise((_, reject) => {
    stop = () => reject(signal.reason);
    signal.addEventListener("abort", stop, { once: true });
  });
  try { return await Promise.race([action(), aborted]); }
  finally { signal.removeEventListener("abort", stop); }
}

// One instance per host-owned run. Reconnection reuses it, never a model-supplied snapshot.
export function createTaskExecutor({ capabilities, mode = "ask", allowed, approve, signal, onStep,
  maxSteps = 32, maxCalls = 32, maxRevisions = 8, deadline = Date.now() + 300_000 }) {
  const registry = register(capabilities);
  check(["auto", "ask"].includes(mode) && Number.isSafeInteger(deadline) &&
    [maxSteps, maxCalls, maxRevisions].every(n => Number.isSafeInteger(n) && n >= 0) && maxSteps <= 32);
  const writes = new Map();
  const declined = [];
  let calls = 0, active;

  async function perform(node) {
    const { cap, step: { id, operation }, callId, revision } = node;
    const identity = { id, operation, revision, callId };
    const emit = status => onStep?.(Object.freeze({ ...identity, status }));
    const result = (status, data) => Object.freeze({ ...identity, status, ...data });
    const external = cap.effect !== "local", write = cap.effect === "write";
    const refs = node.refs.map(ref => ref.source ?? ref.parent.result);
    if (node.refs.some(ref => ref.parent && ref.parent.result?.status !== "succeeded")) return result("blocked");
    const inputs = Object.freeze(Object.fromEntries(node.refs.map(({ name }, i) => [name, refs[i].value])));
    const expiresAt = Math.min(deadline, ...refs.map(ref => ref.expiresAt ?? Infinity));
    const clock = new AbortController();
    const lifetime = AbortSignal.any([clock.signal, node.cancel.signal, signal].filter(Boolean));
    let revoked = false, finished = false, dispatched = false;
    const current = () => {
      if (revoked || finished || lifetime.aborted || Date.now() >= expiresAt) return false;
      try { if (external && allowed?.(ctx) !== true) revoked = true; } catch { revoked = true; }
      return !revoked;
    };
    const stopped = () => result(clock.signal.aborted || Date.now() >= expiresAt ? "expired" :
      lifetime.aborted ? "cancelled" : "revoked");
    const ctx = Object.freeze({ ...identity, effect: cap.effect, inputs, expiresAt, signal: lifetime, current });
    const timer = setTimeout(() => clock.abort(), Math.max(1, Math.min(2_147_483_647, expiresAt - Date.now())));
    try {
      if (!current()) return stopped();
      if (calls >= maxCalls) return result("budget");
      if (write && writes.has(operation)) return result("blocked");
      if (declined.some(previous => previous.operation === operation && isDeepStrictEqual(previous.inputs, inputs)))
        return result("blocked");
      if (external && cap.delegatedApproval !== true) {
        const decision = approvalDecision({ mode, risk: write ? "confirm" : "read", allowed: true,
          channel: typeof approve === "function", needsApproval: cap.needsApproval, paid: cap.paid });
        if (decision.action === "deny") return result("blocked");
        if (decision.action === "confirm") {
          emit("waiting");
          const yes = await untilAbort(() => approve(inputs, ctx), lifetime);
          if (!current()) return stopped();
          if (yes !== true) {
            declined.push({ operation, inputs });
            return result("declined");
          }
        }
      }
      emit("running");
      if (!current()) return stopped();
      calls++;
      dispatched = true;
      // Reserve before invoking the adapter. A replan or lost response cannot undo a write.
      if (write) writes.set(operation, node);
      const output = await untilAbort(() => cap.execute(inputs, ctx), lifetime);
      if (output?.status === "declined" || output?.status === "cancelled") declined.push({ operation, inputs });
      if (failures.has(output?.status)) return result(output.status);
      const unknown = write ? "uncertain" : "failed";
      if (!success(output?.status) || (output.status === "succeeded" && output.value === undefined) ||
          (output.expiresAt !== undefined && !Number.isSafeInteger(output.expiresAt))) return result(unknown);
      const data = snapshot({ ...(output.value !== undefined && { value: output.value }),
        ...(output.evidence !== undefined && { evidence: output.evidence }),
        expiresAt: Math.min(expiresAt, output.expiresAt ?? Infinity) });
      if (external && (data.evidence == null || cap.verify(Object.freeze({ ...data, status: output.status }), ctx) !== true))
        return result(unknown);
      if (!write && !current()) return stopped();
      if (!write && Date.now() >= data.expiresAt) return result("expired");
      return result(output.status, data);
    } catch {
      if (write && dispatched) return result("uncertain");
      return current() ? result("failed") : stopped();
    } finally {
      finished = true;
      clearTimeout(timer);
    }
  }

  async function execute(node) {
    const result = await perform(node);
    const { id, operation, revision, callId, status } = result;
    onStep?.(Object.freeze({ id, operation, revision, callId, status }));
    return result;
  }

  // A bounded list of links is one dependency, but each read has its own identity and approval.
  async function readEach(node) {
    const [ref] = node.refs;
    const input = ref.parent?.result ?? ref.source;
    if (ref.parent && input?.status !== "succeeded") return execute(node);
    const items = input.value;
    if (!Array.isArray(items) || !items.length || items.length > node.cap.each) {
      const { step: { id, operation }, revision, callId } = node;
      const result = Object.freeze({ id, operation, revision, callId, status: "blocked" });
      onStep?.(result);
      return result;
    }
    const results = [];
    for (const value of items) {
      const result = await execute({ ...node, callId: results.length ? randomUUID() : node.callId,
        refs: [{ name: ref.name, source: { value, expiresAt: input.expiresAt } }] });
      if (result.status !== "succeeded") return result;
      results.push(result);
    }
    return Object.freeze({ ...results[0], value: Object.freeze(results.map(r => r.value)),
      evidence: Object.freeze(results.map(r => r.evidence)), expiresAt: Math.min(...results.map(r => r.expiresAt)) });
  }

  async function drive(plan) {
    for (const node of plan.order) {
      if (active !== plan) return { revision: plan.revision, status: "cancelled", steps: {} };
      node.pending ??= (node.cap.each ? readEach(node) : execute(node)).then(result => { node.result = result; });
      await node.pending;
    }
    const results = plan.order.map(node => node.result);
    const status = results.find(r => !success(r.status))?.status ??
      (results.some(r => r.status === "accepted") ? "accepted" : "succeeded");
    return Object.freeze({ status, revision: plan.revision, steps: Object.freeze(Object.fromEntries(results.map(r => [r.id, r]))) });
  }

  async function run(steps, { sources = {}, revision = 1 } = {}) {
    const proposal = snapshot({ steps, sources });
    if (active && revision === active.revision) {
      check(isDeepStrictEqual(active.proposal, proposal), "task_revision_conflict");
      return active.promise;
    }
    check(revision === (active?.revision ?? 0) + 1 && revision <= maxRevisions, "invalid_task_revision");
    const order = compile(proposal.steps, proposal.sources, registry, maxSteps);
    const nodes = new Map();
    for (const node of order) {
      const previous = active?.nodes.get(node.step.id);
      for (const ref of node.refs) if (ref.parent) ref.parent = nodes.get(ref.parent.step.id);
      const reuse = previous && isDeepStrictEqual(previous.step, node.step) &&
        node.refs.every(({ source, parent }, i) => parent === previous.refs[i].parent &&
          isDeepStrictEqual(source, previous.refs[i].source));
      nodes.set(node.step.id, reuse ? previous : { ...node, revision, callId: randomUUID(), cancel: new AbortController() });
    }
    for (const [id, old] of active?.nodes ?? []) if (nodes.get(id) !== old) old.cancel.abort();
    const plan = { nodes, order: [...nodes.values()], proposal, revision };
    active = plan;
    plan.promise = Promise.resolve().then(() => drive(plan));
    return plan.promise;
  }
  return { run, receipts: () => [...writes.values()].map(n => n.result).filter(Boolean) };
}
