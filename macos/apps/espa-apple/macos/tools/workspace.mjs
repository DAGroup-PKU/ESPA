// SPDX-License-Identifier: MIT
import { join } from "node:path";
import { taskMailSendOutcome } from "../agent/mail-receipt.mjs";
import { automationPermissionStore, createWorkbench } from "../../server/shared/workbench.mjs";
export { nativeAppTool, validateWorkbenchRequest } from "../../server/shared/workbench.mjs";
export { handleWorkspaceData, readImportedRoutines, workspaceMemoryPrompt } from "../../server/shared/workspace-data.mjs";
export { searchWorkspaceWeb } from "../../server/shared/public-web-search.mjs";

export function createWorkspaceBridge(dataDir, bridgeOptions) {
  const automationDirectory = join(dataDir, "automation");
  return createWorkbench({ automation: automationPermissionStore(automationDirectory),
    mailDirectory: join(automationDirectory, "scheduled-mail"), ...bridgeOptions, strictMailNonce: true });
}

const writesToApp = new Set(["mac_mail_send", "mac_reminder_create", "mac_calendar_create", "tencent_meeting_schedule",
  "mac_desktop_act", "mac_desktop_activate"]);
const writesToWorkspace = new Set(["workspace_write_artifact", "browser_navigate", "browser_click", "browser_click_visual",
  "browser_type", "browser_scroll", "browser_show"]);

export function taskToolEffect(name) {
  return writesToApp.has(name) || writesToWorkspace.has(name) ? "write" : "read";
}

export async function taskToolResult(name, effect, execute) {
  let status;
  const result = await execute(value => { status = value; });
  if (!status && name === "mac_mail_send") status = taskMailSendOutcome(result);
  if (!status && writesToApp.has(name)) {
    let response;
    try { response = JSON.parse(result); } catch { /* Lost or unreadable bridge receipts leave a write uncertain. */ }
    if (["submitted", "performed", "activated"].includes(response?.status)) status = "accepted";
    else if (["verified", "created"].includes(response?.status)) status = "succeeded";
    else if (["refused", "authorization_required", "blocked"].includes(response?.status)) status = "failed";
    else status = "uncertain";
  }
  if (!status && typeof result === "string" && result.startsWith("Application tool failed:")) status = "failed";
  if (name === "calculator" && ["Invalid operands", "Undefined result"].includes(result)) status = "failed";
  if (!status && name.startsWith("browser_") && typeof result === "string" && result.startsWith("Chromium could not complete"))
    status = effect === "write" ? "uncertain" : "failed";
  return { status: status ?? "succeeded", result };
}
