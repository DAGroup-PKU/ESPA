// SPDX-License-Identifier: MIT
import { agentManifest } from "../../../macos/agent/manifest.mjs";
import { availableTools, fail, rosterEntry } from "../../../macos/agent/bots.mjs";
import { chatApprovalVersion, projectApprovalVersion, workspaceApprovalVersion } from "../../../macos/agent/chat-approval.mjs";
import { catalogModel } from "../../../macos/lumi/catalog.mjs";
import { replyCatalog } from "./http.mjs";

// The local workbench adds its capabilities only when the host has configured its storage and adapters.
export const CAPABILITIES = Object.freeze({
  privacyDetection: 1, privacyMasking: 1, nativeWorkbench: true, hostResources: true, macLocalActions: true, macBrowserOpening: false,
  macChatBrowserTools: true, macChatAgentTools: true, macDailyApps: false, macChatBrowserPreview: false,
  modelTrials: false,
  localTaskEngine: false, nativePhoneInference: false, nativePhoneWorkSelections: false, nativeBrowser: true,
  nativeWebSearch: false, nativeWorkbenchLink: false,
  botManagement: true, pairedBotEditor: true, botAvatarPhotos: true, botDefaultModel: true, botLifecycle: true,
  botSections: true, botReordering: true, codingAgent: true, agentEngine: "opencode", approvalModes: true,
});

export function catalogHandler({ nativeLaunchId, agentControl, bots, roster, catalog, macWorkbench, agentReady, browserEngine, fourSources, chatWebPolicy,
  parallelSearch, chatOperations, chat, robots, serviceAccounts, tasks, supportsSMTP, supportsAccounts, mailAccounts }) {
  async function buildCatalog(paired, localTelemetry) {
    const { workspace, sections, roster: list } = bots();
    const models = await catalog.inventory();
    if (roster().workspaceId !== workspace.workspaceId) fail(409, "workspace_changed");
    const local = !paired && macWorkbench;
    const modelCard = model => catalogModel(paired ? { ...model, precision: undefined } : model);
    return { workspaceId: workspace.workspaceId, bots: list.map(b => rosterEntry(local ? { ...b, workbenchLinked: true } : b)),
      models: models.ready.map(modelCard), unavailableModels: models.unavailable.map(modelCard),
      ...(models.error && { modelCatalogError: models.error }),
      ...(localTelemetry && !models.error && models.modelMemory && { modelMemory: models.modelMemory }),
      ...(!paired && models.runtimeAPI === 1 && { modelRuntimeAPI: 1 }),
      sections, tools: availableTools, ...CAPABILITIES, ...(!paired && { toolReceiptVersion: 1 }),
      ...(!paired && (!catalog.packages || catalog.packages.ready) && typeof catalog.download === "function" && {
        modelDownloads: true, modelFolderImports: true, modelJobLookup: true, modelSourceAPI: 1,
      }),
      ...(local ? macWorkbench.capabilities : {}) };
  }

  return async (req, res, { path, paired, localServices }) => {
    if (path === "local-catalog" && paired) fail(403, "model_requires_mac");
    const value = await buildCatalog(paired, !paired && localServices && path === "local-catalog");
    if (path === "local-catalog" && localServices && catalog.packageOptions?.length &&
        (agentReady || catalog.setupOnly) && !value.modelCatalogError) {
      value.modelPackageOptions = catalog.packages?.localWeightsOnly
        ? catalog.packageOptions.map(row => ({
          ...row, localWeightsOnly: true,
          // Local integration packages can be installable before chat qualification.
          ...(row.runnerId === "muse-spark-nvfp4" && row.weightsId === "muse-spark-nvfp4-46f2373ab2ec" &&
            { displayName: row.displayName + " · 实验性，短文本也可能无回复" }),
        }))
        : catalog.packageOptions;
      if (catalog.packages?.available) {
        value.modelPackageAPI = 1;
        if (!catalog.packages.ready && !catalog.packages.blocked) value.modelSetupRequired = true;
      }
    }
    if (agentReady === false) {
      const { workspaceId, bots, sections, models, unavailableModels, modelCatalogError } = value;
      return replyCatalog(req, res, { workspaceId, bots, sections, models, unavailableModels, modelCatalogError,
        ...(catalog.setupOnly && localServices && path === "local-catalog" &&
          { modelSetupRequired: true, nativeLaunchId, modelPackageOptions: value.modelPackageOptions, modelPackageAPI: value.modelPackageAPI }),
        tools: [], agentReady: false });
    }
    if (agentReady === true) value.agentReady = true;
    if (fourSources) value.botWebPolicy = 1;
    if (path === "local-catalog") {
      if (localServices && nativeLaunchId) value.nativeLaunchId = nativeLaunchId;
      if (localServices && robots.available()) value.robotConnectionsVersion = 1;
      if (localServices && serviceAccounts.available()) value.serviceAccountsVersion = 1;
      value.chatApprovalVersion = chatApprovalVersion;
      if (chat?.supportsProjectApproval) value.projectApprovalVersion = projectApprovalVersion;
      if (value.localTaskEngine) value.workspaceApprovalVersion = workspaceApprovalVersion;
      value.chatRuns = true;
      value.runRecoveryAPI = 1;
      value.runUsageAPI = 1;
      if (chatWebPolicy) {
        value.chatWebPolicy = 1;
        value.chatMultiSourceSearch = 1;
      }
      if (parallelSearch) value.chatParallelSearch = 1;
      const operations = chatOperations();
      if (operations.length) value.chatOperations = operations;
      if (localServices && supportsSMTP()) Object.assign(value, { smtpMailVersion: 1, smtpProxyVersion: 1 });
      if (tasks.available() || value.smtpMailVersion) Object.assign(value, { chatTaskVersion: 1, chatTaskSourcesVersion: 1, chatTaskOperations: ["mail_send"] });
      const revision = mailAccounts?.revision();
      if (supportsAccounts()) {
        value.chatMailAccountsVersion = 1;
        value.chatMailRevision = revision;
      }
      if (localServices && agentControl) value.agentControlVersion = 1;
      if (localServices) value.agentManifest = agentManifest(value, {
        engineRunning: chat?.engineRunning === true, browser: browserEngine,
      });
    }
    else delete value.codingAgent;
    return replyCatalog(req, res, value);
  };
}
