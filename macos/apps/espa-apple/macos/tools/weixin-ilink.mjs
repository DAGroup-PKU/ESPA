// SPDX-License-Identifier: MIT
import { createHash, createPrivateKey, randomBytes, randomUUID, sign } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { connect } from "node:http2";
import { dirname, join } from "node:path";

const DEFAULT_BASE_URL = "https://ilinkai.weixin.qq.com";
const CHANNEL_VERSION = "1.0.0";
const MAX_STORED_MESSAGES = 24;
const RECENT_KEEP_MESSAGES = 4;
const DEFAULT_CONTEXT_BUDGET_BYTES = 24_000;
const MAX_MESSAGE_CHARS = 8_000;
const PHONE_TTL_MS = 24 * 60 * 60_000;
const PHONE_JOB_LIMIT = 32;
const replySource = { iphone: "iPhone 本机", mac: "配对 Mac" };
const phoneError = (status, message) => Object.assign(new Error(message), { status });

export function weixinAPNsSender(env = process.env) {
  const { ESPA_APNS_KEY_FILE: path, ESPA_APNS_KEY_ID: kid, ESPA_APNS_TEAM_ID: team,
    ESPA_APNS_ENVIRONMENT: environment } = env;
  if (!path || !/^[A-Z0-9]{10}$/.test(kid ?? "") || !/^[A-Z0-9]{10}$/.test(team ?? "") ||
      !["development", "production"].includes(environment)) return null;
  let key;
  try { key = createPrivateKey(readFileSync(path)); } catch { return null; }
  if (key.asymmetricKeyType !== "ec" || key.asymmetricKeyDetails?.namedCurve !== "prime256v1") return null;
  const origin = environment === "development" ? "https://api.sandbox.push.apple.com" : "https://api.push.apple.com";
  const encode = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
  let authorization, issuedAt = 0;
  return (token) => new Promise((resolve, reject) => {
    const now = Math.floor(Date.now() / 1000);
    if (now - issuedAt >= 2700) {
      const claims = `${encode({ alg: "ES256", kid })}.${encode({ iss: team, iat: now })}`;
      authorization = `bearer ${claims}.${sign("sha256", Buffer.from(claims), {
        key, dsaEncoding: "ieee-p1363",
      }).toString("base64url")}`;
      issuedAt = now;
    }
    const client = connect(origin);
    const fail = () => { client.destroy(); reject(new Error("apns_request_failed")); };
    client.once("error", fail);
    client.setTimeout(8000, fail);
    const request = client.request({ ":method": "POST", ":path": "/3/device/" + token,
      authorization, "apns-topic": "app.espa2.dev", "apns-push-type": "background",
      "apns-priority": "5", "apns-collapse-id": "espa-weixin", "apns-expiration": String(now + 3600) });
    let status;
    request.on("response", (headers) => { status = headers[":status"]; });
    request.once("error", fail);
    request.on("data", () => {});
    request.once("end", () => { client.close(); if (status === 200) resolve(); else fail(); });
    request.end(JSON.stringify({ aps: { "content-available": 1 }, espa_weixin: 1 }));
  });
}

function randomWechatUin() {
  return Buffer.from(String(randomBytes(4).readUInt32BE(0)), "utf8").toString("base64");
}

function ilinkHeaders(botToken) {
  const headers = {
    "Content-Type": "application/json",
    "iLink-App-ClientVersion": "1",
  };
  if (botToken) {
    headers.AuthorizationType = "ilink_bot_token";
    headers.Authorization = `Bearer ${botToken}`;
    headers["X-WECHAT-UIN"] = randomWechatUin();
  }
  return headers;
}

function utf8Bytes(text) {
  return Buffer.byteLength(String(text || ""), "utf8");
}

function parseCommand(text) {
  const trimmed = text.trim();
  const split = trimmed.search(/\s/);
  return { cmd: (split < 0 ? trimmed : trimmed.slice(0, split)).toLowerCase(),
    arg: split < 0 ? "" : trimmed.slice(split + 1).trim() };
}

function isApiSuccess(data) {
  const retOk = data.ret === undefined || data.ret === 0;
  const errOk = data.errcode === undefined || data.errcode === 0;
  return retOk && errOk;
}

function normalizePersistedState(raw) {
  const obj = raw && typeof raw === "object" ? raw : {};
  const config = obj.config && typeof obj.config === "object" ? obj.config : {};
  const sessions = obj.sessions && typeof obj.sessions === "object" ? obj.sessions : {};
  return {
    bot_token: typeof obj.bot_token === "string" ? obj.bot_token : "",
    baseurl: typeof obj.baseurl === "string" && obj.baseurl ? obj.baseurl : DEFAULT_BASE_URL,
    ilink_bot_id: typeof obj.ilink_bot_id === "string" ? obj.ilink_bot_id : "",
    ilink_user_id: typeof obj.ilink_user_id === "string" ? obj.ilink_user_id : "",
    get_updates_buf: typeof obj.get_updates_buf === "string" ? obj.get_updates_buf : "",
    seen: Array.isArray(obj.seen) ? obj.seen.filter(key => typeof key === "string" && /^[0-9a-f]{64}$/.test(key)).slice(-256) : [],
    lastInference: Object.hasOwn(replySource, obj.lastInference?.device) ? obj.lastInference : null,
    phone: obj.phone?.device && obj.phone?.workspaceId && obj.phone?.model
      ? { ...obj.phone, jobs: Array.isArray(obj.phone.jobs) ? obj.phone.jobs : [],
        history: Array.isArray(obj.phone.history) ? obj.phone.history : [],
        seen: Array.isArray(obj.phone.seen) ? obj.phone.seen : [],
        contextVersion: Number.isSafeInteger(obj.phone.contextVersion) ? obj.phone.contextVersion : 0 }
      : null,
    saved_at: typeof obj.saved_at === "string" ? obj.saved_at : "",
    config: {
      enabled: config.enabled !== false,
      botId: typeof config.botId === "string" ? config.botId : "",
      modelId: typeof config.modelId === "string" ? config.modelId : "",
      ownerOnly: config.ownerOnly !== false,
    },
    sessions,
  };
}

export function createWeixinIlinkService({
  stateDir,
  hostPort = 39771,
  token,
  getCatalog,
  notifyPhone = null, inspect, prefix, localText, assertPublic,
  fetchImpl = globalThis.fetch,
  log = (...args) => console.log("[weixin-ilink]", ...args),
}) {
  const stateFile = join(stateDir, "ilink-weixin.json");
  let state = loadState();
  let pollAbort = null;
  let pollTask = null;
  let loginAbort = null;
  let loginGeneration = 0;
  let qrState = { status: "idle", qrcode: "", url: "", updatedAt: "", error: null };
  let lastError = null;
  const userQueues = new Map();
  let phoneLease = null;
  let phoneSending = false;
  let lastPhoneWakeAt = null;

  function modelMessages(messages) {
    return messages.map(({ role, content }) => ({ role, content: localText(content) }));
  }

  function renewConversation(session) {
    session.conversationId = "ilink-" + randomUUID();
    session.summary = "";
    session.messages = [];
    session.compactionCount = 0;
  }

  function truncateText(text, limit = MAX_MESSAGE_CHARS) {
    const value = String(text || "");
    if (value.length <= limit) return value;
    return (prefix?.(value, limit) ?? value.slice(0, limit)) + "\n…（内容过长，已截断）";
  }

  function loadState() {
    if (!existsSync(stateFile)) return normalizePersistedState(null);
    try {
      return normalizePersistedState(JSON.parse(readFileSync(stateFile, "utf8")));
    } catch {
      return normalizePersistedState(null);
    }
  }

  function saveState() {
    mkdirSync(dirname(stateFile), { recursive: true });
    const tmp = `${stateFile}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(state, null, 2), { mode: 0o600 });
    renameSync(tmp, stateFile);
  }

  function claimMessage(message) {
    const identity = message.client_id || [message.seq, message.create_time_ms, message.context_token];
    const key = createHash("sha256").update(JSON.stringify([
      state.ilink_bot_id, state.ilink_user_id, message.from_user_id, identity,
    ])).digest("hex");
    if (state.seen.includes(key)) return false;
    // A repeated update after restart may already have reached the recipient.
    state.seen = [...state.seen, key].slice(-256);
    saveState();
    return true;
  }

  async function resolveCatalog() {
    const catalog = await getCatalog();
    const bots = Array.isArray(catalog?.bots) ? catalog.bots.filter((b) => !b.archived) : [];
    const models = Array.isArray(catalog?.models) ? catalog.models : [];
    const defaultBot =
      (state.config.botId && bots.find((b) => b.id === state.config.botId)) ||
      bots.find((b) => b.name === "Chief") ||
      bots[0] ||
      null;
    const defaultModel =
      (state.config.modelId && models.find((m) => m.id === state.config.modelId)) ||
      models.find((m) => String(m.id).includes("qwen3.8")) ||
      models[0] ||
      null;
    return {
      workspaceId: catalog?.workspaceId || "",
      bots,
      models,
      defaultBot,
      defaultModel,
    };
  }

  function target(session, catalogInfo) {
    const bot = catalogInfo.bots.find(b => b.id === session.botId) ?? catalogInfo.defaultBot;
    const model = catalogInfo.models.find(m => m.id === session.modelId) ?? catalogInfo.defaultModel;
    return { bot, model };
  }

  function getUserSession(userId, catalogInfo) {
    // Old records keyed only by sender have no verifiable account or workspace scope.
    const key = createHash("sha256").update(JSON.stringify([
      state.ilink_bot_id, state.ilink_user_id, catalogInfo.workspaceId, userId,
    ])).digest("hex");
    let session = state.sessions[key];
    if (!session || typeof session !== "object") {
      session = {
        botId: "",
        modelId: "",
        summary: "",
        messages: [],
        compactionCount: 0,
        updatedAt: "",
      };
      state.sessions[key] = session;
    }
    if (!Array.isArray(session.messages)) session.messages = [];
    if (typeof session.summary !== "string") session.summary = "";
    if (typeof session.compactionCount !== "number") session.compactionCount = 0;

    const { bot, model } = target(session, catalogInfo);
    if (!session.conversationId || session.activeBot !== bot?.id || session.activeModel !== model?.id) {
      renewConversation(session);
      session.activeBot = bot?.id;
      session.activeModel = model?.id;
    }
    return { session, bot, model };
  }

  function sessionBytes(session) {
    let total = utf8Bytes(session.summary);
    for (const m of session.messages) total += utf8Bytes(m.content);
    return total;
  }

  function budgetForModel(model) {
    const rawLimit = model?.turnLimits?.maxInputBytes;
    if (typeof rawLimit === "number" && Number.isFinite(rawLimit) && rawLimit > 0) {
      return Math.max(8_000, Math.min(48_000, Math.floor(rawLimit * 0.65)));
    }
    return DEFAULT_CONTEXT_BUDGET_BYTES;
  }

  async function callLocalChat({ workspaceId, botId, modelId, conversationId, messages }) {
    const body = {
      workspaceId,
      requestId: randomUUID(),
      conversationId,
      modelId,
      ...(botId ? { botId } : {}),
      messages: modelMessages(messages),
      localActions: [],
      thinkingEnabled: false,
    };
    const res = await fetchImpl(`http://127.0.0.1:${hostPort}/__dapa/native/v1/local-chat`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${token}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(150_000),
    });
    if (!res.ok) {
      const err = new Error(res.status === 413 ? "context_limit" : "local_chat_failed");
      err.status = res.status;
      err.code = res.status === 413 ? "context_limit" : undefined;
      throw err;
    }
    const reader = res.body.getReader();
    const decoder = new TextDecoder();
    let buf = "";
    let answer = "", complete = false;
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      buf += decoder.decode(value, { stream: true });
      let idx;
      while ((idx = buf.indexOf("\n")) !== -1) {
        const line = buf.slice(0, idx).trim();
        buf = buf.slice(idx + 1);
        if (!line) continue;
        let evt;
        try {
          evt = JSON.parse(line);
        } catch { throw new Error("local_chat_malformed"); }
        if (evt.type === "delta" && typeof evt.text === "string") {
          answer = evt.replace ? evt.text : answer + evt.text;
        } else if (evt.type === "done") {
          if (typeof evt.answer === "string") answer = evt.answer;
          complete = !evt.finishReason || evt.finishReason === "stop";
        } else if (evt.type === "error") {
          const msg = evt.message || evt.error || "local_chat_error";
          const err = new Error("local_chat_failed");
          if (msg === "context_limit") err.code = "context_limit";
          throw err;
        }
      }
    }
    if (!complete || buf.trim()) throw new Error("local_chat_incomplete");
    return answer.trim();
  }

  async function compactSession(session, catalogInfo, bot, model, keepCount, verify) {
    if (!model || !catalogInfo.workspaceId) return false;
    const splitAt = Math.max(0, session.messages.length - keepCount);
    const older = splitAt > 0 ? session.messages.slice(0, splitAt) : session.messages.slice();
    if (!older.length && !session.summary) return false;

    const transcript = older
      .map((m) => `${m.role === "user" ? "用户" : "助手"}: ${truncateText(m.content, 1200)}`)
      .join("\n");
    const prompt = [
      "请把以下对话内容压缩成一段简明中文“前情提要”（不超过 500 字），保留关键事实、用户偏好、明确要求和尚未完成的事项，不要寒暄或编造：",
      session.summary ? `【已有摘要】\n${session.summary}` : "",
      transcript ? `【新增对话】\n${transcript}` : "",
    ]
      .filter(Boolean)
      .join("\n\n");

    const summary = await callLocalChat({
      workspaceId: catalogInfo.workspaceId,
      botId: bot?.id || null,
      modelId: model.id,
      conversationId: `ilink-compact-${randomUUID()}`,
      messages: [{ role: "user", content: prompt }],
    }).catch(() => null);
    await verify();
    if (!summary) return false;
    session.summary = truncateText(summary, 1500);
    session.messages = splitAt > 0 ? session.messages.slice(splitAt) : [];
    session.compactionCount = (session.compactionCount || 0) + 1;
    session.updatedAt = new Date().toISOString();
    saveState();
    return true;
  }

  function matchByIndexOrName(items, query, getLabel) {
    const trimmed = query.trim();
    if (!trimmed) return null;
    if (/^\d+$/.test(trimmed)) {
      const idx = Number(trimmed) - 1;
      if (idx >= 0 && idx < items.length) return items[idx];
    }
    const lower = trimmed.toLowerCase();
    return (
      items.find((item) => getLabel(item).toLowerCase() === lower || String(item.id).toLowerCase() === lower) ||
      items.find((item) => getLabel(item).toLowerCase().includes(lower) || String(item.id).toLowerCase().includes(lower)) ||
      null
    );
  }

  async function replyScope(userId, current) {
    const catalogInfo = await resolveCatalog();
    if (!current()) throw new Error("weixin_scope_changed");
    const { session, bot, model } = getUserSession(userId, catalogInfo);
    const { conversationId } = session;
    const botId = bot?.id, modelId = model?.id;
    async function verify() {
      if (!current()) throw new Error("weixin_scope_changed");
      const fresh = await resolveCatalog();
      const selected = target(session, fresh);
      if (!current() || fresh.workspaceId !== catalogInfo.workspaceId || session.conversationId !== conversationId ||
          selected.bot?.id !== botId || selected.model?.id !== modelId) throw new Error("weixin_scope_changed");
    }
    return { catalogInfo, session, bot, model, verify };
  }

  async function handleCommand(userId, rawText, current = () => true) {
    const { cmd, arg } = parseCommand(rawText);
    const { catalogInfo, session, bot, model, verify } = await replyScope(userId, current);

    if (cmd === "/help" || cmd === "/h" || cmd === "/菜单") {
      return [
        "可用指令：",
        "/new — 清空上下文，开启全新对话",
        "/status — 查看推理设备、最近推理、模型与上下文占用",
        "/compact — 立即将早期对话压缩为前情提要",
        "/bot — 列出本地助手；/bot <编号或名称> 切换助手",
        "/model — 列出本地模型；/model <编号或名称> 切换模型",
        "/help — 显示此帮助",
      ].join("\n");
    }

    if (cmd === "/new" || cmd === "/reset" || cmd === "/clear") {
      renewConversation(session);
      session.updatedAt = new Date().toISOString();
      saveState();
      return `已开启新对话，上下文已清空。\n当前助手：${bot?.name || "默认"} · 模型：${model?.name || model?.id || "未配置"}`;
    }

    if (cmd === "/status") {
      const bytes = sessionBytes(session);
      const budget = budgetForModel(model);
      const pct = Math.min(100, Math.round((bytes / budget) * 100));
      return [
        "当前推理设置：配对 Mac",
        ...(userId === state.ilink_user_id ? [lastInferenceLine()] : []),
        `当前助手：${bot?.name || "无"}`,
        `当前模型：${model?.name || model?.id || "无"}`,
        `保留原文：${session.messages.length} 条（${Math.round(userId ? bytes : 0)} 字节，约占自动压缩阈值 ${pct}%）`,
        `前情提要：${session.summary ? `已启用（${session.summary.length} 字，累计压缩 ${session.compactionCount || 0} 次）` : "暂无"}`,
      ].join("\n");
    }

    if (cmd === "/compact" || cmd === "/压缩") {
      if (!session.messages.length && !session.summary) {
        return "当前还没有对话历史，无需压缩。";
      }
      const ok = await compactSession(session, catalogInfo, bot, model, 2, verify);
      if (!ok) return "上下文压缩失败，当前对话仍保留。";
      return `已完成上下文压缩（保留最近 ${session.messages.length} 条原文）。\n\n前情提要：\n${session.summary}`;
    }

    if (cmd === "/bot") {
      if (!catalogInfo.bots.length) return "当前工作区没有可用的本地助手。";
      if (!arg) {
        const lines = catalogInfo.bots.map((b, i) => `${i + 1}. ${b.name}${b.id === bot?.id ? "（当前）" : ""}`);
        return `可用本地助手（发送 /bot 编号 或 /bot 名称 切换）：\n${lines.join("\n")}`;
      }
      const picked = matchByIndexOrName(catalogInfo.bots, arg, (b) => b.name || "");
      if (!picked) return `未找到匹配的助手「${arg}」。发送 /bot 查看列表。`;
      if (bot?.id !== picked.id) renewConversation(session);
      session.botId = picked.id;
      session.updatedAt = new Date().toISOString();
      saveState();
      return `已切换助手为：${picked.name}`;
    }

    if (cmd === "/model") {
      if (!catalogInfo.models.length) return "当前没有可用的本地模型。";
      if (!arg) {
        const lines = catalogInfo.models.map((m, i) => `${i + 1}. ${m.name || m.id}${m.id === model?.id ? "（当前）" : ""}`);
        return `可用模型（发送 /model 编号 或 /model 名称 切换）：\n${lines.join("\n")}`;
      }
      const picked = matchByIndexOrName(catalogInfo.models, arg, (m) => m.name || m.id || "");
      if (!picked) return `未找到匹配的模型「${arg}」。发送 /model 查看列表。`;
      if (model?.id !== picked.id) renewConversation(session);
      session.modelId = picked.id;
      session.updatedAt = new Date().toISOString();
      saveState();
      return `已切换模型为：${picked.name || picked.id}`;
    }

    return null;
  }

  async function askDapaWithContextProtection(userId, userText, current = () => true) {
    const { catalogInfo, session, bot, model, verify } = await replyScope(userId, current);
    if (!catalogInfo.workspaceId || !model) {
      throw new Error("本机 ESPA 尚未准备好可用模型，请先在 Mac 端下载或启动模型。");
    }

    const budget = budgetForModel(model);
    let compactedNotice = "";
    if (session.messages.length >= 6 && sessionBytes(session) > budget * 0.72) {
      const ok = await compactSession(session, catalogInfo, bot, model, RECENT_KEEP_MESSAGES, verify);
      if (ok) compactedNotice = "\n\n（已自动精简早期对话为前情提要，发送 /new 可开启全新对话）";
    }

    const clippedUserText = truncateText(userText, MAX_MESSAGE_CHARS);
    let workingHistory = session.messages.slice();
    let workingSummary = session.summary;

    for (let attempt = 0; attempt < 4; attempt++) {
      if (attempt) await verify();
      const requestMessages = [];
      if (workingSummary) {
        requestMessages.push(
          { role: "user", content: `[前情提要：以下为早期对话摘要]\n${workingSummary}` },
          { role: "assistant", content: "收到，我已了解以上背景，请继续。" },
        );
      }
      requestMessages.push(...workingHistory, { role: "user", content: clippedUserText });

      try {
        const answer = await callLocalChat({
          workspaceId: catalogInfo.workspaceId,
          botId: bot?.id || null,
          modelId: model.id,
          conversationId: session.conversationId,
          messages: requestMessages,
        });
        await verify();
        const finalAnswer = answer || "（未生成有效回复）";
        session.summary = workingSummary;
        session.messages = [
          ...workingHistory,
          { role: "user", content: clippedUserText },
          { role: "assistant", content: truncateText(finalAnswer, MAX_MESSAGE_CHARS) },
        ].slice(-MAX_STORED_MESSAGES);
        session.updatedAt = new Date().toISOString();
        saveState();
        return finalAnswer + compactedNotice;
      } catch (err) {
        const isContextLimit = err.code === "context_limit" || err.message === "context_limit" || err.status === 413;
        if (!isContextLimit || attempt === 3) throw err;
        if (workingHistory.length > 2) {
          workingHistory = workingHistory.slice(Math.ceil(workingHistory.length / 2));
        } else if (workingHistory.length > 0) {
          workingHistory = [];
        } else if (workingSummary) {
          workingSummary = "";
        } else {
          throw err;
        }
        compactedNotice = "\n\n（当前输入接近模型窗口上限，已自动裁剪早期历史后完成回答）";
      }
    }
    throw new Error("上下文超限，请发送 /new 开启新对话。");
  }

  async function sendWechatText(toUserId, contextToken, text) {
    if (!state.bot_token || !state.config.enabled || !toUserId ||
        (state.config.ownerOnly && state.ilink_user_id !== toUserId)) throw new Error("not_authenticated");
    // No local card is available to authorize private fields. Check the complete assembled answer.
    assertPublic(text);
    const base = state.baseurl || DEFAULT_BASE_URL;
    const payload = {
      msg: {
        from_user_id: "",
        to_user_id: toUserId,
        client_id: randomUUID(),
        message_type: 2,
        message_state: 2,
        ...(contextToken ? { context_token: contextToken } : {}),
        item_list: [{ type: 1, text_item: { text } }],
      },
      base_info: { channel_version: CHANNEL_VERSION },
    };
    if (inspect) log("Outbound", inspect({ recipient: toUserId, text }, "toolArguments"));
    const res = await fetchImpl(`${base}/ilink/bot/sendmessage`, {
      method: "POST",
      headers: ilinkHeaders(state.bot_token),
      body: JSON.stringify(payload),
      signal: AbortSignal.timeout(15_000),
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok || !isApiSuccess(data)) {
      throw new Error("weixin_delivery_uncertain");
    }
    return data;
  }

  function taggedAnswer(text, device) {
    return `${text}\n\n推理设备 · ${replySource[device]}`;
  }

  function lastInferenceLine() {
    const source = replySource[state.lastInference?.device];
    return source ? `最近一次成功回复的推理设备：${source}` : "最近一次成功回复的推理设备：暂无记录";
  }

  function recordInference(device) {
    state.lastInference = { device };
    saveState();
  }

  function handlePhoneCommand(phone, text) {
    const { cmd } = parseCommand(text);
    const model = phone.model.name || "未配置";
    switch (cmd) {
      case "/help": case "/h": case "/菜单":
        return ["iPhone 模式指令",
          "/new — 清空上下文并开启新对话",
          "/status — 查看推理设备、上次回复来源、模型和队列",
          "/compact — 只保留最近一轮上下文",
          "/model — 查看所选 iPhone 模型",
          "/bot — 查看当前助手",
          "/help — 显示帮助"].join("\n");
      case "/new": case "/reset": case "/clear":
        phone.history = [];
        phone.contextVersion++;
        return ["已开启新对话，上下文已清空。", phone.jobs.length ? "之前已排队的任务仍会完成。" : ""]
          .filter(Boolean).join("\n");
      case "/status":
        return ["当前推理设置：iPhone 本机", lastInferenceLine(),
          `当前模型：${model}`, `待处理：${phone.jobs.length} 条`,
          `锁屏推送：${notifyPhone && phone.pushToken ? "已配置，唤醒由 iOS 调度" : "未配置"}`].join("\n");
      case "/compact": case "/压缩":
        phone.history = phone.history.slice(-2);
        return phone.history.length ? "已保留最近一轮对话。" : "当前没有对话历史。";
      case "/model":
        return `当前模型：${model}\n可在 iPhone 的 ESPA「微信连接」中更换模型。`;
      case "/bot":
        return "当前助手：iPhone 本机文字助手。Mac 工作台的 Bot 和工具在 Mac 模式中使用。";
      default: return null;
    }
  }

  function dropPhone() {
    state.phone = null;
    phoneLease = null;
    lastPhoneWakeAt = null;
  }

  function prunePhone(phone) {
    const jobs = phone.jobs.filter((job) => job.createdAt > Date.now() - PHONE_TTL_MS);
    if (jobs.length !== phone.jobs.length) {
      if (!jobs.some((job) => job.id === phoneLease?.jobId)) phoneLease = null;
      phone.jobs = jobs;
      saveState();
    }
  }

  function phoneStatus(device, workspaceId) {
    const phone = state.phone;
    if (phone) prunePhone(phone);
    const own = phone?.device === device && phone.workspaceId === workspaceId;
    return { connected: Boolean(state.bot_token), enabled: state.config.enabled,
      polling: Boolean(pollTask), qr: { status: qrState.status, url: qrState.url },
      phoneActive: Boolean(own), otherPhoneActive: Boolean(phone && !own),
      modelID: own ? phone.model.id : null, pending: own ? phone.jobs.length : 0,
      deliveryUncertain: Boolean(own && phone.jobs[0]?.sending && !phoneSending),
      pushEnabled: Boolean(own && notifyPhone && phone.pushToken) };
  }

  async function handlePhone(workspaceId, device, operation, input, model) {
    if (operation === "weixin.status") return phoneStatus(device, workspaceId);
    if (operation === "weixin.login") {
      if (!state.bot_token && !["wait", "scaned"].includes(qrState.status)) await startLogin();
      return phoneStatus(device, workspaceId);
    }
    if (operation === "weixin.enablePhone") {
      if (!state.bot_token || !state.ilink_user_id) throw phoneError(409, "weixin_binding_required");
      if (state.phone && (state.phone.device !== device || state.phone.workspaceId !== workspaceId)) {
        throw phoneError(409, "weixin_other_phone_active");
      }
      state.phone ??= { device, workspaceId, model, jobs: [], history: [], seen: [], contextVersion: 0 };
      if (state.phone.model.id !== model.id) {
        phoneLease = null;
        state.phone.history = [];
        state.phone.contextVersion++;
      }
      state.phone.model = model;
      saveState();
      return phoneStatus(device, workspaceId);
    }
    const phone = state.phone;
    if (!phone || phone.device !== device || phone.workspaceId !== workspaceId) {
      if (operation === "weixin.next") return null;
      throw phoneError(409, "weixin_phone_not_active");
    }
    prunePhone(phone);
    if (operation === "weixin.useMac") {
      if (phone.jobs.length || phoneSending) throw phoneError(409, "weixin_jobs_pending");
      dropPhone();
      saveState();
      return phoneStatus(device, workspaceId);
    }
    if (operation === "weixin.discardUncertain") {
      if (phone.jobs[0]?.sending && !phoneSending) {
        phone.jobs.shift();
        saveState();
        wakePhone(phone);
      }
      return phoneStatus(device, workspaceId);
    }
    if (operation === "weixin.registerPush") {
      if (!/^[0-9a-f]{32,512}$/.test(input.token ?? "")) throw phoneError(400, "invalid_push_token");
      phone.pushToken = input.token;
      saveState();
      wakePhone(phone);
      return phoneStatus(device, workspaceId);
    }
    const job = phone.jobs[0];
    if (operation === "weixin.next") {
      if (!job || job.sending || !state.config.enabled || !state.bot_token) return null;
      if (phoneLease?.expires > Date.now()) return null;
      const lease = randomUUID();
      phoneLease = { jobId: job.id, lease, expires: Date.now() + 180_000 };
      return { id: job.id, lease, model: phone.model, request: {
        messages: modelMessages([{ role: "system", content: "你是微信里的个人助手。请用简短、清晰的文字回复。" },
        ...(input.short === true || (job.contextVersion ?? 0) !== phone.contextVersion ? [] : phone.history),
        { role: "user", content: job.text }]),
        max_tokens: input.short === true ? 48 : 192,
      } };
    }
    if (!job || job.id !== input.id || phoneLease?.jobId !== job.id ||
        phoneLease.lease !== input.lease || phoneLease.expires <= Date.now()) return { ok: false };
    if (operation === "weixin.releaseJob") {
      phoneLease = null;
      return { ok: true };
    }
    if (operation !== "weixin.complete" || typeof input.answer !== "string" ||
        !input.answer.trim() || utf8Bytes(input.answer) > 16_000) throw phoneError(400, "invalid_weixin_answer");
    if (!state.config.enabled || !state.bot_token || phoneSending) return { ok: false };
    try { assertPublic(input.answer); } catch {
      phone.jobs.shift();
      phoneLease = null;
      saveState();
      wakePhone(phone);
      throw phoneError(403, "weixin_private_reply_blocked");
    }
    phoneSending = true;
    job.sending = true;
    phoneLease = null;
    try {
      saveState();
      const account = state.bot_token;
      await sendWechatText(state.ilink_user_id, job.contextToken, taggedAnswer(input.answer, "iphone"));
      if (state.bot_token === account) state.lastInference = { device: "iphone" };
      if (state.phone === phone) {
        phone.jobs.shift();
        if ((job.contextVersion ?? 0) === phone.contextVersion) {
          phone.history = [...phone.history, { role: "user", content: job.text },
            { role: "assistant", content: input.answer }].slice(-4);
        }
        saveState();
        wakePhone(phone);
      } else if (state.bot_token === account) {
        saveState();
      }
      return { ok: true };
    } catch {
      // A request may have reached WeChat even if its acknowledgment was lost.
      // Keep it blocked until its expiry instead of automatically sending a duplicate.
      throw phoneError(502, "weixin_delivery_uncertain");
    } finally {
      phoneSending = false;
    }
  }

  function wakePhone(phone) {
    if (!notifyPhone || !phone.pushToken || !phone.jobs[0] || phone.jobs[0].sending ||
        Date.now() - (lastPhoneWakeAt ?? 0) < 20 * 60_000) return;
    lastPhoneWakeAt = Date.now();
    void notifyPhone(phone.pushToken).catch(() => log("APNs wake request failed"));
  }

  function enqueuePhoneMessage(phone, m) {
    if (m.message_type !== 1 || !state.ilink_user_id || m.from_user_id !== state.ilink_user_id) return;
    const text = (m.item_list || []).filter((item) => item.type === 1 && typeof item.text_item?.text === "string")
      .map((item) => item.text_item.text).join("\n").trim();
    if (!text) return;
    const key = createHash("sha256").update(JSON.stringify([
      m.client_id || null, m.seq || null, m.create_time_ms || null, m.context_token || null, text,
    ])).digest("hex");
    if (phone.seen.includes(key)) return;
    if (inspect) log("Inbound", inspect(text, "message"));
    prunePhone(phone);
    const commandReply = handlePhoneCommand(phone, text);
    phone.seen = [...phone.seen, key].slice(-256);
    if (commandReply !== null) {
      const account = state.bot_token;
      return () => {
        if (state.phone === phone && state.bot_token === account)
          return sendWechatText(m.from_user_id, m.context_token, commandReply);
      };
    }
    if (phone.jobs.length >= PHONE_JOB_LIMIT) return;
    phone.jobs.push({ id: randomUUID(), text: truncateText(text, 2000),
      contextToken: m.context_token, createdAt: Date.now(), contextVersion: phone.contextVersion });
  }

  async function sendTyping(toUserId, contextToken) {
    if (!state.bot_token || !contextToken) return;
    const base = state.baseurl || DEFAULT_BASE_URL;
    await fetchImpl(`${base}/ilink/bot/sendtyping`, {
      method: "POST",
      headers: ilinkHeaders(state.bot_token),
      body: JSON.stringify({
        ilink_user_id: toUserId,
        context_token: contextToken,
        status: 1,
        base_info: { channel_version: CHANNEL_VERSION },
      }),
      signal: AbortSignal.timeout(5_000),
    }).catch(() => {});
  }

  async function processInboundMessage(m, signal) {
    const account = state.bot_token;
    const current = () => !signal.aborted && !state.phone && account && state.bot_token === account && state.config.enabled;
    if (!current() || m.message_type !== 1 || !m.from_user_id) return;

    if (state.config.ownerOnly && m.from_user_id !== state.ilink_user_id) {
      log("Ignored message from non-owner");
      return;
    }

    const text = (m.item_list || [])
      .filter((item) => item.type === 1 && item.text_item?.text)
      .map((item) => item.text_item.text)
      .join("\n")
      .trim();
    if (!text || !claimMessage(m)) return;

    if (inspect) log("Inbound", inspect(text, "message"));
    await sendTyping(m.from_user_id, m.context_token);
    if (!current()) return;
    try {
      let reply = null;
      if (text.startsWith("/")) {
        reply = await handleCommand(m.from_user_id, text, current);
      }
      if (!current()) return;
      if (reply === null) {
        reply = await askDapaWithContextProtection(m.from_user_id, text, current);
        if (!current()) return;
        await sendWechatText(m.from_user_id, m.context_token, taggedAnswer(reply, "mac"));
        if (m.from_user_id === state.ilink_user_id && state.bot_token === account) recordInference("mac");
      } else {
        await sendWechatText(m.from_user_id, m.context_token, reply);
      }
      lastError = null;
    } catch {
      if (!current()) return;
      lastError = "微信回复未确认。请在本机检查隐私内容和发送状态。";
      log("Message handling failed");
    }
  }

  function enqueueUserAction(uid, action) {
    const prev = userQueues.get(uid) || Promise.resolve();
    const channel = pollAbort;
    const next = prev.then(() => {
      if (channel && !channel.signal.aborted) return action();
    }).catch(() => log("Queue failed"));
    userQueues.set(uid, next);
    void next.then(() => { if (userQueues.get(uid) === next) userQueues.delete(uid); });
  }

  function stopPolling() {
    if (pollAbort) {
      pollAbort.abort();
      pollAbort = null;
    }
    pollTask = null;
    phoneLease = null;
  }

  function startPolling() {
    if (pollTask || !state.bot_token || !state.config.enabled) return;
    const abort = new AbortController();
    pollAbort = abort;
    pollTask = (async () => {
      log("Starting iLink getupdates loop...");
      while (!abort.signal.aborted && state.bot_token && state.config.enabled) {
        try {
          const base = state.baseurl || DEFAULT_BASE_URL;
          const res = await fetchImpl(`${base}/ilink/bot/getupdates`, {
            method: "POST",
            headers: ilinkHeaders(state.bot_token),
            body: JSON.stringify({
              get_updates_buf: state.get_updates_buf || "",
              base_info: { channel_version: CHANNEL_VERSION },
            }),
            signal: AbortSignal.any([abort.signal, AbortSignal.timeout(45_000)]),
          });
          if (!res.ok) {
            lastError = `getupdates HTTP ${res.status}`;
            await new Promise((r) => setTimeout(r, 2000));
            continue;
          }
          const data = await res.json();
          if (abort.signal.aborted) break;
          if (data.errcode === -14 || data.ret === -14) {
            lastError = "微信登录凭证已过期，请重新扫码绑定。";
            log("Session expired (-14)");
            state.bot_token = "";
            saveState();
            qrState = { status: "expired", qrcode: "", url: "", updatedAt: new Date().toISOString(), error: lastError };
            break;
          }
          if (!isApiSuccess(data)) {
            lastError = "微信暂不可用。";
            await new Promise((r) => setTimeout(r, 2000));
            continue;
          }
          lastError = null;
          const msgs = Array.isArray(data.msgs) ? data.msgs : [];
          const phone = state.phone;
          const commands = phone ? msgs.map((m) => [m.from_user_id, enqueuePhoneMessage(phone, m)]) : [];
          if (typeof data.get_updates_buf === "string" && data.get_updates_buf !== state.get_updates_buf) {
            state.get_updates_buf = data.get_updates_buf;
            saveState();
          } else if (phone && msgs.length) saveState();
          if (phone) {
            for (const [uid, reply] of commands) if (reply) enqueueUserAction(uid, reply);
            wakePhone(phone);
          } else {
            for (const m of msgs) enqueueUserAction(m.from_user_id || "_default", () => processInboundMessage(m, abort.signal));
          }
        } catch (err) {
          if (abort.signal.aborted) break;
          if (err.name !== "TimeoutError" && err.name !== "AbortError") {
            lastError = "微信暂不可用。";
            log("Poll failed");
            await new Promise((r) => setTimeout(r, 2500));
          }
        }
      }
      if (pollAbort === abort) {
        pollAbort = null;
        pollTask = null;
      }
    })();
  }

  async function startLogin() {
    loginAbort?.abort();
    const myGen = ++loginGeneration;
    const abort = new AbortController();
    loginAbort = abort;

    const res = await fetchImpl(`${DEFAULT_BASE_URL}/ilink/bot/get_bot_qrcode?bot_type=3`, {
      headers: { "iLink-App-ClientVersion": "1" },
      signal: AbortSignal.any([abort.signal, AbortSignal.timeout(15_000)]),
    });
    if (!res.ok) throw new Error(`get_bot_qrcode HTTP ${res.status}`);
    const qr = await res.json();
    if (!qr.qrcode || !qr.qrcode_img_content) {
      throw new Error("invalid_weixin_qr");
    }

    qrState = {
      status: "wait",
      qrcode: qr.qrcode,
      url: qr.qrcode_img_content,
      updatedAt: new Date().toISOString(),
      error: null,
    };

    void (async () => {
      while (!abort.signal.aborted && myGen === loginGeneration) {
        try {
          const statusRes = await fetchImpl(
            `${DEFAULT_BASE_URL}/ilink/bot/get_qrcode_status?qrcode=${encodeURIComponent(qr.qrcode)}`,
            {
              headers: { "iLink-App-ClientVersion": "1" },
              signal: AbortSignal.any([abort.signal, AbortSignal.timeout(40_000)]),
            },
          );
          if (!statusRes.ok) {
            await new Promise((r) => setTimeout(r, 1500));
            continue;
          }
          const statusData = await statusRes.json();
          if (myGen !== loginGeneration || abort.signal.aborted) break;
          if (statusData.status === "confirmed") {
            stopPolling();
            dropPhone();
            state.lastInference = null;
            state.bot_token = statusData.bot_token || "";
            state.baseurl = statusData.baseurl || DEFAULT_BASE_URL;
            state.ilink_bot_id = statusData.ilink_bot_id || "";
            state.ilink_user_id = statusData.ilink_user_id || "";
            state.get_updates_buf = "";
            state.saved_at = new Date().toISOString();
            state.config.enabled = true;
            saveState();
            qrState = {
              status: "confirmed",
              qrcode: qr.qrcode,
              url: qr.qrcode_img_content,
              updatedAt: new Date().toISOString(),
              error: null,
            };
            lastError = null;
            startPolling();
            break;
          }
          if (statusData.status === "expired") {
            qrState = {
              status: "expired",
              qrcode: qr.qrcode,
              url: qr.qrcode_img_content,
              updatedAt: new Date().toISOString(),
              error: "二维码已过期，请点击刷新二维码。",
            };
            break;
          }
          if (statusData.status && statusData.status !== qrState.status) {
            qrState = {
              ...qrState,
              status: statusData.status,
              updatedAt: new Date().toISOString(),
            };
          }
          await new Promise((r) => setTimeout(r, 1000));
        } catch (err) {
          if (abort.signal.aborted || myGen !== loginGeneration) break;
          if (err.name !== "TimeoutError" && err.name !== "AbortError") {
            qrState = { ...qrState, error: "微信登录未完成。", updatedAt: new Date().toISOString() };
            await new Promise((r) => setTimeout(r, 2000));
          }
        }
      }
    })();

    return qrState;
  }

  function logout() {
    loginGeneration++;
    loginAbort?.abort();
    loginAbort = null;
    stopPolling();
    dropPhone();
    state.lastInference = null;
    state.bot_token = "";
    state.ilink_bot_id = "";
    state.ilink_user_id = "";
    state.get_updates_buf = "";
    state.saved_at = "";
    saveState();
    qrState = { status: "idle", qrcode: "", url: "", updatedAt: new Date().toISOString(), error: null };
    lastError = null;
  }

  function updateConfig(patch = {}) {
    const previous = JSON.stringify(state.config);
    if (typeof patch.enabled === "boolean") state.config.enabled = patch.enabled;
    if (typeof patch.botId === "string") state.config.botId = patch.botId;
    if (typeof patch.modelId === "string") state.config.modelId = patch.modelId;
    if (typeof patch.ownerOnly === "boolean") state.config.ownerOnly = patch.ownerOnly;
    if (JSON.stringify(state.config) !== previous) stopPolling();
    saveState();
    if (state.config.enabled && state.bot_token) startPolling();
    else stopPolling();
  }

  async function statusPayload() {
    const catalogInfo = await resolveCatalog().catch(() => ({
      workspaceId: "",
      bots: [],
      models: [],
      defaultBot: null,
      defaultModel: null,
    }));
    return {
      connected: Boolean(state.bot_token),
      enabled: state.config.enabled,
      polling: Boolean(pollTask),
      lastError,
      qr: qrState,
      account: {
        ilink_bot_id: state.ilink_bot_id,
        ilink_user_id: state.ilink_user_id,
        baseurl: state.baseurl,
        saved_at: state.saved_at,
      },
      config: {
        enabled: state.config.enabled,
        botId: state.config.botId || catalogInfo.defaultBot?.id || "",
        modelId: state.config.modelId || catalogInfo.defaultModel?.id || "",
        ownerOnly: state.config.ownerOnly,
      },
      bots: catalogInfo.bots.map((b) => ({ id: b.id, name: b.name })),
      models: catalogInfo.models.map((m) => ({ id: m.id, name: m.name || m.id })),
      sessionsCount: Object.keys(state.sessions).length,
      commands: ["/help", "/new", "/status", "/compact", "/bot", "/model"],
    };
  }

  return {
    start: () => startPolling(),
    close: () => {
      loginGeneration++;
      loginAbort?.abort();
      stopPolling();
    },
    startLogin,
    logout,
    updateConfig,
    handlePhone,
    revokePhone(device) {
      if (state.phone?.device === device) {
        dropPhone();
        state.config.enabled = false;
        stopPolling();
        saveState();
      }
    },
    statusPayload,
    handleCommand,
    askDapaWithContextProtection,
  };
}
