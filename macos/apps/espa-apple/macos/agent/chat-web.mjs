// SPDX-License-Identifier: MIT
import { chatWebTools, createWebSession, isChatWebTool } from "../tools/web-tools.mjs";
import { fields, isRecord } from "../tools/web/contracts.mjs";
import { assertPublic } from "./privacy-masking.mjs";
import { createHash } from "node:crypto";
import { deploymentHint, deploymentLead, deploymentView } from "./chat-deployment.mjs";
import { chartHint, citationRows, sufficientCatalogue } from "./chat-citations.mjs";
import { createRetrieval } from "./chat-retrieval.mjs";
import { repositorySource } from "./chat-summary.mjs";
import { providers } from "../tools/web/providers.mjs";
import { keylessSearch, searchSources } from "../tools/web/search.mjs";
import { multiSourceSearch } from "../tools/web/search-policy.mjs";
import { macWebConnection, sameMacNetwork } from "./web-proxy.mjs";

const defaults = Object.freeze({
  concurrency: 5, requestsPerCall: 16, deadlineMsPerCall: 30000, searchBytes: 1048576,
  documentBytes: 3145728, outputChars: 12000, maxCost: 0,
});

export const snapshotLine = id => "snapshot_id: " + id + "\n";
const headerChars = snapshotLine("0".repeat(36)).length;

// Only the host supplies configuration. Expose just the parameters in the chat schema.
export function openChatWeb(owner, options = {}, factory = createWebSession, checkWorkspace, proxy, parallel = false, multiSource = false) {
  const { timezone = Intl.DateTimeFormat().resolvedOptions().timeZone, deadline = Infinity,
    budget: limits = {}, allows, keychain, ...config } = options;
  if (!isRecord(limits) || !(deadline === Infinity || Number.isFinite(deadline))) throw Error("invalid_web_policy");
  const budget = Object.freeze({ ...defaults, ...limits });
  const outputChars = Number.isSafeInteger(budget.outputChars) ? Math.max(0, Math.min(12000, budget.outputChars)) : 0;
  delete config.baiduKey;
  const keyless = config.first === undefined && config.fallback === undefined;
  if (keyless) Object.assign(config, keylessSearch);
  const ordinary = owner.deviceId === "local-mac" && owner.botId == null;
  if (ordinary) config.preferArticleContent = true;
  const concurrent = ordinary && keyless && parallel === true && proxy !== undefined;
  if (multiSource === true) {
    if (!ordinary || !keyless || proxy === undefined) throw Error("invalid_multi_source_search");
    Object.assign(config, multiSourceSearch, { parallelSearch: concurrent });
  } else if (concurrent) {
    config.first = [...keylessSearch.first, ...keylessSearch.fallback];
    config.fallback = [];
    config.parallelSearch = true;
  }
  if (proxy === null) config.sameOriginHttps = true;
  if (proxy) {
    if (!keyless || owner.botId) throw Error("web_proxy_unavailable");
    config.connection = macWebConnection(proxy);
  }
  const price = config.baiduPrice;
  const paid = typeof keychain === "function" && (config.first?.includes("baidu") || config.fallback?.includes("baidu")) &&
    Number.isFinite(price?.amount) && price.amount >= 0 && /^[A-Z]{3}$/.test(price.currency) &&
    budget.currency === price.currency && Number.isFinite(budget.maxCost) && budget.maxCost >= price.amount;
  const begun = performance.now();
  const { first, fallback } = searchSources(config);
  config.first = [...first];
  config.fallback = [...fallback];
  const destinations = ids => ids.filter(id => id !== "baidu" || paid).map(id => providers[id]?.site).filter(Boolean);
  const primary = () => destinations(config.first ?? first);
  const secondary = () => destinations(config.fallback ?? fallback);
  config.assertPublic = assertPublic;
  config.forecastTimeouts = new Set();
  const session = factory(config);
  const issued = new Set();
  const documents = new Map();
  // Scoped to this one approved run. Never use the client or a third-party icon provider.
  const icons = new Map();
  const pending = new Set();
  let closed = false;
  let drained;
  // A file-backed roster can change while OpenCode is thinking or a transfer is stalled.
  const current = () => !closed && (!checkWorkspace || checkWorkspace());
  const owns = (turn, operation) => (turn.botId ?? null) === (owner.botId ?? null) && isChatWebTool(operation) &&
    Object.keys(owner).every(key => turn[key] === owner[key]);
  const watch = setInterval(current, 200).unref();
  function contextFor(turn, operation, callId, signal, reviewing = false) {
    return {
      ...owner, callId, timezone, budget, signal, assertPublic: turn.privacy?.assertPublic,
      deadline: Math.min(deadline, Date.now() + Math.min(30000, budget.deadlineMsPerCall)),
      get permissionVersion() { return closed || signal.aborted ? 1 : 0; },
      allows(grant) {
        if (signal.aborted || !current() || !turn.admission.allows(operation ?? grant.operation)) return false;
        if (grant.operation === "web_search" && grant.destination &&
            !primary().includes(grant.destination) && !secondary().includes(grant.destination)) return false;
        if (grant.operation === "web_fetch" && turn.webPlan && !turn.webPlan.allowsSite(grant.destination)) return false;
        // Session review also walks the parent fetch, including all its redirect destinations.
        if (operation && grant.operation !== operation) {
          if (!reviewing || operation !== "find_in_page" || grant.operation !== "web_fetch" ||
              !turn.admission.allows("web_fetch")) return false;
          return allows ? allows(grant, owner) : true;
        }
        if (grant.operation === "find_in_page") {
          if (!turn.admission.allows("web_fetch")) return false;
          if (!allows) return true;
          // Withdrawing either permission must also stop local reads of the original page.
          return Promise.resolve(allows({ ...grant, operation: "web_fetch" }, owner)).then(ok =>
            ok === true && !signal.aborted && current() && turn.admission.allows(grant.operation) && allows(grant, owner));
        }
        return allows ? allows(grant, owner) : true;
      },
    };
  }

  return {
    current,
    pageIcon(url) { return current() && icons.get(URL.parse(url)?.origin); },
    // A confirmed proxy-free Mac route (null) still requires follow-mode admission.
    followsMacNetwork: proxy !== undefined,
    matchesMacNetwork: expected => sameMacNetwork(proxy, expected),
    parallelSearch: concurrent,
    multiSource,
    costNotice: paid && price.amount > 0 ? "百度搜索可能收费，每次 " + price.amount + " " + price.currency : undefined,
    get multiSearch() { return config.multiSearch === true; },
    get chineseSearch() { return config.chineseSearch === true; },
    hasSnapshot: id => !closed && documents.has(id),
    timezone,
    outputChars,
    searchDestinations() {
      return { first: primary(), fallback: secondary() };
    },
    startRetrieval(finish, plan) {
      if (ordinary && plan?.forecast) config.forecastURL = plan.forecast.url;
      if (ordinary && plan?.publicRecord) config.publicRecord = plan.publicRecord;
      if (plan?.listing) config.titleOnly = true;
      if (multiSource && ordinary) config.allowSitePair = plan?.allowSitePair === true;
      if (!multiSource && ordinary && keyless && proxy !== undefined && plan?.listing?.multi) {
        config.multiSearch = true;
        config.stopOnHit = false;
        config.fallback = [...config.fallback, "bing", "so360", "sogou", "mwmbl"];
      } else if (ordinary && keyless && proxy !== undefined && plan?.chineseSearch) {
        config.first = concurrent ? ["bing", "so360"] : ["bing"];
        config.fallback = concurrent ? [] : ["so360"];
        config.chineseSearch = true;
        config.stopOnHit = true;
        config.multiSearch = false;
      }
      if (keyless && plan?.publication) {
        config.todayNews = plan.publication.todayNews;
        config.first = config.first.filter(id => id !== "firecrawl");
        config.fallback = config.fallback.filter(id => id !== "firecrawl");
      }
      const retrieval = createRetrieval({ ...budget, outputChars }, begun, paid ? price.amount : 0,
        finish, ordinary, plan?.original, ordinary && plan?.complex, concurrent);
      if (ordinary) config.onEvidenceDeadline = retrieval.limitByEvidence;
      return retrieval;
    },
    settle(turn, id, result) {
      const context = contextFor(turn, null, id, turn.signal, true);
      context.deadline = Math.min(context.deadline, turn.retrieval.deadline);
      const readBody = turn.webPlan?.readBody && turn.admission.allows("web_fetch");
      const guide = readBody && turn.webPlan.guide;
      const fetch = result.web?.operation === "web_fetch" && result.web.execution.matches === "hits";
      const find = result.web?.operation === "find_in_page" && result.web.execution.outcome === "completed";
      let suggest, lead, paired;
      if (ordinary && result.web?.operation === "web_fetch" && result.web.execution.reasons.includes("requires_rendering")) {
        const browser = turn.admission.allows("browser_open") && !turn.webPlan?.refusal("browser_open", {});
        suggest = () => "当前页需要渲染，没有可查找的正文。请换用允许的公开来源，无法核实时说明缺口。" +
          (browser ? "仅在用户要求交互浏览且本轮获准时才可使用浏览器。" : "");
      }
      if (ordinary && turn.webPlan?.repositories > 1 && turn.admission.allows("web_fetch") &&
          result.web?.operation === "web_search" && result.web.execution.matches === "hits") {
        suggest = visited => {
          const known = new Set([...visited].map(url => repositorySource(url)?.toLowerCase()));
          const indices = [];
          for (const [index, { url }] of result.web.evidence.sources.entries()) {
            const name = repositorySource(url)?.toLowerCase();
            if (!name || known.has(name) || !result.text.includes("\n   " + url + "\n")) continue;
            known.add(name);
            indices.push(index + 1);
          }
          if (indices.length) return "未读的仓库候选见第 " + indices.join("、") +
            " 项。若相关且尚缺项目，先用 espa-web_web_fetch 按原链接逐一核实，再决定是否补查。";
        };
      }
      if (readBody && turn.webPlan.forecast && result.web?.operation === "web_search") {
        const { url, day } = turn.webPlan.forecast;
        suggest = visited => !visited.has(url) && "核实 " + day + " 的天气和高低温。请用 espa-web_web_fetch 读取 " + url;
      }
      const chart = readBody && turn.webPlan.chartQuestion;
      if (chart && (result.web?.operation === "web_search" && result.web.execution.outcome === "completed" ||
          result.web?.operation === "web_fetch" && (result.web.execution.reasons.includes("timeout") ||
            fetch && !sufficientCatalogue(chart, result, result.text)))) {
        suggest = visited => chartHint(chart, visited);
      }
      if (guide && (fetch || find && turn.webPlan.focusDeployment)) {
        if (fetch && turn.webPlan.focusDeployment)
          result = { ...result, text: deploymentView(guide, citationRows(result, result.text), result.text) };
        const rows = result.web.execution.matches === "hits" ? citationRows(result, result.text) : [];
        if (fetch) suggest = visited => !paired && deploymentHint(guide, rows, visited);
        if (turn.webPlan.focusDeployment) lead = (ids, visited) => {
          const prior = turn.deploymentPages(ids);
          if (!prior.length || find && !prior.some(r => r.snapshot === result.web.evidence.documents[0]?.snapshot_id)) return;
          const pages = [...prior, ...rows];
          // Do not fall back to a single page when its counterpart contradicts it.
          paired = pages.some(r => r.url.toLowerCase().startsWith("https://github.com/" + guide.org + "/")) &&
            pages.some(r => r.url.toLowerCase().startsWith("https://huggingface.co/" + (guide.hub ?? guide.org) + "/"));
          if (paired) return deploymentLead(guide, pages, visited);
        };
      }
      return turn.retrieval.settle(id, result, session, context, readBody, suggest, lead);
    },
    matchesDocument(web) {
      const { sources, documents: pages } = web.evidence;
      const id = pages[0]?.snapshot_id;
      if (!id) return true;
      // Keep only a digest. The Tool owns expiry, eviction, and all page content.
      const digest = createHash("sha256").update(JSON.stringify([sources, pages])).digest("hex");
      if (web.operation === "web_fetch" && web.execution.matches === "hits" && !documents.has(id))
        documents.set(id, digest);
      return web.operation === "web_fetch" && web.execution.matches === "empty" || documents.get(id) === digest;
    },
    review(turn, operation, callId) {
      if (!owns(turn, operation) || !current() || !issued.has(callId) || !session.review) return { ok: false, reason: "blocked" };
      return this.track(Promise.resolve(session.review([callId], contextFor(turn, operation, callId, turn.signal, true))));
    },
    async reviewAll(turn, ids) {
      if (!current() || !ids.every(id => issued.has(id)) || !Object.keys(owner).every(key => turn[key] === owner[key]))
        return { ok: false, reason: "blocked" };
      return this.track(Promise.resolve(session.review(ids, contextFor(turn, null, ids[0], turn.signal, true))));
    },
    async call(turn, operation, args, callId, signal, replay) {
      const denied = { isError: true, text: "本轮联网授权已结束或原调用不可用。" };
      if (closed || signal.aborted || !owns(turn, operation) || (replay && !issued.has(callId))) return denied;
      const keys = Object.keys(chatWebTools.find(tool => tool.name === operation).inputSchema.properties);
      const valid = fields(args, keys);
      if (!valid && operation !== "find_in_page") return { isError: true, text: "联网工具参数无效。" };
      // The receipt store compares canonical JSON. Session replay must see the same key order too.
      const input = valid ? Object.fromEntries(keys.filter(key => Object.hasOwn(args, key)).map(key => [key, args[key]])) : {};
      if (!turn.taskOnly && operation === "web_search" && turn.webPlan) Object.assign(input, turn.webPlan.filters);
      if (!turn.taskOnly && keyless && operation === "web_search" && turn.webPlan?.publication) {
        const { published_from, published_before } = turn.webPlan.publication;
        Object.assign(input, { published_from, published_before });
      }
      // Reserve the snapshot header before the Tool chooses complete excerpts.
      const allocation = turn.retrieval?.allocation(callId);
      if (allocation && !replay) signal = AbortSignal.any([signal, turn.retrieval.signal]);
      const context = contextFor(turn, operation, callId, signal);
      if (turn.taskOnly && operation === "web_fetch") context.taskPage = true;
      if (operation === "web_fetch" && !replay && ordinary && proxy !== undefined && turn.approvalMode === "auto" &&
          turn.webPlan?.pageIcons && !turn.taskOnly && allocation && icons.size < 8) context.icons = icons;
      if (turn.reviewTaskSources && operation === "web_fetch") {
        // Prior grants may change while the user is reviewing the next page.
        const authorize = context.allows;
        context.allows = async grant => await turn.reviewTaskSources() && authorize(grant);
      }
      if (allocation?.lastSources) {
        // A final page can depend on multiple earlier grants. Recheck them before DNS and before sending.
        const source = contextFor(turn, null, allocation.lastSources[0], signal, true);
        const authorize = context.allows;
        context.allows = async grant => (await session.review(allocation.lastSources, source)).ok === true &&
          authorize(grant);
      }
      if ((turn.taskOnly || turn.approvalMode === "ask") && operation === "web_fetch") {
        context.approvedOrigin = URL.parse(input.url)?.origin;
      }
      if (!replay && turn.webProgress) context.observeTransfer = turn.webProgress.observe(operation, callId);
      if (allocation) {
        context.budget = allocation.limit;
        if (!replay) context.deadline = Math.min(context.deadline, turn.retrieval.deadline);
      }
      const chars = context.budget.outputChars;
      if (operation === "web_fetch") {
        const chart = turn.webPlan?.chartQuestion;
        const reserve = turn.webPlan?.guide ? 384 : chart && chartHint(chart, new Set()) ? 224 : 0;
        input.max_chars = Math.max(1, chars - headerChars - (chars > 1024 ? reserve : 0));
      }
      if (operation === "find_in_page" && Number.isSafeInteger(args?.max_chars) && args.max_chars > 0)
        context.budget = { ...context.budget, outputChars: Math.min(chars, args.max_chars) };
      if (paid && operation === "web_search" && !replay && !Object.hasOwn(config, "baiduKey") &&
          context.deadline > Date.now() && turn.admission.allows(operation)) {
        try { config.baiduKey = keychain("baidu", owner); }
        catch { config.baiduKey = null; }
      }
      issued.add(callId);
      const result = await session.call(operation, input, context);
      if (!turn.retrieval || result?.web?.execution?.matches !== "hits") return result;
      // A well-formed envelope alone cannot authenticate the separate text sent over MCP.
      const review = await session.review([callId], contextFor(turn, operation, callId, signal, true));
      const [entry] = review?.receipts ?? [];
      const original = entry?.receipt;
      const expected = replay ? original?.text?.replace(/^(?:\[ESPA网络\][^\n]*\n)+/, "").trimStart() : original?.text;
      if (review.ok !== true || review.receipts.length !== 1 || entry.callId !== callId ||
          !original?.web || expected !== result.text ||
          JSON.stringify(original.web.evidence) !== JSON.stringify(result.web.evidence))
        return { isError: true, web: null, text: "原始结果失效或未能复核。" };
      return result;
    },
    track(task) {
      pending.add(task);
      const remove = () => pending.delete(task);
      task.then(remove, remove);
      return task;
    },
    close() {
      if (!closed) {
        closed = true;
        clearInterval(watch);
        delete config.baiduKey;
        issued.clear();
        documents.clear();
        // Include publication to the receipt store, not just transport completion.
        drained = Promise.allSettled([session.close(), ...pending]);
      }
      return drained;
    },
  };
}
