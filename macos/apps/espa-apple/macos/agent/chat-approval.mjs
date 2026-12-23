// SPDX-License-Identifier: MIT
import { robotTools } from "../tools/robot-schemas.mjs";
import { randomUUID } from "node:crypto";

export const chatApprovalVersion = 1;
export const projectApprovalVersion = 1;
export const workspaceApprovalVersion = 1;

export function approvalScope(turn, runId, deviceId, project) {
  const version = project ? { projectApprovalVersion, projectMode: project.mode } : { chatApprovalVersion };
  return { ...version, approvalMode: turn.approvalMode ?? "auto",
    workspaceId: turn.workspaceId, conversationId: turn.conversationId, requestId: turn.requestId,
    ...(turn.botId && { botId: turn.botId }), runId, deviceId };
}

const reads = new Set(["web_search", "web_fetch", "find_in_page", "browser_open", "browser_observe", "browser_scroll"]);
const confirm = new Set(["browser_type", "browser_click", "browser_press", "meeting_schedule", "mail_send",
  "wechat_send", "mac_reminder_create", ...robotTools]);

// This table only narrows a live offer. A read must have a bounded target before auto can apply.
export function chatDecision({ operation, ...context }) {
  const risk = reads.has(operation) ? "read" : confirm.has(operation) ? "confirm" :
    operation === "browser_ask_user" ? "handoff" : undefined;
  return approvalDecision({ ...context, risk });
}

export function approvalDecision({ risk, mode, allowed, channel, target = true, privacy = true, paid, needsApproval, requiresUser }) {
  if (!allowed || !["read", "confirm", "handoff"].includes(risk))
    return { action: "deny", reason: "unauthorized" };
  if (!privacy) return { action: "deny", reason: "privacy" };
  if (!target) return { action: "deny", reason: "invalid_target" };
  if (requiresUser || risk === "handoff")
    return channel ? { action: "handoff" } : { action: "deny", reason: "no_channel" };
  if (mode === "auto" && risk === "read" && !paid && !needsApproval) return { action: "auto" };
  return channel ? { action: "confirm" } : { action: "deny", reason: "no_channel" };
}

export function browserApproval(operation, args, page) {
  const url = URL.parse(page.url);
  if (url?.protocol !== "https:" || url.username || url.password) return;
  const what = {
    browser_observe: "观察当前网页",
    browser_scroll: args.direction === "up" ? "向上滚动当前网页" : "向下滚动当前网页",
    browser_type: `在 ${args.target} 输入「${args.text}」${args.submit === true ? "并按回车提交" : ""}`,
    browser_press: `按下 ${args.key}`,
    browser_click: `点击 ${args.target}`,
  }[operation];
  if (!what || /[\p{Bidi_Control}]/u.test(what)) return;
  const detail = "ESPA 请求在网页中" + what;
  const preview = [page.url, page.label, page.href, page.focusedText && "当前输入　" + page.focusedText, detail,
    confirm.has(operation) && "操作可能提交内容、跳转或更改网页数据。"].filter(Boolean).join("\n");
  return { kind: "chat-app", title: "网页操作", target: page.url, detail, preview, allowsAlways: false };
}

// Only the live map holds the preview. Each answer consumes exactly one slot even if HTTP delivery fails.
export function requestDecision({ proposals, scope, call, proposal, emit, signal, timeout, current, decide, strict, declined }) {
  const id = randomUUID();
  const expiresAt = Math.floor(Date.now() + timeout);
  if (call) call.approvalId = id;
  const binding = { ...scope, ...call, approvalId: id, expiresAt };
  const card = { ...proposal, id };
  const phase = (phase, extra) => {
    if (scope.chatApprovalVersion || scope.projectApprovalVersion) emit({ type: "approval", ...binding, phase, ...extra });
  };
  return new Promise(resolve => {
    const valid = () => !signal.aborted && Date.now() < expiresAt && current();
    const abort = () => finish(null, "cancelled");
    function finish(output, reason) {
      if (!proposals.delete(id)) return false;
      clearTimeout(timer);
      signal.removeEventListener("abort", abort);
      if (reason || !valid()) {
        declined?.();
        phase("expired", { reason: reason ?? (Date.now() >= expiresAt ? "expired" : "revoked") });
        resolve(null);
        return false;
      }
      const approved = decide(output, expiresAt);
      if (!approved) declined?.();
      phase("received", { decision: approved ? "allow" : "deny", ...(!approved && { reason: "user_denied" }) });
      resolve(output);
      return true;
    }
    if (!valid()) return resolve(null);
    const timer = setTimeout(() => finish(null, "expired"), timeout);
    timer.unref?.();
    signal.addEventListener("abort", abort, { once: true });
    proposals.set(id, { card, ...binding, strict, valid, resolve: finish });
    phase(proposal.kind === "chat-handoff" ? "handoff" : "waiting");
    emit({ type: "localAction", ...binding, proposal: card, actionPending: true });
  });
}
