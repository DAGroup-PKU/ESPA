// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Main Chat Surface (header, find bar, message thread, composer) — parity with ChatDetailView.swift & Composer.swift

import { renderSources } from "./sources.js";
import { renderBotAvatarHTML } from "../avatars.js";
import { renderMarkdown, splitThinking } from "../markdown.js";
import { escapeHTML, inspectPrivacy, renderSensitiveHTML } from "../privacy.js";
import { renderBotProfileHTML } from "./bot-profile.js";
import { ICONS } from "./icons.js";
import { updatePart } from "./update.js";
import { updateMonitor, renderTransferSummaryBrief } from "./monitor.js";
import { modelLabel } from "../model-label.js";
import { retryToolRequest } from "../state.js";

const STARTERS = [
  { title: "总结工作要点", desc: "梳理本周项目进展、阻塞项与下一步计划", prompt: "请帮我梳理一份结构清晰的周报模板，包含本周完成、核心风险与下周计划。" },
  { title: "本地代码审查", desc: "让本地大模型分析代码性能与边界问题", prompt: "请用清晰的分点说明，设计一个跨平台本地大模型代理网关时需要注意哪些流式取消和并发安全边界？" },
  { title: "敏感隐私标红测试", desc: "体验本地敏感信息检测与监测面板遮盖", prompt: "测试隐私识别：我的手机号是 13800138000，邮箱是 test@example.com，API Key: sk-demo1234567890abcdef。" },
  { title: "调用内置工具", desc: "查询当前主机时间或计算复杂数学表达式", prompt: "请告诉我现在的准确时间，并帮我计算 (2048 * 35) / 1024 等于多少。" },
];

function renderMessageRow(msg, bot, store) {
  const isUser = msg.role === "user";
  const isStreaming = store.streaming?.messageId === msg.id;
  const parsed = isUser ? { thinking: "", answer: msg.content || "" } : splitThinking(msg.content || "");
  const thinking = [...new Set([msg.thinking, parsed.thinking].filter(Boolean))].join("\n\n");
  const answer = parsed.answer;

  const avatar = isUser
    ? `<span class="bot-avatar-wrap" style="width:28px;height:28px;border-radius:50%;background:var(--accent-soft);color:var(--accent);font-weight:700;font-size:12px;">我</span>`
    : renderBotAvatarHTML({
        id: bot?.id || "espa-local",
        color: bot?.color || "#246A57::shape_0",
        avatarSet: bot?.avatarSet || "organic",
        size: 28,
        working: isStreaming,
      });

  const bodyHTML = isUser
    ? renderMarkdown(answer, { findQuery: store.findQuery })
    : `
      ${thinking ? `
        <details class="thinking-box message-detail" data-detail="thinking" data-streaming="${isStreaming}" ${isStreaming ? "open" : ""}>
          <summary>思考过程 ${isStreaming && !answer ? "（思考中…）" : ""}</summary>
          <div class="thinking-content">${renderSensitiveHTML(thinking, { findQuery: store.findQuery })}</div>
        </details>
      ` : ""}
      ${msg.activity?.length ? `<details class="thinking-box message-detail" data-detail="activity" data-streaming="${isStreaming}" ${isStreaming ? "open" : ""}>
        <summary>执行过程 · ${escapeHTML(msg.activity.at(-1).label)}</summary>
        <ol>${msg.activity.map(s => `<li>${escapeHTML(s.label)} · ${escapeHTML(({running:"进行中",done:"完成",failed:"失败",skipped:"跳过"})[s.status] || s.status)}${s.detail ? "<br>"+escapeHTML(s.detail) : ""}</li>`).join("")}</ol>
      </details>` : ""}
      ${msg.toolSteps?.length ? `
        <div class="tool-steps-inline">
          ${msg.toolSteps.map((s) => `
            <span class="tool-step-pill">${ICONS.cpu} <strong>${escapeHTML(s.name)}</strong> · ${escapeHTML(s.status)}</span>
          `).join("")}
        </div>
      ` : ""}
      ${answer
        ? renderMarkdown(answer, { findQuery: store.findQuery })
        : (isStreaming ? `<span style="color:var(--text-tertiary);">正在生成回复…</span>` : "")}
    `;

  const attachmentsHTML = `
    ${msg.images?.length ? `
      <div class="attachment-chips" style="margin-bottom:6px;">
        ${msg.images.map((src) => `<img src="${src}" alt="附件图片" style="max-width:180px;max-height:140px;border-radius:10px;border:1px solid var(--hairline);" />`).join("")}
      </div>
    ` : ""}
    ${msg.files?.length ? `
      <div class="attachment-chips" style="margin-bottom:6px;">
        ${msg.files.map((f) => `<span class="chip">📄 ${escapeHTML(f.name)}</span>`).join("")}
      </div>
    ` : ""}
  `;

  return `
    <div class="message-row ${isUser ? "user" : "assistant"}" data-msg-id="${escapeHTML(msg.id)}">
      ${avatar}
      <div class="message-body-wrap">
        <div class="message-bubble">
          ${attachmentsHTML}
          ${bodyHTML}
          ${msg.sources?.length ? renderSources(msg.sources, {foldable:true}) : ""}
        </div>
        <div class="message-meta">
          <span>${new Date(msg.createdAt || Date.now()).toLocaleTimeString("zh-CN", { hour: "2-digit", minute: "2-digit" })}</span>
          ${!isUser && msg.modelName ? `<span>· ${escapeHTML(modelLabel({name:msg.modelName,quantFormat:msg.quantFormat}).text)}</span>` : ""}
          ${!isUser && msg.device ? `<span>· ${escapeHTML(msg.device)}</span>` : ""}
          <span class="message-actions">
            <button type="button" class="icon-btn sm" data-action="copy-msg" data-msg-id="${escapeHTML(msg.id)}" title="复制">${ICONS.copy}</button>
            <button type="button" class="icon-btn sm" data-action="quote-msg" data-msg-id="${escapeHTML(msg.id)}" title="引用回复">${ICONS.reply}</button>
            ${!isUser ? `<button type="button" class="icon-btn sm" data-action="inspect-transfer" data-msg-id="${escapeHTML(msg.id)}" title="查看本条传输回执">${ICONS.activity}</button>` : ""}
          </span>
        </div>
      </div>
    </div>
  `;
}

const renderedHTML = new WeakMap();

function updateMessages(inner, messages, bot, store, atBottom) {
  if (!inner.firstElementChild?.hasAttribute("data-msg-id")) inner.replaceChildren();
  let row = inner.firstElementChild;
  for (const msg of messages) {
    const html = renderMessageRow(msg, bot, store);
    if (!row) {
      inner.insertAdjacentHTML("beforeend", html.trim());
      renderedHTML.set(inner.lastElementChild, html);
      continue;
    }
    const next = row.nextElementSibling;
    if (renderedHTML.get(row) !== html) {
      const sameMessage = row.dataset.msgId === msg.id;

      const horizontal = ".md-table-scroll, .md-code-block pre";
      const left = sameMessage ? Array.from(row.querySelectorAll(horizontal), el => el.scrollLeft) : [];
      row.insertAdjacentHTML("beforebegin", html.trim());
      const replacement = row.previousElementSibling;
      if (sameMessage) {
        for (const box of replacement.querySelectorAll("details[data-detail]")) {
          const prior = row.querySelector(`details[data-detail="${box.dataset.detail}"]`);
          // A completed or interrupted stream starts collapsed, even when the reader scrolled away.
          if (prior && prior.dataset.streaming === box.dataset.streaming) box.open = prior.open;
        }
      }
      if (left.some(Boolean)) {
        replacement.querySelectorAll(horizontal).forEach((el, i) => { if (left[i]) el.scrollLeft = left[i]; });
      }
      renderedHTML.set(replacement, html);
      row.remove();
    }
    row = next;
  }
  while (row) {
    const next = row.nextElementSibling;
    row.remove();
    row = next;
  }
}

export function renderChatSurface(store, root) {
  const conv = store.activeConversation;
  const approveLabel = escapeHTML(store.streaming?.review?.confirmLabel || (store.streaming?.review?.canRememberRead ? "允许读取本页" : "") || ({ "chat-meeting": "确认本次预约", "chat-calendar": "确认添加日程" }[store.streaming?.review?.kind]) || "允许本次搜索");
  const bot = store.activeBot;
  const model = store.effectiveModel;
  const isStreaming = Boolean(store.streaming && store.streaming.conversationId === conv?.id);
  const tools = store.chatTools;

  const draftPrivacy = inspectPrivacy(
    [conv?.draft || "", store.replyQuote?.excerpt || "", ...store.pendingFiles.map((f) => `${f.name}\n${f.text || ""}`)],
    { uninspectedImages: store.pendingImages.length > 0 }
  );

  const title = bot ? bot.name : (conv?.title || "新聊天");
  const subtitle = model
    ? modelLabel(model).text
    : (store.hostOnline ? "尚未发现可用模型" : "请先启动或配置本地算力后端");

  const messages = conv?.messages || [];

  let thread = root.querySelector("#chat-thread");
  if (!thread || thread.dataset.conversation !== conv?.id) {
    root.innerHTML = `<div class="chat-workspace-split"><section class="chat-column">
      <div class="chat-part" data-part="heading"></div>
      <div class="chat-thread" id="chat-thread"><div class="thread-inner"></div></div>
      <div class="composer-shell"><div class="composer-inner">
        <div class="chat-part" data-part="composer-controls"></div>
        <div class="composer-input-row"><div class="chat-part" data-part="attachments"></div>
          <textarea id="composer-input" class="composer-textarea" rows="1" placeholder="输入消息…（Enter 发送，Shift+Enter 换行，⌘K / Ctrl+K 快捷操作）"></textarea>
          <div class="chat-part" data-part="submit"></div></div>
      </div></div></section>
      <div class="chat-part" data-part="profile"></div>
      <aside class="monitor-panel" aria-label="传输监测"></aside></div>`;
    thread = root.querySelector("#chat-thread");
    thread.dataset.conversation = conv?.id || "";
  }
  const previousTop = thread.scrollTop;
  const atBottom = thread.scrollHeight - thread.clientHeight - previousTop <= 2;
  const follow = atBottom && (isStreaming || thread.dataset.streaming === "true");
  thread.dataset.streaming = String(isStreaming);
  updatePart(root.querySelector('[data-part="heading"]'), `
        <header class="chat-header">
          <div class="chat-heading">
            <button type="button" class="icon-btn sm" data-action="toggle-mobile-drawer" title="打开侧栏">${ICONS.sidebar}</button>
            <button type="button" class="chat-heading-btn" data-action="${bot ? "toggle-bot-profile" : "open-model-switcher"}" ${bot ? `data-bot-id="${escapeHTML(bot.id)}"` : ""}>
              ${bot ? renderBotAvatarHTML({ id: bot.id, color: bot.color, avatarSet: bot.avatarSet, size: 28, working: isStreaming }) : ""}
              <div style="text-align:left;min-width:0;">
                <div class="chat-heading-title">${escapeHTML(title)}</div>
                <div class="chat-heading-sub">${escapeHTML(subtitle)}</div>
              </div>
            </button>
          </div>

          <div class="chat-header-actions">
            <button type="button" class="icon-btn sm" data-action="nav-back" ${store.navIndex <= 0 ? "disabled" : ""} title="后退">${ICONS.chevronLeft}</button>
            <button type="button" class="icon-btn sm" data-action="nav-forward" ${store.navIndex >= store.navHistory.length - 1 ? "disabled" : ""} title="前进">${ICONS.chevronRight}</button>
            <button type="button" class="icon-btn sm ${store.findOpen ? "active" : ""}" data-action="toggle-find" title="在此聊天中查找 (⌘F / Ctrl+F)">${ICONS.search}</button>
            <button ${(store.managed || store.settings.connectionMode === "direct") && !store.capabilities.nativeWebSearch && !store.capabilities.nativeBrowser ? "hidden" : ""} type="button" class="icon-btn sm" data-action="open-browser-modal" title="网页检索">${ICONS.globe}</button>
            <button type="button" class="icon-btn sm" data-action="open-commands" title="快捷操作 (⌘K / Ctrl+K)">${ICONS.command}</button>
            <button type="button" class="transfer-summary-pill" data-action="toggle-monitor" title="展开/收起传输监测">
              ${ICONS.activity}
              <span>${escapeHTML(renderTransferSummaryBrief(store))}</span>
            </button>
          </div>
        </header>

        ${store.findOpen ? `
          <div class="thread-find-bar">
            ${ICONS.search}
            <input id="thread-find-input" type="search" placeholder="在此聊天中查找文字…" value="${escapeHTML(store.findQuery)}" />
            <button type="button" class="icon-btn sm" data-action="toggle-find" title="关闭查找">${ICONS.close}</button>
          </div>
        ` : ""}

  `);
  const inner = thread.firstElementChild;
  if (!messages.length) {
    if (!inner.firstElementChild?.classList.contains("empty-chat-hero")) {
      const empty = document.createElement("div");
      empty.className = "empty-chat-hero";
      inner.replaceChildren(empty);
    }
    updatePart(inner.firstElementChild, `
                ${bot
                  ? renderBotAvatarHTML({ id: bot.id, color: bot.color, avatarSet: bot.avatarSet, size: 64 })
                  : `<img src="./assets/espa-wordmark.svg" alt="ESPA" style="height:44px;border-radius:10px;border:1px solid var(--hairline);background:#fff;padding:4px 12px;" />`}
                <h1>${bot ? escapeHTML(bot.name) : "ESPA 本地算力工作台"}</h1>
                <p>${bot
                  ? escapeHTML(bot.description || "该 Bot 已绑定当前工作区，可在右侧 Bot 工作区切换本地模型与工具。")
                  : "所有对话与敏感词检测均在本机完成。直接调度你配置的本地 LUMI / Ollama / vLLM / llama.cpp 算力端口。"}</p>
                <div class="starter-grid">
                  ${STARTERS.map((s) => `
                    <button type="button" class="starter-card" data-action="use-starter" data-prompt="${escapeHTML(s.prompt)}">
                      <strong>${escapeHTML(s.title)}</strong>
                      <span>${escapeHTML(s.desc)}</span>
                    </button>
                  `).join("")}
                </div>
    `);
  } else {
    updateMessages(inner, messages, bot, store, atBottom);
  }
  updatePart(root.querySelector('[data-part="composer-controls"]'), `
            <div class="composer-top-bar">
              <button type="button" class="model-selector-btn" data-action="open-model-switcher" ${isStreaming ? "disabled" : ""}>
                <span class="status-dot ${model ? "online" : "amber"}"></span>
                <span title="${escapeHTML(modelLabel(model).detail)}">${escapeHTML(model ? modelLabel(model).text : "选择或配置本地模型")}</span>
                ${ICONS.chevronDown}
              </button>
              <div style="display:flex;flex-wrap:wrap;align-items:center;gap:6px;">
                ${[
                  ["chatPlanning","planFirst","先规划","toggle-windows-tools"],
                  ["nativeWebSearch","webSearch","联网搜索","toggle-web-search"],
                  ["nativeTencentMeeting","meetingTools","腾讯会议","toggle-meeting-tools"],
                  ["nativeLocalCalendar","calendarTools","本地日程","toggle-calendar-tools"],
                  ["nativeWindowsCloud","cloudCalendarTools","云日历","toggle-windows-tools"],
                  ["nativeMail","mailTools","邮件","toggle-windows-tools"],
                  ["nativeWindowsDesktop","desktopTools",store.capabilities.platform === "linux" ? "Linux 桌面" : "Windows 桌面","toggle-windows-tools"],
                ].filter(([cap])=>store.managed && store.capabilities[cap]).map(([,key,label,action])=>
                  `<button type="button" class="chip tool-toggle" data-action="${action}" data-group="${key}" aria-pressed="${tools[key]}"
                    ${isStreaming || !model || (key !== "planFirst" && !model.tools) ? "disabled" : ""}><span class="toggle-mark" aria-hidden="true">${tools[key] ? ICONS.check : ""}</span>${label}</button>`).join("")}
                ${store.managed && store.capabilities.nativeMail && conv?.mailTools ? `<button type="button" class="chip" data-action="mail-account" ${isStreaming ? "disabled" : ""}>邮箱账号</button>` : ""}
                ${store.managed && store.capabilities.nativeTencentMeeting && conv?.meetingTools ? `<button type="button" class="chip" data-action="authorize-meeting" ${isStreaming ? "disabled" : ""}>授权腾讯会议</button>` : ""}
                ${store.managed && store.capabilities.nativeWindowsCloud && conv?.cloudCalendarTools ? `<button type="button" class="chip" data-action="authorize-outlook" ${isStreaming ? "disabled" : ""}>登录 Outlook</button>` : ""}
                ${store.managed && store.capabilities.nativeWindowsCloud && conv?.cloudCalendarTools ? `<button type="button" class="chip" data-action="outlook-status">检查授权</button>` : ""}
                ${bot ? `<button type="button" class="chip filled" data-action="toggle-bot-profile" data-bot-id="${escapeHTML(bot.id)}">Bot 工作区</button>` : ""}
                <button type="button" class="chip" data-action="open-models">算力端口 (${store.providers.length || (store.hostOnline ? 1 : 0)})</button>
                ${!isStreaming && !conv?.draft && !store.replyQuote && !store.pendingImages.length && !store.pendingFiles.length &&
                  store.managed && retryToolRequest(messages, tools) ? '<button type="button" class="chip" data-action="retry-with-tools">重试上一条请求</button>' : ""}
              </div>
            </div>

            ${isStreaming && store.streaming.review ? `<div class="studio-card" role="group" aria-label="${approveLabel}">
              <div style="white-space:pre-wrap">${escapeHTML(store.streaming.review.detail)}</div>
              ${store.streaming.review.kind === "chat-desktop" && /^data:image\/jpeg;base64,[A-Za-z0-9+/]+=*$/.test(store.streaming.review.image || "") ? `<img src="${escapeHTML(store.streaming.review.image)}" alt="待发送的微信图片" style="max-width:160px;max-height:120px;object-fit:contain">` : ""}
              <button class="studio-btn primary sm" data-action="search-decision" data-allow="yes" ${store.streaming.review.sending ? "disabled" : ""}>${approveLabel}</button>
              ${store.streaming.review.canRememberRead ? `<button class="studio-btn secondary sm" data-action="search-decision" data-allow="always-read" ${store.streaming.review.sending ? "disabled" : ""}>始终允许读取网页内容</button>` : ""}
              ${store.streaming.review.canRememberSearch ? `<button class="studio-btn secondary sm" data-action="search-decision" data-allow="always" ${store.streaming.review.sending ? "disabled" : ""}>始终允许联网搜索</button>` : ""}
              <button class="studio-btn secondary sm" data-action="search-decision" data-allow="no" ${store.streaming.review.sending ? "disabled" : ""}>拒绝</button></div>` : ""}
            ${store.replyQuote ? `
              <div class="reply-quote-bar">
                <span>引用：${escapeHTML(store.replyQuote.excerpt)}</span>
                <button type="button" class="icon-btn sm" data-action="clear-quote">${ICONS.close}</button>
              </div>
            ` : ""}

            ${(store.pendingImages.length || store.pendingFiles.length) ? `
              <div class="attachment-chips">
                ${store.pendingImages.map((img, i) => `
                  <span class="attachment-chip">
                    <img src="${img.dataUrl}" alt="" />
                    <span>${escapeHTML(img.name)}</span>
                    <button type="button" class="icon-btn sm" data-action="remove-image" data-idx="${i}">${ICONS.close}</button>
                  </span>
                `).join("")}
                ${store.pendingFiles.map((f, i) => `
                  <span class="attachment-chip">
                    <span>📄 ${escapeHTML(f.name)}${f.notice ? " · "+escapeHTML(f.notice) : ""}</span>
                    <button type="button" class="icon-btn sm" data-action="remove-file" data-idx="${i}">${ICONS.close}</button>
                  </span>
                `).join("")}
              </div>
            ` : ""}

            ${(draftPrivacy.categoryTitles.length || draftPrivacy.containsUninspectedImages) ? `
              <div class="privacy-advisory-banner">
                ${ICONS.shield}
                <span>${draftPrivacy.categoryTitles.length
                  ? `敏感信息提醒 · ${escapeHTML(draftPrivacy.categoryTitles.join("、"))}`
                  : "图片附件内容未做文本隐私检查"}</span>
              </div>
            ` : ""}

  `);
  updatePart(root.querySelector('[data-part="attachments"]'), `
              <label class="icon-btn" title="${store.managed ? "读取 PDF、Word、Excel、PowerPoint 或文本（合计最多 4 MiB）" : "添加文本文件"}" style="cursor:pointer;">
                ${ICONS.paperclip}
                <input id="file-attach-input" type="file" ${store.managed ? "" : 'accept=".txt,.md,.json,.csv,.py,.js,.ts,.log,.yaml,.yml"'} multiple hidden />
              </label>
              <label ${store.managed && !model?.vision ? "hidden" : ""} class="icon-btn" title="添加图片，也可以在输入框粘贴截图" style="cursor:pointer;">
                ${ICONS.image}
                <input id="image-attach-input" type="file" accept="image/png,image/jpeg,image/webp" ${store.managed ? "" : "multiple"} hidden />
              </label>
  `);
  updatePart(root.querySelector('[data-part="submit"]'), `

              ${isStreaming
                ? `<button type="button" class="send-btn stop" data-action="stop-stream" title="停止生成">${ICONS.stop}</button>`
                : `<button type="button" class="send-btn" data-action="send-message" title="发送">${ICONS.send}</button>`}
  `);
  const input = root.querySelector("#composer-input");
  if (input.value !== (conv?.draft || "")) input.value = conv?.draft || "";
  updatePart(root.querySelector('[data-part="profile"]'), renderBotProfileHTML(store), ".panel-scroll");
  updateMonitor(store, root.querySelector(".monitor-panel"));
  // Apply after focus and composer sizing, which can also change the thread viewport.
  return () => {
    const top = follow ? thread.scrollHeight - thread.clientHeight : previousTop;
    if (thread.scrollTop !== top) thread.scrollTop = top;
  };
}
