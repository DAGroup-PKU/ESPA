// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { spawn } from "node:child_process";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { join } from "node:path";

const string = { type: "string" };
const integer = { type: "integer" };
const choice = (...items) => ({ type: "string", enum: items });
const provider = choice("outlook", "google");
function tool(description, properties, required = Object.keys(properties)) {
  return { description, parameters: { type: "object", properties, required, additionalProperties: false } };
}
const period = { start: string, end: string };
export const meetingManagement = {
  tencent_meeting_list: tool("List Tencent meetings without knowing their IDs. Includes pending and recent ended meetings by default. Optional time range and filter.", { status: choice("all","pending","ended"), ...period }, []),
  tencent_meeting_update: tool("Reschedule an existing Tencent meeting by exact ID.", { meeting_id: string, ...period }),
  tencent_meeting_cancel: tool("Cancel a single non-recurring Tencent meeting by exact ID.", { meeting_id: string }),
  tencent_meeting_invite: tool("Add a Tencent meeting invitee by Tencent open_id or registered email. Some personal accounts only support open_id.", { meeting_id: string, email: string, open_id: string }, ["meeting_id"]),
};
export const cloudCalendar = {
  cloud_calendar_list: tool("List events directly from the user's default Outlook calendar or primary Google calendar in an ISO time interval.", { provider, ...period }),
  cloud_calendar_create: tool("Create an event in Outlook or Google Calendar, synced to clients of that account.", { provider, title: string, ...period }),
  cloud_calendar_update: tool("Reschedule a cloud calendar event by the exact provider event ID returned by list.", { provider, event_id: string, ...period }),
  cloud_calendar_delete: tool("Delete an event from its cloud calendar by exact provider event ID.", { provider, event_id: string }),
};
export const mailTools = {
  mail_send: tool("Send email using the account configured in this conversation. ESPA reviews the complete message before sending. The local host privately captures inline mailbox credentials. An empty body is valid.", {to:string, subject:string, body:string}, ["to","subject"]),
  tencent_meeting_email_invite: tool("Send the verified Tencent join link from the configured mailbox. Requires email and Tencent Meeting.", { meeting_id: string, email: string }),

};
const legacyOutlookTools = {
  outlook_inbox: tool("Read the latest inbox messages from the connected Outlook account.", { count: integer }, []),
  outlook_read: tool("Read one Outlook inbox message by exact ID as plain text.", { event_id: string }),
  outlook_send: tool("Send a plain text Outlook email. Use recipient self for the connected account's own address.", { recipient: string, subject: string, body: string }),
  outlook_schedule: tool("Schedule a plain text email for an ISO 8601 instant. ESPA must be running for delivery.", { recipient: string, subject: string, body: string, send_at: string }),
  outlook_scheduled: tool("Check the status of outgoing mail submitted through ESPA.", {}),
};
export const desktopTools = {
  wechat_find_contact: tool("Find a WeChat contact by exact display name or remark in the local WeChat client and verify the chat title. Use for a lookup without sending.", { contact: string }),
  wechat_send_message: tool("Send any combination of text, one attached image, and attached files in one reviewed WeChat delivery. Specify one-based attachment indices from the current selection. Use 文件传输助手 for self and an exact name for another contact. Never supply a local path or split a combined request into separate tool calls.", { contact: { ...string, maxLength: 128 }, text: { ...string, maxLength: 1024 }, image_index:{type:"integer",minimum:1,maximum:4}, file_indices:{type:"array",items:{type:"integer",minimum:1,maximum:6},minItems:1,maxItems:6,uniqueItems:true} }, []),
  windows_apps: tool("List supported visible desktop application windows, IDs and client dimensions for desktop input.", {}),
  windows_open_app: tool("Open or focus a desktop client.", { app: choice("wechat","zoom","notepad","terminal") }),
  windows_click: tool("Click within the specified supported application window using client-relative pixel coordinates.", { window_id: string, x: integer, y: integer }),
  windows_type: tool("Type literal plain text into the specified application window.", { window_id: string, text: string }),
  windows_key: tool("Press one navigation or editing key in the specified application window.", { window_id: string, key: choice("Tab","Enter","Escape","Backspace","Up","Down","Left","Right") }),
  windows_terminal: tool("Run a host terminal diagnostic on the local host.", { command: choice("date","hostname","disk","os","working_directory") }),
};
export function windowsDesktopGuide(enabled, modelTools, disabledTools = [], platform = "windows") {
  const actions = [
    ["windows_open_app", "启动客户端"], ["windows_apps", "查找可见窗口"],
    ["windows_click", "点击"], ["windows_type", "输入文字"], ["windows_key", "按键"],
    ["wechat_find_contact", "按准确名称查找联系人"], ["wechat_send_message", "在一次确认中发送文字、图片和文件并核对回显"],
  ].filter(([name]) => !disabledTools.includes(name)).map(([, label]) => label);
  if (!actions.length) return "";
  const system = platform === "linux" ? "Linux" : "Windows";
  const state = !modelTools ? "操作桌面需要先选择支持工具调用的模型。" :
    enabled ? `本对话「${system} 桌面」已开启。` : `本对话「${system} 桌面」未开启，用户可点击输入框旁的同名开关启用。`;
  return [
    `本机 ESPA 支持通过 ${system} 桌面操作微信（WeChat）客户端，可用功能包括` + actions.join("、") + "。",
    state,
    "用户只说发到微信、发给我的微信时，收件人是文件传输助手。指定其他联系人时使用其完整名字或唯一备注。图片用 image_index，文件用 file_indices，正文用 text。要求一起发送时在同一次 wechat_send_message 中提交全部内容。",
    "询问是否支持时请直接说明客户端操作方式及当前开关状态。启动、点击、输入和按键需要用户逐次确认。",
    "请登录电脑微信。在 ESPA 的发送卡片核对收件人、正文和附件；确认后工具才切换到客户端。发送请求直接使用统一发送工具，无需预先打开客户端或查找联系人。",
    !disabledTools.includes("wechat_send_message") && "已启用桌面并明确要求发送时，知道联系人和正文即可直接调用 wechat_send_message。保留正文换行，一次提交整条消息。ESPA 会展示发送确认卡，无需在对话里重复询问。工具异常时停止，不要改用通用按键重发。",
  ].filter(Boolean).join("");
}
export const windowsDefinitions = { ...meetingManagement, ...cloudCalendar, ...mailTools, ...desktopTools };

export const weChatRetry = /^(?:(?:我?已(?:经)?(?:开启|打开|启用)(?:了)?[，,。\s]*)?(?:请|帮我)?(?:重试(?:一下)?|再试(?:试|一[次下])?|重新试(?:一[次下])?|重新发送)|retry|try again)[。.!！]?$/i;

export function weChatFollowupText(request) {
  const command = /^(?:请|帮我)?(?:并且|并|再|另外|顺便|接着|然后|也)?(?:给[他她]|给对方)?(?:再)?(?:发送|发)(?:给[他她]|给对方)?(?:一条(?:消息)?|一句(?:话)?)?\s*([：:]?)\s*([\s\S]+)$/u.exec(request.trim());
  if (!command) return;
  const body = command[2];
  const quotes = {"“":"”", "‘":"’", "「":"」", "『":"』", '"':'"', "'":"'"};
  const close = quotes[body[0]];
  if (!close) return command[1] ? body : undefined;
  const end = body.indexOf(close,1);
  if (end > 0 && /^[。.!！]?$/.test(body.slice(end+1))) return body.slice(1,end);
}

export function requestedWeChatImage(messages) {
  let index = messages.length - 1;
  while (index >= 2 && messages[index].role === "user" && typeof messages[index].content === "string" &&
         weChatRetry.test(messages[index].content.trim())) {
    const last = messages[index-1];
    if (last.role !== "assistant" || typeof last.content !== "string" ||
        !/未开启|未启用|未打开|没有可用的微信发送工具|没有唯一且可读的精确联系人|未找到唯一的精确匹配|未点击发送/.test(last.content) ||
        /已发送|已尝试发送|结果待核实|发送结果未知/.test(last.content)) return null;
    index -= 2;
  }
  if (messages[index]?.role !== "user" || !Array.isArray(messages[index].content)) return null;
  const parts = messages[index].content;
  const text = parts.find(p => p.type === "text")?.text?.trim() ?? "";
  // A retry must bind one original attachment to an explicit destination in the same user request.
  const match = /^(?:请)?(?:帮我)?(?:把|将)?(?:这张|这幅|这个|所附的?)?(?:图片|照片|截图|图)(?:直接)?(?:发送|发|转发)(?:给|至|到)(?:我(?:的)?)?微信(.*?)[。！!]?$/u.exec(text);
  if (!match) return null;
  const suffix = match[1].trim();
  let contact = "文件传输助手";
  if (suffix && suffix !== contact) {
    const named = suffix.replace(/^(?:好友|联系人)\s*/u, "");
    const quoted = /^[“「『"]([^”」』"\n]{1,128})[”」』"]$/u.exec(named);
    if (quoted) contact = quoted[1];
    else if (named !== suffix && /^[\p{L}\p{N}]+(?: [\p{L}\p{N}]+)*$/u.test(named)) contact = named;
    else return null;
  }
  const images = parts.filter(p => p.type === "image_url");
  if (images.length !== 1) return null;
  return {image:images[0].image_url.url, contact};
}
export const weChatMessageArgsError = "请核对微信联系人名称（最多 128 个字符）、消息正文（最多 1024 个字符，可换行）及所选附件。";
const email = /^[^\s@,;<>]+@[^\s@,;<>]+\.[^\s@,;<>]+$/;
export function validWindowsArgs(name, args) {
  const s = (windowsDefinitions[name] ?? legacyOutlookTools[name])?.parameters;
  if (!s || !args || typeof args !== "object" || Array.isArray(args) || !s.required.every(k => Object.hasOwn(args,k))) return false;
  for (const [key,value] of Object.entries(args)) {
    const spec = s.properties[key];
    if (!Object.hasOwn(s.properties,key) || (spec.enum && !spec.enum.includes(value))) return false;
    if (spec.type === "array") {
      if (!Array.isArray(value) || !value.length || value.length > spec.maxItems || new Set(value).size !== value.length ||
          !value.every(i => Number.isInteger(i) && i >= spec.items.minimum && i <= spec.items.maximum)) return false;
    } else if (spec.type === "integer") {
      if (key === "image_index" && (value < 1 || value > 4)) return false;
      if (!Number.isSafeInteger(value) || value < (key === "count" ? 1 : 0) || value > (key === "count" ? 30 : 32767)) return false;
    } else {
      if (typeof value !== "string" || (!value.trim() && !(name === "mail_send" && key === "body")) || value.length > (key === "body" ? 8000 : 1024)) return false;
      const checked = name === "wechat_send_message" && key === "text" ? value.replace(/\r?\n/g, "") : value;
      if ((key === "body" ? /[\x00-\x08\x0b\x0c\x0e-\x1f]/ : /\p{Cc}/u).test(checked)) return false;
    }
    if (["start","end","send_at"].includes(key) && (!/^\d{4}-\d\d-\d\dT\d\d:\d\d(?:\:\d\d(?:\.\d{1,3})?)?(?:Z|[+-]\d\d:\d\d)$/.test(value) || !Number.isFinite(Date.parse(value)))) return false;
    if ((key === "to" || key === "email" || (key === "recipient" && value !== "self")) && !email.test(value)) return false;
    if (key === "meeting_id" && !/^\d{1,32}$/.test(value)) return false;
    if (key === "event_id" && !/^[A-Za-z0-9_+=/-]+$/.test(value)) return false;
    if (key === "window_id" && !/^\d+:\d+$/.test(value)) return false;
    if (key === "contact" && (value.trim() !== value || value.length > 128)) return false;
    if (key === "open_id" && !/^[A-Za-z0-9_-]{1,128}$/.test(value)) return false;
  }
  if (name === "wechat_send_message" && !args.text && !args.image_index && !args.file_indices) return false;
  if (name === "tencent_meeting_invite" && Boolean(args.open_id) === Boolean(args.email)) return false;
  return !("start" in args || "end" in args) || Date.parse(args.end) > Date.parse(args.start);
}

export const approvalLabels = {
  calendar_create: "确认添加日程", calendar_delete: "确认删除日程", calendar_update: "确认修改日程",
  tencent_meeting_schedule: "确认本次预约", tencent_meeting_update: "确认改期", tencent_meeting_cancel: "确认取消会议", tencent_meeting_invite: "确认添加受邀人",
  tencent_meeting_email_invite: "确认发送会议邀请",
  wechat_send_message: "确认发送微信消息",
  cloud_calendar_create: "确认添加云日程", cloud_calendar_update: "确认修改云日程", cloud_calendar_delete: "确认删除云日程",
  outlook_send: "确认发送邮件", outlook_schedule: "确认定时发送", windows_open_app: "确认打开应用", windows_click: "确认点击", windows_type: "确认输入", windows_key: "确认按键", windows_terminal: "确认终端操作",
};

export function runWindows(script, data, signal, onSubmitted) {
  const file = fileURLToPath(new URL(script, import.meta.url));
  const graph = script === "./graph.ps1";
  const binary = graph ? (process.platform === "win32" ? "pwsh.exe" : "pwsh") : join(process.env.SystemRoot, "System32/WindowsPowerShell/v1.0/powershell.exe");
  return new Promise((resolve,reject) => {
    const timeout = data.name === "wechat_send_message" ? 180000 + (data.files?.length || 0)*60000 : 60000;
    const child = spawn(binary,
      ["-NoLogo","-NoProfile","-NonInteractive",...(process.platform === "win32" ? ["-ExecutionPolicy","RemoteSigned"] : []),"-File",file], { cwd:process.platform === "win32" ? join(process.env.SystemRoot,"System32") : "/", windowsHide:true, signal, timeout, stdio:["pipe","pipe","pipe"] });
    const out = [];
    child.stdout.on("data", part => out.push(part));
    if (onSubmitted) {
      createInterface({input:child.stderr}).on("line", line => {
        const match = /^ESPA_WECHAT_SUBMITTED (\d+)$/.exec(line);
        if (match) onSubmitted(Number(match[1]));
      });
    } else child.stderr.resume();
    child.on("error", reject);
    child.stdin.on("error", () => {});
    child.on("close", code => {
      if (code !== 0) return reject(new Error("Windows helper unavailable: " + script));
      try { resolve(JSON.parse(Buffer.concat(out).toString("utf8").replace(/^\uFEFF/, "").trim())); } catch (error) { reject(error); }
    });
    child.stdin.end(JSON.stringify(data), "utf8");
  });
}
