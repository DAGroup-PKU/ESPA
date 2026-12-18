// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Right-side Bot Workspace Panel (parity with NativeBotProfileView.swift)

import { renderBotAvatarHTML } from "../avatars.js";
import { escapeHTML } from "../privacy.js";
import { ICONS } from "./icons.js";
import { modelLabel } from "../model-label.js";

export function renderBotProfileHTML(store) {
  if (!store.botProfileTarget) return "";
  const { botId, tab = "history", files = null, routines = null } = store.botProfileTarget;
  const bot = store.bots.find((b) => b.id === botId);
  if (!bot) return "";

  const convs = store.conversations.filter((c) => c.botId === bot.id);
  const activeConv = store.activeConversation;
  const currentModel = store.effectiveModel;

  const tabs = [
    ["history", "聊天记录"],
    ["computer", "电脑"],
    ["routines", "例程"],
    ["advanced", "高级"],
  ];

  let bodyHTML = "";
  if (tab === "history") {
    bodyHTML = `
      ${!bot.archived ? `
        <button type="button" class="studio-btn primary" style="width:100%;" data-action="new-bot-chat" data-bot-id="${escapeHTML(bot.id)}">
          ${ICONS.pencil} 新建 Bot 聊天
        </button>
      ` : ""}
      <div class="sidebar-section-header" style="padding-left:0;"><span>本机聊天记录 (${convs.length})</span></div>
      ${convs.length === 0
        ? `<div style="font-size:12.5px;color:var(--text-tertiary);">还没有本机聊天记录</div>`
        : convs.map((c) => `
          <button type="button" class="sidebar-row ${c.id === store.activeConversationId ? "active" : ""}" data-action="select-conv" data-id="${escapeHTML(c.id)}">
            <div class="sidebar-row-text">
              <span class="sidebar-row-title">${escapeHTML(c.title || "新聊天")}</span>
              <span class="sidebar-row-sub">${new Date(c.updatedAt).toLocaleString("zh-CN")}</span>
            </div>
            ${c.id === store.activeConversationId ? ICONS.check : ""}
          </button>
        `).join("")}
      ${convs.length ? `
        <button type="button" class="studio-btn secondary sm" data-action="export-bot-history" data-bot-id="${escapeHTML(bot.id)}">
          导出此 Bot 聊天记录 (JSON)
        </button>
      ` : ""}
    `;
  } else if (tab === "computer") {
    bodyHTML = `
      <div class="studio-card" style="padding:10px 12px;">
        <div style="font-size:12px;color:var(--text-tertiary);margin-bottom:6px;">运行位置与默认模型</div>
        <div class="list-item-row" style="padding:6px 0;">
          <span style="font-size:12.5px;color:var(--text-secondary);">算力宿主</span>
          <strong style="font-size:12.5px;">${store.hostOnline ? escapeHTML(store.hostName) : "未连接"}</strong>
        </div>
        <div class="list-item-row" style="padding:6px 0;">
          <span style="font-size:12.5px;color:var(--text-secondary);">Bot 默认模型</span>
          <strong style="font-size:12.5px;">${escapeHTML(bot.defaultModelId || "跟随工作区默认")}</strong>
        </div>
        <div class="list-item-row" style="padding:6px 0;">
          <span style="font-size:12.5px;color:var(--text-secondary);">当前对话模型</span>
          <strong style="font-size:12.5px;">${escapeHTML(currentModel?.name || "未选择")}</strong>
        </div>
      </div>

      <div class="sidebar-section-header" style="padding-left:0;"><span>可用本地算力模型（仅影响当前对话）</span></div>
      ${store.models.length === 0
        ? `<div style="font-size:12.5px;color:var(--text-tertiary);">暂无可用模型，请先在「模型管理」配置或启动本地算力端口。</div>`
        : store.models.map((m) => `
          <button type="button" class="sidebar-row ${activeConv?.modelId === m.id ? "active" : ""}" data-action="pick-model" data-model-id="${escapeHTML(m.id)}">
            <div class="sidebar-row-text">
              <span class="sidebar-row-title">${escapeHTML(modelLabel(m).text)}</span>
              <span class="sidebar-row-sub">${escapeHTML(m.providerName || m.engine || "本地")} · ${escapeHTML(m.format || "OpenAI-Compatible")}</span>
            </div>
            ${activeConv?.modelId === m.id ? ICONS.check : ""}
          </button>
        `).join("")}

      <div class="sidebar-section-header" style="padding-left:0;">
        <span>工作区文件</span>
        <button type="button" class="icon-btn sm" data-action="refresh-bot-files" data-bot-id="${escapeHTML(bot.id)}" title="刷新文件">${ICONS.refresh}</button>
      </div>
      ${files === null
        ? `<button type="button" class="studio-btn secondary sm" data-action="refresh-bot-files" data-bot-id="${escapeHTML(bot.id)}">${ICONS.folder} 读取工作区文件</button>`
        : files.length === 0
          ? `<div style="font-size:12px;color:var(--text-tertiary);">工作区目录为空</div>`
          : files.map((f) => `
            <div class="list-item-row" style="padding:6px 0;font-size:12.5px;">
              <span>${f.kind === "dir" ? "📁" : "📄"} ${escapeHTML(f.path)}</span>
              <span style="color:var(--text-tertiary);">${f.kind === "dir" ? "目录" : store.formatBytes(f.size)}</span>
            </div>
          `).join("")}
    `;
  } else if (tab === "routines") {
    bodyHTML = `
      <div style="display:flex;justify-content:space-between;align-items:center;">
        <span style="font-size:12.5px;color:var(--text-secondary);">周期定时例程 (Cron)</span>
        <button type="button" class="studio-btn secondary sm" data-action="refresh-bot-routines" data-bot-id="${escapeHTML(bot.id)}">${ICONS.refresh} 刷新</button>
      </div>
      ${routines === null
        ? `<div style="font-size:12.5px;color:var(--text-tertiary);">点击刷新加载此 Bot 在宿主后端配置的定时例程。</div>`
        : routines.length === 0
          ? `<div style="font-size:12.5px;color:var(--text-tertiary);">此 Bot 暂无定时例程。</div>`
          : routines.map((r) => `
            <div class="studio-card" style="padding:10px 12px;">
              <div style="display:flex;justify-content:space-between;align-items:center;gap:6px;">
                <strong style="font-size:13px;">${escapeHTML(r.name || r.id)}</strong>
                <span class="chip ${r.enabled ? "filled" : ""}">${r.enabled ? "运行中" : "已暂停"}</span>
              </div>
              <div style="font-size:12px;color:var(--text-secondary);margin-top:4px;">Cron: <code>${escapeHTML(r.cron || "* * * * *")}</code></div>
              <div style="margin-top:8px;display:flex;gap:6px;">
                <button type="button" class="studio-btn secondary sm" data-action="test-routine" data-bot-id="${escapeHTML(bot.id)}" data-routine-id="${escapeHTML(r.id)}">${ICONS.play} 试运行</button>
              </div>
            </div>
          `).join("")}
    `;
  } else {
    bodyHTML = `
      <div class="studio-card" style="padding:12px;">
        <div style="font-size:12px;color:var(--text-tertiary);margin-bottom:6px;">Bot 指令</div>
        <div style="font-size:12.5px;white-space:pre-wrap;color:var(--text-primary);">${escapeHTML(bot.instructions || "（使用默认系统提示词）")}</div>
      </div>
      <div style="display:flex;flex-direction:column;gap:8px;">
        <button type="button" class="studio-btn secondary" data-action="edit-bot" data-bot-id="${escapeHTML(bot.id)}">编辑 Bot 资料、头像与默认模型</button>
        <button type="button" class="studio-btn secondary" data-action="duplicate-bot" data-bot-id="${escapeHTML(bot.id)}">复制此 Bot 配置</button>
        <button type="button" class="studio-btn danger" data-action="toggle-archive-bot" data-bot-id="${escapeHTML(bot.id)}">
          ${bot.archived ? "恢复已归档 Bot" : "归档此 Bot"}
        </button>
      </div>
    `;
  }

  return `
    <aside class="bot-profile-panel" aria-label="Bot 工作区">
      <div class="panel-header">
        <span class="panel-title">Bot 工作区</span>
        <button type="button" class="icon-btn sm" data-action="close-bot-profile" title="关闭 Bot 工作区">${ICONS.close}</button>
      </div>
      <div style="padding:14px 14px 10px;text-align:center;display:flex;flex-direction:column;align-items:center;gap:6px;border-bottom:1px solid var(--hairline);">
        <button type="button" data-action="edit-bot" data-bot-id="${escapeHTML(bot.id)}" title="点击编辑头像与资料">
          ${renderBotAvatarHTML({ id: bot.id, color: bot.color, avatarSet: bot.avatarSet, size: 64 })}
        </button>
        <div style="font-size:16px;font-weight:700;">${escapeHTML(bot.name)}</div>
        <div style="font-size:12px;color:var(--text-secondary);">${bot.archived ? "已归档" : store.hostOnline ? "本地算力在线" : "宿主机离线"}</div>
        <div class="segmented" style="width:100%;margin-top:6px;">
          ${tabs.map(([id, label]) => `
            <button type="button" class="${tab === id ? "active" : ""}" data-action="bot-profile-tab" data-tab="${id}">${label}</button>
          `).join("")}
        </div>
      </div>
      <div class="panel-scroll">${bodyHTML}</div>
    </aside>
  `;
}
