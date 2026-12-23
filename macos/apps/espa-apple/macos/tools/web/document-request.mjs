// SPDX-License-Identifier: MIT
import { lookup } from "node:dns/promises";
import { isIP } from "node:net";
import { brotliDecompressSync, gunzipSync, inflateSync } from "node:zlib";
import { canonicalUrl } from "./identity.mjs";
import { bounded, contentEncoding, isPublicAddress, responseError, retryGate, transfer } from "./transport.mjs";

function safeReference(value) {
  return typeof value === "string" && value.isWellFormed() && value.length <= 16384 &&
    !/[\p{Cc}\\]/u.test(value) && !/^(?:https?:)?\/\/+[^/?#]*@/i.test(value.trim()) &&
    [...value].length <= 8192;
}

export function pageUrl(value) {
  if (!safeReference(value) || !/^https?:\/\/[^/\\?#\s]+/i.test(value.trim())) return;
  try {
    const url = new URL(value);
    if (!url.username && !url.password && url.hostname && url.href.length <= 8192) return url.href;
  } catch {}
}

function blocked(url, site, source) {
  if (/^(?:localhost|.*\.local|.*\.localhost|.*\.internal)$/.test(site) ||
      isIP(site) && !isPublicAddress(site) ||
      url.port && !["80", "443", "8080", "8443"].includes(url.port)) return true;
  if (!source) return false;
  const { allowed_domains, excluded_domains, languages, from } = source.filters;
  const inside = domain => site === domain || site.endsWith("." + domain);
  if (allowed_domains && !allowed_domains.some(inside) || excluded_domains?.some(inside)) return true;
  // A feed's language and publication time cannot be attributed to a different document.
  return Boolean((languages || from !== undefined) && canonicalUrl(url.href) !== source.source.canonical_url);
}

function payload(response, maxBytes) {
  const body = Buffer.from(response.body);
  const encoding = contentEncoding(response);
  if (encoding === "identity") return { body };
  const decode = new Map([["gzip", gunzipSync], ["br", brotliDecompressSync], ["deflate", inflateSync]]).get(encoding);
  if (!decode) return { reason: "unsupported_type", stage: "encoding" };
  try { return { body: decode(body, { maxOutputLength: maxBytes }) }; }
  catch (err) {
    return err.code === "ERR_BUFFER_TOO_LARGE" ? { reason: "too_large" } : { reason: "parse_error", stage: "encoding" };
  }
}

const count = n => Number.isSafeInteger(n) && n >= 0 ? n : null;
export function documentTransport(options, context, start, budget, attemptId, lookupSource) {
  const { net, resolveHost = host => lookup(host, { all: true }) } = options;
  const scopedProxy = options.connection?.approveDomain !== undefined;
  const { signal } = context;
  const cap = (field, max) => !(field in context.budget) ? max :
    Math.min(max, count(context.budget[field]) ?? 0);
  const maxBytes = cap("documentBytes", 3 * 1024 * 1024);
  const external = cap("externalRequests", 4);
  const maxRequests = Math.min(budget.requests, net ? 4 : external);
  const end = Math.min(start + budget.duration, context.deadline);
  const retry = retryGate(options.retryAfter);
  const traffic = [];

  async function authorize(destination, resource_id, due = end) {
    if (signal.aborted) return "cancelled";
    if (Date.now() >= due) return "timeout";
    const clock = new AbortController();
    const timer = setTimeout(() => clock.abort(), due - Date.now());
    const active = AbortSignal.any([signal, clock.signal]);
    let allowed;
    try {
      allowed = await bounded(() => context.allows({ operation: "web_fetch", destination, resource_id }), active);
    } catch { allowed = false; }
    finally { clearTimeout(timer); }
    if (signal.aborted) return "cancelled";
    if (active.aborted || Date.now() >= due) return "timeout";
    return allowed === true ? null : "blocked";
  }

  async function exchange(url, site, sourceId, due, byteLimit = maxBytes) {
    const clock = new AbortController();
    const timer = setTimeout(() => clock.abort(), Math.max(0, due - Date.now()));
    const active = AbortSignal.any([signal, clock.signal]);
    let meter;
    try {
      if (signal.aborted) return { reason: "cancelled" };
      if (Date.now() >= due) return { reason: "timeout" };
      const deferred = retry.check(url);
      if (deferred) return { reason: deferred };
      let address;
      let connection = options.connection;
      // Ordinary pages still check the complete system DNS response before choosing a tunnel.
      if (scopedProxy && connection.approveDomain(url, { document: true, method: "GET" }) !== true)
        connection = connection.pinnedDocument;
      if (scopedProxy && !connection?.agent) return { reason: "blocked" };
      if (!connection?.approveDomain) {
        const answers = isIP(site) ? [{ address: site }] : await bounded(() => resolveHost(site, { signal: active }), active);
        if (signal.aborted) return { reason: "cancelled" };
        if (active.aborted || Date.now() >= due) return { reason: "timeout" };
        if (!answers?.length) return { reason: "dns_error" };
        if (answers.every(a => isPublicAddress(a.address))) address = answers[0].address;
        else {
          connection = scopedProxy && options.connection.syntheticDocument?.(url, answers);
          if (!connection?.agent || connection.approveDomain?.(url, { document: true, method: "GET" }) !== true)
            return { reason: "blocked" };
        }
      }
      const denied = await authorize(site, sourceId, due);
      if (denied) return { reason: denied };
      if (sourceId && !lookupSource(sourceId)) return { reason: "snapshot_unavailable" };
      const remaining = due - Date.now();
      if (remaining <= 0 || active.aborted) return { reason: signal.aborted ? "cancelled" : "timeout" };
      const delayed = retry.check(url);
      if (delayed) return { reason: delayed };
      const port = url.port || (url.protocol === "https:" ? "443" : "80");
      const pin = connection?.approveDomain ? undefined : site + ":" + port + ":" + (isIP(address) === 6 ? "[" + address + "]" : address);
      meter = { request_id: attemptId + "-" + traffic.length, attempt_id: attemptId, hop: traffic.length,
        site, http_status: null, sent_bytes: null, received_bytes: null, method: net ? "simulated" : "socket" };
      traffic.push(meter);
      const response = await transfer(net, url.href, {
        ...(connection && { connection }),
        document: true, address, resolve: pin, method: "GET", follow: false, maxBytes: byteLimit,
        timeout: remaining / 1000, signal: active,
        headers: ["Accept: text/html,application/xhtml+xml,text/plain,application/json,application/pdf,*/*;q=0.5"],
      }, meter, context.observeTransfer);
      if (signal.aborted) return { reason: "cancelled" };
      if (active.aborted || Date.now() >= due) return { reason: "timeout" };
      retry.observe(url, response);
      if ([301, 302, 303, 307, 308].includes(response?.status) && response.redirect && !response.error) {
        if (!safeReference(response.redirect)) return { reason: "blocked" };
        let next;
        try {
          const target = new URL(response.redirect, url);
          if (!response.redirect.includes("#")) target.hash = url.hash;
          next = pageUrl(target.href);
        } catch {}
        return next ? { next } : { reason: "blocked" };
      }
      const reason = responseError(response, byteLimit, true);
      if (reason) return { reason };
      if (response.contentType != null && typeof response.contentType !== "string") {
        return { reason: "parse_error" };
      }
      return { ...payload(response, byteLimit), contentType: response.contentType ?? "", url: url.href };
    } catch (err) {
      if (signal.aborted) return { reason: "cancelled" };
      if (active.aborted || Date.now() >= due || err?.code === "ETIMEDOUT" || err?.name === "TimeoutError") {
        return { reason: "timeout" };
      }
      return { reason: meter ? "http_error" : "dns_error" };
    } finally { clearTimeout(timer); }
  }

  async function read(target, source) {
    if (![maxBytes, maxRequests].every(n => Number.isSafeInteger(n) && n > 0)) return { reason: "budget_exhausted" };
    if (!pageUrl(target)) return { reason: "invalid_input" };
    const forecast = target === options.forecastURL ||
      (context.taskPage && /^https:\/\/www\.weather\.com\.cn\/weather\/\d{9}\.shtml$/.test(target));
    const initialOrigin = (scopedProxy || options.sameOriginHttps === true) && new URL(target).origin;
    for (let i = 0; i < maxRequests; i++) {
      // Slow article bodies can still be in flight after the headers. Leave room for parsing in the 30s call.
      const hopMs = forecast ? 5000 : options.parallelSearch && options.preferArticleContent ? 25000 : 15000;
      const due = Math.min(end, Date.now() + hopMs);
      const url = new URL(target);
      try { (context.assertPublic ?? options.assertPublic)?.(url.href); }
      catch { return { reason: "blocked" }; }
      if (initialOrigin && (url.protocol !== "https:" || url.origin !== initialOrigin || url.port)) return { reason: "blocked" };
      if (options.requiredOrigin && url.origin !== options.requiredOrigin) return { reason: "blocked" };
      if (context.approvedOrigin && url.origin !== context.approvedOrigin) return { reason: "blocked" };
      if (options.connection?.agent && (url.protocol !== "https:" || (url.port && url.port !== "8443")))
        return { reason: "blocked" };
      const site = url.hostname.replace(/^\[|\]$/g, "").replace(/\.$/, "");
      if (blocked(url, site, source)) return { reason: "blocked" };
      const sourceId = source?.source.source_id;
      if (!isIP(site) && !options.resolveHost && external === 0) return { reason: "budget_exhausted" };
      const denied = await authorize(site, sourceId, due);
      if (denied) return { reason: denied };
      if (sourceId && !lookupSource(sourceId)) return { reason: "snapshot_unavailable" };
      if (forecast && options.forecastTimeouts?.has(target)) return { reason: "timeout" };
      const result = await exchange(url, site, sourceId, due);
      // Retry only a forecast GET without a response. Re-enter the original budget and grant checks.
      if (forecast && result.reason === "timeout" && !signal.aborted) {
        if (i === 0 && maxRequests > 1 && Date.now() < end && traffic.length === 1 && traffic[0].http_status === null)
          continue;
        options.forecastTimeouts?.add(target);
      }
      if (!result.next) return result;
      target = result.next;
    }
    return { reason: "budget_exhausted" };
  }
  // A single same-origin GET with a fixed path, no redirects, no cookies and the same
  // DNS, approval, cancellation, accounting and proxy rules as the successful document.
  async function pageIcon(page, source) {
    const { icons } = context;
    if (!icons || traffic.length >= maxRequests || end - Date.now() < 1600 || signal.aborted) return;
    const url = new URL("/favicon.ico", page);
    if (url.protocol !== "https:" || url.port || icons.has(url.origin) || !traffic.length ||
        url.hostname !== traffic.at(-1).site || blocked(url, url.hostname, source) ||
        context.approvedOrigin && context.approvedOrigin !== url.origin ||
        options.requiredOrigin && options.requiredOrigin !== url.origin) return;
    (context.assertPublic ?? options.assertPublic)?.(url.href);
    const due = Math.min(end - 500, Date.now() + 1000);
    const sourceId = source?.source.source_id;
    if (await authorize(url.hostname, sourceId, due) || icons.has(url.origin)) return;
    icons.set(url.origin, null);
    const { body } = await exchange(url, url.hostname, sourceId, due, Math.min(maxBytes, 24576));
    if (!body || body.length < 24 || body.length > 24576 || signal.aborted ||
        await authorize(url.hostname, sourceId, due)) return;
    const png = body.subarray(0, 8).toString("hex") === "89504e470d0a1a0a" &&
      body.readUInt32BE(16) <= 512 && body.readUInt32BE(20) <= 512;
    const ico = body.readUInt32BE(0) === 256 && body.readUInt16LE(4) > 0 && body.readUInt16LE(4) <= 32;
    if (png || ico) icons.set(url.origin, body.toString("base64"));
  }
  return { read, traffic, authorize, end, pageIcon };
}
