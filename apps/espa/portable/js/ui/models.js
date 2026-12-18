// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Model Management & Local Compute Port Scheduler View (parity with ModelManagementView.swift & ENGINE_MEMORY.md)

import { escapeHTML } from "../privacy.js";
import { modelLabel } from "../model-label.js";
import { ICONS } from "./icons.js";

function renderMemoryBudgetCard(store) {
  const pct = Number(store.settings.memoryBudgetPercent || 65);
  const memTotalMetric = store.resources?.metrics?.find((m) => m.key === "memoryTotal");
  const memUsedMetric = store.resources?.metrics?.find((m) => m.key === "memory");
  const P = memTotalMetric?.value || null;
  const U = memUsedMetric?.value || null;

  let detailHTML = `<span style="color:var(--text-tertiary);">连接宿主后端并上报内存指标后，自动按 P × 比例 计算目标 T 与有效预算 B。</span>`;
  if (P) {
    const T = (P * pct) / 100;
    const R = Math.max(P * 0.1, 0.5);
    const H = U != null ? Math.max(0, P - U) : P * 0.5;
    const B = Math.min(T, (U || 0) + Math.max(0, H - R));
    detailHTML = `
      <div style="display:grid;grid-template-columns:repeat(3,1fr);gap:8px;margin-top:8px;">
        <div class="monitor-status-card"><span class="label">目标 T</span><span class="value">${T.toFixed(1)} GiB</span><span class="detail">物理内存 ${P.toFixed(0)} GiB × ${pct}%</span></div>
        <div class="monitor-status-card"><span class="label">保护余量 R</span><span class="value">${R.toFixed(1)} GiB</span><span class="detail">max(10%, 0.5 GiB)</span></div>
        <div class="monitor-status-card"><span class="label">有效预算 B</span><span class="value">${B.toFixed(1)} GiB</span><span class="detail">当前占用 ${(U || 0).toFixed(1)} GiB</span></div>
      </div>
    `;
  }

  return `
    <div class="studio-card">
      <div class="section-card-title">
        <span>本机引擎内存预算</span>
        <span class="chip filled">${pct}%</span>
      </div>
      <div style="display:flex;align-items:center;gap:12px;">
        <span style="font-size:12px;color:var(--text-tertiary);">25%</span>
        <input id="memory-budget-slider" type="range" min="25" max="80" step="1" value="${pct}" style="flex:1;accent-color:var(--accent);" />
        <span style="font-size:12px;color:var(--text-tertiary);">80%</span>
      </div>
      <div style="font-size:12px;color:var(--text-secondary);margin-top:6px;">${detailHTML}</div>
    </div>
  `;
}

export function renderModelsSurface(store) {
  const tab = store.modelsTab || "installed";
  const tabs = [
    ["installed", `已有模型 (${store.models.length})`],
    ["ports", `本地算力端口 (${store.providers.length})`],
    ["trials", "本机试跑"],
  ];

  let tabBody = "";
  if (tab === "installed") {
    tabBody = `
      ${store.managed ? `<div class="studio-card"><div class="section-card-title"><span>LUMI 模型配置</span>
        <a class="studio-btn secondary sm" href="/manage-models" target="_blank" rel="noopener">管理模型与显存</a></div>
        ${store.providers[0]?.lossy === true ? "有损加速已开启，可能导致误差。" : store.providers[0]?.lossy === false ? "有损加速已关闭。" : ""}</div>` : renderMemoryBudgetCard(store)}

      <div class="studio-card">
        <div class="section-card-title">
          <span>可用推理模型目录</span>
          <button type="button" class="studio-btn secondary sm" data-action="refresh-catalog">${ICONS.refresh} 重新探测算力端口</button>
        </div>
        ${store.models.length === 0 ? `
          <div style="padding:18px 0;color:var(--text-secondary);font-size:13px;">
            暂未检测到在线模型。${store.managed ? "请在 Companion 中加载 FTW 权重，然后刷新目录。" : "请检查本地算力端口，再刷新目录。"}
          </div>
        ` : store.models.map((m) => {
          const isActive = store.effectiveModel?.id === m.id;
          return `
            <div class="list-item-row">
              <div style="min-width:0;">
                <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">
                  <strong style="font-size:14px;" title="${escapeHTML(modelLabel(m).detail)}">${escapeHTML(modelLabel(m).text)}</strong>
                  <span class="chip filled">${escapeHTML(m.format || m.engine || "本地")}</span>
                  ${m.vision ? `<span class="chip">支持图片</span>` : ""}
                  ${m.tools ? `<span class="chip">支持工具</span>` : ""}
                </div>
                <div style="font-size:12px;color:var(--text-secondary);margin-top:3px;">
                  ID: <code>${escapeHTML(m.id)}</code> · 端口节点：${escapeHTML(m.providerName || m.endpointUrl || "默认宿主")}
                </div>
              </div>
              <div style="display:flex;gap:6px;flex-shrink:0;">
                <button type="button" class="studio-btn ${isActive ? "secondary" : "primary"} sm" data-action="use-model-for-chat" data-model-id="${escapeHTML(m.id)}">
                  ${isActive ? "当前对话使用中" : "用于聊天"}
                </button>
              </div>
            </div>
          `;
        }).join("")}
      </div>

      ${store.unavailableModels.length ? `
        <div class="studio-card">
          <div class="section-card-title"><span>不可用或未验证模型 (${store.unavailableModels.length})</span></div>
          ${store.unavailableModels.map((m) => `
            <div class="list-item-row">
              <div>
                <strong>${escapeHTML(modelLabel(m).text)}</strong>
                <div style="font-size:12px;color:var(--text-tertiary);">${escapeHTML(m.availability || "unavailable")}</div>
              </div>
              <span class="chip amber">未就绪</span>
            </div>
          `).join("")}
        </div>
      ` : ""}
    `;
  } else if (tab === "ports") {
    tabBody = `
      <div class="studio-card">
        <div class="section-card-title">
          <span>已注册的本地/局域网算力端口</span>
          <button type="button" class="studio-btn secondary sm" data-action="refresh-catalog">${ICONS.refresh} 刷新全部</button>
        </div>
        <p style="margin:0 0 12px;font-size:12.5px;color:var(--text-secondary);">
          ${store.managed ? "自动使用 Companion 中已加载的模型，也可以在设置中直连其他本地 OpenAI 兼容端口。" : "在此管理后端用于推理的算力端口。"}
        </p>
        ${store.providers.length === 0
          ? `<div style="font-size:13px;color:var(--text-tertiary);padding:10px 0;">当前后端未返回算力端口列表（直连模式下请到「设置」修改直连地址）。</div>`
          : store.providers.map((p) => `
            <div class="list-item-row">
              <div style="min-width:0;">
                <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">
                  <span class="status-dot ${p.status === "ready" ? "online" : p.enabled ? "amber" : ""}"></span>
                  <strong>${escapeHTML(p.name)}</strong>
                  <span class="chip">${escapeHTML(p.kind || "openai-compatible")}</span>
                  <span class="chip ${p.status === "ready" ? "filled" : ""}">${p.status === "ready" ? `在线 (${p.modelCount ?? "?"} 模型)` : (p.enabled ? "未探测到服务" : "已停用")}</span>
                </div>
                <div style="font-size:12px;color:var(--text-secondary);margin-top:3px;">
                  <code>${escapeHTML(p.url)}</code>${p.latencyMs != null ? ` · 延迟 ${p.latencyMs} ms` : ""}
                </div>
              </div>
              <div style="display:flex;gap:6px;flex-shrink:0;">
                <button type="button" class="studio-btn secondary sm" data-action="${store.managed ? "refresh-catalog" : "probe-provider"}" data-provider-id="${escapeHTML(p.id)}">${store.managed ? "刷新" : "测速探测"}</button>
                ${store.settings.connectionMode === "host" && !store.managed ? `
                  <button type="button" class="studio-btn secondary sm" data-action="toggle-provider" data-provider-id="${escapeHTML(p.id)}">${p.enabled ? "停用" : "启用"}</button>
                  <button type="button" class="studio-btn danger sm" data-action="delete-provider" data-provider-id="${escapeHTML(p.id)}">移除</button>
                ` : ""}
              </div>
            </div>
          `).join("")}
      </div>

      ${store.settings.connectionMode === "host" && !store.managed ? `
        <form id="add-provider-form" class="studio-card">
          <div class="section-card-title"><span>新增本地算力端口</span></div>
          <div class="field-grid">
            <div class="field-group">
              <label for="prov-name">节点名称</label>
              <input id="prov-name" name="name" class="studio-input" placeholder="例如：LUMI RTX5090 / 本地 vLLM" required />
            </div>
            <div class="field-group">
              <label for="prov-kind">引擎类型</label>
              <select id="prov-kind" name="kind" class="studio-select">
                <option value="lumi">LUMI Backend (FTW)</option>
                <option value="ollama">Ollama (OpenAI 兼容)</option>
                <option value="vllm">vLLM / SGLang</option>
                <option value="llama.cpp">llama.cpp server</option>
                <option value="openai-compatible">通用 OpenAI Compatible</option>
              </select>
            </div>
            <div class="field-group">
              <label for="prov-url">算力端口地址 (Base URL)</label>
              <input id="prov-url" name="url" class="studio-input" placeholder="http://127.0.0.1:8080" required />
            </div>
            <div class="field-group">
              <label for="prov-key">访问令牌 / API Key（本地通常留空）</label>
              <input id="prov-key" name="apiKey" type="password" class="studio-input" placeholder="可选" />
            </div>
          </div>
          <div style="margin-top:14px;display:flex;justify-content:flex-end;">
            <button type="submit" class="studio-btn primary">${ICONS.plus} 保存并探测端口</button>
          </div>
        </form>
      ` : ""}
    `;
  } else {
    tabBody = `
      <form id="model-trial-form" class="studio-card">
        <div class="section-card-title"><span>本机模型试跑（短提示词生成校验）</span></div>
        <p style="margin:0 0 12px;font-size:12.5px;color:var(--text-secondary);">
          向选定的本地模型发送一条受限长度的短测试提示词，用于验证 Windows / Linux 宿主机算力端口的首字延迟与生成回执。
        </p>
        <div class="field-group" style="margin-bottom:10px;">
          <label for="trial-model">选择模型</label>
          <select id="trial-model" name="modelId" class="studio-select" required>
            ${store.models.length
              ? store.models.map((m) => `<option value="${escapeHTML(m.id)}">${escapeHTML(modelLabel(m).text)} (${escapeHTML(m.providerName || m.engine)})</option>`).join("")
              : `<option value="">暂无可用模型</option>`}
          </select>
        </div>
        <div class="field-group" style="margin-bottom:12px;">
          <label for="trial-prompt">测试提示词（≤ 200 字节）</label>
          <input id="trial-prompt" name="prompt" class="studio-input" value="请用一句话回复“本地算力就绪”。" maxlength="160" required />
        </div>
        <div style="display:flex;justify-content:flex-end;">
          <button type="submit" class="studio-btn primary" ${store.models.length ? "" : "disabled"}>${ICONS.play} 执行试跑</button>
        </div>
        <output id="trial-output" aria-live="polite">${store.trial?.pending ? "正在本机试跑…" :
          store.trial?.error ? escapeHTML(store.trial.error) : store.trial ?
          escapeHTML(`${store.trial.latencyMs} ms · ${store.trial.output}`) : ""}</output>
      </form>
    `;
  }

  return `
    <div class="page-shell">
      <header class="chat-header">
        <div class="chat-heading">
          <button type="button" class="icon-btn sm" data-action="toggle-mobile-drawer">${ICONS.sidebar}</button>
          <span class="chat-heading-title">模型管理与算力端口调度</span>
        </div>
        <div class="chat-header-actions">
          <button type="button" class="icon-btn sm" data-action="open-commands" title="快捷操作 (⌘K)">${ICONS.command}</button>
          <button type="button" class="studio-btn secondary sm" data-action="back-to-chat">返回聊天</button>
        </div>
      </header>
      <div class="page-scroll">
        <div class="page-inner">
          <div class="segmented" style="max-width:460px;">
            ${tabs.map(([id, label]) => `
              <button type="button" class="${tab === id ? "active" : ""}" data-action="models-tab" data-tab="${id}">${label}</button>
            `).join("")}
          </div>
          ${tabBody}
        </div>
      </div>
    </div>
  `;
}
