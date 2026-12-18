// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// ESPA Cross-Platform Web Entry Point & Event Controller

import { EspaApiClient } from "./api.js";
import { prepareImage } from "./images.js";
import { inspectPrivacy, escapeHTML, inlineMailAccount, needsMailAccountDetails, passwordFields, redactPasswords } from "./privacy.js";
import { EspaStore, isToolRetry, previousWeChatSend, retryToolRequest, uid } from "./state.js";
import { renderChatSurface } from "./ui/chat.js";
import { localEndpoint, updateResourceMeters } from "./ui/monitor.js";
import { renderModal } from "./ui/modals.js";
import { renderModelsSurface } from "./ui/models.js";
import { renderSettingsSurface } from "./ui/settings.js";
import { renderSidebar } from "./ui/sidebar.js";

const store = new EspaStore();
const api = new EspaApiClient(() => store.settings);
const preparingAttachments = new WeakMap();

const sidebarEl = document.getElementById("sidebar");
const railEl = document.getElementById("avatar-rail");
const backdropEl = document.getElementById("sidebar-backdrop");
const mainEl = document.getElementById("main-surface");
const modalRoot = document.getElementById("modal-root");
const toastRoot = document.getElementById("toast-root");

store.applyTheme();

let composing = false;
document.addEventListener("compositionstart", () => { composing = true; });
document.addEventListener("compositionend", () => { composing = false; scheduleRender(); });
let renderQueued = false;
function scheduleRender(preserveFocusId = null) {
  if (renderQueued) return;
  renderQueued = true;
  requestAnimationFrame(() => {
    renderQueued = false;
    if (composing) return;
    const activeEl = document.activeElement;
    const focusId = preserveFocusId || (activeEl?.id ? activeEl.id : null);
    const selStart = activeEl?.selectionStart;
    const selEnd = activeEl?.selectionEnd;

    renderSidebar(store, sidebarEl, railEl, backdropEl);
    let restoreThread;
    if (store.section === "chat") restoreThread = renderChatSurface(store, mainEl);
    else if (store.section === "models") mainEl.innerHTML = renderModelsSurface(store);
    else if (store.section === "settings") mainEl.innerHTML = renderSettingsSurface(store);

    renderModal(store, modalRoot);

    toastRoot.innerHTML = store.toasts
      .map((t) => `<div class="toast-pill">${escapeHTML(t.message)}</div>`)
      .join("");

    // Restore focus & caret position for smooth typing during updates
    if (focusId) {
      const next = document.getElementById(focusId);
      if (next && document.activeElement !== next) {
        next.focus({ preventScroll: true });
        if (typeof selStart === "number" && typeof next.setSelectionRange === "function") {
          try { next.setSelectionRange(selStart, selEnd); } catch { /* ignore */ }
        }
      }
    }

    autoResizeComposer();
    restoreThread?.();
  });
}

store.subscribe(() => scheduleRender());

function autoResizeComposer() {
  const ta = document.getElementById("composer-input");
  if (!ta) return;
  ta.style.height = "auto";
  ta.style.height = Math.min(ta.scrollHeight, 180) + "px";
}

async function refreshCatalog(silent = true) {
  try {
    const [catalog, provRes] = await Promise.all([
      api.fetchCatalog(),
      api.fetchProviders().catch(() => ({ providers: [] })),
    ]);
    store.providers = provRes?.providers || [];
    store.applyCatalog(catalog);
    if (!silent) store.showToast(`已同步算力目录：发现 ${store.models.length} 个可用模型`);
  } catch (err) {
    store.hostOnline = false;
    store.hostError = err.message;
    store.emit();
    if (!silent) store.showToast(`连接失败：${err.message}`, "error");
  }
}

async function pollResources() {
  if (document.hidden || store.settings.connectionMode !== "host") return;
  try {
    const res = await api.fetchResources();
    store.resources = res;
    if (!store.hostOnline && res?.state === "live") {
      await refreshCatalog(true);
    }
    updateResourceMeters(store, mainEl.querySelector(".monitor-panel .resource-card"));
  } catch {
    if (store.resources.state === "live") {
      store.resources = { ...store.resources, state: "stale" };
      updateResourceMeters(store, mainEl.querySelector(".monitor-panel .resource-card"));
    }
  }
}

async function openModelSwitcher() {
  const modal = {type:"model-switcher"};
  store.modal = modal;
  store.emit();
  if (!store.managed) return;
  await initialCatalog;
  if (store.modal !== modal || !store.capabilities.lumiModelManager) return;
  try {
    const [inventory] = await Promise.all([api.requestHost("installed-models"),refreshCatalog()]);
    modal.inventory = inventory;
    await monitorConversion(modal);
    while (store.modal === modal && !modal.form && modal.inventory.scanning) {
      store.emit();
      await new Promise(resolve => setTimeout(resolve, 3000));
      if (store.modal !== modal || modal.form) return;
      const update = await api.requestHost("installed-models");
      if (store.modal !== modal || modal.form) return;
      modal.inventory = update;
    }
  }
  catch (error) { modal.error = error.message; }
  if (store.modal === modal) store.emit();
}

async function monitorConversion(modal) {
  if (modal.inventory?.phase !== "converting") return;
  while (store.modal === modal && modal.inventory.phase === "converting") {
    store.emit();
    await new Promise(resolve => setTimeout(resolve, 1500));
    if (store.modal !== modal) return;
    Object.assign(modal.inventory, await api.requestHost("model-load-state"));
  }
  if (store.modal !== modal) return;
  modal.inventory = await api.requestHost("installed-models");
  await refreshCatalog();
  if (modal.inventory.phase === "failed") modal.error = modal.inventory.error || "转换失败，请检查目标目录和可用空间";
}

function suggestConversionTarget(volume, source, inventory) {
  const separator = volume.includes("\\") ? "\\" : "/";
  const base = volume.replace(/[\\/]+$/, "") + separator + source.name + "-FTW";
  const key = path => separator === "\\" ? path.toLowerCase() : path;
  const occupied = new Set(inventory.models.flatMap(m => [m.path,m.textVariant?.path]).filter(Boolean).map(key));
  let target = base;
  for (let i = 2; occupied.has(key(target)); i++) target = base + "-" + i;
  return target;
}

async function checkConversionTokenizer(modal) {
  const form = modal.form;
  if (form.source.family !== "dsv41flash" || form.source.format !== "gguf") return;
  const assetsPath = form.assetsPath.trim();
  try {
    const status = await api.requestHost("conversion-tokenizer", {method:"POST", body:{id:form.source.id, assetsPath}});
    const missing = status.supported && status.missing;
    if (store.modal === modal && modal.form === form && form.assetsPath.trim() === assetsPath &&
        !modal.submitting && Boolean(form.downloadTokenizer) !== missing) {
      form.downloadTokenizer = missing;
      store.emit();
    }
  } catch {
    // The conversion plan reports authoritative errors if the local probe is unavailable.
  }
}

async function startConversion(modal) {
  if (modal.submitting || store.modelLoad || store.streaming) return;
  const {source, target, assetsPath} = modal.form;
  modal.submitting = true;
  modal.error = "";
  store.emit();
  try {
    const state = await api.requestHost("convert-model", {method:"POST", body:{
      id:source.id, expectedActive:modal.inventory.active, target:target.trim(),
      assetsPath:assetsPath?.trim() || undefined,
      downloadTokenizer:modal.form.downloadTokenizer || undefined,
    }});
    modal.form = null;
    if (store.modal !== modal) {
      if (store.modal?.type === "model-switcher") await openModelSwitcher();
      return;
    }
    modal.inventory = await api.requestHost("installed-models");
    await refreshCatalog();
    if (state.phase === "failed") throw Error(state.error || "转换失败");
    await monitorConversion(modal);
  } catch (error) {
    const messages = {output_not_empty:"输出目录已有文件，请选择新的空目录。",
      output_overlaps_source:"输出目录与原始权重目录不能重叠。", tokenizer_required:"未找到 tokenizer.json。请选择包含配套 HF 文件的文件夹。",
      tokenizer_incompatible:"所选 tokenizer 与原始权重不兼容。", ram_insufficient:"可用内存不足，请释放内存后重试。",
      disk_space_insufficient:"目标磁盘可用空间不足。",vision_config_required:"已找到视觉投影，请选择包含匹配的 HF config.json 的配套文件夹。",
      conversion_assets_not_found:"找不到配套文件夹，请核对完整路径。",
      download_conversion_sources_failed:"未能下载并校验配套文件。请检查网络后重试，或选择本地配套文件夹。",
      download_relay_unavailable:"无法连接本机下载服务，请重启 Companion 后重试。",
      download_in_progress:"已有下载正在进行，请在下载完成后重试。",
      download_manager_closed:"下载服务已关闭，请重启 Companion 后重试。",
      vision_projector_ambiguous:"找到多个兼容的视觉投影，请选择只包含所需投影的配套文件夹。",
      vision_projector_incompatible:"视觉投影与此模型不匹配，请核对配套文件夹。",
      vision_projector_required:"请选择配套的视觉投影文件。"};
    modal.error = messages[error.message] || error.message;
    if (store.modal !== modal) store.showToast(modal.error,"error");
  } finally {
    modal.submitting = false;
    if (modal.form && modal.error && store.modal === modal) void checkConversionTokenizer(modal);
    if (store.modal === modal) store.emit();
  }
}

async function loadChatModel(id, requestedVision) {
  const modal = store.modal;
  const conversation = store.activeConversation;
  const model = modal?.inventory?.models.find(m => m.id === id);
  if (!model || store.streaming || store.modelLoad) return;
  const enableVision = requestedVision ?? store.ftwVisionMode(model, modal.inventory);
  if (enableVision === null) return;
  const variant = !enableVision && model.textVariant || model;
  store.modelLoad = model;
  delete modal.error;
  store.emit();
  try {
    let state = await api.requestHost("select-model", {method:"POST",body:{id:variant.id,enableVision:!!enableVision,expectedActive:modal.inventory.active}});
    const deadline = Date.now() + 30 * 60 * 1000;
    while (!(state.active === variant.id && state.ready)) {
      if (state.error || ["failed","cancelled"].includes(state.phase)) throw Error(state.error || "加载已停止");
      if (state.phase === "idle" && !state.active) throw Error("模型加载已停止，请重新选择");
      if (state.active && state.active !== variant.id) throw Error("Companion 已切换到其他模型");
      if (Date.now() >= deadline) throw Error("模型仍未就绪，请查看 Companion 加载进度");
      await new Promise(resolve => setTimeout(resolve, 1200));
      state = await api.requestHost("model-load-state");
    }
    if (model.vision && state.visionEnabled !== enableVision) throw Error("模型服务返回的视觉状态与所选模式不符。请查看模型管理中的运行状态。");
    if (model.vision) store.rememberFtwVision(id, enableVision);
    await refreshCatalog();
    const live = store.models.find(m => m.name === variant.name && m.source === "lumi");
    if (!store.hostOnline || !live) throw Error("模型已加载，聊天端口尚未返回该模型");
    conversation.modelId = live.id;
    if (store.activeConversation === conversation && store.modal?.type === "model-switcher") store.modal = null;
    store.showToast("已加载 " + model.name);
  } catch (error) {
    modal.error = error.message;
    await refreshCatalog();
    try { modal.inventory = await api.requestHost("installed-models"); } catch { /* keep the last inventory */ }
    store.showToast(error.message, "error");
  } finally {
    store.modelLoad = null;
    store.emit();
  }
}

const preparingMail = new WeakSet();

async function sendMessage(overrideText = null) {
  const conv = store.activeConversation;
  if (!conv || preparingMail.has(conv)) return;
  if (store.modelLoad) { store.showToast("正在切换模型，请等待加载完成"); return; }
  if (store.streaming) return;
  while (preparingAttachments.has(conv)) {
    await preparingAttachments.get(conv);
    if (conv !== store.activeConversation || store.streaming) return;
  }
  if (store.managed && !store.effectiveModel) {
    await initialCatalog;
    if (store.streaming || conv !== store.activeConversation) return;
  }

  let text = (overrideText != null ? overrideText : conv.draft || "").trim();
  if (!text && store.pendingImages.length === 0 && store.pendingFiles.length === 0) return;

  const model = store.effectiveModel;
  if (!model) {
    store.showToast("尚未选择可用模型，请先在「模型管理」启动或配置本地算力端口");
    await openModelSwitcher();
    return;
  }
  if (store.managed && store.pendingImages.length && !model.vision) {
    store.showToast("当前模型仅支持文本，请切回视觉模型或移除图片", "error");
    return;
  }

  const fields = passwordFields(text);
  const account = inlineMailAccount(text, fields);
  if (!account && needsMailAccountDetails(text, fields)) {
    if (store.managed && store.capabilities.nativeMail) {
      store.modal = {type:"mail-account", conversationId:conv.id, compose:true};
      store.emit();
    } else {
      store.showToast("这条消息可能含有邮箱登录信息。请移除凭据后再发送。", "error");
    }
    return;
  }
  text = redactPasswords(text, fields);
  if (account && store.managed && store.capabilities.nativeMail) {
    preparingMail.add(conv);
    try {
      await api.requestHost("mail-account", {method:"POST",body:{conversationId:conv.id,...account}});
      if (store.activeConversation !== conv || store.streaming) return;
      conv.mailTools = true;
    } catch (error) {
      store.showToast(error.message, "error");
      return;
    } finally {
      preparingMail.delete(conv);
    }
  }
  let composedUserText = text;
  if (store.replyQuote) {
    composedUserText = `> 引用：${store.replyQuote.excerpt}\n\n${composedUserText}`;
  }
  if (store.pendingFiles.length) {
    const fileBlocks = store.pendingFiles.map(f => `\n\n[附件：${f.name}]${f.notice ? "（"+f.notice+"）" : ""}\n${f.text || ""}`).join("");
    composedUserText += fileBlocks;
    if (!composedUserText) composedUserText = "[附件]";
  }

  const chatTools = store.chatTools;
  const retryHistory = store.managed && isToolRetry(composedUserText) && !store.pendingImages.length && !store.pendingFiles.length
    ? retryToolRequest(conv.messages, chatTools) : null;
  if (retryHistory?.at(-1).images?.length && !model.vision) {
    store.showToast("上一条请求包含图片，请选择支持图片的模型后重试");
    return;
  }
  const userMsg = {
    id: uid(),
    role: "user",
    content: composedUserText,
    chatTools,
    images: store.pendingImages.map((i) => i.dataUrl),
    files: store.pendingFiles.map(({name, contentBase64}) => ({ name, contentBase64 })),
    createdAt: Date.now(),
  };

  const assistantMsg = {
    id: uid(),
    role: "assistant",
    content: "",
    thinking: "",
    toolSteps: [],
    modelId: model.id,
    modelName: model.name,
    quantFormat: model.quantFormat,
    device: model.providerName || store.hostName,
    createdAt: Date.now(),
  };

  const effectiveRequest = retryHistory?.at(-1) || userMsg;
  const transfer = {
    id: uid(),
    messageId: assistantMsg.id,
    model: model.name,
    quantFormat: model.quantFormat,
    modelId: model.id,
    route: store.settings.connectionMode === "direct" ? "Web → 本地端口" : `Web → ${store.hostName}`,
    local: localEndpoint(store.settings.connectionMode === "direct" ? model.endpointUrl : store.settings.hostUrl || location.origin),
    location: model.providerName || model.endpointUrl || store.hostPlatform,
    state: "pending",
    statusText: "等待回执",
    startedAt: Date.now(),
    updatedAt: Date.now(),
    sentBytes: 0,
    receivedBytes: 0,
    requestPreview: retryHistory ? effectiveRequest.content || "[仅附件请求]" : text || "[仅附件请求]",
    responsePreview: "",
    imageCount: effectiveRequest.images?.length || 0,
    privacy: inspectPrivacy(effectiveRequest.content, { uninspectedImages: Boolean(effectiveRequest.images?.length) }),
    steps: [],
  };

  if (conv.messages.length === 0 && !conv.botId) {
    conv.title = (text || "新对话").slice(0, 28);
  }
  conv.draft = "";
  conv.messages = [...conv.messages, userMsg, assistantMsg];
  conv.transfers = [transfer, ...(conv.transfers || [])];
  conv.updatedAt = Date.now();
  store.replyQuote = null;
  store.pendingImages.length = 0;
  store.pendingFiles.length = 0;

  const abortController = new AbortController();
  store.streaming = { conversationId: conv.id, messageId: assistantMsg.id, abortController };
  store.emit();

  const history = (retryHistory || conv.messages).filter(m => m.id !== assistantMsg.id && (m.role !== "assistant" || m.content));
  const historyMessages = history.map((m) => ({ role: m.role, content: m.content, ...(m.images?.length ? { images: m.images } : {}), ...(store.managed && m.files?.length ? { files:m.files } : {}) }));
  if (store.managed) {
    // The native image budget applies to the entire request, including conversation history.
    let slots = model.vision ? 1 : 0;
    let filesSeen = false;
    for (const message of historyMessages.toReversed()) {
      if (message.files) {
        if (!filesSeen && chatTools.desktopTools && message.files.every(f => typeof f.contentBase64 === "string")) filesSeen = true;
        else { filesSeen = true; delete message.files; }
      }
      if (!message.images) continue;
      if (slots) { message.images = message.images.slice(-slots); slots -= message.images.length; }
      else { delete message.images; message.content ||= "[先前的图片附件]"; }
    }
  }

  const turn = {
    requestId: transfer.id,
    conversationId: conv.id,
    workspaceId: store.workspaceId,
    botId: conv.botId || undefined,
    modelId: model.id,
    messages: historyMessages,
    systemPrompt: store.activeBot?.instructions || store.settings.systemPrompt,
    temperature: Number(store.settings.temperature),
    maxTokens: store.managed ? Math.min(8192, Number(store.settings.maxTokens)) : Number(store.settings.maxTokens),
    ...chatTools,
    ...(store.managed && chatTools.desktopTools && { previousWeChatSend:previousWeChatSend(history) }),
    localActions: store.settings.allowWorkspaceTools ? ["text-tools"] : [],
  };

  const pageTitle = document.title;
  let reviewTitle;
  let lastFlush = 0, flushTimer;
  const flush = (force = false) => {
    const now = performance.now();
    if (!force && now - lastFlush < 50) {
      flushTimer ??= setTimeout(() => flush(true), 50 - (now-lastFlush));
      return;
    }
    clearTimeout(flushTimer);
    flushTimer = undefined;
    lastFlush = now;
    transfer.updatedAt = Date.now();
    transfer.responsePreview = assistantMsg.content.slice(0, 280);
    scheduleRender();
  };

  try {
    await api.streamChat(
      turn,
      {
        onBytes: ({ sentBytes, receivedBytes }) => {
          transfer.sentBytes = sentBytes;
          transfer.receivedBytes = receivedBytes;
          flush();
        },
        onStart: (ev) => {
          transfer.state = "generating";
          transfer.statusText = "生成中";
          if (ev.device) {
            assistantMsg.device = ev.device;
            transfer.location = ev.location || ev.device;
          }
          flush(true);
        },
        onToolTraffic: ({uploaded, downloaded}) => {
          if (Number.isSafeInteger(uploaded) && uploaded > 0)
            transfer.toolUploaded = (transfer.toolUploaded || 0) + uploaded;
          if (Number.isSafeInteger(downloaded) && downloaded > 0)
            transfer.toolDownloaded = (transfer.toolDownloaded || 0) + downloaded;
          flush();
        },
        onThinkingDelta: (chunk) => {
          assistantMsg.thinking = (assistantMsg.thinking || "") + chunk;
          transfer.state = "generating";
          transfer.statusText = "思考中";
          flush();
        },
        onDelta: (chunk) => {
          assistantMsg.content += chunk;
          transfer.state = "generating";
          transfer.statusText = "生成中";
          flush();
        },
        onSearchReview: ({ requestId, proposal }) => {
          store.streaming.review = { requestId, ...proposal };
          if (proposal.wechatReview) {
            reviewTitle = "ESPA · 微信发送确认 [" + proposal.id + "]";
            document.title = reviewTitle;
            if (!document.hasFocus() || document.visibilityState !== "visible") window.focus();
            api.requestHost("local-action-focus",{method:"POST",body:{id:proposal.id,requestId}}).catch(()=>{});
          }
          transfer.statusText = proposal.confirmLabel || "等待确认搜索词";
          flush(true);
        },
        onSources: ({ sources }) => {
          const urls = new Set((assistantMsg.sources || []).map(source => source.url));
          assistantMsg.sources = [...(assistantMsg.sources || []), ...sources.filter(source => !urls.has(source.url))];
          flush(true);
        },
        onActivity: ({label,status,detail}) => {
          if (typeof label !== "string" || !label || typeof status !== "string") return;
          const steps = assistantMsg.activity ??= [];
          const previous = steps.at(-1);
          const step = {label,status,...(typeof detail === "string" && {detail})};
          if (previous?.label === label) Object.assign(previous,step);
          else steps.push(step);
          transfer.statusText = label;
          flush(true);
        },
        onTool: (ev) => {
          if (ev.name === "wechat_send_message" && ev.status === "done") assistantMsg.wechatContact = ev.wechatContact;
          const existing = assistantMsg.toolSteps.find((s) => s.name === ev.name && s.status === "running");
          if (existing) existing.status = ev.status;
          else assistantMsg.toolSteps.push({ name: ev.name, status: ev.status, started: ev.status === "running" });
          transfer.steps = assistantMsg.toolSteps.map((s) => ({ ...s }));
          transfer.statusText = `工具 · ${ev.name}`;
          flush(true);
        },
        onDone: (ev) => {
          transfer.state = "completed";
          const delivery = transfer.steps.findLast(step => step.name === "wechat_send_message");
          const deliveryLabels = {"待核实":"微信发送待核实","部分已发送":"微信已部分发送",failed:"微信发送失败"};
          transfer.statusText = deliveryLabels[delivery?.status] ||
            (ev?.metrics?.rssMB ? `已完成 · ${ev.metrics.rssMB} MB` : "已完成");
          flush(true);
        },
      },
      abortController.signal
    );
    if (transfer.state !== "completed") {
      transfer.state = "completed";
      transfer.statusText = "已完成";
    }
  } catch (err) {
    if (abortController.signal.aborted) {
      transfer.state = "cancelled";
      transfer.statusText = "已停止";
    } else {
      transfer.state = "failed";
      const imageError = {
        vision_workspace_insufficient: "当前视觉工作区显存不足。可以裁剪图片后重试，或在模型管理中调整显存分配。",
        model_image_limit: "当前模型或视觉模式无法接收这么多图片。请检查视觉开关，每次发送一张图片。",
      }[err.message];
      const reason = imageError || (err.message === "context_limit" ? "超出模型上下文窗口" : err.message);
      transfer.statusText = `失败：${reason}`;
      if (!assistantMsg.content) {
        assistantMsg.content = imageError || (err.message === "context_limit"
          ? "这次输入和预留输出超过当前模型的上下文窗口。可以缩短对话、减少最大输出，或在模型管理中加载更长上下文。"
          : `**请求未完成**：\`${err.message}\`\n\n请检查本地算力后端是否运行，或在「模型管理」探测算力端口状态。`);
      }
      store.showToast(`生成失败：${reason}`, "error");
    }
  } finally {
    clearTimeout(flushTimer);
    if (reviewTitle && document.title === reviewTitle) document.title = pageTitle;
    store.streaming = null;
    conv.updatedAt = Date.now();
    store.emit();
  }
}

function openBotEditor(bot = null) {
  const draft = bot
    ? {
        isNew: false, revision: bot.revision, enabledTools: bot.enabledTools,
        id: bot.id,
        name: bot.name,
        description: bot.description || "",
        instructions: bot.instructions || "",
        color: bot.color || "#FF781C::shape_0",
        avatarSet: bot.avatarSet || "organic",
        pinned: Boolean(bot.pinned),
        defaultModelId: bot.defaultModelId || "",
      }
    : {
        isNew: true,
        id: "native-" + uid(),
        name: "",
        description: "",
        instructions: "",
        color: "#246A57::shape_0",
        avatarSet: "organic",
        pinned: false,
        defaultModelId: "",
      };
  store.modal = { type: "bot-editor", payload: { draft } };
  store.emit();
}

function downloadJSON(filename, data) {
  const blob = new Blob([JSON.stringify(data, null, 2)], { type: "application/json" });
  const a = document.createElement("a");
  a.href = URL.createObjectURL(blob);
  a.download = filename;
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 1000);
}

// ==================== Global Click Delegation ====================

document.addEventListener("click", async (e) => {
  const copyBtn = e.target.closest("[data-copy-code]");
  if (copyBtn) {
    await navigator.clipboard.writeText(copyBtn.getAttribute("data-copy-code") || "").catch(() => {});
    store.showToast("已复制代码块");
    return;
  }

  if (e.target === backdropEl) {
    store.mobileDrawerOpen = false;
    store.emit();
    return;
  }
  if (e.target === modalRoot) {
    store.modal = null;
    store.emit();
    return;
  }

  const el = e.target.closest("[data-action]");
  if (!el) return;
  const action = el.getAttribute("data-action");

  if (action === "toggle-sidebar") {
    store.updateSettings({ sidebarMinimized: !store.settings.sidebarMinimized });
  } else if (action === "toggle-mobile-drawer") {
    store.mobileDrawerOpen = !store.mobileDrawerOpen;
    store.emit();
  } else if (action === "focus-search") {
    store.updateSettings({ sidebarMinimized: false });
    store.sidebarActivityOpen = false;
    store.mobileDrawerOpen = true;
    scheduleRender("sidebar-search-input");
  } else if (action === "open-activity") {
    store.updateSettings({ sidebarMinimized: false });
    store.sidebarActivityOpen = true;
    store.emit();
  } else if (action === "close-activity") {
    store.sidebarActivityOpen = false;
    store.emit();
  } else if (action === "new-chat") {
    store.newConversation(null);
    scheduleRender("composer-input");
  } else if (action === "select-conv") {
    store.selectConversation(el.getAttribute("data-id"));
  } else if (action === "pin-conv") {
    e.stopPropagation();
    store.togglePinConversation(el.getAttribute("data-id"));
  } else if (action === "delete-conv") {
    e.stopPropagation();
    store.deleteConversation(el.getAttribute("data-id"));
  } else if (action === "toggle-bots-expanded") {
    store.updateSettings({ botsExpanded: !store.settings.botsExpanded });
  } else if (action === "open-bot") {
    const bot = store.bots.find((b) => b.id === el.getAttribute("data-bot-id"));
    if (bot) store.openBot(bot);
  } else if (action === "open-bot-profile" || action === "toggle-bot-profile") {
    e.stopPropagation();
    const botId = el.getAttribute("data-bot-id");
    if (action === "toggle-bot-profile" && store.botProfileTarget?.botId === botId) {
      store.botProfileTarget = null;
    } else {
      store.botProfileTarget = { botId, tab: "history", files: null, routines: null };
    }
    store.emit();
  } else if (action === "close-bot-profile") {
    store.botProfileTarget = null;
    store.emit();
  } else if (action === "bot-profile-tab") {
    if (store.botProfileTarget) {
      store.botProfileTarget = { ...store.botProfileTarget, tab: el.getAttribute("data-tab") };
      store.emit();
    }
  } else if (action === "new-bot-chat") {
    const bot = store.bots.find((b) => b.id === el.getAttribute("data-bot-id"));
    if (bot) store.newConversation(bot);
  } else if (action === "create-bot") {
    openBotEditor(null);
  } else if (action === "edit-bot") {
    const bot = store.bots.find((b) => b.id === el.getAttribute("data-bot-id"));
    if (bot && store.managed) {
      try {
        const result = await api.manageBot({ workspaceId: store.workspaceId, action: "read", botId: bot.id });
        openBotEditor({ ...bot, ...result.profile, revision: result.revision });
      } catch (err) { store.showToast(err.message, "error"); }
    } else if (bot) openBotEditor(bot);
  } else if (action === "duplicate-bot") {
    const botId = el.getAttribute("data-bot-id");
    try {
      await api.manageBot({ action: "duplicate", workspaceId: store.workspaceId, botId, ...(store.managed && { sourceBotId: botId, botId: "native-" + uid() }) });
      await refreshCatalog(true);
      store.showToast("已复制 Bot 配置");
    } catch (err) {
      store.showToast(`复制失败：${err.message}`, "error");
    }
  } else if (action === "toggle-archive-bot") {
    const bot = store.bots.find((b) => b.id === el.getAttribute("data-bot-id"));
    if (!bot) return;
    try {
      await api.manageBot({ action: bot.archived ? "restore" : "archive", workspaceId: store.workspaceId, botId: bot.id });
      await refreshCatalog(true);
      store.showToast(bot.archived ? "已恢复 Bot" : "已归档 Bot");
    } catch (err) {
      store.showToast(`操作失败：${err.message}`, "error");
    }
  } else if (action === "export-bot-history") {
    const botId = el.getAttribute("data-bot-id");
    const items = store.conversations.filter((c) => c.botId === botId);
    downloadJSON(`espa-bot-${botId}.json`, { exportedAt: new Date().toISOString(), botId, conversations: items });
    store.showToast("已导出 Bot 聊天记录");
  } else if (action === "refresh-bot-files") {
    const botId = el.getAttribute("data-bot-id");
    try {
      const res = await api.workbench(store.workspaceId, botId, store.managed ? "computer.files" : "files.list", {});
      if (store.botProfileTarget?.botId === botId) {
        store.botProfileTarget.files = (store.managed ? res.result : res?.result?.files) || [];
        store.emit();
      }
    } catch (err) {
      store.showToast(`读取文件失败：${err.message}`, "error");
    }
  } else if (action === "refresh-bot-routines") {
    const botId = el.getAttribute("data-bot-id");
    try {
      const res = await api.workbench(store.workspaceId, botId, "routines.list", {});
      if (store.botProfileTarget?.botId === botId) {
        store.botProfileTarget.routines = (store.managed ? res.result.map(r => ({ ...r, enabled: r.active, cron: r.crons?.join(", ") })) : res?.result?.routines) || [];
        store.emit();
      }
    } catch (err) {
      store.showToast(`读取例程失败：${err.message}`, "error");
    }
  } else if (action === "test-routine") {
    const botId = el.getAttribute("data-bot-id");
    const routineId = el.getAttribute("data-routine-id");
    try {
      await api.workbench(store.workspaceId, botId, "routines.testRun", { routineId, ...(store.managed ? { clientNonce: uid(), lumiModelId: store.effectiveModel?.id } : { modelId: store.effectiveModel?.id }) });
      store.showToast("已触发例程试运行");
    } catch (err) {
      store.showToast(`试运行失败：${err.message}`, "error");
    }
  } else if (action === "open-models") {
    store.section = "models";
    store.mobileDrawerOpen = false;
    store.emit();
  } else if (action === "open-settings") {
    store.section = "settings";
    store.mobileDrawerOpen = false;
    store.emit();
  } else if (action === "back-to-chat") {
    store.section = "chat";
    store.emit();
  } else if (action === "models-tab") {
    store.modelsTab = el.getAttribute("data-tab");
    store.emit();
  } else if (action === "refresh-catalog") {
    await refreshCatalog(false);
  } else if (action === "use-model-for-chat") {
    store.setConversationModel(el.getAttribute("data-model-id"));
    store.section = "chat";
    store.showToast("已切换当前对话模型");
  } else if (action === "pick-model") {
    store.setConversationModel(el.getAttribute("data-model-id"));
  } else if (action === "pick-model-close") {
    store.setConversationModel(el.getAttribute("data-model-id"));
    store.modal = null;
    store.emit();
  } else if (action === "open-model-switcher") {
    await openModelSwitcher();
  } else if (action === "toggle-ftw-vision") {
    const modal = store.modal, id = el.dataset.modelId;
    const model = modal?.inventory?.models.find(m => m.id === id);
    if (!model?.vision || store.modelLoad || store.streaming) return;
    const enabled = store.ftwVisionMode(model, modal.inventory);
    if (enabled === null) return;
    if (modal.inventory.active && [id,model.textVariant?.id].includes(modal.inventory.active)) await loadChatModel(id, !enabled);
    else store.rememberFtwVision(id, !enabled);
  } else if (action === "load-chat-model") {
    await loadChatModel(el.dataset.modelId);
  } else if (action === "pick-conversion") {
    const modal = store.modal;
    const source = modal.inventory.sources.find(m => m.id === el.dataset.modelId);
    if (source) {
      modal.form = {source,target:"",volume:"",assetsPath:""};
      modal.error = "";
      store.emit();
      await checkConversionTokenizer(modal);
    }
  } else if (action === "back-to-model-list") {
    if (!store.modal.submitting) await openModelSwitcher();
  } else if (action === "open-commands") {
    store.modal = { type: "commands", payload: { query: "" } };
    scheduleRender("command-search-input");
  } else if (["authorize-meeting","authorize-outlook","outlook-status"].includes(action)) {
    try {
      const operation = {"authorize-outlook":"account.outlookAuthorize","outlook-status":"account.outlookStatus","authorize-meeting":"account.meetingAuthorize"}[action];
      const { result } = await api.workbench(store.workspaceId, "native-browser", operation);
      store.showToast(result.message);
    } catch (err) { store.showToast(err.message, "error"); }
  } else if (action === "mail-account") {
    store.modal = {type:"mail-account", conversationId:store.activeConversation.id};
    scheduleRender("mail-address");
  } else if (action === "toggle-windows-tools") {
    const key = el.dataset.group;
    store.toggleChatTool(key);
  } else if (action === "toggle-calendar-tools") {
    store.toggleChatTool("calendarTools");
  } else if (action === "toggle-meeting-tools") {
    store.toggleChatTool("meetingTools");
  } else if (action === "toggle-web-search") {
    store.toggleChatTool("webSearch");
  } else if (["revoke-search-consent","revoke-read-consent"].includes(action)) {
    try {
      const scope = action === "revoke-read-consent" ? "alwaysAllowWebRead" : "alwaysAllowWebSearch";
      await api.workbench(store.workspaceId, "native-browser", "automation.set", {scope, allowed:false});
      store.capabilities[scope] = false;
      store.emit();
    } catch (err) { store.showToast(err.message, "error"); }
  } else if (action === "search-decision") {
    const review = store.streaming?.review;
    if (!review || review.sending) return;
    if (review.wechatReview && el.dataset.allow === "yes" &&
        (document.visibilityState !== "visible" || !document.hasFocus())) {
      window.focus();
      store.showToast("请在前台 ESPA 核对并确认此次微信发送");
      return;
    }
    review.sending = true;
    scheduleRender();
    const remember = el.dataset.allow === "always" && review.canRememberSearch;
    const rememberRead = el.dataset.allow === "always-read" && review.canRememberRead;
    try {
      await api.requestHost("local-action-result", { method: "POST", body: {
        id: review.id, requestId: review.requestId,
        output: rememberRead ? "always-allow-web-read" : remember ? "always-allow-web-search" : el.dataset.allow !== "yes" ? "declined" :
          { "chat-meeting": "allow-meeting-action", "chat-calendar": "allow-calendar-action", "chat-mail":"allow-mail-action", "chat-desktop":"allow-desktop-action", "chat-browser": "allow-browser-action" }[review.kind],
      } });
      if (remember) store.capabilities.alwaysAllowWebSearch = true;
      if (rememberRead) store.capabilities.alwaysAllowWebRead = true;
      if (store.streaming?.review === review) delete store.streaming.review;
    } catch (err) { review.sending = false; store.showToast(review.wechatReview ? "请将此 ESPA 确认页置于前台，再确认发送。" : err.message, "error"); }
    scheduleRender();
  } else if (action === "open-browser-modal") {
    store.modal = { type: "browser", payload: { url: "", result: null, loading: false } };
    scheduleRender("browser-url-input");
  } else if (action === "close-modal") {
    store.modal = null;
    store.emit();
  } else if (action === "toggle-monitor") {
    store.monitorOpen = !store.monitorOpen;
    store.emit();
  } else if (action === "monitor-reset-scope") {
    store.monitorFocusMessageId = null;
    store.emit();
  } else if (action === "toggle-hide-sensitive") {
    store.updateSettings({ hideSensitive: !store.settings.hideSensitive });
  } else if (action === "toggle-setting") {
    const key = el.getAttribute("data-key");
    store.updateSettings({ [key]: !store.settings[key] });
  } else if (action === "set-appearance") {
    store.updateSettings({ appearance: el.getAttribute("data-mode") });
  } else if (action === "set-conn-mode") {
    store.updateSettings({ connectionMode: el.getAttribute("data-mode") });
    await refreshCatalog(true);
  } else if (action === "nav-back") {
    store.moveHistory(-1);
  } else if (action === "nav-forward") {
    store.moveHistory(1);
  } else if (action === "toggle-find") {
    store.findOpen = !store.findOpen;
    if (!store.findOpen) store.findQuery = "";
    scheduleRender(store.findOpen ? "thread-find-input" : null);
  } else if (action === "use-starter") {
    await sendMessage(el.getAttribute("data-prompt"));
  } else if (action === "send-message") {
    await sendMessage();
  } else if (action === "retry-with-tools") {
    await sendMessage("重试");
  } else if (action === "stop-stream") {
    store.streaming?.abortController?.abort();
  } else if (action === "copy-msg") {
    const msg = store.activeConversation?.messages.find((m) => m.id === el.getAttribute("data-msg-id"));
    if (msg) {
      await navigator.clipboard.writeText(msg.content || "").catch(() => {});
      store.showToast("已复制消息原文");
    }
  } else if (action === "quote-msg") {
    const msg = store.activeConversation?.messages.find((m) => m.id === el.getAttribute("data-msg-id"));
    if (msg) {
      store.replyQuote = { messageId: msg.id, excerpt: (msg.content || "").slice(0, 80) };
      scheduleRender("composer-input");
    }
  } else if (action === "clear-quote") {
    store.replyQuote = null;
    store.emit();
  } else if (action === "inspect-transfer") {
    store.monitorOpen = true;
    store.monitorFocusMessageId = el.getAttribute("data-msg-id");
    store.emit();
  } else if (action === "jump-msg") {
    const convId = el.getAttribute("data-conv-id");
    const msgId = el.getAttribute("data-msg-id");
    store.selectConversation(convId);
    requestAnimationFrame(() => {
      const node = document.querySelector(`[data-msg-id="${CSS.escape(msgId)}"]`);
      if (node) {
        node.scrollIntoView({ behavior: "smooth", block: "center" });
        node.classList.add("jump-highlight");
        setTimeout(() => node.classList.remove("jump-highlight"), 1500);
      }
    });
  } else if (action === "remove-image") {
    store.pendingImages.splice(Number(el.getAttribute("data-idx")), 1);
    store.emit();
  } else if (action === "remove-file") {
    store.pendingFiles.splice(Number(el.getAttribute("data-idx")), 1);
    store.emit();
  } else if (action === "probe-provider") {
    const p = store.providers.find((x) => x.id === el.getAttribute("data-provider-id"));
    if (!p) return;
    try {
      const res = await api.probeProvider(p);
      await refreshCatalog(true);
      store.showToast(res.ok ? `${p.name} 在线 · ${res.modelCount} 个模型 (${res.latencyMs} ms)` : `${p.name} 不可达：${res.error}`);
    } catch (err) {
      store.showToast(`探测失败：${err.message}`, "error");
    }
  } else if (action === "toggle-provider") {
    const p = store.providers.find((x) => x.id === el.getAttribute("data-provider-id"));
    if (!p) return;
    await api.saveProvider("upsert", { ...p, enabled: !p.enabled });
    await refreshCatalog(true);
  } else if (action === "delete-provider") {
    const id = el.getAttribute("data-provider-id");
    await api.saveProvider("delete", { id });
    await refreshCatalog(true);
    store.showToast("已移除算力端口");
  } else if (action === "cmd-open-bot") {
    const bot = store.bots.find((b) => b.id === el.getAttribute("data-bot-id"));
    store.modal = null;
    if (bot) store.openBot(bot);
  } else if (action === "cmd-select-conv") {
    store.modal = null;
    store.selectConversation(el.getAttribute("data-id"));
  } else if (action === "cmd-run") {
    const cmd = el.getAttribute("data-cmd");
    store.modal = null;
    if (cmd === "new-chat") store.newConversation(null);
    else if (cmd === "create-bot") openBotEditor(null);
    else if (cmd === "open-models") { store.section = "models"; store.emit(); }
    else if (cmd === "open-settings") { store.section = "settings"; store.emit(); }
    else if (cmd === "toggle-monitor") { store.monitorOpen = !store.monitorOpen; store.emit(); }
  } else if (action === "bot-pick-shape") {
    if (store.modal?.type === "bot-editor") {
      const d = store.modal.payload.draft;
      const hex = (d.color || "#246A57").split("::shape_")[0];
      d.color = `${hex}::shape_${el.getAttribute("data-shape")}`;
      store.emit();
    }
  } else if (action === "bot-pick-color") {
    if (store.modal?.type === "bot-editor") {
      const d = store.modal.payload.draft;
      const shape = (d.color || "").split("::shape_")[1] || "0";
      d.color = `${el.getAttribute("data-hex")}::shape_${shape}`;
      store.emit();
    }
  } else if (action === "bot-reset-robot-avatar") {
    if (store.modal?.type === "bot-editor") {
      store.modal.payload.draft.color = "#246A57::shape_0";
      store.emit();
    }
  } else if (action === "bot-toggle-pinned") {
    if (store.modal?.type === "bot-editor") {
      store.modal.payload.draft.pinned = !store.modal.payload.draft.pinned;
      store.emit();
    }
  } else if (action === "export-all-data") {
    downloadJSON(`espa-web-backup-${Date.now()}.json`, {
      exportedAt: new Date().toISOString(),
      settings: store.settings,
      conversations: store.conversations,
    });
    store.showToast("已导出全部本机数据");
  } else if (action === "clear-all-chats") {
    if (confirm("确定清空全部本机聊天记录？此操作不可撤销。")) {
      store.clearAllChats();
    }
  }
});

// ==================== Input & Form Handling ====================

document.addEventListener("input", (e) => {
  const id = e.target.id;
  if (e.target.form?.id === "model-conversion-form" && e.target.name && store.modal?.form) {
    store.modal.form[e.target.name] = e.target.value;
  } else if (store.modal?.type === "bot-editor" && e.target.form?.id === "bot-editor-form" &&
      ["name", "description", "instructions", "defaultModelId"].includes(e.target.name)) {
    store.modal.payload.draft[e.target.name] = e.target.value;
  } else if (id === "browser-url-input" && store.modal?.type === "browser") {
    store.modal.payload.url = e.target.value;
  } else if (id === "composer-input") {
    if (store.activeConversation) {
      store.activeConversation.draft = e.target.value;
      autoResizeComposer();
      // Update privacy advisory without losing cursor
      store.persist();
      scheduleRender("composer-input");
    }
  } else if (id === "sidebar-search-input") {
    store.sidebarSearch = e.target.value;
    scheduleRender("sidebar-search-input");
  } else if (id === "thread-find-input") {
    store.findQuery = e.target.value;
    scheduleRender("thread-find-input");
  } else if (id === "command-search-input" && store.modal?.type === "commands") {
    store.modal.payload.query = e.target.value;
    scheduleRender("command-search-input");
  } else if (id === "memory-budget-slider") {
    const val = Number(e.target.value);
    store.updateSettings({ memoryBudgetPercent: val });
    void api.updateMemoryBudget(val);
  }
});

function prepareAttachments(conv, prepare) {
  const task = Promise.resolve(preparingAttachments.get(conv)).then(prepare);
  preparingAttachments.set(conv,task);
  task.finally(() => {
    if (preparingAttachments.get(conv) === task) preparingAttachments.delete(conv);
    store.emit();
  });
}

function attachFiles(files) {
  const conv = store.activeConversation;
  if (!conv || store.streaming) return;
  const managed = store.managed;
  const draft = store.pendingFiles;
  prepareAttachments(conv,async () => {
    if (files.length + draft.length > 6 || (managed &&
        [...files, ...draft].reduce((n,f)=>n+(f.size || 0),0) > 4*1024*1024)) {
      store.showToast("每次最多选择 6 个文件，文件合计最多 4 MiB", "error");
      return;
    }
    try {
      const batch = [];
      for (const file of files) {
        if (!managed) {
          const text = /\.(?:txt|md|json|csv|py|js|ts|log|ya?ml)$/i.test(file.name) ? await file.slice(0,32000).text() : "";
          batch.push({name:file.name,text});
          continue;
        }
        const url = await new Promise((resolve,reject) => {
          const reader = new FileReader();
          reader.onload = () => resolve(reader.result);
          reader.onerror = () => reject(reader.error);
          reader.readAsDataURL(file);
        });
        const contentBase64 = url.slice(url.indexOf(",")+1);
        const body = {name:file.name,contentBase64};
        let extracted;
        try { extracted = await api.requestHost("read-attachment",{method:"POST",body}); }
        catch { extracted = {text:"",notice:"正文读取失败，可移除附件并重试"}; }
        if (extracted.notice) store.showToast(file.name + "：" + extracted.notice);
        batch.push({...body,size:file.size,...extracted});
      }
      draft.push(...batch);
    } catch { store.showToast("附件读取失败，请重新选择", "error"); }
  });
}

function attachImages(files) {
  const conv = store.activeConversation;
  const managed = store.managed;
  if (!conv || store.streaming) return;
  if (managed && !store.effectiveModel?.vision) return store.showToast("请先加载支持图片的视觉模型", "error");
  const draft = store.pendingImages;
  prepareAttachments(conv,async () => {
    for (const file of files) {
      if (draft.length >= (managed ? 1 : 4)) {
        store.showToast(managed ? "每条消息最多附一张图片" : "每条消息最多附四张图片", "error");
        break;
      }
      try {
        const url = await prepareImage(file, managed);
        draft.push({ name: file.name || "截图", dataUrl: url });
      } catch {
        store.showToast("无法读取图片，请使用 PNG、JPEG 或 WebP", "error");
      }
    }
  });
}

document.addEventListener("paste", e => {
  if (e.target.id !== "composer-input") return;
  let files = Array.from(e.clipboardData?.items || [])
    .filter(item => item.kind === "file" && item.type.startsWith("image/"))
    .map(item => item.getAsFile()).filter(Boolean);
  if (!files.length) files = Array.from(e.clipboardData?.files || []).filter(file => file.type.startsWith("image/"));
  if (!files.length) return;
  e.preventDefault();
  attachImages(files);
});

document.addEventListener("change", async (e) => {
  if (e.target.id === "conversion-assetsPath" && store.modal?.form) {
    await checkConversionTokenizer(store.modal);
  } else if (e.target.id === "conversion-volume" && store.modal?.form) {
    const {form, inventory} = store.modal;
    form.volume = e.target.value;
    form.target = form.volume ? suggestConversionTarget(form.volume, form.source, inventory) : "";
    store.emit();
  } else if (store.modal?.type === "browser" && e.target.form?.id === "browser-nav-form" && e.target.name === "provider") {
    store.modal.payload.provider = e.target.value;
  } else if (e.target.id === "image-attach-input") {
    attachImages(Array.from(e.target.files || []));
    e.target.value = "";
  } else if (e.target.id === "file-attach-input") {
    attachFiles(Array.from(e.target.files || []));
    e.target.value = "";
  } else if (e.target.id === "bot-photo-input" && store.modal?.type === "bot-editor") {
    const file = e.target.files?.[0];
    if (!file) return;
    const img = new Image();
    img.src = URL.createObjectURL(file);
    img.onload = () => {
      const size = 192;
      const canvas = document.createElement("canvas");
      canvas.width = size;
      canvas.height = size;
      const ctx = canvas.getContext("2d");
      const min = Math.min(img.width, img.height);
      ctx.drawImage(img, (img.width - min) / 2, (img.height - min) / 2, min, min, 0, 0, size, size);
      store.modal.payload.draft.color = canvas.toDataURL("image/png");
      URL.revokeObjectURL(img.src);
      store.emit();
    };
  }
});

document.addEventListener("submit", async (e) => {
  e.preventDefault();
  const form = e.target;
  const fd = new FormData(form);

  if (form.id === "mail-account-form" && store.modal?.type === "mail-account" && store.managed) {
    const forget = e.submitter?.value === "forget";
    const {conversationId, compose} = store.modal;
    const password = fd.get("password");
    const task = compose ? String(fd.get("task") || "").trim() : "";
    if (compose && (!task || task.includes(password))) {
      store.showToast("请在邮件任务中填写要执行的操作，并将密码只填在密码栏。", "error");
      return;
    }
    if (form.dataset.saving) return;
    form.dataset.saving = "true";
    try {
      await api.requestHost("mail-account", {method:"POST", body:{conversationId,
        ...(forget ? {forget:true} : {email:fd.get("email").trim(), password, authorizationCode:fd.has("authorizationCode")})}});
      form.reset();
      if (store.activeConversation?.id !== conversationId || store.modal?.conversationId !== conversationId) return;
      store.modal = null;
      if (compose) {
        store.activeConversation.mailTools = true;
        store.activeConversation.draft = task;
        store.emit();
        await sendMessage(task);
      } else {
        store.showToast(forget ? "已清除本对话的邮箱账号" : "本对话的发件邮箱已设置");
      }
    } catch (error) { store.showToast(error.message, "error"); }
    finally { delete form.dataset.saving; }
  } else if (form.id === "model-conversion-form" && store.modal?.form) {
    await startConversion(store.modal);
  } else if (form.id === "add-provider-form") {
    const provider = {
      id: "prov-" + uid().slice(0, 8),
      name: String(fd.get("name") || "").trim(),
      kind: String(fd.get("kind") || "openai-compatible"),
      url: String(fd.get("url") || "").trim(),
      apiKey: String(fd.get("apiKey") || "").trim(),
      enabled: true,
    };
    try {
      await api.saveProvider("upsert", provider);
      await refreshCatalog(false);
      form.reset();
    } catch (err) {
      store.showToast(`保存算力端口失败：${err.message}`, "error");
    }
  } else if (form.id === "connection-settings-form") {
    if (store.settings.connectionMode === "host") {
      store.updateSettings({
        hostUrl: String(fd.get("hostUrl") || "").trim(),
        hostToken: String(fd.get("hostToken") || "").trim(),
      });
    } else {
      store.updateSettings({
        directBaseUrl: String(fd.get("directBaseUrl") || "").trim(),
        directApiKey: String(fd.get("directApiKey") || "").trim(),
      });
    }
    await refreshCatalog(false);
  } else if (form.id === "behavior-settings-form") {
    store.updateSettings({
      systemPrompt: String(fd.get("systemPrompt") || ""),
      temperature: Number(fd.get("temperature") || 0.7),
      maxTokens: Number(fd.get("maxTokens") || 2048),
    });
    store.showToast("已保存对话参数");
  } else if (form.id === "bot-editor-form" && store.modal?.type === "bot-editor") {
    const d = store.modal.payload.draft;
    const profile = {
      ...(store.managed ? { enabledTools: d.enabledTools || ["datetime", "calculator"] } : { id: d.id }),
      name: String(fd.get("name") || "").trim(),
      description: String(fd.get("description") || "").trim(),
      instructions: String(fd.get("instructions") || "").trim(),
      defaultModelId: String(fd.get("defaultModelId") || "").trim(),
      color: d.color,
      avatarSet: "organic",
      pinned: Boolean(d.pinned),
    };
    try {
      const res = await api.manageBot({
        action: d.isNew ? "create" : "update",
        workspaceId: store.workspaceId,
        botId: d.id, revision: d.revision,
        profile,
      });
      store.modal = null;
      await refreshCatalog(true);
      if (d.isNew && res?.bot) store.openBot(res.bot);
      store.showToast(d.isNew ? "已新建 Bot" : "已保存 Bot 修改");
    } catch (err) {
      store.showToast(`保存 Bot 失败：${err.message}`, "error");
    }
  } else if (form.id === "model-trial-form") {
    const modelId = String(fd.get("modelId") || "");
    const prompt = String(fd.get("prompt") || "");
    if (store.trial?.pending) return;
    store.trial = { pending: true };
    scheduleRender();
    try {
      const res = await api.runModelTrial(store.workspaceId, modelId, prompt);
      store.trial = { output: res.output, latencyMs: res.latencyMs };
    } catch (err) {
      store.trial = { error: err.message };
    }
    scheduleRender();
  } else if (form.id === "browser-nav-form" && store.modal?.type === "browser") {
    const input = String(fd.get("input") || "").trim();
    if (!input) return;
    const provider = fd.get("provider") || "auto";
    const modal = store.modal;
    if (modal.payload.loading) return;
    modal.payload = { provider, url: input, result: null, loading: true };
    store.emit();
    try {
      const isUrl = /^https?:\/\//i.test(input);
      if (isUrl && store.managed && !store.capabilities.nativeBrowser) throw new Error("本机未配置网页预览，请输入搜索关键词");
      const baidu = !isUrl && store.managed && store.capabilities.nativeBrowser && provider === "baidu";
      const address = baidu ? "https://www.baidu.com/s?" + new URLSearchParams({ wd: input }) : input;
      const res = await api.workbench(
        store.workspaceId,
        "native-browser",
        isUrl || baidu ? "browser.manual" : "browser.search",
        isUrl || baidu ? { action: "navigate", url: address } : { query: input }
      );
      modal.payload = { provider, url: input, result: res.result, loading: false };
    } catch (err) {
      const errors = { native_web_search_no_results: "没有找到匹配的公开来源", native_news_no_current_articles: "新闻源中没有可核实的当日报道", native_market_quotes_unavailable: "行情服务没有返回带时间的有效报价", native_web_search_rate_limited: "搜索服务暂时限流，请稍后再试",
        native_web_search_unavailable: "暂时无法连接搜索服务", native_browser_network_unavailable: "隔离浏览器无法连接此网站。使用代理的网络可能返回保留地址。", native_browser_tls_failed: "隔离浏览器无法验证网站的 HTTPS 连接。", native_browser_navigation_rejected: "请输入公共 HTTPS 网页地址" };
      modal.payload = { provider, url: input, result: errors[err.message] || `请求失败：${err.message}`, loading: false,
        openExternally: err.message === "native_browser_network_unavailable" && /^https:\/\//i.test(input) };
    }
    store.emit();
  }
});

// ==================== Keyboard Shortcuts (Mac & Windows/Linux) ====================

document.addEventListener("keydown", (e) => {
  const mod = e.metaKey || e.ctrlKey;

  if (e.target.id === "composer-input" && e.key === "Enter" && !e.shiftKey && !e.isComposing) {
    e.preventDefault();
    void sendMessage();
    return;
  }

  if (e.key === "Escape" && store.modal) {
    store.modal = null;
    store.emit();
    return;
  }

  if (mod && e.key.toLowerCase() === "k") {
    e.preventDefault();
    store.modal = { type: "commands", payload: { query: "" } };
    scheduleRender("command-search-input");
    return;
  }

  if (mod && e.shiftKey && e.key.toLowerCase() === "f") {
    e.preventDefault();
    store.updateSettings({ sidebarMinimized: false });
    store.sidebarActivityOpen = false;
    scheduleRender("sidebar-search-input");
    return;
  }

  if (mod && !e.shiftKey && e.key.toLowerCase() === "f" && store.section === "chat") {
    e.preventDefault();
    store.findOpen = true;
    scheduleRender("thread-find-input");
    return;
  }

  if (mod && e.key >= "1" && e.key <= "9") {
    const idx = Number(e.key) - 1;
    const visible = store.bots.filter((b) => !b.archived);
    if (visible[idx]) {
      e.preventDefault();
      store.openBot(visible[idx]);
    }
  }
});

// ==================== Bootstrap ====================

scheduleRender();
const initialCatalog = refreshCatalog(true);
void pollResources();
setInterval(() => void pollResources(), 2000);
