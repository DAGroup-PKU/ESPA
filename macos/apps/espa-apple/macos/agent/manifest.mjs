// SPDX-License-Identifier: MIT
import { chatWebTools } from "../tools/web-tools.mjs";

// This describes connectors, never an authorization. Admission is rechecked for each tool call.
export function agentManifest(catalog, { engineRunning, browser }) {
  const running = engineRunning && catalog.agentEngine === "opencode";
  const inference = running && !catalog.modelCatalogError && catalog.models.some(model =>
    model.location === "local" && model.device === "mac" && model.engine === "LUMI" &&
    ["loaded", "prepared"].includes(model.availability));
  const web = inference && catalog.chatWebPolicy === 1;
  return {
    version: 1, workspaceId: catalog.workspaceId, engine: running ? "opencode" : null, inference,
    replay: catalog.chatRuns === true && catalog.runRecoveryAPI === 1,
    approvals: inference && catalog.chatApprovalVersion === 1 && catalog.macChatAgentTools === true,
    webTools: web ? chatWebTools.map(tool => tool.name) : [],
    browser: web && !!browser && catalog.macChatBrowserTools === true,
    projects: inference && catalog.codingAgent === true && catalog.projectApprovalVersion === 1,
    mail: web && (catalog.smtpMailVersion === 1 || catalog.chatOperations?.includes("mail_send") === true),
    robots: web && catalog.robotConnectionsVersion === 1,
    resourceMonitor: catalog.hostResources === true,
  };
}
