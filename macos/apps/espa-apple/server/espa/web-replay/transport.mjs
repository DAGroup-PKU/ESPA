// SPDX-License-Identifier: MIT
import { setImmediate as nextTurn } from "node:timers/promises";

function pinFor({ host, addresses }, url) {
  const target = new URL(url);
  const port = target.port || (target.protocol === "https:" ? "443" : "80");
  const address = addresses[0];
  return host + ":" + port + ":" + (address.includes(":") ? "[" + address + "]" : address);
}

// Only return transport fields. In particular, the original route may contain the answer or PDF transcription.
function reply(route, maxBytes, failure) {
  const { url, contentType, sent, redirect, headers } = route;
  const body = Buffer.from(route.body, route.encoding);
  // Model curl rejecting an oversized file after HTTP headers. Counters are frozen, not a wire cutoff.
  const status = failure ? 0 : route.status;
  const error = failure ?? route.error ?? (body.length > maxBytes ? "too_large" : null);
  return {
    ok: !error && status >= 200 && status < 300, status, url, contentType, redirect: redirect ?? "",
    ...(headers && { headers: { ...headers } }), sent, received: failure ? 0 : route.received,
    body: error ? Buffer.alloc(0) : body, error,
  };
}

export async function exchange(step, budget, invoke, onAdvance = () => {}, schedule) {
  const { requests, dns, context = {} } = step;
  const trace = { dns: 0, requests: 0, sent: 0, received: 0, elapsedMs: 0, peakConcurrency: 0, aborted: false, events: [] };
  const issues = new Set();
  const servedRoutes = [];
  const controller = new AbortController();
  const used = new Set();
  const pending = new Set();
  let resolved = 0;
  let cancelAt = Infinity;

  function record(type) {
    const event = { atMs: trace.elapsedMs, type };
    trace.events.push(event);
    return event;
  }
  function refuse(event, issue) {
    // The caller can catch and discard any transport exception.
    issues.add(issue);
    event.issue = issue;
    throw new Error(issue);
  }
  function cancel() {
    trace.aborted = true;
    cancelAt = Infinity;
    record("abort");
    controller.abort();
  }
  async function resolveHost(host) {
    const event = record("dns");
    trace.dns++;
    if (trace.aborted) refuse(event, "after_cancel");
    if (!dns[resolved] || dns[resolved].host !== host) refuse(event, "unexpected_dns");
    if (resolved !== servedRoutes.length) refuse(event, "redirect_order");
    event.route = resolved;
    return dns[resolved++].addresses.map(address => ({ address }));
  }

  // Yield between virtual instants so Promise continuations can dispatch dependent work at the current time.
  function enqueue() {
    if (!schedule) return setImmediate(advance);
    const next = Math.min(cancelAt, ...Array.from(pending, p => p.due));
    schedule(next, advance);
  }
  function advance() {
    trace.elapsedMs = Math.min(cancelAt, ...Array.from(pending, p => p.due));
    onAdvance(trace.elapsedMs);
    if (trace.elapsedMs === cancelAt) cancel();
    for (const item of pending) {
      if (trace.aborted && !item.signal?.aborted) issues.add("missing_signal");
      const aborted = item.signal?.aborted && !context.ignoresAbort;
      if (!aborted && item.due > trace.elapsedMs) continue;
      pending.delete(item);
      const response = reply(item.route, item.maxBytes, aborted ? "ABORT_ERR" : item.failure);
      const { status, sent, received, error } = response;
      trace.sent += sent;
      trace.received += received;
      Object.assign(record("response"), item.identity, { status, sent, received, error });
      const changed = status !== item.route.status || error !== (item.route.error ?? null);
      servedRoutes.push(changed ? { ...item.route, status, error, sent, received } : item.route);
      item.resolve(response);
    }
    if (pending.size) enqueue();
  }

  async function net(url, options) {
    const event = record("request");
    trace.requests++;
    const { method = "GET", body, resolve, follow = true, signal, timeout = 9, maxBytes = 1048576 } = options ?? {};
    if (trace.aborted || signal?.aborted) refuse(event, "after_cancel");
    if (trace.requests > budget.requestsPerCall) refuse(event, "request_budget");
    const matching = requests.filter(r => r.url === url);
    if (!matching.length) refuse(event, "unexpected_request");
    const byMethod = matching.filter(r => r.method === method);
    if (!byMethod.length) refuse(event, "method_mismatch");
    const byBody = byMethod.filter(r => JSON.stringify(r.post) === body);
    if (!byBody.length) refuse(event, "body_mismatch");
    const route = byBody.find(r => !used.has(r));
    if (!route) refuse(event, "duplicate_request");
    const index = requests.indexOf(route);
    const identity = { route: index, provider: route.provider ?? "document" };
    Object.assign(event, identity);
    if (!route.provider) {
      if (index !== servedRoutes.length) refuse(event, "redirect_order");
      if (resolved !== index + 1) refuse(event, "missing_dns");
      if (resolve !== pinFor(dns[index], url)) refuse(event, "pin_mismatch");
      if (follow !== false) refuse(event, "auto_redirect");
    } else if (step.fallback?.includes(route.provider) && index !== servedRoutes.length) {
      refuse(event, "fallback_order");
    }
    const limit = route.provider ? budget.searchBytes : budget.documentBytes;
    if (!Number.isSafeInteger(maxBytes) || maxBytes <= 0 || maxBytes > limit) refuse(event, "byte_limit");
    if (!Number.isFinite(timeout) || timeout <= 0) refuse(event, "invalid_timeout");
    if (pending.size >= budget.concurrency) refuse(event, "concurrency_exceeded");
    used.add(route);
    if (context.abort === "in_sogou" && route.provider === "sogou") cancelAt = trace.elapsedMs + context.afterDispatchMs;
    if (context.abort === "in_fetch" && !route.provider) cancelAt = trace.elapsedMs + context.afterDispatchMs;
    const end = trace.elapsedMs + route.delayMs;
    const due = Math.min(end, trace.elapsedMs + timeout * 1000, budget.deadlineMsPerCall);
    if (end > budget.deadlineMsPerCall && due === budget.deadlineMsPerCall) issues.add("deadline");
    return new Promise(done => {
      pending.add({ route, identity, maxBytes, signal, due, failure: due < end ? "ETIMEDOUT" : null, resolve: done });
      trace.peakConcurrency = Math.max(trace.peakConcurrency, pending.size);
      if (pending.size === 1) enqueue();
    });
  }

  if (context.abort === "before_dns") cancel();
  let result, error = null;
  try {
    result = await invoke({ net, resolveHost, signal: controller.signal });
  } catch (caught) {
    error = ["AbortError", "TimeoutError", "TypeError", "SyntaxError", "RangeError"].includes(caught?.name) ? caught.name : "Error";
  }
  if (context.ignoresAbort && trace.aborted) {
    trace.returnedMs = trace.elapsedMs;
    if (!pending.size) issues.add("waited_for_late_response");
  } else if (pending.size) issues.add("unfinished_request");
  const original = pending.size && JSON.stringify(result);
  while (pending.size) await nextTurn();
  if (original && JSON.stringify(result) !== original) issues.add("late_mutation");
  if (resolved !== dns.length) issues.add("missing_dns");
  if (servedRoutes.length !== requests.length) issues.add("missing_request");
  if (context.abort && !trace.aborted) issues.add("missing_cancel");
  return { result, error, servedRoutes, trace, issues: [...issues] };
}
