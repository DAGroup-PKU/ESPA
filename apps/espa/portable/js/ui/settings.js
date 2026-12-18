// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Settings Page (parity with SettingsView.swift + Cross-Platform Backend Connection Config)

import { escapeHTML } from "../privacy.js";
import { ICONS } from "./icons.js";

export function renderSettingsSurface(store) {
  const s = store.settings;

  return `
    <div class="page-shell">
      <header class="chat-header">
        <div class="chat-heading">
          <button type="button" class="icon-btn sm" data-action="toggle-mobile-drawer">${ICONS.sidebar}</button>
          <span class="chat-heading-title">设置</span>
        </div>
        <div class="chat-header-actions">
          <button type="button" class="icon-btn sm" data-action="open-commands" title="快捷操作 (⌘K)">${ICONS.command}</button>
          <button type="button" class="studio-btn secondary sm" data-action="back-to-chat">返回聊天</button>
        </div>
      </header>

      <div class="page-scroll">
        <div class="page-inner narrow">
          <div class="studio-card">
            <div class="section-card-title">
              <span>后端与本地算力连接模式</span>
              <span class="chip ${store.hostOnline ? "filled" : "danger"}">${store.hostOnline ? "已连接" : "未连接"}</span>
            </div>
            <div class="segmented" style="margin-bottom:14px;">
              <button type="button" class="${s.connectionMode === "host" ? "active" : ""}" data-action="set-conn-mode" data-mode="host">ESPA 宿主后端模式（推荐）</button>
              <button type="button" class="${s.connectionMode === "direct" ? "active" : ""}" data-action="set-conn-mode" data-mode="direct">直连本地 OpenAI 算力端口</button>
            </div>

            <form id="connection-settings-form" style="display:flex;flex-direction:column;gap:12px;">
              ${s.connectionMode === "host" ? `
                <div class="field-group">
                  <label for="cfg-host-url">宿主后端地址（留空 = 同源托管）</label>
                  <input id="cfg-host-url" name="hostUrl" class="studio-input" value="${escapeHTML(s.hostUrl)}" placeholder="例如：http://127.0.0.1:8771（若由后端直接托管本页面则留空）" />
                </div>
                <div class="field-group">
                  <label for="cfg-host-token">宿主 Bearer Token（可选，取决于后端鉴权配置）</label>
                  <input id="cfg-host-token" name="hostToken" type="password" class="studio-input" value="${escapeHTML(s.hostToken)}" placeholder="若后端开启鉴权则填写" />
                </div>
              ` : `
                <div class="field-group">
                  <label for="cfg-direct-url">本地算力端口地址 (OpenAI Compatible /v1)</label>
                  <input id="cfg-direct-url" name="directBaseUrl" class="studio-input" value="${escapeHTML(s.directBaseUrl)}" placeholder="http://127.0.0.1:8080/v1" />
                </div>
                <div class="field-group">
                  <label for="cfg-direct-key">API Key（本地端口通常留空）</label>
                  <input id="cfg-direct-key" name="directApiKey" type="password" class="studio-input" value="${escapeHTML(s.directApiKey)}" placeholder="可选" />
                </div>
              `}
              <div style="display:flex;justify-content:flex-end;gap:8px;">
                <button type="submit" class="studio-btn primary sm">保存并测试连接</button>
              </div>
            </form>
          </div>

          <div class="studio-card">
            <div class="section-card-title"><span>外观主题（ESPA Garden 配色）</span></div>
            <div class="segmented">
              <button type="button" class="${s.appearance === "system" ? "active" : ""}" data-action="set-appearance" data-mode="system">跟随系统</button>
              <button type="button" class="${s.appearance === "light" ? "active" : ""}" data-action="set-appearance" data-mode="light">浅色（暖白 / 森林绿）</button>
              <button type="button" class="${s.appearance === "dark" ? "active" : ""}" data-action="set-appearance" data-mode="dark">深色（墨绿 / 薄荷）</button>
            </div>
          </div>

          <form id="behavior-settings-form" class="studio-card" style="display:flex;flex-direction:column;gap:12px;">
            <div class="section-card-title"><span>对话行为与采样参数</span></div>
            <div class="field-group">
              <label for="cfg-sys-prompt">默认系统提示词（普通聊天）</label>
              <textarea id="cfg-sys-prompt" name="systemPrompt" class="studio-textarea" rows="3">${escapeHTML(s.systemPrompt)}</textarea>
            </div>
            <div class="field-grid">
              <div class="field-group">
                <label for="cfg-temp">Temperature (0.0 – 2.0)</label>
                <input id="cfg-temp" name="temperature" type="number" step="0.1" min="0" max="2" class="studio-input" value="${store.managed ? 0 : s.temperature}" ${store.managed ? "disabled" : ""} />
              </div>
              <div class="field-group">
                <label for="cfg-max-tokens">单轮最大输出 Tokens</label>
                <input id="cfg-max-tokens" name="maxTokens" type="number" step="1" min="1" max="${store.managed ? 8192 : 32768}" class="studio-input" value="${store.managed ? Math.min(8192, s.maxTokens) : s.maxTokens}" />
              </div>
            </div>
            <div style="display:flex;justify-content:flex-end;">
              <button type="submit" class="studio-btn secondary sm">保存对话参数</button>
            </div>
          </form>

          <div class="studio-card" style="display:flex;flex-direction:column;gap:12px;">
            <div class="section-card-title"><span>隐私与本地自动化边界</span></div>
            ${store.managed && store.capabilities.alwaysAllowWebRead ? `<div class="toggle-row">
              <div><strong>已始终允许读取公开网页</strong><div>聊天可直接读取所需网页的正文。</div></div>
              <button type="button" class="studio-btn secondary sm" data-action="revoke-read-consent">恢复逐次询问</button>
            </div>` : ""}
            ${store.managed && store.capabilities.alwaysAllowWebSearch ? `<div class="toggle-row">
              <div><strong>已始终允许联网搜索</strong><div>此工作区的聊天可以直接搜索网页和查询行情。</div></div>
              <button type="button" class="studio-btn secondary sm" data-action="revoke-search-consent">恢复逐次询问</button>
            </div>` : ""}
            <div class="toggle-row">
              <div>
                <strong>传输监测隐藏敏感原文</strong>
                <div style="font-size:12px;color:var(--text-secondary);">默认开启。仅影响监测面板显示，不修改发送原文。</div>
              </div>
              <button type="button" class="switch" role="switch" aria-checked="${s.hideSensitive ? "true" : "false"}" data-action="toggle-hide-sensitive"></button>
            </div>
            <div class="toggle-row">
              <div>
                <strong>允许调用工作区内置工具</strong>
                <div style="font-size:12px;color:var(--text-secondary);">允许模型按需调用本机日期时间、计算器及授权工作区文件工具。</div>
              </div>
              <button type="button" class="switch" role="switch" aria-checked="${s.allowWorkspaceTools ? "true" : "false"}" data-action="toggle-setting" data-key="allowWorkspaceTools"></button>
            </div>
          </div>

          <div class="studio-card" style="display:flex;flex-direction:column;gap:10px;">
            <div class="section-card-title"><span>本机数据与交接信息</span></div>
            <div style="font-size:12.5px;color:var(--text-secondary);">
              聊天记录和草稿保存在当前浏览器中。 <a href="/classic">打开经典工作区与原有对话</a>
            </div>
            <div style="display:flex;gap:8px;flex-wrap:wrap;">
              <button type="button" class="studio-btn secondary sm" data-action="export-all-data">导出全部本机数据 (JSON)</button>
              <button type="button" class="studio-btn danger sm" data-action="clear-all-chats">清空全部聊天记录</button>
            </div>
          </div>
        </div>
      </div>
    </div>
  `;
}
