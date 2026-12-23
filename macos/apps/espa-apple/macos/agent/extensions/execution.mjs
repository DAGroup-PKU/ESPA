// SPDX-License-Identifier: MIT
import { fail } from "../bots.mjs";

const routes = new Map([
  ["mac_mail_send", "mail_send"], ["mac_reminder_create", "mac_reminder_create"],
  ["tencent_meeting_schedule", "meeting_schedule"], ["account.meetingSchedule", "meeting_schedule"],
  ["account.mailSchedule", "mail_send"], ["account.mailSend", "mail_send"],
]);

export function permitsTask(control, operation) {
  if (!control) return true;
  if (operation === "browser_search" && !control.permits("web_search")) return false;
  if (operation === "browser_navigate" && !control.permits("web_fetch")) return false;
  const rule = operation.startsWith("browser_") || operation.startsWith("task.browser") ? "browser" : routes.get(operation);
  return !rule || control.permits(rule);
}

export function checkWorkbench(control, { operation, input }) {
  if (!control) return;
  // Stopping work and inspecting its outcome must remain possible after a withdrawal.
  if (["task.cancel", "task.receipt", "task.status", "task.browserRelease", "routines.list", "routines.history",
    "routines.remove", "account.mailCancel", "account.mailScheduled", "computer.disconnect", "computer.release", "automation.status"].includes(operation) ||
    (operation === "automation.set" && input.allowed === false) ||
    (operation === "routines.update" && input.active === false && Object.keys(input).length === 2)) return;
  if (!control.permits("workbench") || !permitsTask(control, operation) ||
      (operation.startsWith("routines.") && !control.permits("routines"))) fail(403, "agent_access_denied");
  if (operation === "task.start" || input.lumiModelId != null) {
    const model = operation === "task.start" ? input.modelId : input.lumiModelId;
    if (typeof model !== "string" || !model.startsWith("lumi-managed:") || input.phoneModel != null)
      fail(409, "local_model_required");
  }
}

export function executionCenter({ control, receipts, robots, mailAccounts, serviceAccounts, smtp, macWorkbench,
  humanSessions, engine, supportsSMTP, supportsAccounts, chat }) {
  function count(read) {
    try { return read(); } catch { return null; }
  }
  function snapshot(workspaceId) {
    const query = { workspaceId, action: "list" };
    const robot = count(() => robots.manage(query).connections);
    const accounts = count(() => serviceAccounts.manage(query).accounts);
    const active = macWorkbench?.running?.(workspaceId) ?? [];
    return {
      version: 1, browser: !!engine, takeovers: humanSessions?.size ?? 0,
      smtp: !!supportsSMTP(), webmail: !!supportsAccounts(),
      mailAccounts: accounts?.filter(a => a.enabled && a.operations.includes("mail_send")).length ?? null,
      robots: robot?.length ?? null, enabledRobots: robot?.filter(r => r.enabled).length ?? null,
      project: chat?.supportsProjectApproval === true, workbench: !!macWorkbench,
      running: active.map(({ id, status, createdAt, routine, conversationId }) =>
        ({ id, status, createdAt, routine, conversation: conversationId?.slice(0, 8) })),
      finished: receipts.finished?.(workspaceId, active) ?? [],
      receipts: receipts.recent?.(workspaceId) ?? [],
    };
  }
  async function manage(input) {
    let state;
    if (input?.action === "stopTask") {
      state = control.state(input.workspaceId);
      if (input.revision !== state.revision || Object.keys(input).sort().join(",") !== "action,id,revision,workspaceId" ||
          !macWorkbench?.stop?.(state.workspaceId, input.id)) fail(409, "task_not_active");
    } else {
      state = await control.manage(input);
      if (input.action === "revokeAll" || (input.action === "rule" && input.effect === "deny")) {
        const key = input.action === "revokeAll" ? "all" : input.id;
        if (key === "robot" || key === "all") robots.revoke();
        if (key === "mail_send" || key === "all") {
          smtp.invalidate();
          mailAccounts?.revoke();
        }
        macWorkbench?.withdraw?.(state.workspaceId, key);
      }
    }
    return { ...state, execution: snapshot(state.workspaceId) };
  }
  return { manage };
}
