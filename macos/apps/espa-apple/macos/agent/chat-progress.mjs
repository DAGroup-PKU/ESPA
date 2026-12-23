// SPDX-License-Identifier: MIT
import { isIP } from "node:net";
import { providers } from "../tools/web/providers.mjs";
import { keylessSearch } from "../tools/web/search.mjs";
import { multiSourceSearch } from "../tools/web/search-policy.mjs";

const multiOrder = [...multiSourceSearch.first, ...multiSourceSearch.fallback];
// Receipts created before the backup order changed remain displayable.
const previousOrder = ["bing", "so360", "sogou", "mwmbl", "tavily", "exa", "parallel", "firecrawl"];
const globalOrder = [...keylessSearch.first, ...keylessSearch.fallback];
const problems = new Set(["rate_limited", "blocked", "timeout", "dns_error", "cancelled", "budget_exhausted"]);

function searchSteps(attempts, rows) {
  const order = attempts?.[0]?.provider === "bing" ?
    (attempts[3]?.provider === "mwmbl" ? previousOrder : multiOrder) :
    [...globalOrder, "bing", "so360", "sogou", "mwmbl"];
  if (!attempts?.length || attempts.length > order.length) return;
  const steps = [];
  for (const attempt of attempts) {
    if (attempt.state === "skipped") continue;
    const { provider, reason } = attempt;
    if (provider !== order[steps.length]) return;
    const transfer = [...rows.values()].find(row => row.attempt_id === attempt.attempt_id);
    if (transfer && transfer.site !== providers[provider].site) return;
    if (attempt.state === "completed" && !transfer) return;
    const state = attempt.state === "completed" ?
      (attempt.usable_count ? "hit" : attempt.raw_count ? "filtered" : "empty") :
      problems.has(reason) ? reason : "failed";
    steps.push({ provider, state, sent: !!transfer, ...(reason === "parse_error" && transfer && { parseIssue: true }) });
  }
  if (steps.length && steps.filter(step => step.sent).length === rows.size) return steps;
}

const count = value => Number.isSafeInteger(value) && value >= 0 ? value : null;

function host(site) {
  if (typeof site !== "string" || !site || site.length > 253) return;
  if (isIP(site) || site.split(".").every(label => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/i.test(label))) return site;
}

// OpenCode step IDs and callback IDs are different namespaces. Only the transport can create a meter.
export function createWebProgress({ runId, conversationId, botId, deviceId }, requestId, emit) {
  const route = { webVersion: 1, runId, conversationId, requestId, deviceId, ...(botId && { botId }) };
  const pending = new Map();
  function publish(callId, operation, rows) {
    for (const row of rows) {
      const { request_id: transferId, attempt_id: attemptId, hop, method, site, http_status: status } = row;
      const common = { type: "webTraffic", ...route, callId, operation, transferId, attemptId, hop, method,
        site: host(site) ?? "unknown", httpStatus: status >= 100 && status <= 599 ? status : null };
      emit({ ...common, kind: "request", bytes: count(row.sent_bytes), title: operation === "web_fetch" ? "网页读取" : "联网搜索" });
      emit({ ...common, kind: "response", bytes: count(row.received_bytes),
        title: common.httpStatus === null ? "未取得响应状态" : "HTTP " + common.httpStatus });
    }
  }
  function interrupt(callId) {
    const call = pending.get(callId);
    if (!call) return;
    pending.delete(callId);
    emit({ type: "webInterrupted", ...route, callId, operation: call.operation, transfers: call.rows.size });
    publish(callId, call.operation, call.rows.values());
  }
  return {
    get pending() { return pending.size > 0; },
    observe(operation, callId) {
      return row => {
        const call = pending.get(callId) ?? { operation, rows: new Map() };
        pending.set(callId, call);
        call.rows.set(row.request_id, row);
        return actual => { if (pending.get(callId) === call) call.rows.set(row.request_id, actual); };
      };
    },
    receipt(receipt, attempts) {
      const { operation, callId } = receipt;
      const rows = pending.get(callId)?.rows ?? new Map();
      pending.delete(callId);
      const webProgress = { version: 1, transfers: rows.size, sourceSites: [] };
      if (operation === "web_search" && receipt.web) {
        const steps = searchSteps(attempts, rows);
        if (steps) webProgress.searchSteps = steps;
      }
      emit({ type: "toolReceipt", receipt, webProgress });
      publish(callId, operation, rows.values());
    },
    sources(callId, operation, urls) {
      const sites = urls.map(url => host(URL.parse(url)?.hostname.replace(/^\[|\]$|\.$/g, "")));
      const sourceSites = [...new Set(sites.filter(Boolean))].slice(0, 8);
      if (sourceSites.length) emit({ type: "webSources", ...route, operation, callId, sourceSites });
    },
    interrupt,
    flush() { for (const id of pending.keys()) interrupt(id); },
  };
}
