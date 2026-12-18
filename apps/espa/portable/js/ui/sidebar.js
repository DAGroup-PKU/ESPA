// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Left Sidebar & Collapsed 62px Avatar Rail (parity with RootView.swift & ConversationListView.swift)

import { renderBotAvatarHTML } from "../avatars.js";
import { escapeHTML, renderSensitiveHTML } from "../privacy.js";
import { updatePart } from "./update.js";
import { ICONS } from "./icons.js";

function recencyGroup(ts) {
  const now = new Date();
  const d = new Date(ts || Date.now());
  const startToday = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
  const startYesterday = startToday - 86400_000;
  const startWeek = startToday - 7 * 86400_000;
  if (ts >= startToday) return "今天";
  if (ts >= startYesterday) return "昨天";
  if (ts >= startWeek) return "近 7 天";
  return "更早";
}

function renderActivityPanel(store) {
  const recentTransfers = store.conversations
    .flatMap((c) => (c.transfers || []).map((t) => ({ conv: c, transfer: t })))
    .sort((a, b) => (b.transfer.startedAt || 0) - (a.transfer.startedAt || 0))
    .slice(0, 20);

  return `
    <div class="panel-header">
      <span class="panel-title">${ICONS.activity} 活动中心</span>
      <button type="button" class="icon-btn sm" data-action="close-activity" title="关闭活动中心">${ICONS.close}</button>
    </div>
    <div class="sidebar-scroll">
      ${recentTransfers.length === 0
        ? `<div style="padding:20px 10px;color:var(--text-tertiary);font-size:13px;text-align:center;">暂无运行中的任务或最近回复</div>`
        : recentTransfers.map(({ conv, transfer }) => `
          <button type="button" class="sidebar-row" data-action="select-conv" data-id="${escapeHTML(conv.id)}">
            <div class="sidebar-row-text">
              <span class="sidebar-row-title">${escapeHTML(conv.title || "新聊天")}</span>
              <span class="sidebar-row-sub">${escapeHTML(transfer.model || "本地模型")} · ${escapeHTML(transfer.statusText || transfer.state)}</span>
            </div>
          </button>
        `).join("")}
    </div>
  `;
}

function renderSearchResults(store, term) {
  const q = term.toLowerCase();
  const matchedBots = store.bots.filter(
    (b) => !b.archived && (b.name.toLowerCase().includes(q) || (b.description || "").toLowerCase().includes(q))
  );
  const matchedConvs = store.conversations.filter((c) => (c.title || "").toLowerCase().includes(q));
  const matchedMsgs = [];
  for (const conv of store.conversations) {
    for (const m of conv.messages || []) {
      if ((m.content || "").toLowerCase().includes(q)) {
        matchedMsgs.push({ conv, msg: m });
        if (matchedMsgs.length >= 20) break;
      }
    }
    if (matchedMsgs.length >= 20) break;
  }

  return `
    ${matchedBots.length ? `
      <div class="sidebar-section-header"><span>Robotics (${matchedBots.length})</span></div>
      ${matchedBots.map((bot) => `
        <button type="button" class="sidebar-row" data-action="open-bot" data-bot-id="${escapeHTML(bot.id)}">
          ${renderBotAvatarHTML({ id: bot.id, color: bot.color, avatarSet: bot.avatarSet, size: 26 })}
          <div class="sidebar-row-text">
            <span class="sidebar-row-title">${escapeHTML(bot.name)}</span>
            <span class="sidebar-row-sub">${escapeHTML(bot.description || "本地 Bot")}</span>
          </div>
        </button>
      `).join("")}
    ` : ""}
    ${matchedConvs.length ? `
      <div class="sidebar-section-header"><span>聊天标题 (${matchedConvs.length})</span></div>
      ${matchedConvs.map((c) => `
        <button type="button" class="sidebar-row" data-action="select-conv" data-id="${escapeHTML(c.id)}">
          <div class="sidebar-row-text">
            <span class="sidebar-row-title">${renderSensitiveHTML(c.title || "新聊天", { findQuery: term })}</span>
          </div>
        </button>
      `).join("")}
    ` : ""}
    ${matchedMsgs.length ? `
      <div class="sidebar-section-header"><span>本机消息 (${matchedMsgs.length})</span></div>
      ${matchedMsgs.map(({ conv, msg }) => `
        <button type="button" class="sidebar-row" data-action="jump-msg" data-conv-id="${escapeHTML(conv.id)}" data-msg-id="${escapeHTML(msg.id)}">
          <div class="sidebar-row-text">
            <span class="sidebar-row-title">${escapeHTML(conv.title || "新聊天")}</span>
            <span class="sidebar-row-sub">${renderSensitiveHTML((msg.content || "").slice(0, 72), { findQuery: term })}</span>
          </div>
        </button>
      `).join("")}
    ` : ""}
    ${!matchedBots.length && !matchedConvs.length && !matchedMsgs.length
      ? `<div style="padding:20px 10px;color:var(--text-tertiary);font-size:13px;text-align:center;">未找到与“${escapeHTML(term)}”相关的 Bot 或消息</div>`
      : ""}
  `;
}

export function renderSidebar(store, sidebarEl, railEl, backdropEl) {
  const minimized = Boolean(store.settings.sidebarMinimized);
  sidebarEl.hidden = minimized;
  railEl.hidden = !minimized;
  sidebarEl.setAttribute("data-drawer-open", store.mobileDrawerOpen ? "true" : "false");
  backdropEl.hidden = !store.mobileDrawerOpen;

  const activeBots = store.bots.filter((b) => !b.archived);
  const archivedBots = store.bots.filter((b) => b.archived);
  const pinnedBots = activeBots.filter((b) => b.pinned);
  const regularBots = activeBots.filter((b) => !b.pinned);
  const orderedBots = [...pinnedBots, ...regularBots];

  // Collapsed 62px Avatar Rail
  updatePart(railEl, `
    <button type="button" class="rail-btn" data-action="toggle-sidebar" title="展开 Bot 侧栏">${ICONS.sidebar}</button>
    <button type="button" class="rail-btn" data-action="new-chat" title="新聊天">${ICONS.pencil}</button>
    <button type="button" class="rail-btn" data-action="focus-search" title="搜索 Bot、聊天和消息 (⇧⌘F)">${ICONS.search}</button>
    <button type="button" class="rail-btn" data-action="open-activity" title="活动中心">${ICONS.activity}</button>
    <div class="rail-divider"></div>
    <div class="rail-bots">
      ${orderedBots.map((bot) => {
        const isCurrent = store.section === "chat" && store.activeConversation?.botId === bot.id;
        const working = store.streaming && store.conversations.find((c) => c.id === store.streaming.conversationId)?.botId === bot.id;
        return `<button type="button" class="rail-bot-btn ${isCurrent ? "active" : ""}" data-action="open-bot" data-bot-id="${escapeHTML(bot.id)}" title="${escapeHTML(bot.name)}">
          ${renderBotAvatarHTML({ id: bot.id, color: bot.color, avatarSet: bot.avatarSet, size: 32, working })}
        </button>`;
      }).join("")}
    </div>
    <div class="rail-divider"></div>
    <button type="button" class="rail-btn" data-action="open-models" title="模型管理">${ICONS.drive}</button>
    <button type="button" class="rail-btn" data-action="open-settings" title="设置">${ICONS.settings}</button>
  `, ".rail-bots");

  if (store.sidebarActivityOpen) {
    updatePart(sidebarEl, renderActivityPanel(store), ".sidebar-scroll");
    return;
  }

  const term = (store.sidebarSearch || "").trim();
  const visibleBots = store.settings.botsExpanded ? orderedBots : orderedBots.slice(0, 3);
  const hiddenCount = Math.max(0, orderedBots.length - visibleBots.length);

  // Group conversations: Pinned first, then recency buckets
  const pinnedConvs = store.conversations.filter((c) => c.pinned);
  const unpinnedConvs = store.conversations
    .filter((c) => !c.pinned)
    .sort((a, b) => (b.updatedAt || 0) - (a.updatedAt || 0));
  const convGroups = [];
  if (pinnedConvs.length) convGroups.push(["已置顶", pinnedConvs]);
  const buckets = new Map();
  for (const c of unpinnedConvs) {
    const label = recencyGroup(c.updatedAt);
    if (!buckets.has(label)) buckets.set(label, []);
    buckets.get(label).push(c);
  }
  for (const [label, items] of buckets.entries()) convGroups.push([label, items]);

  const botRow = (bot) => {
    const isCurrent = store.section === "chat" && store.activeConversation?.botId === bot.id;
    const working = store.streaming && store.conversations.find((c) => c.id === store.streaming.conversationId)?.botId === bot.id;
    return `
      <div class="sidebar-row ${isCurrent ? "active" : ""}" role="button" tabindex="0" data-action="open-bot" data-bot-id="${escapeHTML(bot.id)}">
        ${renderBotAvatarHTML({ id: bot.id, color: bot.color, avatarSet: bot.avatarSet, size: 28, working })}
        <div class="sidebar-row-text">
          <span class="sidebar-row-title">${escapeHTML(bot.name)}${bot.pinned ? " · 置顶" : ""}</span>
          <span class="sidebar-row-sub">${escapeHTML(bot.description || (store.hostOnline ? "本地算力在线" : "宿主离线"))}</span>
        </div>
        <span class="sidebar-row-hover-actions">
          <button type="button" class="icon-btn sm" data-action="open-bot-profile" data-bot-id="${escapeHTML(bot.id)}" title="打开 Bot 工作区">${ICONS.more}</button>
        </span>
      </div>
    `;
  };

  const convRow = (conv) => {
    const isCurrent = store.section === "chat" && store.activeConversationId === conv.id;
    const bot = conv.botId ? store.bots.find((b) => b.id === conv.botId) : null;
    return `
      <div class="sidebar-row ${isCurrent ? "active" : ""}" role="button" tabindex="0" data-action="select-conv" data-id="${escapeHTML(conv.id)}">
        ${bot ? renderBotAvatarHTML({ id: bot.id, color: bot.color, avatarSet: bot.avatarSet, size: 22 }) : ""}
        <div class="sidebar-row-text">
          <span class="sidebar-row-title">${renderSensitiveHTML(conv.title || "新聊天")}</span>
        </div>
        <span class="sidebar-row-hover-actions">
          <button type="button" class="icon-btn sm" data-action="pin-conv" data-id="${escapeHTML(conv.id)}" title="${conv.pinned ? "取消置顶" : "置顶"}">${ICONS.pin}</button>
          <button type="button" class="icon-btn sm" data-action="delete-conv" data-id="${escapeHTML(conv.id)}" title="删除对话">${ICONS.trash}</button>
        </span>
      </div>
    `;
  };

  const hostStatusClass = store.hostOnline ? "online" : "danger";
  const hostStatusLabel = store.hostOnline
    ? `${store.hostName} (${store.models.length} 模型)`
    : "算力后端未连接";

  updatePart(sidebarEl, `
    <div class="sidebar-top">
      <div class="brand-lockup" title="ESPA 跨平台本地算力工作台">
        <img class="brand-wordmark" src="./assets/espa-wordmark.svg" alt="ESPA" />
      </div>
      <div class="sidebar-top-actions">
        <button type="button" class="icon-btn sm" data-action="open-activity" title="活动中心">${ICONS.activity}</button>
        <button type="button" class="icon-btn sm" data-action="toggle-sidebar" title="折叠为头像栏">${ICONS.sidebar}</button>
      </div>
    </div>

    <div class="sidebar-search-row">
      <div class="search-box">
        ${ICONS.search}
        <input id="sidebar-search-input" type="search" placeholder="搜索 Bot、聊天和消息…" value="${escapeHTML(store.sidebarSearch)}" autocomplete="off" />
      </div>
    </div>

    <div class="sidebar-scroll">
      ${term ? renderSearchResults(store, term) : `
        <button type="button" class="sidebar-new-chat" data-action="new-chat">
          ${ICONS.pencil}
          <span>新聊天</span>
        </button>

        <div class="sidebar-section-header">
          <span>Robotics</span>
          <span class="sidebar-section-actions">
            ${store.capabilities.botManagement !== false ? `<button type="button" class="icon-btn sm" data-action="create-bot" title="新建 Bot">${ICONS.plus}</button>` : ""}
          </span>
        </div>

        ${orderedBots.length === 0
          ? `<div style="padding:6px 10px 10px;font-size:12px;color:var(--text-tertiary);">暂无 Bot，点击右上角 ＋ 新建，或直接开始普通聊天。</div>`
          : `
            ${visibleBots.map(botRow).join("")}
            ${hiddenCount > 0
              ? `<button type="button" class="sidebar-expand-btn" data-action="toggle-bots-expanded">展开全部 Bot（还有 ${hiddenCount} 个）</button>`
              : orderedBots.length > 3
                ? `<button type="button" class="sidebar-expand-btn" data-action="toggle-bots-expanded">收起 Robotics</button>`
                : ""}
          `}

        ${archivedBots.length ? `
          <details style="margin-top:6px;">
            <summary class="sidebar-expand-btn" style="cursor:pointer;">已归档 Bot (${archivedBots.length})</summary>
            ${archivedBots.map(botRow).join("")}
          </details>
        ` : ""}

        ${convGroups.map(([label, items]) => `
          <div class="sidebar-section-header"><span>${escapeHTML(label)}</span></div>
          ${items.map(convRow).join("")}
        `).join("")}
      `}
    </div>

    <div class="sidebar-footer">
      <div style="display:flex;gap:4px;">
        <button type="button" class="icon-btn ${store.section === "models" ? "active" : ""}" data-action="open-models" title="模型与算力端口管理">${ICONS.drive}</button>
        <button type="button" class="icon-btn ${store.section === "settings" ? "active" : ""}" data-action="open-settings" title="设置">${ICONS.settings}</button>
      </div>
      <button type="button" class="host-pill" data-action="open-models" title="${escapeHTML(hostStatusLabel)}">
        <span class="status-dot ${hostStatusClass}"></span>
        <span>${escapeHTML(hostStatusLabel)}</span>
      </button>
    </div>
  `, ".sidebar-scroll");
}
