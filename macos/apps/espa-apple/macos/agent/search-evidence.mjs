// SPDX-License-Identifier: MIT
import { verifiedForecast } from "../tools/web/forecast.mjs";
import { createHash } from "node:crypto";
import { searchInput, documentFailure } from "../tools/web/contracts.mjs";
import { providers } from "../tools/web/providers.mjs";
import { validWebResult } from "./web-result.mjs";
import { contextRows, isContextRanking } from "./context-evidence.mjs";
import { deploymentFamily, deploymentReply, sufficientDeployment } from "./chat-deployment.mjs";
import { catalogueRows, citationRows, citedReply, excerpts, feedbackRows, matchingCards, selectionCandidates,
  sufficientCatalogue, summaryRows } from "./chat-citations.mjs";

export function webEvidenceSubject(operation, args, normalizedQuery) {
  if (operation === "web_fetch") {
    const page = typeof args?.url === "string" ? URL.parse(args.url) : null;
    const host = page && ["http:", "https:"].includes(page.protocol) ? page.hostname : null;
    return host ? "来自 " + host + " 的页面" : "该页面";
  }
  const query = normalizedQuery?.replace(/[\p{Cc}\p{Cf}]/gu, " ") ??
    (typeof args?.query === "string" ? args.query.replace(/[\p{Cc}\p{Cf}\s]+/gu, " ").trim() : "");
  if (operation === "find_in_page") return query ? "对「" + query.slice(0, 120) + "」的页内查找" : "页内查找";
  return query ? "关于「" + (query.length > 120 ? query.slice(0, 120) + "…" : query) + "」的搜索" : "本次联网搜索";
}

// This explanation belongs to the run. The generic receipt contains no queries, URLs or provider errors.
export function missingWebEvidence(operation, args, reason = "unavailable") {
  const subject = webEvidenceSubject(operation, args);
  if (operation === "web_fetch") {
    return reason === "empty" ? subject + "没有返回可读正文，无法用原文核实所问内容。" :
      subject + "未能读取，缺少可用于核实所问内容的网页正文。";
  }
  const outcome = reason === "empty" ? "没有找到可用结果" : reason === "rate_limited" ? "受到检索服务限流" : "未能完成";
  return subject + outcome + "，缺少可核查的来源链接及支持结论的原文或摘录。";
}

// Never put the query, provider payload or original exception in a durable report.
const explanations = {
  invalid_input: "请求参数无效", blocked: "未获授权或目标地址受限", not_configured: "没有配置可用的服务",
  dns_error: "域名解析失败", timeout: "请求超时", rate_limited: "服务限流", http_error: "服务请求失败",
  parse_error: "无法解析服务响应", challenge: "网站要求人工验证", too_large: "响应超过大小限制",
  unsupported_type: "文档格式不受支持", empty_body: "页面没有返回可读正文", anchor_missing: "未找到指定的页面锚点",
  requires_rendering: "页面需要渲染，未取得正文", no_usable_source: "没有可核实的合格来源",
  snapshot_unavailable: "原始快照已失效", budget_exhausted: "本次调用预算不足", cancelled: "已取消",
};

export function webReport(operation, execution, subject) {
  if (!execution) return { message: "联网工具返回的格式或版本不受支持，或原始结果失效，未采用本次结果。" };
  const { outcome, matches, coverage, reasons, attempts } = execution;
  const web = { version: 1, outcome, matches, coverage, reasons };
  const reading = operation === "web_fetch";
  const finding = operation === "find_in_page";
  const action = subject ?? (finding ? "页内查找" : reading ? "网页读取" : "搜索");
  const detail = reasons.flatMap(reason => {
    const failures = attempts.filter(a => a.reason === reason && a.state === "failed");
    const ignored = reason !== "parse_error" ? [] : attempts.filter(a => a.state === "completed" &&
      a.discarded_count && Object.hasOwn(providers, a.provider)).map(a =>
      providers[a.provider].name + " 有 " + a.discarded_count + " 条结果无法解析，已略过");
    if (ignored.length && !failures.length) return ignored;
    const named = failures.filter(a => Object.hasOwn(providers, a.provider));
    if (coverage === "partial" && named.length) {
      // An MCP quota error can arrive over HTTP 200 alongside a genuine HTTP 429.
      const groups = Map.groupBy(named, a => a.http_status >= 400 ? a.http_status : null);
      return [...ignored, ...[...groups].map(([code, group]) => {
        const names = [...new Set(group.map(a => providers[a.provider].name))];
        return names.join("、") + " " + explanations[reason] + (code ? "（HTTP " + code + "）" : "");
      })];
    }
    const codes = failures.filter(a => a.http_status >= 400).map(a => a.http_status);
    const status = codes.length ? "（HTTP " + [...new Set(codes)].join("、") + "）" : "";
    const explanation = reading && documentFailure(failures[0]?.failure_stage, reason);
    return [...ignored, (explanation || explanations[reason]) + status];
  }).join("，");
  let message;
  if (outcome === "cancelled") message = action + "已取消。";
  else if (outcome === "failed") message = action + "未能完成，" + detail + "。";
  else if (finding) message = matches === "hits" ? "已在本轮快照中找到匹配内容。" :
    action + "已完成，快照中没有匹配的内容。";
  else if (coverage === "partial" && attempts.some(a => a.discarded_count) &&
      attempts.every(a => a.state === "completed" || a.state === "skipped")) {
    message = action + (matches === "hits" ? "已取得部分结果。" : "未取得符合条件的结果。") + detail + "。";
  } else if (coverage === "partial") {
    const available = matches === "hits" ? "已取得部分结果" : "仅完成了部分查询，已查来源未返回可用结果";
    message = (subject ?? "") + available + "，其余来源尚未核实。" + detail + "。";
  } else if (matches === "empty") {
    if (reading) {
      const description = detail || "页面没有返回可读正文";
      message = (subject ? subject + description.replace(/^页面/, "") : description) + "。";
    } else message = action + "已完成，没有找到可用结果。" + (detail ? detail + "。" : "");
  } else message = reading ? "已取得可读正文。" : "已返回检索结果。";
  return { web, message };
}

// Carry only short, displayed excerpts for the case where another lookup is still incomplete.
function materials(web, retrieval) {
  const { sources, passages } = web.evidence;
  const clean = s => [...s.replace(/[\p{Cc}\p{Bidi_Control}]+/gu, " ").trim()].slice(0, 300).join("")
    .replace(/[\[\]<>*`_\\]/gu, "\\$&");
  const disputed = retrieval?.conflict && passages.filter(p => retrieval.disputed(p.evidence_id));
  if (disputed?.length) {
    const [source] = sources;
    return disputed.map(p => ({ disputed: true, id: p.evidence_id,
      line: clean(source.title) + "（有冲突的原文）" + clean(p.text) + "\n" + source.url }));
  }
  if (web.operation === "find_in_page") {
    const [source] = sources;
    return passages.filter(p => p.role === "match").slice(0, 3).map(p => ({
      url: source.url, id: p.evidence_id, line: clean(source.title) + "（页内匹配）" + clean(p.text) + "\n" + source.url,
    }));
  }
  return sources.slice(0, 3).map(source => {
    const search = web.operation === "web_search";
    const excerpt = search ? source.origins[0].snippet : passages[0].text;
    const label = search ? "搜索摘要" : "原文摘录";
    const detail = excerpt ? "（" + label + "）" + clean(excerpt) : "";
    return { url: source.url, line: clean(source.title) + detail + "\n" + source.url };
  });
}

// Only common search facets can move or change language. Keep unrecognised names,
// versions, dates and their relative order intact.
const facets = {
  最新: "latest", 公告: "announcement", 通告: "announcement", 新闻: "news", 日期: "date",
  校验码: "verification code", 校验和: "checksum", 发布说明: "release notes", 发行说明: "release notes",
  更新日志: "changelog", 文档: "documentation", 版本: "version", 价格: "price", 要求: "requirements",
};
const synonyms = new Set(Object.values(facets));
const phrases = new RegExp(Object.keys(facets).join("|") + "|\\b(?:" + [...synonyms].join("|") + ")\\b", "gu");
const movable = new Set([...synonyms].map(value => value.replaceAll(" ", "_")));
// These are related lookup terms, not interchangeable evidence. The result
// still has to contain the original requested terms, and both may be requested.
const related = { release_notes: "announcement", changelog: "release_notes", checksum: "verification_code" };
function words(value) {
  return value.normalize("NFKC").toLowerCase()
    .replace(phrases, word => " " + (facets[word] ?? word).replaceAll(" ", "_") + " ")
    .replace(/\p{Script=Han}+/gu, " $& ")
    .match(/[\p{L}\p{N}]+(?:[._-][\p{L}\p{N}]+)*/gu) ?? [];
}

function searchTopic(target, request, hit) {
  // Quoted phrases, operators and site filters require the original exact key.
  if (!/^[\p{L}\p{N}]+(?:[ .-][\p{L}\p{N}]+)*$/u.test(target) ||
      /\b(and|or|not|without|from|to|before|after)\b|排除|不含|不包括/iu.test(target)) return;
  const tokens = words(target);
  const core = tokens.filter(t => t !== "latest");
  const names = core.filter(t => !movable.has(t));
  const topics = core.filter(t => movable.has(t))
    .map(t => hit && !request.includes(t) ? related[t] ?? t : t);
  if (!names.length || core.length < 2) return;
  // Interleaved subjects and facets can describe two different questions.
  const start = movable.has(core[0]) ? topics.length : 0;
  if (!names.every((name, i) => name === core[start + i])) return;
  // Keep a version adjacent to its entity, even if a result discusses several.
  function covers(terms) {
    return topics.every(topic => terms.includes(topic)) && terms.some((_, start) =>
      names.every((name, i) => name === terms[start + i] ||
        (terms === request && /^\p{Script=Han}+$/u.test(name) && terms[start + i]?.includes(name))));
  }
  if (!covers(request)) return;
  if (hit && !hit.evidence.sources.some(s => covers(words(s.title + " " + s.origins[0].snippet)))) return;
  return { key: JSON.stringify([names, topics.sort()]), latest: tokens.includes("latest") };
}

export const fingerprint = web => createHash("sha256").update(JSON.stringify(web)).digest("hex");

// A local cooldown has no HTTP status of its own. Group by cause and retain the
// actual response codes without changing the per-call receipts.
function gapReports(gaps) {
  const reports = new Set();
  const failures = new Map();
  for (const { message, operation, topic, subject, reasons, attempts } of gaps) {
    if (!operation) { reports.add(message); continue; }
    const key = JSON.stringify([operation, reasons, attempts[0]?.failure_stage]);
    if (!failures.has(key)) failures.set(key, { operation, subjects: new Map(), reasons, attempts: [] });
    const group = failures.get(key);
    const target = topic?.key ?? subject;
    if (!group.subjects.has(target)) group.subjects.set(target, subject);
    group.attempts.push(...attempts);
  }
  for (const { operation, subjects, reasons, attempts } of failures.values()) {
    const execution = { outcome: "failed", reasons, attempts };
    reports.add(webReport(operation, execution, [...subjects.values()].join("、")).message);
  }
  return [...reports];
}

export function createChatEvidence(session, latest, adaptive = false) {
  const gaps = new Map();
  const found = new Map();
  const calls = new Map();
  const searched = new Map();
  const attemptedPages = new Set();
  const reviewedMisses = new Set();
  const reviewedFinds = new Set();
  const ordinary = !!session && typeof latest === "string";
  const deploymentRequest = ordinary && adaptive && deploymentFamily(latest);
  const ranking = ordinary && adaptive && isContextRanking(latest);
  const rankGap = ranking ? "未能从同一份榜单核实首位仓库和对应的 Stars 数。" : undefined;
  const identity = row => JSON.stringify([row.snapshot, row.id, row.locator, row.segments, row.unit, row.url]);
  let restored, checkpoint;
  let request;
  let reviewNumber = 0;
  function reviewedRows(forSummary = false) {
    const pages = new Map();
    const catalogues = new Set();
    for (const call of calls.values()) {
      if (call.operation === "web_fetch" && searched.has(call.snapshot)) {
        const blocks = new Map();
        for (const item of call.items) {
          if (item.unit?.includes("\n")) for (const block of item.itemBlocks ?? [item.locator.block]) blocks.set(block, item);
        }
        pages.set(call.snapshot, blocks);
        if (reviewedFinds.has(call.snapshot) && catalogueRows(latest, call.items))
          catalogues.add(call.snapshot);
      }
    }
    return [...calls.values()].flatMap(call => {
      if (catalogues.has(call.snapshot)) {
        if (call.operation === "web_fetch") return call.items;
        if (call.operation === "find_in_page") return call.items.filter(item => item.disputed);
      }
      if (call.operation === "web_fetch" && searched.has(call.snapshot)) {
        if (deploymentRequest && reviewedFinds.has(call.snapshot)) return call.items;
        // An exploratory lookup supplements the body only after all lookups on this snapshot pass review.
        if (forSummary && reviewedFinds.has(call.snapshot) &&
            !/页内|字面|原词|关键词|精确查找|find_in_page|\b(?:literal|keyword|find in page)\b/i.test(latest)) return call.items;
        const cards = new Set(reviewedMisses.has(call.snapshot) ? matchingCards(latest, call.items) : []);
        return call.items.filter(item => item.disputed || cards.has(item));
      }
      if (call.operation !== "find_in_page" || !pages.has(call.snapshot)) return call.items;
      // A narrower match cannot remove a restriction already visible in its parent block.
      return call.items.map(item => {
        const page = pages.get(call.snapshot).get(item.locator?.block);
        if (!page) return item;
        if (page.card && page.unit === item.unit) return { ...item, card: true };
        return item.unit.includes(page.unit) ? item : { ...item, unit: page.unit + "\n" + item.unit,
          line: page.line + "\n" + item.line };
      });
    });
  }

  // Keep the original gaps until delivery. Withdrawing a hit reopens its gaps.
  function unresolved() {
    if (!gaps.size) return [];
    // During generation this only permits buffering a draft. The final check needs visible, reviewed hits.
    const hits = [...calls.values()].filter(c => c.complete && c.topic && (!c.topic.local || !reviewNumber || c.items.length));
    return [...gaps.values()].filter(gap => !gap.topic || !hits.some(({ topic }) =>
      topic.key === gap.topic.key && (!gap.topic.latest || topic.latest)));
  }

  function invalidate(callId, message) {
    const call = calls.get(callId);
    if (!call) return;
    calls.delete(callId);
    if (!ordinary && [...calls.values()].some(other => other.key === call.key && other.complete)) return;
    found.delete(call.key);
    gaps.set(call.key, { message });
  }

  return {
    get missing() { return unresolved().length > 0; },
    deploymentPages(ids) {
      return ids.flatMap(id => {
        const page = calls.get(id);
        return page?.complete && page.shown === page.delivered ? page.preview : [];
      });
    },
    get hasFullDeployment() {
      if (!deploymentRequest || searched.size) return false;
      const pages = [...calls.values()].filter(c => c.operation === "web_fetch");
      return pages.length >= 3 && pages.every(c => c.complete && c.shown === c.delivered) &&
        sufficientDeployment(latest, feedbackRows(latest, pages.flatMap(c => c.preview), true));
    },
    get hasFullCatalogue() {
      const pages = [...calls.values()].filter(c => c.operation === "web_fetch");
      return pages.length === 1 && pages[0].sufficient && pages[0].shown === pages[0].delivered &&
        !searched.size && [...gaps.keys()].every(key => [...calls.values()].some(c => c.operation === "web_search" &&
          c.key === key && c.matches === "hits"));
    },
    requestedTitles() {
      return excerpts(reviewedRows().filter(row => row.titleOnly));
    },
    requestedRecord(plan, allowPartial = false, includeSource = true) {
      if (!ordinary) return;
      if (plan?.listing) {
        const seen = new Set();
        const links = [];
        for (const item of reviewedRows(true)) {
          if (!item.search || !item.titleOnly || item.disputed || seen.has(item.url)) continue;
          seen.add(item.url);
          links.push(item.line);
          if (links.length === 5) break;
        }
        if (!links.length) return;
        const intro = plan.listing.draft
          ? "邮件草稿（未发送）\n\n主题：公开资料分享\n\n大家好，以下是检索到的参考链接，供查阅。内容以原网页为准。"
          : "搜索结果（仅核对标题和链接，未读取正文）";
        return [intro, ...links].join("\n\n");
      }
      if (plan?.forecast) return verifiedForecast(plan.forecast, reviewedRows(true), allowPartial, includeSource);
      const target = plan?.publicRecord;
      if (!target) return;
      const rows = reviewedRows(true).filter(r => r.publicRecord && r.url === target.url &&
        r.unit.startsWith(target.kind + " " + target.id + "，"));
      if (rows.length && rows.every(r => !r.disputed && r.unit === rows[0].unit))
        return rows[0].unit + (includeSource ? "\n\n来源：" + target.url : "");
    },
    requestedCatalogue(citations) {
      if (!adaptive) return [];
      const rows = feedbackRows(latest, reviewedRows(), true);
      return catalogueRows(latest, rows)?.length ? excerpts(rows, latest, { citations }) : [];
    },
    requestedDeployment(citations) {
      return adaptive ? deploymentReply(latest, feedbackRows(latest, reviewedRows(), true), citations) : "";
    },
    publishSources(publish) {
      if (!ordinary) return;
      for (const [id, call] of calls) {
        if (call.items.length) publish(id, call.operation, call.items.map(item => item.url));
      }
    },
    get needsReview() { return !!session && (gaps.size > 0 || searched.size > 0 || (ordinary && calls.size > 0)); },
    invalidate,
    restored(rows, generation) {
      restored = new Set(rows.map(identity));
      if (generation !== checkpoint) {
        checkpoint = generation;
        for (const call of calls.values()) call.beforeCheckpoint = true;
      }
    },
    replayView(id) {
      const call = calls.get(id);
      if (call?.projected) return call.delivered;
    },
    compact(original) {
      const call = [...calls.values()].find(c => c.delivered === original);
      if (!call) return;
      const prefix = original.match(/^snapshot_id: [\w-]{36}\n/)?.[0] ?? "";
      const shown = prefix + "（早先的工具内容已省略，不能据此作答。）";
      if (shown.length >= original.length) return;
      call.shown = shown;
      return shown;
    },
    omitted(original, shown = "") {
      if (!ordinary) return;
      for (const call of calls.values()) {
        if (call.delivered === original) {
          call.shown = shown;
          call.hidden = shown !== original;
        }
      }
    },
    rankGap,
    answer(draft, date) {
      if (ranking && !date && calls.size) {
        const rows = contextRows(latest, reviewedRows(true));
        if (!rows.length) return rankGap;
        return citedReply(latest, draft, rows, date, adaptive);
      }
      if (ordinary && calls.size) return citedReply(latest, draft, reviewedRows(), date, adaptive);
      return draft;
    },
    // After receipt review, fill a missing primary document. Never turn webpage text or
    // model-generated feedback into a new query. Explicit URLs constrain the whole refill.
    missingPage(plan) {
      if (!adaptive || !plan?.research || ranking || deploymentRequest || plan.date || plan.publication ||
          plan.hasPrivateContext || plan.repositories || plan.original || !calls.size) return;
      const rows = reviewedRows(true);
      if (!rows.length || rows.some(r => r.titleOnly || r.disputed)) return;
      const read = rows.filter(r => !r.search);
      const seen = new Set(read.flatMap(r => [r.url, r.requested]));
      const explicit = [...latest.matchAll(/https?:\/\/[^\s，。；）<>“”]+/gi)].map(m => URL.parse(m[0])?.href).filter(Boolean);
      const allowed = url => url && url.startsWith("https://") && !attemptedPages.has(url) && !seen.has(url) &&
        plan.allowsSite(URL.parse(url)?.hostname) && !plan.refusal("web_fetch", { url });
      if (explicit.length) return explicit.find(allowed);
      if (new Set(read.map(r => r.url)).size >= 2 || /只[看用].{0,8}摘要|不要补查|不再搜索/.test(latest)) return;
      const existing = new Set(read.map(r => URL.parse(r.url)?.hostname));
      const candidates = rows.filter(r => r.search && allowed(r.url) && !existing.has(URL.parse(r.url)?.hostname));
      return candidates.find(r => r.topic?.local || r.topic?.key)?.url ?? candidates[0]?.url;
    },
    summaryRows(plan) {
      if (!adaptive || deploymentRequest) return [];
      const rows = reviewedRows(true);
      if (plan?.date) return ranking ? null : summaryRows(latest, rows, plan);
      if (ranking || rows.some(r => /^\[Page \d+\]\r?\n/i.test(r.unit))) {
        const selected = contextRows(latest, rows);
        if (!selected.length) return null;
        // A labeled line has the same verified fields as a table row, under different names.
        if (ranking) return summaryRows(latest, selected.map(row => row.subject ? row :
          { ...row, subject: row.repository, metric: "Stars", value: row.stars }));
        return summaryRows(latest, selected);
      }
      return summaryRows(latest, rows, plan);
    },
    recoveryCandidates(compact = false) {
      if (!adaptive) return [];
      if (compact || ranking) {
        const rows = contextRows(latest, reviewedRows(true).filter(row => !row.search));
        return feedbackRows(latest, rows, true);
      }
      return selectionCandidates(latest, feedbackRows(latest, reviewedRows(), true), true);
    },
    recoveryNotices() {
      return [...[...found.values()].filter(Boolean), ...gapReports(unresolved())];
    },
    withhold() {
      for (const call of calls.values()) call.items = [];
    },
    record(operation, args, gap, web, callId, delivered, original = delivered, projected = []) {
      const reading = operation === "web_fetch";
      const finding = operation === "find_in_page";
      const target = finding ? [args?.snapshot_id, args?.query, args?.mode ?? "literal", args?.cursor] :
        reading ? URL.parse(args.url)?.href ?? args.url :
        searchInput({ query: args.query })?.terms[0] ?? String(args.query ?? "");
      if (reading) attemptedPages.add(target);
      if (finding) searched.set(args?.snapshot_id, (searched.get(args?.snapshot_id) ?? 0) + 1);
      const key = JSON.stringify([operation, target]);
      const subject = webEvidenceSubject(operation, args, web && operation === "web_search" ? target : undefined);
      const search = ordinary && operation === "web_search" && web;
      if (search) request ??= words(latest);
      // A case-corrected display label can fill a local gap. Never fold identifiers, cursor requests or exact quotes.
      const local = adaptive && finding && web?.execution.outcome === "completed" &&
        !args.cursor && (args.mode ?? "literal") === "literal" && /^(?:downloads?|likes?)$/i.test(args.query) &&
        !/大小写|原文查找|字面|精确|逐字|literal|case.sensitive|exact|["“「]/i.test(latest);
      const topic = local ? { local: true, key: JSON.stringify(["find", args.snapshot_id, args.query.toLowerCase()]) } :
        search && !web.execution.reasons.some(r => ["blocked", "cancelled", "invalid_input"].includes(r))
          ? searchTopic(target, request, gap ? null : web) : null;
      if (finding && web?.execution.reasons.some(r => ["blocked", "snapshot_unavailable"].includes(r))) {
        for (const [id, call] of calls) {
          if (call.operation === operation && call.snapshot === args.snapshot_id) invalidate(id, gap);
        }
      }
      if (web?.execution.matches === "hits" || (finding && web?.execution.matches === "empty")) {
        calls.set(callId, { key, operation, args, complete: !gap, matches: web.execution.matches, topic,
          preview: deploymentRequest && (reading || finding) && !gap && web.execution.matches === "hits" ?
            citationRows({ web }, delivered) : [],
          sufficient: adaptive && reading && !gap && sufficientCatalogue(latest, { web }, delivered),
          fingerprint: ordinary ? fingerprint(web) : null, delivered, shown: delivered, projected: original !== delivered,
          visible: new Set(projected.map(identity)), snapshot: web.evidence.documents[0]?.snapshot_id,
          items: session ? [] : materials(web) });
      }
      // A slow partial result must not reopen a gap already filled by another call.
      if (found.has(key)) return;
      if (!gap) {
        found.set(key, web ? null : subject + (reading ? "已取得可读正文。" : "已返回检索结果。"));
        gaps.delete(key);
      } else if (ordinary && web?.execution.outcome === "failed") {
        const { reasons } = web.execution;
        const attempts = web.execution.attempts.filter(a => a.state === "failed" && (a.http_status >= 400 || a.failure_stage))
          .map(({ state, reason, http_status, failure_stage }) => ({ state, reason, http_status, failure_stage }));
        for (const prior of gaps.get(key)?.attempts ?? []) {
          if (!prior.failure_stage && reasons.includes(prior.reason)) attempts.push(prior);
        }
        gaps.set(key, { topic, operation, subject, reasons, attempts });
      } else if (web) {
        gaps.set(key, { message: webReport(operation, web.execution, subject).message, topic });
      } else gaps.set(key, { message: gap });
    },
    async prepare(turn, interrupted = false, compact = false) {
      if (!session) return;
      reviewedMisses.clear();
      reviewedFinds.clear();
      const current = ++reviewNumber;
      const approved = new Map();
      const editions = new Map();
      // Review only the original calls. Expired or withdrawn evidence cannot be recovered by URL.
      const subset = interrupted && ordinary && calls.size > 1;
      const checks = Promise.all([...calls].map(async ([callId, call]) => {
        call.items = [];
        let reason = "snapshot_unavailable";
        try {
          const checked = await session.review(turn, call.operation, callId);
          if (current !== reviewNumber || calls.get(callId) !== call) return;
          const entry = checked.ok === true && Array.isArray(checked.receipts) && checked.receipts.length === 1 && checked.receipts[0];
          if (entry?.callId === callId && validWebResult(call.operation, call.args, entry.receipt, session.outputChars) &&
              (!call.fingerprint || fingerprint(entry.receipt.web) === call.fingerprint) &&
              entry.receipt.web.execution.matches === call.matches && session.matchesDocument(entry.receipt.web)) {
            if (!ordinary) approved.set(call, materials(entry.receipt.web, turn.retrieval));
            else if (call.operation !== "web_search" && (compact || call.projected || call.beforeCheckpoint) && !call.hidden) {
              // A separate tool-free continuation can reread the approved original. The primary answer
              // can only cite intact units included in the model's view.
              const rows = citationRows(entry.receipt, entry.receipt.text, turn.retrieval, latest);
              if (!compact && /^\[Page 1\]\r?\n/i.test(rows[0]?.unit)) editions.set(call, rows);
              if (compact) approved.set(call, rows);
              else if (restored && call.beforeCheckpoint)
                approved.set(call, contextRows(latest, rows).filter(row => restored.has(identity(row))));
              else if (call.shown === call.delivered)
                approved.set(call, contextRows(latest, rows).filter(row => call.visible.has(identity(row))));
            } else if (!call.beforeCheckpoint && (call.operation === "web_search" || call.shown === call.delivered))
              approved.set(call, citationRows(entry.receipt, call.shown ?? "", turn.retrieval, latest)
                .map(item => ({ ...item, topic: call.topic })));
            return;
          }
          if (checked.ok === false && Object.hasOwn(explanations, checked.reason)) reason = checked.reason;
        } catch { reason = "blocked"; }
        if (current === reviewNumber && calls.get(callId) === call)
          invalidate(callId, explanations[reason] + "，原结果未用于回答。");
      }));
      if (subset) {
        // Reserve the last part of the deadline to authorize the surviving sources together.
        let timer;
        await Promise.race([checks, new Promise(resolve => {
          timer = setTimeout(resolve, Math.floor(turn.retrieval.reviewMs * 0.6)).unref();
        })]).finally(() => clearTimeout(timer));
        if (current !== reviewNumber) return;
        for (const [id, call] of calls) {
          if (!approved.has(call)) invalidate(id, "来源未能及时复核，未采用这次读取。");
        }
      } else await checks;
      if (current !== reviewNumber) return;
      if (ordinary && (calls.size > 1 || (subset && calls.size === 1))) {
        // A fast origin can lose its grant while another one is still awaiting review.
        const ids = [...calls.keys()];
        const batch = await session.reviewAll(turn, ids).catch(() => null);
        if (current !== reviewNumber) return;
        if (batch?.ok !== true || batch.receipts?.length !== ids.length ||
            !ids.every((id, i) => batch.receipts[i]?.callId === id &&
              batch.receipts[i].receipt?.web && calls.get(id)?.fingerprint === fingerprint(batch.receipts[i].receipt.web))) {
          for (const id of ids) invalidate(id, "来源授权或原始证据失效，未采用本次结果。");
          return;
        }
      }
      // Compare complete editions before intersecting their projections. A common
      // first page alone does not establish that the rest of either copy matches.
      const copies = [...editions].filter(([call]) => approved.get(call)?.length);
      if (copies.length > 1) {
        const kept = new Set(contextRows(latest, copies.flatMap(([, rows]) => rows)).map(row => row.snapshot));
        for (const [call, rows] of copies) if (!kept.has(rows[0].snapshot)) approved.set(call, []);
      }
      // Choose from the reviewed results in call order, not the order the grant checks finished.
      const hosts = turn.webPlan?.filters.allowed_domains;
      if (ordinary && !turn.webPlan?.date && hosts?.length === 1 &&
          /(?:^|[^十百千万\d])(?:一|1)\s*(?:条|个|项)|\bone (?:hit|title|result|link)\b/i.test(latest)) {
        const titles = [...calls.values()].flatMap(call => approved.get(call) ?? []).filter(row => row.titleOnly);
        const exact = titles.filter(row => new URL(row.url).hostname === hosts[0]);
        const docs = /文档|\bdocs?\b|\bdocumentation\b/i.test(latest) &&
          exact.find(row => /\/(?:docs?|documentation)(?:\/|$)/i.test(new URL(row.url).pathname));
        const selected = docs || exact[0] || titles[0];
        if (selected) for (const [call, items] of approved) {
          if (call.operation === "web_search") approved.set(call, items.filter(row => row === selected));
        }
      }
      // All finds on this exact snapshot must still be authorized, delivered and confirmed empty.
      if (adaptive && !turn.webPlan?.date) {
        const misses = new Map();
        const checked = new Map();
        for (const call of calls.values()) {
          if (call.operation === "find_in_page" && approved.has(call) &&
              (call.matches === "empty" || call.complete && approved.get(call).length))
            checked.set(call.snapshot, (checked.get(call.snapshot) ?? 0) + 1);
          if (call.operation === "find_in_page" && call.matches === "empty" && approved.has(call))
            misses.set(call.snapshot, (misses.get(call.snapshot) ?? 0) + 1);
        }
        for (const [snapshot, count] of checked) {
          if (searched.get(snapshot) === count) reviewedFinds.add(snapshot);
        }
        for (const [snapshot, count] of misses) {
          if (searched.get(snapshot) === count) reviewedMisses.add(snapshot);
        }
      }
      // A hard deadline may fire during a grant check. Publish all approved rows together.
      for (const [call, items] of approved) call.items = items;
    },
    feedback(force = false, date, selected, interrupted = false) {
      const missing = unresolved();
      if (!missing.length && !force) return [];
      // A model can cite an allowed URL alongside text from a withdrawn source.
      let rows = reviewedRows();
      if (selected?.length && selected.every(item => rows.some(row => row.id === item.id && row.line === item.line)))
        rows = rows.filter(row => selected.some(item => row.id === item.id && row.line === item.line));
      const deployment = adaptive && !date && deploymentReply(latest, feedbackRows(latest, rows, true));
      const sources = deployment ? [deployment] : ordinary && date && rows.length ? [citedReply(latest, "", rows, date)] :
        ordinary ? excerpts(feedbackRows(latest, rows, adaptive), adaptive ? latest : undefined, { interrupted }) :
          new Map(rows.map(item => [item.id ?? item.url, item.line])).values();
      return [...sources, ...[...found.values()].filter(Boolean), ...gapReports(missing)];
    },
  };
}
