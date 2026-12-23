// SPDX-License-Identifier: MIT
import { recordBlock } from "./public-record.mjs";
import { forecastBlocks } from "./forecast.mjs";
import { createHash, randomUUID } from "node:crypto";
import { fields, limits, failure, documentFailure } from "./contracts.mjs";
import { canonicalUrl } from "./identity.mjs";
import { bounded } from "./transport.mjs";
import { documentTransport, pageUrl } from "./document-request.mjs";
import { parseDocument } from "./parse-document.mjs";
import { compute, isolate } from "./compute.mjs";
import { parsePdf } from "./pdf.mjs";
import { formatPage, present } from "./excerpts.mjs";

const emptyReasons = new Set(["empty_body", "anchor_missing", "requires_rendering"]);
// HTML excerpts cannot reproduce the original byte hash. Keep card links bound to this exact host receipt.
const cardViews = new WeakMap();
const viewDigest = evidence => createHash("sha256").update(JSON.stringify(evidence)).digest("hex");

export function capturedCards(evidence) {
  const view = cardViews.get(evidence);
  if (view && view.digest === viewDigest(evidence)) return view.cards;
}
const errors = {
  invalid_input: "请提供一个有效的公开网页地址或来源编号。", blocked: "未获授权或地址被拒绝，不能读取本机或局域网地址。",
  dns_error: "无法解析域名。", timeout: "读取网页超时。", rate_limited: "网站限流，读取未完成。",
  http_error: "网站请求失败。", too_large: "文档超过读取上限。", parse_error: "无法解析文档。",
  unsupported_type: "不支持该文档格式。", challenge: "网站要求人工验证，未取得正文。",
  budget_exhausted: "读取或输出预算不足。", cancelled: "已取消网页读取。",
  snapshot_unavailable: "来源或快照已失效，请重新取得来源。",
};
const valid = s => typeof s === "string" && s.isWellFormed() && !!s.trim() && !/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/.test(s);

function input(args, legacy) {
  if (!fields(args, legacy ? ["url"] : ["url", "source_id", "focus", "max_chars"])) return;
  if (Object.hasOwn(args, "url") === Object.hasOwn(args, "source_id")) return;
  if ("url" in args ? !pageUrl(args.url) : !valid(args.source_id)) return;
  if ("focus" in args && (!valid(args.focus) || [...args.focus].length > 1024)) return;
  if ("max_chars" in args && (!Number.isSafeInteger(args.max_chars) || args.max_chars < 1 || args.max_chars > 12000)) return;
  return { url: pageUrl(args.url), source_id: args.source_id, focus: args.focus?.trim(), limit: args.max_chars ?? 12000 };
}

async function parse(response, options, source, context, end, legacy) {
  const { body, url, contentType } = response;
  const type = contentType.split(";")[0].trim().toLowerCase();
  const { hash, origin: site, pathname } = new URL(url);
  const retrieved_at = new Date().toISOString();
  if (options.localPdfOnly && (type === "application/pdf" || body.subarray(0, 5).toString() === "%PDF-"))
    return { reason: "unsupported_type", localPdfOnly: true };
  options.onParse?.({ bytes: body.length, contentType });
  const pdf = type === "application/pdf" || !type && body.subarray(0, 5).toString() === "%PDF-";
  const preferArticleContent = !legacy && options.preferArticleContent === true;
  const repository = preferArticleContent && site === "https://github.com" && /^\/[\w.-]+\/[\w.-]+\/?$/.test(pathname) &&
    pathname.replace(/\/$/, "").toLowerCase();
  const modelCard = preferArticleContent && site === "https://huggingface.co" &&
    /^\/(?!(?:datasets|spaces|models|collections)\/)[\w.-]+\/[\w.-]+\/?$/i.test(pathname);
  const sortLabels = preferArticleContent || legacy === true && options.readSortLabels === true;
  const readCards = legacy === true && sortLabels && options.readRankingCards === true && type === "text/html";
  if (context.signal.aborted) return { reason: "cancelled" };
  const parsed = isolate(body.length) ?
    await compute("document", { body, contentType, hash, pdf, sortLabels, readCards, preferArticleContent, modelCard, repository }, context, end) :
    pdf ? parsePdf(body) : parseDocument(body, contentType, hash, sortLabels, readCards, preferArticleContent, modelCard, repository);
  if (parsed.reason && !emptyReasons.has(parsed.reason)) {
    const stage = parsed.stage ?? (parsed.reason === "unsupported_type" ? "media_type" : "extract");
    return { reason: parsed.reason, stage };
  }
  if (pdf && hash && parsed.blocks.length) {
    const match = /^#page=(\d+)$/i.exec(hash);
    const anchor = match ? parsed.blocks.findIndex(b => b.page === Number(match[1])) : -1;
    if (anchor < 0) parsed.reason = "anchor_missing";
    else parsed.anchor = anchor;
  }
  const record = !legacy && options.publicRecord?.url === url && response.requested === url &&
    !parsed.reason && parsed.blocks[0]?.kind === "json" && recordBlock(options.publicRecord, parsed.blocks[0].text);
  if (record) parsed.blocks = [record];
  const forecasts = !legacy && !hash && type === "text/html" && site === "https://www.weather.com.cn" &&
    (context.taskPage || options.forecastURL === url) && response.requested === url && !parsed.reason &&
    forecastBlocks(url, body.toString("utf8", 0, 262144), Date.parse(retrieved_at));
  if (forecasts?.length) parsed.blocks = forecasts;
  const title = parsed.title || url;
  const id = source?.source_id ?? randomUUID();
  const origin = source ?? { source_id: id, url: response.requested, canonical_url: canonicalUrl(response.requested),
    title, publisher: null, content_group_id: id, published_at: null, date_precision: null, origins: [] };
  const sortedHtml = sortLabels && ["text/html", "application/xhtml+xml"].includes(type || parsed.inferredType);
  const document = { snapshot_id: randomUUID(), source_id: id, title, requested_url: response.requested,
    final_url: url, retrieved_at, content_type: type || parsed.inferredType || (pdf ? "application/pdf" : "text/plain"),
    content_hash: createHash("sha256").update(body).digest("hex"),
    parser_version: record ? "public-record-1" : forecasts?.length ? "forecast-" + forecasts.length : pdf ? "pdf-1" : readCards ? "document-4" : sortedHtml ? "document-3" : "document-1",
    quality: parsed.reason === "requires_rendering" ? parsed.reason : parsed.blocks.length ? "readable" : "empty",
    anchor_matched: hash ? parsed.anchor !== undefined : null, capture_complete: true };
  return { source: origin, document, parsed };
}

function pageTraffic(traffic, completed) {
  return traffic.map(t => {
    const redirect = [301, 302, 303, 307, 308].includes(t.http_status);
    return { site: t.site, sent: t.sent_bytes, received: t.received_bytes, status: t.http_status,
      redirect, ok: redirect || completed };
  });
}

function cached(result, start, stages) {
  const copy = structuredClone(result);
  const lines = copy.text.split("\n");
  while (lines[0]?.startsWith("[ESPA网络]")) lines.shift();
  copy.text = lines.join("\n").trimStart();
  Object.assign(copy.web.metrics, { elapsed_ms: Date.now() - start, stages_ms: stages, traffic: [],
    cost: 0, cache_hit: true, output_chars: [...copy.text].length, output_bytes: Buffer.byteLength(copy.text) });
  return { result: copy };
}

export async function readDocument(args, options, context, { legacy, fullPage, reject, replay, lookupSource } = {}) {
  const start = Date.now();
  const stages = { search: 0, fetch: 0, parse: 0, rank: 0, extract: 0 };
  const budget = limits(context.budget);
  const params = input(args, legacy);
  const limit = Math.min(params?.limit ?? 12000, Number.isSafeInteger(budget.chars) ? Math.max(0, budget.chars) : 0);
  const id = randomUUID();
  const { authorize, read, traffic, end, pageIcon } = documentTransport(options, context, start, budget, id, lookupSource);
  let stop = reject ?? (!params ? "invalid_input" : null);
  if (!stop && !Object.values(budget).every(n => Number.isSafeInteger(n) && n > 0)) stop = "budget_exhausted";
  const resource = params?.source_id;
  stop ??= await authorize(undefined, resource);
  if (!stop && replay) {
    if (replay.pending) {
      const clock = new AbortController();
      const timer = setTimeout(() => clock.abort(), Math.max(0, Math.ceil(end - Date.now())));
      try { await bounded(() => replay.pending, AbortSignal.any([clock.signal, context.signal])); }
      catch { stop = context.signal.aborted ? "cancelled" : "timeout"; }
      finally { clearTimeout(timer); }
    }
    if (!stop && (!replay.result || replay.expires <= Date.now())) stop = "snapshot_unavailable";
    if (!stop) {
      const snapshot = replay.result.web.evidence.documents[0].snapshot_id;
      for (const { site } of replay.result.web.metrics.traffic) {
        stop = await authorize(site, resource);
        stop ??= await authorize(site, snapshot);
        if (stop) break;
      }
      stop ??= await authorize(undefined, snapshot);
      stop ??= await authorize(undefined, resource);
      if (!stop && resource && !lookupSource(resource)) stop = "snapshot_unavailable";
      if (!stop && (!replay.result || replay.expires <= Date.now())) stop = "snapshot_unavailable";
      if (!stop) return cached(replay.result, start, stages);
    }
  }

  let stored, response, material, output, page, pageStatus;
  if (!stop && resource) {
    stored = lookupSource(resource);
    if (!stored) stop = "snapshot_unavailable";
  }
  if (!stop) {
    const requested = stored?.source.url ?? params.url;
    const fetching = performance.now();
    response = await read(requested, stored);
    if (context.wall) context.wall.fetch = performance.now() - fetching;
    stages.fetch = Date.now() - start;
    stop = response.reason;
    if (!stop && Date.now() >= end) stop = "timeout";
    if (context.signal.aborted) stop = "cancelled";
    if (!stop) {
      const before = Date.now(), began = performance.now();
      material = await parse({ ...response, requested }, options, stored?.source, context, end, legacy);
      stages.parse = Date.now() - before;
      if (context.wall) context.wall.parse = performance.now() - began;
      stop = material.reason;
      if (!stop && Date.now() >= end) stop = "timeout";
      if (context.signal.aborted) stop = "cancelled";
    }
    if (!stop) {
      const before = Date.now(), began = performance.now();
      const { document, parsed } = material;
      pageStatus = traffic.at(-1)?.http_status;
      if (context.icons && !parsed.reason && /text\/html/i.test(response.contentType))
        await pageIcon(response.url, stored).catch(() => {});
      page = { url: response.url, title: parsed.title || "", traffic: pageTraffic(traffic, true) };
      output = present(page, document, parsed, params.focus, limit, fullPage, !legacy && options.preferArticleContent === true);
      stages.extract = Date.now() - before;
      if (context.wall) context.wall.extract = performance.now() - began;
      if (!output && !fullPage) stop = "budget_exhausted";
      if (!output && fullPage) output = { text: "", passages: [], truncated: true };
    }
    if (!stop) {
      for (const { site } of traffic) {
        stop = await authorize(site, resource);
        if (stop) break;
      }
      stop ??= await authorize(undefined, resource);
      if (!stop && resource && !lookupSource(resource)) stop = "snapshot_unavailable";
    }
  }
  if (context.signal.aborted) stop = "cancelled";
  const reason = stop ?? material.parsed.reason;
  const stage = !legacy && options.preferArticleContent && (response?.stage ?? material?.stage);
  const detail = documentFailure(stage, reason);
  const status = pageStatus ?? traffic.at(-1)?.http_status ?? null;
  const state = stop ? failure(stop, stop === "cancelled" && output ? "complete" : "none") : { outcome: "completed", matches: reason ? "empty" : "hits",
    coverage: "complete", reasons: reason ? [reason] : [] };
  const attempts = traffic.length ? [{ attempt_id: id, provider: "document", state: state.outcome,
    http_status: status, ...(reason && { reason }), ...(detail && { failure_stage: stage }), raw_count: stop ? null : 1,
    usable_count: stop ? null : Number(!reason), elapsed_ms: Date.now() - start }] : [];
  if (stop) {
    const error = stop === "unsupported_type" && material?.localPdfOnly ? "请通过本地 PDF 附件选择文件和页码。" :
      stop === "http_error" && status >= 400 ? "网站返回 HTTP " + status + "。" : detail ? detail + "。" : errors[stop];
    page = { error, traffic: pageTraffic(traffic, false) };
    const text = formatPage(page);
    output = { text: [...text].length <= limit ? text : "", passages: [], truncated: false };
  }
  const { text, passages, truncated } = output;
  const evidence = { sources: stop ? [] : [structuredClone(material.source)],
    documents: stop ? [] : [material.document], passages, truncated };
  if (!stop && !truncated && material.parsed.cards) {
    const cards = Object.freeze(material.parsed.cards.map(card => Object.freeze(card)));
    cardViews.set(evidence, { cards, digest: viewDigest(evidence) });
  }
  const metrics = { elapsed_ms: Date.now() - start, stages_ms: stages, traffic, cache_hit: false,
    output_chars: [...text].length, output_bytes: Buffer.byteLength(text), tokens: null, token_method: null,
    cost: 0, currency: null, cost_method: options.net ? "simulated" : "free" };
  const web = { version: 1, operation: "web_fetch", execution: { ...state, queries: [], attempts }, evidence, metrics };
  const snapshot = stop ? undefined : { ...material.document, blocks: material.parsed.blocks };
  return { page, result: { text, isError: !!stop, web }, snapshot, expires: stored?.expires };
}

export function legacyFetch(args, options = {}, fullPage = false) {
  const current = options.context ?? {};
  return readDocument(args, options, {
    signal: options.signal ?? current.signal ?? new AbortController().signal,
    deadline: current.deadline ?? Date.now() + 30000, budget: current.budget ?? {},
    allows: typeof current.allows === "function" ? current.allows : () => current.allows === true || current.allows === undefined,
  }, { legacy: true, fullPage });
}

export async function fetchPage(url, options = {}) {
  return (await legacyFetch({ url }, options, true)).page;
}
