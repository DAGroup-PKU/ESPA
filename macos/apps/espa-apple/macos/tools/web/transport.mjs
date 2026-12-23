// SPDX-License-Identifier: MIT
import { lookup } from "node:dns/promises";
import { request } from "node:https";
import { request as httpRequest } from "node:http";
import { isIP } from "node:net";

export function isPublicAddress(ip) {
  if (isIP(ip) === 4) {
    const [a, b, c] = ip.split(".").map(Number);
    if ([0, 10, 127].includes(a) || a >= 224) return false;
    if (a === 169 && b === 254 || a === 172 && b >= 16 && b <= 31) return false;
    if (a === 192 && (b === 168 || b === 0 || b === 88 && c === 99)) return false;
    if (a === 100 && b >= 64 && b <= 127) return false;
    if (a === 198 && (b === 18 || b === 19 || b === 51 && c === 100)) return false;
    return !(a === 203 && b === 0 && c === 113);
  }
  if (isIP(ip) !== 6 || ip.includes("%")) return false;
  const host = new URL("http://[" + ip + "]/").hostname.slice(1, -1);
  return /^[23][0-9a-f]{3}:/.test(host) && !/^(?:2002:|2001:(?:0:|:|db8:|2:(?:0:|:))|3ff[0-f]:)/.test(host);
}

function header(response, name) {
  const headers = response?.headers;
  if (!headers) return;
  if (typeof headers.get === "function") return headers.get(name);
  for (const key of Object.keys(headers)) if (key.toLowerCase() === name) return headers[key];
}

export function contentEncoding(response) {
  const value = response.contentEncoding ?? header(response, "content-encoding") ?? "identity";
  return typeof value === "string" ? value.trim().toLowerCase() : "";
}

function retryTime(response, now) {
  const wait = String(response.retryAfter ?? header(response, "retry-after") ?? "").trim();
  if (/^\d+$/.test(wait)) return Math.min(Number.MAX_SAFE_INTEGER, now + Number(wait) * 1000);
  const time = Date.parse(wait);
  return Number.isFinite(time) && new Date(time).toUTCString() === wait ? time : 0;
}

// Use a run-local table with no background timers. Concurrent responses may extend but never shorten a delay.
export function retryGate(table = new Map()) {
  const origin = url => url.origin.replace(/\.(?=:\d+$|$)/, "");
  const capacity = 256;
  return {
    check(url) {
      if (!table.size) return null;
      const now = Date.now();
      for (const [key, until] of table) if (until <= now) table.delete(key);
      if (table.has(origin(url))) return "rate_limited";
      return table.size >= capacity || table.has(null) ? "budget_exhausted" : null;
    },
    observe(url, response, cooldown = 0) {
      if (response?.status !== 429 && !cooldown) return;
      const now = Date.now(), hint = response ? retryTime(response, now) : 0;
      const until = hint > now ? hint : now + cooldown;
      if (until <= now) return;
      const site = origin(url);
      // If more in-flight origins fill the table, pause new origins until all overflow hints expire.
      const key = table.has(site) || table.size < capacity ? site : null;
      table.set(key, Math.max(until, table.get(key) ?? 0));
    },
  };
}

// v1 recordings identify Mwmbl by /search?s=. Send the canonical path in one exchange.
export function searchEndpoint(url) {
  return url.replace(/^https:\/\/api\.mwmbl\.org\/search\?s=/, "https://api.mwmbl.org/search/?s=");
}

// Socket errors can include hostnames and certificate data. Only report stable categories to the trial.
export function tlsFailure(code) {
  if (code === "ECONNRESET") return "reset";
  if (code === "ETIMEDOUT") return "timeout";
  if (code === "ECONNREFUSED") return "refused";
  if (code === "ERR_SSL_WRONG_VERSION_NUMBER") return "protocol";
  if (["ERR_TLS_CERT_ALTNAME_INVALID", "DEPTH_ZERO_SELF_SIGNED_CERT", "SELF_SIGNED_CERT_IN_CHAIN",
    "CERT_HAS_EXPIRED", "CERT_NOT_YET_VALID", "UNABLE_TO_VERIFY_LEAF_SIGNATURE",
    "UNABLE_TO_GET_ISSUER_CERT_LOCALLY"].includes(code)) return "certificate";
}

// Resolve and authorize outside the socket. A document redirect returns to the caller for a fresh check.
export function pinnedRequest(url, { headers, method, body, address, signal, maxBytes, document = false, connection }) {
  return new Promise(resolve => {
    signal.throwIfAborted();
    const extra = Object.fromEntries((headers ?? []).map(line => {
      const colon = line.indexOf(":");
      return [line.slice(0, colon), line.slice(colon + 1).trim()];
    }));
    let socket, stream, status = 0, done = false;
    let stage = connection?.agent ? "proxy" : "connect";
    const onTunnel = () => { stage = "tls"; };
    function finish(error, data, cause) {
      if (done) return;
      done = true;
      signal.removeEventListener("abort", abort);
      const failure = stage === "tls" ? tlsFailure(cause ?? error) : undefined;
      connection?.observe?.({ site: new URL(url).hostname, stage, status: status || null, ...(failure && { failure }) });
      resolve({ status, error, ...data, sent: socket?.bytesWritten ?? null, received: socket?.bytesRead ?? null });
      if (error || data?.redirect) {
        stream?.destroy();
        if (!req.destroyed) req.destroy?.();
      }
    }
    function abort() { finish("ABORT_ERR"); }
    // Authorize exactly the path sent on the wire, including Mwmbl's canonical trailing slash.
    const endpoint = document ? url : searchEndpoint(url);
    const send = document && url.startsWith("http:") ? httpRequest : request;
    const delegated = connection?.approveDomain !== undefined;
    if (delegated && (!connection.agent || address !== undefined)) throw Error("invalid_domain_proxy");
    let agent = false;
    if (connection?.agent) {
      if (send !== request || (!delegated && !isPublicAddress(address))) throw Error("invalid_tunnel");
      agent = connection.agent({ url: endpoint, address, signal, onTunnel, document, method });
      if (!agent) throw Error("missing_tunnel");
    }
    const req = send(endpoint, {
      agent, method, signal, family: isIP(address), rejectUnauthorized: true,
      lookup: (_host, _options, done) => delegated ? done(Error("unexpected_dns")) : done(null, address, isIP(address)),
      headers: { "Accept-Encoding": "identity", "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.6",
        "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Version/18.0 Safari/605.1.15",
        ...extra },
    }, res => {
      if (done) return res.destroy();
      stream = res;
      stage = "http";
      status = res.statusCode;
      res.on("error", () => finish("http_error"));
      res.on("close", () => finish("http_error"));
      if (document && status >= 300 && status < 400 && res.headers.location) {
        return finish(null, { redirect: res.headers.location });
      }
      if ([402, 429, 432].includes(status)) return finish("http_error", { retryAfter: header(res, "retry-after") });
      if (status < 200 || status >= 300) return finish("http_error");
      if (Number(res.headers["content-length"]) > maxBytes) return finish("too_large");
      if (!document && contentEncoding(res) !== "identity") return finish("unsupported_type");
      const parts = [];
      let bytes = 0;
      res.on("data", chunk => {
        if (done) return;
        bytes += chunk.length;
        if (bytes > maxBytes) return finish("too_large");
        parts.push(chunk);
      });
      res.on("end", () => {
        if (done) return;
        if (res.complete === false) return finish("http_error");
        finish(null, { ok: true, contentType: res.headers["content-type"],
          contentEncoding: res.headers["content-encoding"], body: Buffer.concat(parts) });
      });
    });
    req.on("socket", value => {
      socket = value;
      if (!connection) return;
      if (connection.agent) stage = "http";
      else {
        value.once("connect", () => { stage = value.encrypted ? "tls" : "http"; });
        if (value.encrypted) value.once("secureConnect", () => { stage = "http"; });
      }
    });
    req.on("error", err => finish(err.code ?? "http_error", undefined, err.cause?.code));
    req.on("close", () => finish("http_error"));
    signal.addEventListener("abort", abort, { once: true });
    try { req.end(body); }
    catch (err) { finish(err.code ?? "http_error"); }
  });
}

// Give cooperative dependencies a turn to report their final byte counts, without waiting on a stuck one.
export async function bounded(work, signal) {
  signal.throwIfAborted();
  let stop, turn;
  const cancelled = new Promise((_, reject) => {
    stop = () => { turn = setImmediate(() => reject(signal.reason)); };
    signal.addEventListener("abort", stop, { once: true });
  });
  try { return await Promise.race([work(), cancelled]); }
  finally {
    signal.removeEventListener("abort", stop);
    if (turn) clearImmediate(turn);
  }
}

const count = n => Number.isSafeInteger(n) && n >= 0 ? n : null;

export async function transfer(net, url, params, meter, observe) {
  let result;
  // The host may have to close the turn before the socket reports its byte counts.
  const measured = observe?.({ ...meter });
  try {
    result = await bounded(() => (net ?? pinnedRequest)(url, params), params.signal);
  } catch (err) {
    if (params.signal.aborted && err === params.signal.reason) throw err;
    result = { status: err?.status, sent: err?.sent, received: err?.received, retryAfter: header(err, "retry-after"),
      error: err?.name === "TimeoutError" ? "ETIMEDOUT" : err?.code || "http_error" };
  }
  meter.sent_bytes = count(result?.sent);
  meter.received_bytes = count(result?.received);
  meter.http_status = count(result?.status) || null;
  measured?.({ ...meter });
  return result;
}

export function responseError(result, maxBytes, document = false) {
  if (result?.status === 429) return "rate_limited";
  if (result?.error === "ETIMEDOUT" || result?.status === 408) return "timeout";
  if (result?.error === "too_large") return "too_large";
  if (result?.error === "unsupported_type") return "unsupported_type";
  if (!result?.ok || result.error || !(result.status >= 200 && result.status < 300)) return "http_error";
  if (Number(header(result, "content-length")) > maxBytes) return "too_large";
  if (typeof result.body !== "string" && !(result.body instanceof Uint8Array)) return "parse_error";
  if (Buffer.byteLength(result.body) > maxBytes) return "too_large";
  if (result.status === 206) return "parse_error";
  if (!document && contentEncoding(result) !== "identity") return "unsupported_type";
  return null;
}

export function searchTransport(options, context, limits, start) {
  const { net, resolveSearchHost = host => lookup(host, { all: true }) } = options;
  const { signal, deadline, budget } = context;
  const end = Math.min(deadline, start + limits.duration);
  const retry = retryGate(options.retryAfter);
  const traffic = [];
  let spent = 0;
  function withinPrice() {
    const { baiduPrice } = options;
    return Number.isFinite(baiduPrice?.amount) && baiduPrice.amount >= 0 && Boolean(baiduPrice.currency) &&
      baiduPrice.currency === budget.currency && Number.isFinite(budget.maxCost) &&
      spent + baiduPrice.amount <= budget.maxCost;
  }

  async function authorize(destination, active = signal) {
    if (signal.aborted) return "cancelled";
    if (Date.now() >= end || active.aborted) return "timeout";
    try {
      const allowed = await bounded(() => context.allows({ operation: "web_search", destination }), active);
      if (signal.aborted) return "cancelled";
      if (Date.now() >= end || active.aborted) return "timeout";
      return allowed === true ? null : "blocked";
    } catch {
      return signal.aborted ? "cancelled" : active.aborted ? "timeout" : "blocked";
    }
  }

  async function send(attempt, site, spec, keyless = false, groupDeadline) {
    const { url, ...params } = spec;
    const destination = new URL(url);
    if (destination.origin !== "https://" + site) return { reason: "blocked" };
    // Keep a small slice of the call deadline for the final live permission check.
    const reserve = Math.min(100, Math.floor((end - start) / 20));
    const wait = options.multiSearch ? 3500 : options.parallelSearch ? 15000 : 9000;
    const due = Math.min(end - reserve, Date.now() + wait);
    const timer = new AbortController();
    const active = AbortSignal.any(groupDeadline ? [signal, timer.signal, groupDeadline] : [signal, timer.signal]);
    const timeout = setTimeout(() => timer.abort(), Math.max(0, due - Date.now()));
    let record;
    try {
      const refused = await authorize(site, active);
      if (refused) return { reason: refused };
      if (Date.now() >= due) return { reason: "timeout" };
      const deferred = retry.check(destination);
      if (deferred) return { reason: deferred };
      const max = net ? limits.requests : Math.min(limits.requests, budget.externalRequests ?? limits.requests);
      if (traffic.length >= max || !Number.isSafeInteger(max)) return { reason: "budget_exhausted" };
      const paid = attempt.provider === "baidu" && !net;
      if (paid && !withinPrice()) return { reason: "budget_exhausted" };
      let address;
      // Injected offline transports own their DNS simulation unless an explicit resolver is under test.
      const { connection } = options;
      if (connection?.approveDomain !== undefined || !net || options.resolveSearchHost) {
        if (connection?.approveDomain !== undefined) {
          if (!keyless || !connection.agent ||
              connection.approveDomain(destination, { document: false, method: params.method }) !== true)
            return { reason: "blocked" };
        } else {
          const answers = await bounded(() => resolveSearchHost(site, { signal: active }), active);
          if (signal.aborted) return { reason: "cancelled" };
          if (active.aborted || Date.now() >= due) return { reason: "timeout" };
          if (!answers.length) return { reason: "dns_error" };
          if (!answers.every(a => isPublicAddress(a.address))) return { reason: "blocked" };
          address = answers[0].address;
        }
        const denied = await authorize(site, active);
        if (denied) return { reason: denied };
      }
      if (signal.aborted) return { reason: "cancelled" };
      const remaining = due - Date.now();
      if (remaining <= 0 || active.aborted) return { reason: "timeout" };
      if (traffic.length >= max) return { reason: "budget_exhausted" };
      if (paid && !withinPrice()) return { reason: "budget_exhausted" };
      const delayed = retry.check(destination);
      if (delayed) return { reason: delayed };
      if (paid) spent += options.baiduPrice.amount;
      record = { request_id: attempt.attempt_id + "-0", attempt_id: attempt.attempt_id, site, hop: 0,
        http_status: null, sent_bytes: null, received_bytes: null, method: net ? "simulated" : "socket" };
      traffic.push(record);
      const result = await transfer(net, url, { ...params, address, signal: active,
        ...(options.connection && { connection: options.connection }),
        timeout: remaining / 1000, maxBytes: limits.bytes, follow: false }, record, context.observeTransfer);
      if (record.http_status) attempt.http_status = record.http_status;
      if (signal.aborted) return { reason: "cancelled" };
      if (active.aborted || Date.now() >= due) return { reason: "timeout" };
      const quota = keyless && [402, 432].includes(result?.status);
      retry.observe(destination, result, quota ? 900000 : keyless && result?.status === 429 ? 60000 : 0);
      const reason = quota ? "rate_limited" : responseError(result, limits.bytes);
      return reason ? { reason } : { response: result, due };
    } catch (err) {
      if (signal.aborted) return { reason: "cancelled" };
      if (active.aborted || Date.now() >= due || err?.code === "ETIMEDOUT" || err?.name === "TimeoutError") {
        return { reason: "timeout" };
      }
      return { reason: record ? "http_error" : "dns_error" };
    } finally {
      clearTimeout(timeout);
    }
  }
  const quotaError = url => retry.observe(new URL(url), null, 900000);
  return { authorize, send, traffic, end, quotaError, get spent() { return spent; } };
}
