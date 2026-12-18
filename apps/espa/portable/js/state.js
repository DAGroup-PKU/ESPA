// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Reactive client store with localStorage persistence & default demo bootstrap.

import { managedHost } from "./api.js";

import { isCredentialDraft, passwordFields, redactPasswords } from "./privacy.js";

const STORAGE_KEY = "espa.web.state.v1";

export function isToolRetry(text) {
  if (typeof text !== "string") return false;
  const command = text.trim().replace(/^(?:我?(?:已(?:经)?)?(?:开启|打开|启用)了?)[，,。\s]*/u,"");
  return /^(?:(?:请|帮我)?(?:重试(?:一下)?|再试(?:试|一[次下])?|重新试(?:一[次下])?|重新发送)|retry|try again)[。.!！]?$/i.test(command);
}

export function previousWeChatSend(history) {
  let index = history.length - 2;
  // A retry that ran no tools leaves the previous delivery receipt in effect.
  while (index >= 1 && history[index]?.role === "assistant" && !history[index].toolSteps?.length &&
         history[index-1]?.role === "user" && isToolRetry(history[index-1].content) &&
         !history[index-1].images?.length && !history[index-1].files?.length) index -= 2;
  const reply = history[index];
  if (reply?.role !== "assistant") return;
  const step = reply.toolSteps?.findLast(s => s.name === "wechat_send_message");
  if (!step) return;
  if (step.status === "done") {
    // Older saved chats kept the native receipt and tool status but not the contact field.
    const contact = reply.wechatContact || /^已在微信「([^」\r\n]{1,128})」(?:聊天中)?核对新增/u.exec(reply.content)?.[1];
    return {status:"done", contact};
  }
  if (step.started) return {status:"unconfirmed"};
}

export function retryToolRequest(history, tools) {
  const lastRequest = history.at(-2);
  if (lastRequest?.role !== "user") return null;
  const changed = lastRequest.chatTools
    ? Object.keys(tools).some(key => key !== "planFirst" && tools[key] && !lastRequest.chatTools[key])
    : Object.entries(tools).some(([key,on]) => key !== "planFirst" && on) && /未开启|未启用|开关未打开|请先(?:开启|启用)|没有可用的.{0,12}工具/.test(history.at(-1)?.content);
  for (let i = history.length - 2; i >= 0; i -= 2) {
    const request = history[i], reply = history[i+1];
    if (request.role !== "user" || reply.role !== "assistant") return null;
    // Replaying a compound request must not repeat a write that already ran or lost its receipt.
    if (reply.toolSteps?.some(step => (step.started || step.status === "done" || step.status === "running") &&
      /^(?:wechat_send_|mail_send|outlook_(?:send|schedule)|(?:cloud_)?calendar_(?:create|update|delete)|tencent_meeting_(?:schedule|update|cancel|invite|email_invite)|windows_(?:click|type|key|open_app))/.test(step.name))) return null;
    const retry = isToolRetry(request.content) && !request.images?.length && !request.files?.length;
    if (!changed) {
      if (!tools.desktopTools || !reply.content?.startsWith("请核对微信联系人名称（")) return null;
      const rejected = reply.toolSteps?.some(step => step.name === "wechat_send_message" && step.status === "failed" && !step.started);
      if (!rejected && !(retry && !reply.toolSteps?.length)) return null;
    }
    if (!retry) return history.slice(0, i+1);
  }
  return null;
}

function uid() {
  return crypto.randomUUID ? crypto.randomUUID() : "id-" + Math.random().toString(36).slice(2) + Date.now().toString(36);
}

const DEFAULT_SETTINGS = {
  appearance: "system", // system | light | dark
  connectionMode: "host", // host | direct
  hostUrl: "", // empty = same-origin (served by reference backend)
  hostToken: "",
  directBaseUrl: "http://127.0.0.1:8080/v1",
  directApiKey: "",
  hideSensitive: true,
  memoryBudgetPercent: 65,
  systemPrompt: "你是 ESPA 本地私人助理，回答准确、简洁，严格尊重本地隐私与工具执行边界。",
  temperature: 0.7,
  maxTokens: 2048,
  allowWorkspaceTools: true,
  allowLocalApps: true,
  reuseToolConsent: false,
  sidebarMinimized: false,
  botsExpanded: false,
};

function createEmptyConversation(bot = null, workspaceId = "local-workspace", modelId = null) {
  const now = Date.now();
  return {
    id: uid(),
    title: bot ? `${bot.name}` : "新聊天",
    botId: bot?.id || null,
    botName: bot?.name || null,
    workspaceId,
    modelId: modelId || bot?.defaultModelId || null,
    pinned: false,
    createdAt: now,
    updatedAt: now,
    draft: "",
    messages: [],
    transfers: [],
  };
}

function loadPersisted() {
  try {
    const raw = localStorage.getItem(STORAGE_KEY);
    if (!raw) return null;
    const saved = JSON.parse(raw);
    let changed = false;
    for (const c of saved?.conversations || []) {
      const inputs = [c.draft, ...(c.messages || []).filter(m => m.role === "user").map(m => m.content),
        ...(c.transfers || []).map(t => t.requestPreview)];
      const fields = inputs.flatMap(text => passwordFields(text));
      const secrets = [...new Set(fields.map(f => f.value))].sort((a,b) => b.length-a.length);
      function scrub(value) {
        if (typeof value !== "string") return value;
        let safe = redactPasswords(value);
        for (const secret of secrets) if (secret.length >= 3) safe = safe.replaceAll(secret,"[密码已隐藏]");
        if (safe !== value) changed = true;
        return safe;
      }
      const firstRequest = c.messages?.find(m => m.role === "user")?.content;
      if (c.title && firstRequest?.startsWith(c.title)) {
        const title = scrub(firstRequest).slice(0,c.title.length);
        if (title !== c.title) { c.title = title; changed = true; }
      } else {
        c.title = scrub(c.title);
      }
      c.draft = scrub(c.draft);
      for (const m of c.messages || []) {
        m.content = scrub(m.content);
        m.thinking = scrub(m.thinking);
        for (const source of m.sources || []) {
          for (const key of ["title","url","excerpt"]) if (source[key]) source[key] = scrub(source[key]);
        }
        for (const step of m.activity || []) {
          step.label = scrub(step.label);
          step.detail = scrub(step.detail);
        }
      }
      for (const t of c.transfers || []) {
        t.requestPreview = scrub(t.requestPreview);
        t.responsePreview = scrub(t.responsePreview);
        if (t.requestPreview?.includes("[密码已隐藏]") && t.privacy && !t.privacy.categoryTitles?.includes("密码")) {
          t.privacy.categoryTitles = [...(t.privacy.categoryTitles || []), "密码"];
          t.privacy.matchCount = (t.privacy.matchCount || 0) + 1;
          changed = true;
        }
      }
    }
    if (changed) {
      try { localStorage.setItem(STORAGE_KEY, JSON.stringify(saved)); } catch { /* keep the sanitized in-memory copy */ }
    }
    return saved;
  } catch {
    return null;
  }
}

export class EspaStore {
  constructor() {
    const saved = loadPersisted();
    this.listeners = new Set();
    this.settings = { ...DEFAULT_SETTINGS, ...(saved?.settings || {}) };
    this.conversations = Array.isArray(saved?.conversations) && saved.conversations.length
      ? saved.conversations
      : [createEmptyConversation()];
    this.activeConversationId = saved?.activeConversationId || this.conversations[0].id;
    if (!this.conversations.some((c) => c.id === this.activeConversationId)) {
      this.activeConversationId = this.conversations[0].id;
    }

    // Live host catalog & runtime state (not persisted)
    this.section = "chat"; // chat | models | settings
    this.hostOnline = false;
    this.hostError = null;
    this.workspaceId = "local-workspace";
    this.hostPlatform = "unknown";
    this.hostName = "本地宿主机";
    this.bots = [];
    this.sections = [];
    this.models = [];
    this.unavailableModels = [];
    this.providers = [];
    this.capabilities = {};
    this.resources = { state: "unavailable", at: null, metrics: [], thermal: null };

    // UI transient state
    this.sidebarSearch = "";
    this.sidebarActivityOpen = false;
    this.mobileDrawerOpen = false;
    this.monitorOpen = true;
    this.monitorFocusMessageId = null;
    this.botProfileTarget = null; // { botId, tab }
    this.findOpen = false;
    this.findQuery = "";
    this.replyQuote = null;
    this.attachmentDrafts = new WeakMap();
    this.streaming = null; // { conversationId, messageId, abortController }
    this.navHistory = [this.activeConversationId];
    this.navIndex = 0;
    this.modal = null; // { type, payload }
    this.modelsTab = "installed"; // installed | ports | trials
    this.toasts = [];
  }

  subscribe(fn) {
    this.listeners.add(fn);
    return () => this.listeners.delete(fn);
  }

  emit() {
    this.persist();
    for (const fn of this.listeners) fn(this);
  }

  persist() {
    try {
      const compact = {
        settings: this.settings,
        activeConversationId: this.activeConversationId,
        conversations: this.conversations.slice(0, 80).map((c) => ({
          ...c,
          draft: isCredentialDraft(c.draft) ? "" : c.draft,
          messages: c.messages.slice(-120).map(m => m.files?.length ? {...m,files:m.files.map(({name})=>({name}))} : m),
          transfers: c.transfers.slice(0, 40),
        })),
      };
      localStorage.setItem(STORAGE_KEY, JSON.stringify(compact));
    } catch {
      /* ignore quota errors */
    }
  }

  get managed() { return managedHost(this.settings); }

  ftwVisionMode(model, inventory) {
    if (!model.vision) return false;
    if (typeof inventory.visionEnabled !== "boolean") return null;
    if (inventory.active && [model.id, model.textVariant?.id].includes(inventory.active)) return inventory.visionEnabled;
    return this.settings.ftwVisionChoices?.[this.workspaceId]?.[model.id] ?? true;
  }

  rememberFtwVision(id, enabled) {
    const choices = this.settings.ftwVisionChoices || {};
    this.settings.ftwVisionChoices = {...choices, [this.workspaceId]: {...choices[this.workspaceId], [id]:enabled}};
    this.emit();
  }

  get pendingAttachments() {
    const conversation = this.activeConversation;
    if (!conversation) return {images:[], files:[]};
    if (!this.attachmentDrafts.has(conversation)) this.attachmentDrafts.set(conversation,{images:[], files:[]});
    return this.attachmentDrafts.get(conversation);
  }
  get pendingImages() { return this.pendingAttachments.images; }
  get pendingFiles() { return this.pendingAttachments.files; }

  get activeConversation() {
    return this.conversations.find((c) => c.id === this.activeConversationId) || this.conversations[0] || null;
  }

  get webSearchEnabled() {
    return this.managed && this.capabilities.nativeWebSearch === true &&
      (this.activeConversation?.webSearch ?? this.capabilities.alwaysAllowWebSearch) === true;
  }

  get calendarEnabled() {
    return this.managed && this.capabilities.nativeLocalCalendar === true && this.effectiveModel?.tools === true &&
      (this.activeConversation?.calendarTools ?? this.settings.allowWorkspaceTools) === true;
  }

  get chatTools() {
    const c = this.activeConversation;
    const caps = this.capabilities;
    const supported = Boolean(this.managed && this.effectiveModel?.tools);
    return {
      ...(this.managed && {workspaceTools:this.settings.allowWorkspaceTools === true}),
      webSearch: supported && this.webSearchEnabled,
      planFirst: this.managed && !!caps.chatPlanning && c?.planFirst === true,
      meetingTools: supported && !!caps.nativeTencentMeeting && c?.meetingTools === true,
      calendarTools: this.calendarEnabled,
      cloudCalendarTools: supported && !!caps.nativeWindowsCloud && c?.cloudCalendarTools === true,
      mailTools: supported && !!caps.nativeMail && c?.mailTools === true,
      desktopTools: supported && !!caps.nativeWindowsDesktop && c?.desktopTools === true,
    };
  }

  toggleChatTool(key) {
    const tools = this.chatTools;
    if (!Object.hasOwn(tools, key) || !this.activeConversation) return;
    const last = this.activeConversation.messages.at(-2);
    if (last?.role === "user") last.chatTools ??= tools;
    this.activeConversation[key] = !tools[key];
    this.emit();
  }

  get activeBot() {
    const conv = this.activeConversation;
    if (!conv?.botId) return null;
    return this.bots.find((b) => b.id === conv.botId) || null;
  }

  get effectiveModel() {
    const conv = this.activeConversation;
    if (conv?.modelId) {
      const found = this.models.find((m) => m.id === conv.modelId);
      if (found) return found;
      if (this.managed && conv.modelId.startsWith("lumi:")) return null;
    }
    const bot = this.activeBot;
    if (bot?.defaultModelId) {
      const found = this.models.find((m) => m.id === bot.defaultModelId);
      if (found) return found;
    }
    return this.models[0] || null;
  }

  applyTheme() {
    const mode = this.settings.appearance;
    if (mode === "light" || mode === "dark") {
      document.documentElement.setAttribute("data-theme", mode);
    } else {
      document.documentElement.removeAttribute("data-theme");
    }
  }

  showToast(message, kind = "info") {
    const id = uid();
    this.toasts = [...this.toasts, { id, message, kind }];
    this.emit();
    setTimeout(() => {
      this.toasts = this.toasts.filter((t) => t.id !== id);
      this.emit();
    }, 3200);
  }

  updateSettings(patch) {
    if (Object.hasOwn(patch,"allowWorkspaceTools")) {
      const previous = this.activeConversation?.messages.at(-2);
      if (previous?.role === "user") previous.chatTools ??= this.chatTools;
    }
    this.settings = { ...this.settings, ...patch };
    this.applyTheme();
    this.emit();
  }

  selectConversation(id) {
    if (!this.conversations.some((c) => c.id === id)) return;
    this.activeConversationId = id;
    this.section = "chat";
    this.mobileDrawerOpen = false;
    this.monitorFocusMessageId = null;
    this.replyQuote = null;
    if (this.navHistory[this.navIndex] !== id) {
      this.navHistory = this.navHistory.slice(0, this.navIndex + 1);
      this.navHistory.push(id);
      this.navIndex = this.navHistory.length - 1;
    }
    this.emit();
  }

  moveHistory(delta) {
    const next = this.navIndex + delta;
    if (next < 0 || next >= this.navHistory.length) return;
    const id = this.navHistory[next];
    if (!this.conversations.some((c) => c.id === id)) return;
    this.navIndex = next;
    this.activeConversationId = id;
    this.section = "chat";
    this.emit();
  }

  newConversation(bot = null) {
    const conv = createEmptyConversation(bot, this.workspaceId, this.effectiveModel?.id || null);
    this.conversations = [conv, ...this.conversations];
    this.selectConversation(conv.id);
    return conv;
  }

  openBot(bot) {
    const existing = this.conversations.find((c) => c.botId === bot.id && !bot.archived);
    if (existing) {
      this.selectConversation(existing.id);
      return existing;
    }
    return this.newConversation(bot);
  }

  renameConversation(id, title) {
    const clean = String(title || "").trim();
    if (!clean) return;
    const conv = this.conversations.find((c) => c.id === id);
    if (conv) {
      conv.title = clean;
      conv.updatedAt = Date.now();
      this.emit();
    }
  }

  togglePinConversation(id) {
    const conv = this.conversations.find((c) => c.id === id);
    if (conv) {
      conv.pinned = !conv.pinned;
      this.emit();
    }
  }

  deleteConversation(id) {
    this.conversations = this.conversations.filter((c) => c.id !== id);
    if (!this.conversations.length) {
      this.conversations = [createEmptyConversation()];
    }
    if (this.activeConversationId === id) {
      this.activeConversationId = this.conversations[0].id;
    }
    this.showToast("已删除对话");
    this.emit();
  }

  clearAllChats() {
    this.conversations = [createEmptyConversation()];
    this.activeConversationId = this.conversations[0].id;
    this.showToast("已清空全部本机聊天记录");
    this.emit();
  }

  setConversationModel(modelId) {
    const conv = this.activeConversation;
    if (!conv) return;
    conv.modelId = modelId;
    this.emit();
  }

  applyCatalog(catalog) {
    this.hostOnline = true;
    this.hostError = null;
    this.workspaceId = catalog.workspaceId || "local-workspace";
    this.hostPlatform = catalog.platform || "host";
    this.hostName = catalog.hostName || "本地算力宿主";
    this.bots = Array.isArray(catalog.bots) ? catalog.bots : [];
    this.sections = Array.isArray(catalog.sections) ? catalog.sections : [];
    this.models = Array.isArray(catalog.models) ? catalog.models : [];
    this.unavailableModels = Array.isArray(catalog.unavailableModels) ? catalog.unavailableModels : [];
    this.capabilities = catalog;
    this.emit();
  }

  formatBytes(n) {
    if (n == null || n < 0) return "未知";
    if (n < 1000) return `${n} B`;
    if (n < 1e6) return `${(n / 1000).toFixed(1)} KB`;
    if (n < 1e9) return `${(n / 1e6).toFixed(2)} MB`;
    return `${(n / 1e9).toFixed(2)} GB`;
  }
}

export { uid };
