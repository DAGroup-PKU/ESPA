// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Right-hand Transfer & Resource Monitor (1:1 parity with ChatTransferSummary.swift)

import { escapeHTML, inspectPrivacy, renderSensitiveHTML } from "../privacy.js";
import { updatePart } from "./update.js";
import { ICONS } from "./icons.js";
import { modelLabel } from "../model-label.js";

export function localEndpoint(address) {
  try {
    const { hostname } = new URL(address);
    return hostname === "localhost" || hostname === "[::1]" || /^127(?:\.\d{1,3}){3}$/.test(hostname);
  }
  catch { return false; }
}

export function toolFlow(step) {
  if (["未获授权", "已取消"].includes(step.status)) return "本地";
  if (step.status === "failed" && !step.started) return "未完成";
  const reads = ["browser_search", "browser_search_baidu", "browser_navigate", "market_index_quotes", "outlook_inbox", "outlook_read", "tencent_meeting_get", "tencent_meeting_list", "cloud_calendar_list"];
  const writes = ["mail_send", "wechat_send_message", "wechat_send_image", "outlook_send", "tencent_meeting_schedule", "tencent_meeting_cancel", "tencent_meeting_update", "tencent_meeting_invite", "tencent_meeting_email_invite", "cloud_calendar_create", "cloud_calendar_update", "cloud_calendar_delete"];
  const direction = reads.includes(step.name) ? "下载" : writes.includes(step.name) ? "上传" : null;
  if (!direction) return "本地";
  return step.status === "done" ? direction : "尝试" + direction;
}

function localTransfer(transfer) {
  if (typeof transfer.local === "boolean") return transfer.local;
  if (/^https?:\/\//i.test(transfer.location || "")) return localEndpoint(transfer.location);
  return /^(windows|linux|mac|macos|本地端口|LUMI)$/i.test(transfer.location || "") ? true : undefined;
}

function formatClock(ts) {
  if (!ts) return "--:--:--";
  return new Date(ts).toLocaleTimeString("zh-CN", { hour12: false });
}

function toolTrafficLabel(t, store) {
  const labels = [];
  if (t.toolUploaded > 0) labels.push("↑ 上传 " + store.formatBytes(t.toolUploaded));
  if (t.toolDownloaded > 0) labels.push("↓ 下载 " + store.formatBytes(t.toolDownloaded));
  return labels.join(" · ");
}

function renderMeters(resources, store) {
  const state = resources?.state || "unavailable";
  const metrics = Array.isArray(resources?.metrics) ? resources.metrics : [];
  const cpu = metrics.find((m) => m.key === "cpu");
  const gpu = metrics.find((m) => m.key === "gpu");
  const mem = metrics.find((m) => m.key === "memory");
  const memTotal = metrics.find((m) => m.key === "memoryTotal");
  const disk = metrics.find((m) => m.key === "diskUsedPercent");

  const memPct = mem && memTotal && memTotal.value > 0 ? Math.min(100, (mem.value / memTotal.value) * 100) : null;
  const barClass = (pct) => (pct >= 88 ? "danger" : pct >= 72 ? "warn" : "");

  const statusLabel = state === "live" ? "实时" : state === "stale" ? "已缓存" : store.hostOnline ? "未提供指标" : "离线";

  const meterRow = (label, pct, text) => `
    <div class="meter-row">
      <span>${label}</span>
      <div class="meter-track"><div class="meter-fill ${barClass(pct || 0)}" style="width:${Math.max(0, Math.min(100, pct || 0)).toFixed(1)}%"></div></div>
      <span class="meter-val">${escapeHTML(text)}</span>
    </div>
  `;

  return `
      <div class="resource-head">
        <span>宿主设备 · ${escapeHTML(resources?.hostPlatform || store.hostPlatform || "本地")}</span>
        <span style="font-weight:500;color:var(--text-tertiary);">${escapeHTML(statusLabel)}${resources?.thermal ? " · " + escapeHTML(resources.thermal) : ""}</span>
      </div>
      ${metrics.length === 0
        ? `<div style="font-size:12px;color:var(--text-tertiary);">当前连接模式未上报硬件指标，可在设置或后端实现 <code>/__dapa/native/v1/resources</code>。</div>`
        : `
          ${cpu ? meterRow("CPU", cpu.value, `${cpu.value.toFixed(1)}%`) : ""}
          ${gpu ? meterRow("GPU", gpu.value, `${gpu.value.toFixed(1)}%`) : ""}
          ${mem && memTotal ? meterRow("内存", memPct, `${mem.value.toFixed(1)}/${memTotal.value.toFixed(0)} GB`) : ""}
          ${disk ? meterRow("磁盘", disk.value, `${disk.value.toFixed(0)}%`) : ""}
        `}
  `;
}

export function updateResourceMeters(store, card) {
  if (card) updatePart(card, renderMeters(store.resources, store));
}

export function updateMonitor(store, panel) {
  const conv = store.activeConversation;
  const hideSensitive = Boolean(store.settings.hideSensitive);
  const allTransfers = conv?.transfers || [];
  const focused = store.monitorFocusMessageId
    ? allTransfers.filter((t) => t.messageId === store.monitorFocusMessageId)
    : allTransfers;

  const latest = focused[0] || allTransfers[0] || null;
  const model = store.effectiveModel;

  const serverTitle = store.settings.connectionMode === "direct" ? "直连算力端口" : (store.hostName || "本地宿主");
  const serverDetail = store.hostOnline ? `已连接 · ${store.hostPlatform}` : "离线 / 未连接";
  const aiTitle = modelLabel(latest?.model ? {name:latest.model,quantFormat:latest.quantFormat} : model).text || "未选择模型";
  const aiDetail = latest?.route || (model?.providerName || "等待执行回执");

  const anySensitive = focused.some((t) => {
    const p = inspectPrivacy([t.requestPreview, t.responsePreview]);
    return p.categoryTitles.length > 0 || (t.privacy?.categoryTitles?.length > 0);
  });

  const renderEntry = (t) => {
    const local = localTransfer(t);
    const traffic = toolTrafficLabel(t, store);
    const reqPrivacy = inspectPrivacy(t.requestPreview || "");
    const resPrivacy = inspectPrivacy(t.responsePreview || "");
    const allCats = [...new Set([...(t.privacy?.categoryTitles || []), ...reqPrivacy.categoryTitles, ...resPrivacy.categoryTitles])];
    const reqPreviewHtml = renderSensitiveHTML(t.requestPreview || "（无文本请求）", {
      hideSensitive,
      showBadges: true,
      limit: 220,
    });
    const resPreviewHtml = renderSensitiveHTML(t.responsePreview || (t.state === "generating" ? "正在流式接收…" : "（暂无正文）"), {
      hideSensitive,
      showBadges: true,
      limit: 240,
    });

    return `
      <div class="timeline-entry">
        <div class="timeline-flow user">
          <div class="timeline-flow-head">
            <span>${formatClock(t.startedAt)}</span>
            <span class="role-tag user">User</span>
            ${local === false && !(t.sentBytes > 0) ? "" : `<span>${local === false ? "↑ 上传" : local ? "本地" : "请求"} ${escapeHTML(store.formatBytes(t.sentBytes))}</span>`}
          </div>
          <div class="timeline-preview">
            <span style="color:var(--text-tertiary);">Web 客户端 · </span>${reqPreviewHtml}
          </div>
          ${t.imageCount ? `<div style="font-size:11px;color:var(--text-secondary);">图片 × ${t.imageCount}（未扫描图像内文字）</div>` : ""}
        </div>

        <div class="timeline-flow model">
          <div class="timeline-flow-head">
            <span>${formatClock(t.updatedAt || t.startedAt)}</span>
            <span class="role-tag model">Model</span>
            ${local === false && !(t.receivedBytes > 0) ? "" : `<span>${local === false ? "↓ 下载" : local ? "本地" : "响应"} ${escapeHTML(store.formatBytes(t.receivedBytes))}</span>`}
            ${traffic ? `<span title="本轮工具对外收发的内容大小，按正文或附件计">· ${escapeHTML(traffic)}</span>` : ""}
            <span>· ${escapeHTML(t.statusText || t.state)}</span>
          </div>
          <div class="timeline-preview">
            <span style="color:var(--text-tertiary);">${escapeHTML(modelLabel({name:t.model,quantFormat:t.quantFormat}).text || "模型")} · ${escapeHTML(t.location || "本地端口")} · </span>${resPreviewHtml}
          </div>
        </div>

        ${allCats.length ? `
          <div style="display:flex;flex-wrap:wrap;gap:4px;">
            ${allCats.map((c) => `<span class="chip danger">${escapeHTML(c)}</span>`).join("")}
          </div>
        ` : ""}

        ${t.steps?.length ? `
          <details style="font-size:12px;">
            <summary style="cursor:pointer;color:var(--text-secondary);">工具步骤 (${t.steps.length})</summary>
            <div style="padding:6px 0 0 8px;display:flex;flex-direction:column;gap:4px;">
              ${t.steps.map((s) => `
                <div style="display:flex;justify-content:space-between;gap:8px;">
                  <span>${escapeHTML(s.name)} · ${escapeHTML(toolFlow(s))}</span>
                  <span style="color:var(--text-tertiary);">${escapeHTML(s.status)}</span>
                </div>
              `).join("")}
            </div>
          </details>
        ` : ""}

        ${t.messageId ? `
          <div>
            <button type="button" class="studio-btn secondary sm" data-action="jump-msg" data-conv-id="${escapeHTML(conv.id)}" data-msg-id="${escapeHTML(t.messageId)}">
              在聊天中查看
            </button>
          </div>
        ` : ""}
      </div>
    `;
  };

  if (!panel.firstElementChild) {
    panel.innerHTML = `<div class="chat-part" data-part="controls"></div>
      <div class="panel-scroll"><div class="status-card-grid"></div>
      <div class="resource-card"></div><div class="chat-part" data-part="transfers"></div></div>`;
  }
  panel.dataset.open = String(store.monitorOpen);
  updatePart(panel.firstElementChild, `
      <div class="panel-header">
        <span class="panel-title">${ICONS.activity} 传输监测</span>
        <div style="display:flex;align-items:center;gap:4px;">
          ${store.monitorFocusMessageId ? `<button type="button" class="studio-btn secondary sm" data-action="monitor-reset-scope">返回实时</button>` : ""}
          <button type="button" class="icon-btn sm" data-action="toggle-monitor" title="收起传输监测">${ICONS.close}</button>
        </div>
      </div>

      <div style="padding:8px 14px;border-bottom:1px solid var(--hairline);">
        <div class="toggle-row">
          <span>Sensitive · 隐藏敏感信息</span>
          <button type="button" class="switch" role="switch" aria-checked="${hideSensitive ? "true" : "false"}" data-action="toggle-hide-sensitive" title="隐藏或标亮传输监测中的敏感原文"></button>
        </div>
      </div>

  `);
  updatePart(panel.querySelector(".status-card-grid"), `
          <div class="monitor-status-card">
            <span class="label">Server</span>
            <span class="value">${escapeHTML(serverTitle)}</span>
            <span class="detail">${escapeHTML(serverDetail)}</span>
          </div>
          <div class="monitor-status-card">
            <span class="label">AI</span>
            <span class="value">${escapeHTML(aiTitle)}</span>
            <span class="detail">${escapeHTML(aiDetail)}</span>
          </div>
  `);
  updateResourceMeters(store, panel.querySelector(".resource-card"));
  updatePart(panel.querySelector('[data-part="transfers"]'), `
        <div style="display:flex;align-items:center;justify-content:space-between;margin-top:2px;">
          <strong style="font-size:13px;">传输记录（User ↔ Model）</strong>
          <span style="font-size:11.5px;color:var(--text-tertiary);">${focused.length} 条</span>
        </div>

        ${anySensitive ? `
          <div class="privacy-advisory-banner">
            ${ICONS.shield}
            <span>${hideSensitive ? "包含敏感信息（已隐藏）" : "包含敏感信息（已标亮）"}</span>
          </div>
        ` : ""}

        ${focused.length === 0
          ? `<div style="font-size:12.5px;color:var(--text-tertiary);padding:8px 0;">暂无收发记录。发出请求后将在此实时显示算力端口、收发字节与隐私检查结果。</div>`
          : focused.map(renderEntry).join("")}
  `);
}

export function renderTransferSummaryBrief(store) {
  const conv = store.activeConversation;
  const latest = conv?.transfers?.[0];
  if (!latest) return "传输 · 待命";
  const parts = [latest.route || "本地算力", latest.statusText || latest.state];
  const local = localTransfer(latest);
  if (local) parts.push("本地");
  else if (local === false) {
    if (latest.sentBytes > 0) parts.push(`↑ ${store.formatBytes(latest.sentBytes)}`);
    if (latest.receivedBytes > 0) parts.push(`↓ ${store.formatBytes(latest.receivedBytes)}`);
  }
  const traffic = toolTrafficLabel(latest,store);
  if (traffic) parts.push(traffic);
  return parts.join(" · ");
}
