// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Modals: Command Palette (⌘K), Model Switcher, Bot Editor (8 robots + 11 colors + photo), Workspace Browser

import { renderSources, sourceLink } from "./sources.js";
import { modelLabel } from "../model-label.js";
import { isPhotoAvatar, renderBotAvatarHTML, resolveBotAppearance, ROBOT_PALETTE } from "../avatars.js";
import { escapeHTML } from "../privacy.js";
import { ICONS } from "./icons.js";

function renderCommandPalette(store, payload) {
  const q = (payload?.query || "").trim().toLowerCase();
  const bots = store.bots
    .filter((b) => !b.archived && (!q || b.name.toLowerCase().includes(q)))
    .slice(0, 9);
  const actions = [
    { id: "new-chat", title: "新建聊天", sub: "开启空白本地对话" },
    { id: "create-bot", title: "新建 Bot", sub: "创建新的 Robotics 助手并配置默认模型" },
    { id: "open-models", title: "模型管理与算力端口", sub: "管理 LUMI / Ollama / vLLM / llama.cpp 端口" },
    { id: "open-settings", title: "打开设置", sub: "切换主题、后端地址与隐私边界" },
    { id: "toggle-monitor", title: store.monitorOpen ? "收起传输监测面板" : "展开传输监测面板", sub: "查看硬件仪表与 User ↔ Model 传输记录" },
  ].filter((a) => !q || a.title.toLowerCase().includes(q) || a.sub.toLowerCase().includes(q));

  const chats = store.conversations
    .filter((c) => !q || (c.title || "").toLowerCase().includes(q))
    .slice(0, 6);

  return `
    <div class="modal-card" role="dialog" aria-label="快捷操作">
      <div class="modal-header" style="padding:10px 14px;">
        <div class="search-box" style="border:none;padding:0;background:transparent;">
          ${ICONS.search}
          <input id="command-search-input" type="search" placeholder="搜索 Bot、聊天和快捷操作…" value="${escapeHTML(payload?.query || "")}" autofocus />
        </div>
        <button type="button" class="icon-btn sm" data-action="close-modal">${ICONS.close}</button>
      </div>
      <div class="modal-body" style="gap:8px;padding:10px 12px;">
        ${bots.length ? `
          <div class="sidebar-section-header" style="padding-top:2px;"><span>Robotics (⌘1–⌘9)</span></div>
          ${bots.map((bot, idx) => `
            <button type="button" class="sidebar-row" data-action="cmd-open-bot" data-bot-id="${escapeHTML(bot.id)}">
              ${renderBotAvatarHTML({ id: bot.id, color: bot.color, avatarSet: bot.avatarSet, size: 26 })}
              <div class="sidebar-row-text">
                <span class="sidebar-row-title">${escapeHTML(bot.name)}</span>
                <span class="sidebar-row-sub">${escapeHTML(bot.description || "本地 Bot")}</span>
              </div>
              <span class="chip">⌘${idx + 1}</span>
            </button>
          `).join("")}
        ` : ""}

        ${actions.length ? `
          <div class="sidebar-section-header"><span>快捷操作</span></div>
          ${actions.map((a) => `
            <button type="button" class="sidebar-row" data-action="cmd-run" data-cmd="${a.id}">
              <div class="sidebar-row-text">
                <span class="sidebar-row-title">${escapeHTML(a.title)}</span>
                <span class="sidebar-row-sub">${escapeHTML(a.sub)}</span>
              </div>
            </button>
          `).join("")}
        ` : ""}

        ${chats.length ? `
          <div class="sidebar-section-header"><span>最近聊天</span></div>
          ${chats.map((c) => `
            <button type="button" class="sidebar-row" data-action="cmd-select-conv" data-id="${escapeHTML(c.id)}">
              <div class="sidebar-row-text">
                <span class="sidebar-row-title">${escapeHTML(c.title || "新聊天")}</span>
              </div>
            </button>
          `).join("")}
        ` : ""}
      </div>
    </div>
  `;
}

function renderConversionForm(modal) {
  const {source, target, assetsPath, volume} = modal.form;
  const field = (title, name, value, required = false) => `<label class="field-group">${title}
    <input class="studio-input" id="conversion-${name}" name="${name}" value="${escapeHTML(value)}" maxlength="4096" ${modal.submitting ? "disabled" : ""} ${required ? "required" : ""}></label>`;
  return `<form class="modal-card" role="dialog" aria-label="转换为 FTW" id="model-conversion-form">
    <div class="modal-header"><strong>${source.converted ? "重新转换" : "转换为 FTW"}</strong>
      <button type="button" class="icon-btn sm" data-action="close-modal" aria-label="关闭">${ICONS.close}</button></div>
    <div class="modal-body">
      <div><strong>${escapeHTML(modelLabel(source).text)}</strong><div class="conversion-path">${escapeHTML(source.path)}</div></div>
      <label class="field-group">保存位置<select class="studio-select" id="conversion-volume" ${modal.submitting ? "disabled" : ""}>
        <option value="">自定义输出目录</option>
        ${(modal.inventory.volumes || []).map(v => `<option value="${escapeHTML(v.path)}" ${volume === v.path ? "selected" : ""}>${escapeHTML(v.path)}${Number.isFinite(v.free_gib) ? " · 可用 " + v.free_gib.toFixed(1) + " GiB" : ""}</option>`).join("")}
      </select></label>
      ${field("FTW 输出目录（新建或空目录）","target",target,true)}
      <span class="sidebar-row-sub">建议选择读取速度快、空间充足的 SSD，例如 NVMe 固态硬盘，以缩短模型加载时间。</span>
      ${source.format === "gguf" ? `<details${assetsPath || modal.error ? " open" : ""}>
        <summary>配套文件夹（自动查找）</summary>
        ${field("另选配套文件夹","assetsPath",assetsPath)}
        <span class="sidebar-row-sub">默认从原始权重及相邻模型目录匹配 tokenizer 和视觉配置。配套文件另存时，填写包含它们的文件夹即可。</span>
      </details>` : ""}
      ${modal.form.downloadTokenizer ? '<p role="status">本机缺少此权重的 tokenizer。将从 Hugging Face 下载约 6.1 MiB 的 DeepSeek 官方分词器和配置。主站下载失败时自动改用 hf-mirror。</p>' : ""}
      ${modal.inventory.active ? '<span>开始转换会先卸载当前模型，释放转换所需内存。</span>' : ""}
      ${modal.error ? `<p role="alert">${escapeHTML(modal.error)}</p>` : ""}
    </div>
    <div class="modal-footer"><button type="button" class="studio-btn secondary sm" data-action="back-to-model-list">返回</button>
      <button type="submit" class="studio-btn primary sm" ${modal.submitting ? "disabled" : ""}>${modal.submitting ? "正在准备…" : modal.form.downloadTokenizer ? "下载并转换" : "开始安全转换"}</button></div>
    </form>`;
}

function renderModelSwitcher(store) {
  const activeId = store.effectiveModel?.id;
  const {inventory, error} = store.modal;
  if (store.modal.form) return renderConversionForm(store.modal);
  const sources = inventory?.sources || [];
  const converting = inventory?.phase === "converting";
  const hasManager = store.managed && store.capabilities.lumiModelManager;
  const inventoryModels = inventory?.models || [];
  const activeFTW = inventoryModels.find(m => inventory.active && [m.id,m.textVariant?.id].includes(inventory.active));
  const managedLive = m => m.source === "lumi" && m.name === inventory?.name && inventory?.ready;
  const liveModels = store.models.filter(m => !(activeFTW?.vision && managedLive(m)));
  const installed = inventoryModels.filter(m => m.vision || !(m === activeFTW && liveModels.some(managedLive)));
  const busy = converting || store.modelLoad || store.streaming;
  return `
    <div class="modal-card" role="dialog" aria-label="选择模型">
      <div class="modal-header">
        <strong>选择当前对话的本地算力模型</strong>
        <button type="button" class="icon-btn sm" data-action="close-modal">${ICONS.close}</button>
      </div>
      <div class="modal-body" data-model-list>
        ${inventoryModels.some(m => m.vision) && typeof inventory.visionEnabled !== "boolean" ? '<p role="status">当前工作台服务版本较旧。请重启 ESPA 工作台以合并视觉版条目并切换图片输入。</p>' : ""}
        ${inventory?.scanning ? '<p role="status">正在扫描本地磁盘和移动硬盘，找到的模型会陆续显示。</p>' : ""}
        ${converting ? `<p role="status">正在安全转换 · ${Math.round((inventory.conversion?.fraction || 0)*100)}%<br><span class="conversion-path">${escapeHTML(inventory.conversion?.target)}</span></p>` : ""}
        ${inventory?.conversion && inventory.phase === "done" && inventory.conversion.verified ? `<p role="status">FTW 已通过校验 · ${escapeHTML(inventory.conversion.target)}</p>` : ""}
        ${error || (inventory?.conversion && inventory.phase === "failed") ? `<p role="alert">${escapeHTML(error || inventory.error || "转换失败，请检查可用空间及输出目录。")}</p>` : ""}
        ${store.models.length === 0 && !installed.length && !sources.length && !inventory?.scanning && (!hasManager || inventory) ? `
          <div style="font-size:13px;color:var(--text-secondary);">
            当前没有可用模型。请前往「模型管理」启动或添加本地算力端口（如 LUMI :8080、Ollama :11434、vLLM :8000）。
          </div>
          ` : liveModels.map((m) => `
          <button type="button" class="sidebar-row ${m.id === activeId ? "active" : ""}" data-action="pick-model-close" data-model-id="${escapeHTML(m.id)}" ${store.modelLoad ? "disabled" : ""}>
            <div class="sidebar-row-text">
              <span class="sidebar-row-title" title="${escapeHTML(modelLabel(m).detail)}">${escapeHTML(modelLabel(m).text)}</span>
              <span class="sidebar-row-sub">${escapeHTML(m.providerName || m.engine || "本地算力")} · ${escapeHTML(m.format || "OpenAI-Compatible")}${m.vision ? " · 支持图片" : ""}</span>
            </div>
            ${m.id === activeId ? ICONS.check : ""}
          </button>
        `).join("")}
        ${installed.map(m => {
          const active = activeFTW === m;
          const enabled = store.ftwVisionMode(m, inventory);
          const variant = !enabled && m.textVariant || m;
          const label = modelLabel({...m, name:(m.textVariant?.name || m.name).replace(/[-_ ]Vision(?=$|[-_ ])/i,"")});
          return `<div class="ftw-picker-row">
            <button type="button" class="sidebar-row ${active && inventory.ready ? "active" : ""}" data-action="load-chat-model" data-model-id="${escapeHTML(m.id)}" ${busy || enabled === null ? "disabled" : ""}>
              <div class="sidebar-row-text">
                <span class="sidebar-row-title" title="${escapeHTML(label.detail)}">${escapeHTML(label.text)}</span>
                <span class="sidebar-row-sub">${store.modelLoad?.id === m.id ? "正在加载…" : active && inventory.ready ? "已加载" : "本机 FTW · 点击加载并使用"}</span>
                ${variant.path ? `<span class="conversion-path">${escapeHTML(variant.path)}</span>` : ""}
              </div>
            </button>
            ${m.vision && enabled !== null ? `<label class="ftw-vision">视觉<button type="button" class="switch" role="switch" aria-label="${escapeHTML(label.text)} 视觉输入" aria-checked="${enabled}" data-action="toggle-ftw-vision" data-model-id="${escapeHTML(m.id)}" title="${active ? "切换后会重新加载当前模型" : "加载时启用或关闭图片输入"}" ${busy ? "disabled" : ""}></button></label>` : ""}
          </div>`;
        }).join("")}
        ${hasManager && !inventory && !error ? '<p role="status">正在读取本机模型…</p>' : ""}
        ${store.modelLoad ? '<p role="status">正在切换本机模型，加载完成后即可对话。</p>' :
          installed.length && inventory.active ? '<p class="sidebar-row-sub">选择其他 FTW 会卸载当前模型，再加载所选模型。</p>' : ""}
        ${sources.length ? `<section class="conversion-sources" aria-label="可转换的原始权重">
          <strong>可转换的原始权重</strong>
          ${sources.map(m => `<div class="conversion-row"><div class="sidebar-row-text">
            <span class="sidebar-row-title" title="${escapeHTML(modelLabel(m).detail)}">${escapeHTML(modelLabel(m).text)}</span>
            <span class="conversion-path">${m.format === "gguf" ? "GGUF" : "Safetensors"} · ${escapeHTML(m.path)}</span>
          </div><button type="button" class="studio-btn secondary sm" data-action="pick-conversion" data-model-id="${escapeHTML(m.id)}"
            ${converting || store.modelLoad || store.streaming ? "disabled" : ""}>${m.converted ? "重新转换" : "转换"}</button></div>`).join("")}
        </section>` : ""}
      </div>
      <div class="modal-footer">
        <button type="button" class="studio-btn secondary sm" data-action="cmd-run" data-cmd="open-models">管理算力端口与模型…</button>
        <button type="button" class="studio-btn primary sm" data-action="close-modal">完成</button>
      </div>
    </div>
  `;
}

function renderBotEditor(store, payload) {
  const draft = payload.draft;
  const ap = resolveBotAppearance(draft.id || "new", draft.color, draft.avatarSet || "organic");
  const isPhoto = isPhotoAvatar(draft.color);
  const activeHex = ap.hex;

  return `
    <form id="bot-editor-form" class="modal-card" role="dialog" aria-label="${draft.isNew ? "新建 Bot" : "编辑 Bot"}">
      <div class="modal-header">
        <strong>${draft.isNew ? "新建 Bot" : "编辑 Bot"}</strong>
        <button type="button" class="icon-btn sm" data-action="close-modal">${ICONS.close}</button>
      </div>
      <div class="modal-body">
        <div style="display:flex;align-items:center;gap:16px;">
          ${renderBotAvatarHTML({ id: draft.id || "preview", color: draft.color, avatarSet: "organic", size: 64 })}
          <div style="display:flex;flex-direction:column;gap:6px;">
            <div style="font-size:12.5px;color:var(--text-secondary);">选择 8 款机器人轮廓与 11 色配色，或上传自定义图片头像。</div>
            <div style="display:flex;gap:8px;">
              <label class="studio-btn secondary sm" style="cursor:pointer;">
                上传图片头像
                <input id="bot-photo-input" type="file" accept="image/png,image/jpeg,image/webp" hidden />
              </label>
              ${isPhoto ? `<button type="button" class="studio-btn secondary sm" data-action="bot-reset-robot-avatar">恢复机器人头像</button>` : ""}
            </div>
          </div>
        </div>

        ${!isPhoto ? `
          <div class="avatar-shape-grid">
            ${Array.from({ length: 8 }, (_, idx) => `
              <button type="button" class="avatar-shape-btn ${ap.shape === idx ? "active" : ""}" data-action="bot-pick-shape" data-shape="${idx}" title="机器人造型 ${idx + 1}">
                ${renderBotAvatarHTML({ id: "s" + idx, color: `${activeHex}::shape_${idx}`, size: 32 })}
              </button>
            `).join("")}
          </div>
          <div class="color-swatch-row">
            ${ROBOT_PALETTE.map((c) => `
              <button type="button" class="color-swatch ${c.hex.toLowerCase() === activeHex.toLowerCase() ? "active" : ""}" style="background:${c.hex};" data-action="bot-pick-color" data-hex="${c.hex}" title="${c.label}"></button>
            `).join("")}
          </div>
        ` : ""}

        <div class="field-group">
          <label for="bot-name">名称</label>
          <input id="bot-name" name="name" class="studio-input" value="${escapeHTML(draft.name || "")}" placeholder="例如：本地研发助手" required />
        </div>
        <div class="field-group">
          <label for="bot-desc">简介</label>
          <input id="bot-desc" name="description" class="studio-input" value="${escapeHTML(draft.description || "")}" placeholder="简短描述这个 Bot 的专长" />
        </div>
        <div class="field-group">
          <label for="bot-model">Bot 默认模型（仅影响新建聊天）</label>
          <select id="bot-model" name="defaultModelId" class="studio-select">
            <option value="">跟随工作区默认</option>
            ${store.models.map((m) => `<option value="${escapeHTML(m.id)}" ${draft.defaultModelId === m.id ? "selected" : ""}>${escapeHTML(modelLabel(m).text)}</option>`).join("")}
          </select>
        </div>
        <div class="field-group">
          <label for="bot-inst">系统指令 (Instructions)</label>
          <textarea id="bot-inst" name="instructions" class="studio-textarea" rows="3" placeholder="定义角色设定、回答风格与工具约束…">${escapeHTML(draft.instructions || "")}</textarea>
        </div>
        <div class="toggle-row">
          <span>在 Robotics 中置顶</span>
          <button type="button" class="switch" role="switch" aria-checked="${draft.pinned ? "true" : "false"}" data-action="bot-toggle-pinned"></button>
        </div>
      </div>
      <div class="modal-footer">
        <button type="button" class="studio-btn secondary" data-action="close-modal">取消</button>
        <button type="submit" class="studio-btn primary">保存 Bot</button>
      </div>
    </form>
  `;
}

function renderBrowserModal(store, payload) {
  const url = payload?.url || "";
  const result = payload?.result || null;
  const loading = Boolean(payload?.loading);
  let details = "";
  if (Array.isArray(result?.sources)) {
    details = renderSources(result.sources);
  } else if (result?.page) {
    const { title, url, jpeg } = result.page;
    details = sourceLink(title, url);
    if (typeof jpeg === "string" && /^[A-Za-z0-9+/]+=*$/.test(jpeg)) {
      details += `<img style="display:block;max-width:100%" alt="网页预览" src="data:image/jpeg;base64,${jpeg}">`;
    }
  } else if (result) {
    details = escapeHTML(typeof result === "string" ? result : JSON.stringify(result));
  }
  return `
    <div class="modal-card wide" role="dialog" aria-label="工作区浏览器与检索">
      <div class="modal-header">
        <span class="panel-title">${ICONS.globe} 工作区浏览器 / 网页检索</span>
        <button type="button" class="icon-btn sm" data-action="close-modal">${ICONS.close}</button>
      </div>
      <div class="modal-body">
        <form id="browser-nav-form" style="display:flex;gap:8px;">
          ${store.managed && store.capabilities.nativeBrowser ? `<select name="provider" class="studio-select" style="width:auto" aria-label="搜索引擎">
            <option value="auto">自动（网页 / 新闻 / 行情）</option><option value="baidu" ${payload.provider === "baidu" ? "selected" : ""}>百度</option></select>` : ""}
          <input id="browser-url-input" name="input" class="studio-input" value="${escapeHTML(url)}" placeholder="${!store.managed || store.capabilities.nativeBrowser ? "输入公开 HTTPS 网址或搜索关键词…" : "输入搜索关键词…"}" />
          <button type="submit" class="studio-btn primary" ${loading ? "disabled" : ""}>${loading ? "加载中…" : "访问 / 搜索"}</button>
        </form>
        <div style="font-size:12px;color:var(--text-secondary);">
          ${store.managed ? "自动搜索并行查询必应中国、360搜索和已配置的百度，结果不足时补查搜狗和 Mwmbl。今日要闻读取中国新闻网和央视新闻的公开栏目。查询主要股指行情时，仅向腾讯行情发送指数代码。选择百度会将关键词发往百度。" : ""}
        </div>
        ${result ? `
          <div class="studio-card" style="max-height:360px;overflow:auto;font-size:13px;">
            ${details}
            ${payload.openExternally ? sourceLink("在浏览器打开原文", url) : ""}
          </div>
        ` : ""}
      </div>
    </div>
  `;
}

export function renderModal(store, modalRoot) {
  if (!store.modal) {
    modalRoot.hidden = true;
    modalRoot.innerHTML = "";
    return;
  }
  modalRoot.hidden = false;
  const { type, payload } = store.modal;
  if (type === "mail-account") {
    if (modalRoot.querySelector("#mail-account-form")) return;
    modalRoot.innerHTML = `<form class="modal-card" role="dialog" aria-label="发件邮箱" id="mail-account-form">
      <div class="modal-header"><strong>发件邮箱</strong><button type="button" class="icon-btn sm" data-action="close-modal" aria-label="关闭">${ICONS.close}</button></div>
      <div class="modal-body">
        ${store.modal.compose ? `<p>请确认发件账号，并在邮件任务中填写收件人和要发送的内容。</p>` : ""}
        <label class="field-group">邮箱地址<input class="studio-input" id="mail-address" name="email" type="email" required autocomplete="off"></label>
        <label class="field-group">登录密码或客户端授权码<input class="studio-input" name="password" type="password" required maxlength="512" autocomplete="off"></label>
        <label><input type="checkbox" name="authorizationCode"> 使用客户端授权码</label>
        ${store.modal.compose ? `<label class="field-group">邮件任务<textarea class="studio-input" name="task" required placeholder="例如：查一周天气，发给收件人"></textarea></label>` : ""}
        <p>支持北大学生邮箱、网易、QQ、Foxmail、Gmail 和 Outlook。也可在聊天中直接提供发件邮箱和密码。账号仅在本对话的本机内存中保留两小时。需要登录验证时会打开邮箱窗口。</p>
      </div>
      <div class="modal-footer">${store.modal.compose ? "" : `<button class="studio-btn secondary sm" value="forget" formnovalidate>清除账号</button>`}<button class="studio-btn primary sm" value="save">${store.modal.compose ? "继续邮件任务" : "保存账号"}</button></div>
    </form>`;
  } else if (type === "commands") modalRoot.innerHTML = renderCommandPalette(store, payload);
  else if (type === "model-switcher") {
    const scroll = modalRoot.querySelector("[data-model-list]")?.scrollTop;
    modalRoot.innerHTML = renderModelSwitcher(store);
    const list = modalRoot.querySelector("[data-model-list]");
    if (list && scroll) list.scrollTop = scroll;
  }
  else if (type === "bot-editor") modalRoot.innerHTML = renderBotEditor(store, payload);
  else if (type === "browser") modalRoot.innerHTML = renderBrowserModal(store, payload);
}
