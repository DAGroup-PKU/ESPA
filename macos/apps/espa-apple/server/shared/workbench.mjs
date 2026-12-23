// SPDX-License-Identifier: MIT
import { execFile } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { closeSync, constants, fstatSync, mkdirSync, openSync, readFileSync, readdirSync, realpathSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, join, sep } from "node:path";
import { promisify } from "node:util";
import { validWebSearchQuery } from "./public-web-search.mjs";

const origin = "http://127.0.0.1:39773";
export const workbenchBodyLimit = 24 * 1024 * 1024;
const nativeControlLease = /^native-v1-[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}-([a-f0-9]{64})$/;
const screenOriginFile = join(homedir(), "Library/Application Support/ESPA2-Dev/NativeHost/workbench-screen-origin");
const browserPreviewMaxJPEG = 128 * 1024;
const browserPreviewMaxReply = 256 * 1024;
const automationDirectory = join(homedir(), "Library/Application Support/ESPA2-Dev/NativeHost/automation");
const automationScopes = new Set(["macApps", "workspace", "reuseToolConsent"]);
export const isAutomationPermissionOperation = (operation) => operation === "automation.status" || operation === "automation.set";

const operations = {
  "automation.status": [],
  "automation.set": ["scope", "allowed"],
  "browser.manual": ["action", "tabId", "url", "frameId", "x", "y", "text", "key", "delta", "surface", "width", "height", "after"],
  "browser.search": ["query", "provider"],
  "link.create": [],
  "link.candidates": [],
  "link.bind": ["existingBotId"],
  "computer.status": [],
  "computer.browserPreview": [],
  "computer.boot": [],
  "computer.stop": [],
  "computer.screenUrl": ["viewOnly"],
  "computer.takeover": [],
  "computer.release": ["reason", "leaseId"],
  "computer.heartbeat": ["leaseId"],
  "computer.terminalUrl": [],
  "computer.files": ["path"],
  "computer.readFile": ["path"],
  "computer.downloadFile": ["path"],
  "computer.uploadFile": ["path", "contentBase64", "leaseId"],
  "memory.list": [],
  "memory.budget": [],
  "memory.update": ["documentId", "content", "expectedRevision"],
  "routines.list": [],
  "routines.history": ["routineId", "before", "limit"],
  "routines.create": ["name", "prompt", "crons", "timezone", "active", "notify", "lumiModelId"],
  "routines.update": ["routineId", "name", "prompt", "crons", "timezone", "active", "notify", "lumiModelId"],
  "routines.remove": ["routineId"],
  "routines.testRun": ["routineId", "clientNonce", "lumiModelId"],
  "scratchpad.list": ["status", "includeDone"],
  "scratchpad.create": ["title", "status", "notes"],
  "scratchpad.update": ["itemId", "title", "status", "notes"],
  "scratchpad.remove": ["itemId"],
  "task.models": [],
  "task.modelOptions": [],
  "task.attachModel": ["modelId"],
  "task.start": ["modelId", "text", "clientNonce", "attachments", "phoneModel", "publicBrowsing", "publicWebSearchEnabled"],
  "task.receipt": ["clientNonce"],
  "task.status": ["runId"],
  "task.answer": ["runId", "messageId", "decision"],
  "task.cancel": ["runId"],
  "task.browserPreview": ["runId"],
  "task.browserTakeover": ["runId"],
  "task.browserRelease": ["runId"],
  "task.browserAction": ["runId", "action", "target", "text"],
  "task.browserEmbedded": ["runId", "action", "tabId", "url", "frameId", "x", "y", "text", "key", "delta", "surface", "width", "height", "after"],
  "task.artifact": ["runId", "artifactId"],
  "phoneInference.next": ["workerId"],
  "phoneInference.alive": ["workerId", "roundId"],
  "phoneInference.complete": ["workerId", "roundId", "modelId", "result", "error"],
  "weixin.status": [],
  "weixin.login": [],
  "weixin.enablePhone": ["model"],
  "weixin.useMac": [],
  "weixin.discardUncertain": [],
  "weixin.registerPush": ["token"],
  "weixin.next": ["short"],
  "weixin.releaseJob": ["id", "lease"],
  "weixin.complete": ["id", "lease", "answer"],
  "account.mailAccounts": [],
  "account.mailSchedule": ["sender", "recipient", "subject", "body", "sendAt", "nonce"],
  "account.mailScheduled": [],
  "account.mailCancel": ["nonce"],
  "account.mailRecent": ["address"],
  "account.mailSend": ["sender", "recipient", "subject", "body"],
  "account.meetingStatus": [],
  "account.meetingAuthorize": [],
  "account.meetingSchedule": ["subject", "start", "end", "nonce"],
  "account.openApp": ["name"],
};

const appAliases = new Map([["腾讯会议", "TencentMeeting"], ["邮件", "Mail"], ["日历", "Calendar"]]);
const appKey = (value) => value.normalize("NFKC").trim().replace(/\.app$/i, "").toLowerCase();

async function openInstalledApp(name) {
  const roots = ["/Applications", "/System/Applications", "/System/Applications/Utilities", join(homedir(), "Applications")];
  const key = appKey(appAliases.get(name) ?? name);
  const entries = (directory) => {
    try { return readdirSync(directory, { withFileTypes: true }); }
    catch { return []; }
  };
  const matches = new Set();
  for (const root of roots) {
    for (const directory of [root, ...entries(root).filter((item) => item.isDirectory() &&
      !item.name.endsWith(".app") && !item.name.startsWith(".")).map((item) => join(root, item.name))]) {
      for (const item of entries(directory)) {
        if (!item.isDirectory() || !item.name.endsWith(".app") || appKey(item.name) !== key) continue;
        const path = realpathSync(join(directory, item.name));
        if (path.startsWith(root + sep)) matches.add(path);
      }
    }
  }
  if (matches.size !== 1) fail(409, matches.size ? "mac_app_ambiguous" : "mac_app_not_found");
  const [path] = matches;
  await promisify(execFile)("/usr/bin/open", ["-a", path], { timeout: 12_000 })
    .catch(() => fail(409, "mac_app_open_failed"));
  return { status: "opened", appName: basename(path, ".app") };
}

const accountTools = {
  "account.mailAccounts": "mac_mail_accounts",
  "account.mailRecent": "mac_mail_recent",
  "account.mailSend": "mac_mail_send",
  "account.meetingStatus": "tencent_meeting_status",
  "account.meetingAuthorize": "tencent_meeting_begin_authorization",
  "account.meetingSchedule": "tencent_meeting_schedule",
};

export function automationPermissionStore(directory = automationDirectory) {
  const file = (workspaceId, device) =>
    join(directory, createHash("sha256").update(JSON.stringify([workspaceId, device])).digest("hex") + ".json");
  function read(workspaceId, device) {
    const empty = { macApps: false, workspace: false };
    try {
      const raw = JSON.parse(readFileSync(file(workspaceId, device), "utf8"));
      return { macApps: raw.macApps === true, workspace: raw.workspace === true,
        ...(device === "local-mac" && raw.workspace === true && raw.reuseToolConsent === true ? { reuseToolConsent: true } : {}) };
    } catch (error) {
      if (error.code !== "ENOENT") fail(503, "automation_settings_unavailable");
      return empty;
    }
  }
  function write(workspaceId, device, scope, allowed) {
    const next = { ...read(workspaceId, device), [scope]: allowed };
    if (scope === "reuseToolConsent" && (device !== "local-mac" || (allowed && !next.workspace)))
      fail(403, "automation_permission_required");
    if (!allowed && (scope === "workspace" || scope === "reuseToolConsent")) delete next.reuseToolConsent;
    const path = file(workspaceId, device);
    if (!next.macApps && !next.workspace) {
      rmSync(path, { force: true });
      return next;
    }
    mkdirSync(directory, { mode: 0o700, recursive: true });
    const staged = path + "." + randomBytes(12).toString("hex");
    try {
      writeFileSync(staged, JSON.stringify(next), { flag: "wx", mode: 0o600 });
      renameSync(staged, path);
    } finally { rmSync(staged, { force: true }); }
    return next;
  }
  return { read, write };
}
const replyAddress = (value) => typeof value === "string" && value.length <= 254 && /^[^\s<>@,;]+@[^\s<>@,;]+\.[^\s<>@,;]+$/.test(value);
const taskText = (value, limit) => typeof value === "string" && value.length <= limit && value.trim() && !value.includes("\0");
const instant = (value) => typeof value === "string" && /^\d{4}-\d\d-\d\dT\d\d:\d\d(?::\d\d)?(?:Z|[+-]\d\d:\d\d)$/.test(value) && Number.isFinite(Date.parse(value));

function accountArguments(request) {
  const { operation, input, workspaceId, botId } = request;
  if (operation === "account.mailRecent") {
    if (!replyAddress(input.address)) fail(400, "account_invalid_fields");
    return { address: input.address };
  }
  if (operation === "account.mailSend") {
    if (!replyAddress(input.sender) || !replyAddress(input.recipient) ||
        !taskText(input.subject, 240) || /[\r\n]/.test(input.subject) || !taskText(input.body, 32000))
      fail(400, "account_invalid_fields");
  } else if (operation === "account.meetingSchedule") {
    if ((input.nonce !== undefined && (typeof input.nonce !== "string" || !/^[0-9a-f-]{36}$/i.test(input.nonce))) ||
        !taskText(input.subject, 120) || /[\r\n]/.test(input.subject) || !instant(input.start) || !instant(input.end) ||
        Date.parse(input.start) >= Date.parse(input.end)) fail(400, "account_invalid_fields");
  } else {
    return {};
  }
  // An identical confirmed action reuses the Bridge's durable receipt, including after a transport timeout.
  const stable = JSON.stringify([workspaceId, botId, operation, Object.entries(input).sort()]);
  const request_id = "native_" + createHash("sha256").update(stable).digest("hex");
  return operation === "account.mailSend"
    ? { request_id, sender: input.sender, to: [input.recipient], subject: input.subject, body: input.body }
    : { request_id, subject: input.subject, start: input.start, end: input.end };
}

function accountBridgeToken() {
  const file = join(homedir(), "Library/Application Support/ESPA2-Dev/AppBridge/token");
  const fd = openSync(file, constants.O_RDONLY | constants.O_NOFOLLOW);
  try {
    const stat = fstatSync(fd);
    if (!stat.isFile() || (stat.mode & 0o077) !== 0 || stat.size > 512) return null;
    const token = readFileSync(fd, "utf8").trim();
    return /^[A-Za-z0-9_-]{32,256}$/.test(token) ? token : null;
  } finally { closeSync(fd); }
}

export async function nativeAppTool(name, input, run, signal, {
  includeImage = false, fetchImpl = fetch, getToken = accountBridgeToken,
} = {}) {
  let token;
  try { token = getToken(); } catch { fail(503, "account_bridge_unavailable"); }
  if (!token) fail(503, "account_bridge_unavailable");
  const writes = ["mac_desktop_activate", "mac_desktop_act", "tencent_meeting_schedule", "mac_mail_send", "mac_calendar_create", "mac_reminder_create"];
  const args = writes.includes(name) ? { ...input,
    request_id: "native_" + createHash("sha256").update(JSON.stringify([run.runId, name, Object.entries(input).sort()])).digest("hex")
  } : input;
  if (name === "mac_mail_send") {
    accountArguments({ operation: "account.mailSend", input, workspaceId: "native", botId: run.runId });
    args.to = [args.recipient];
    delete args.recipient;
  }
  if (name === "tencent_meeting_schedule") {
    try {
      accountArguments({ operation: "account.meetingSchedule", input, workspaceId: "native", botId: run.runId });
    } catch (error) {
      if (error.message !== "account_invalid_fields") throw error;
      return "Application tool failed: No meeting request was sent. Provide a single-line subject (up to 120 characters) and ISO 8601 start and end times with an explicit time zone. End must be after start.";
    }
  }
  const response = await fetchImpl("http://127.0.0.1:39766/mcp", {
    method: "POST", redirect: "error",
    headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name, arguments: args } }),
    signal: AbortSignal.any([AbortSignal.timeout(42_000), signal]),
  }).catch(() => fail(503, "account_bridge_unavailable"));
  if (!response.ok) fail(503, "account_bridge_unavailable");
  const payload = await boundedJson(response, 4 * 1024 * 1024);
  if (payload?.id !== 1 || payload?.jsonrpc !== "2.0") fail(502, "invalid_workbench_response");
  const text = payload.result?.content?.find((item) => item?.type === "text")?.text;
  if (typeof text !== "string") fail(502, "mac_app_action_unavailable");
  if (payload.result.isError === true) {
    return "Application tool failed: " + text;
  }
  if (name === "mac_desktop_observe" && payload.result.isError !== true) {
    const image = includeImage && payload.result.content.find((item) => item?.type === "image");
    const data = image?.mimeType === "image/jpeg" && image.data;
    let imageURL;
    if (typeof data === "string" && data.length <= 2_666_668) {
      const jpeg = Buffer.from(data, "base64");
      if (jpeg.length >= 4 && jpeg.length < 2_000_000 && jpeg.toString("base64") === data &&
          jpeg.readUInt16BE(0) === 0xffd8 && jpeg.readUInt16BE(jpeg.length - 2) === 0xffd9) {
        imageURL = "data:image/jpeg;base64," + data;
      }
    }
    return { text, imageURL };
  }
  return text;
}

async function executeAccountAction(request, signal, fetchImpl, getToken) {
  const args = accountArguments(request);
  let token;
  try { token = getToken(); } catch { fail(503, "account_bridge_unavailable", { notDispatched: true }); }
  if (!token) fail(503, "account_bridge_unavailable", { notDispatched: true });
  const id = 1;
  const response = await fetchImpl("http://127.0.0.1:39766/mcp", {
    method: "POST", redirect: "error", headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id, method: "tools/call",
      params: { name: accountTools[request.operation], arguments: args } }),
    signal: AbortSignal.any([AbortSignal.timeout(42_000), ...(signal ? [signal] : [])]),
  }).catch(() => fail(503, "account_bridge_unavailable"));
  if (!response.ok) fail(503, "account_bridge_unavailable");
  const envelope = await boundedJson(response, 128 * 1024);
  if (envelope?.id !== id || envelope?.jsonrpc !== "2.0" || !Array.isArray(envelope.result?.content))
    fail(502, "invalid_workbench_response");
  const part = envelope.result.content.find((item) => item?.type === "text");
  if (typeof part?.text !== "string") fail(502, "invalid_workbench_response");
  let result;
  try { result = JSON.parse(part.text); } catch {
    fail(409, request.operation.startsWith("account.mail") ? "mail_access_unavailable" : "meeting_access_unavailable", { outcomeUnknown: true });
  }
  if (envelope.result.isError === true && !["uncertain", "created_unverified", "authorization_required", "refused"].includes(result?.status))
    fail(409, request.operation.startsWith("account.mail") ? "mail_access_unavailable" : "meeting_access_unavailable", { outcomeUnknown: true });
  return result;
}

const controlOperations = new Set([
  "computer.boot", "computer.stop", "computer.screenUrl", "computer.takeover", "computer.release",
  "computer.heartbeat", "computer.terminalUrl", "computer.uploadFile",
]);
const requiresControl = new Set(["computer.release", "computer.heartbeat", "computer.terminalUrl", "computer.uploadFile"]);
const fileOperations = new Set(["computer.files", "computer.readFile", "computer.downloadFile", "computer.uploadFile"]);

const identifier = (value) => typeof value === "string" && /^[A-Za-z0-9_-]{1,256}$/.test(value);
const object = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
const maxTaskAttachmentBytes = 8 * 1024 * 1024;
const managedModelReference = /^lumi-managed:dapa\/[a-z0-9][a-z0-9._-]{0,63}$/;

export function linkedWorkbenchBotId(workspaceId, botId) {
  return "c" + createHash("sha256").update(`${workspaceId}\0${botId}`).digest("hex").slice(0, 24);
}

function fail(status, message, disposition) {
  throw Object.assign(new Error(message), { status }, disposition);
}

function validateAttachments(attachments) {
  if (attachments === undefined) return;
  if (!Array.isArray(attachments) || attachments.length > 4) fail(400, "invalid_workbench_attachments");
  let total = 0;
  for (const file of attachments) {
    if (!object(file) || Object.keys(file).some((key) => !["name", "mimeType", "contentBase64"].includes(key)) ||
        typeof file.name !== "string" || !file.name.trim() || file.name.length > 160 || /[\\/\x00-\x1f]/.test(file.name) ||
        typeof file.mimeType !== "string" || !/^[a-z0-9][a-z0-9.+-]{0,79}\/[a-z0-9][a-z0-9.+-]{0,79}$/i.test(file.mimeType) ||
        typeof file.contentBase64 !== "string" || !file.contentBase64 || file.contentBase64.length > Math.ceil(maxTaskAttachmentBytes / 3) * 4) {
      fail(400, "invalid_workbench_attachments");
    }
    const bytes = Buffer.from(file.contentBase64, "base64");
    if (!bytes.length || bytes.toString("base64") !== file.contentBase64) fail(400, "invalid_workbench_attachments");
    total += bytes.length;
    if (total > maxTaskAttachmentBytes) fail(413, "request_too_large");
  }
}

const manualBrowserActions = {
  preview: [[], ["tabId"]],
  navigate: [["url"], ["tabId"]],
  newTab: [[], ["url"]],
  selectTab: [["tabId"], []],
  closeTab: [["tabId"], []],
  back: [[], ["tabId"]],
  forward: [[], ["tabId"]],
  reload: [[], ["tabId"]],
  click: [["tabId", "frameId", "x", "y"], []],
  type: [["tabId", "frameId", "text"], []],
  key: [["tabId", "frameId", "key"], []],
  scroll: [["tabId", "frameId", "delta"], ["x", "y"]],
  frame: [[], ["tabId", "after"]],
  resize: [["width", "height"], ["tabId"]],
  move: [["tabId", "frameId", "x", "y"], []],
  show: [[], ["tabId"]],
  close: [[], []],
};

function validateManualBrowser(input) {
  if (typeof input.action !== "string" || !Object.hasOwn(manualBrowserActions, input.action))
    fail(400, "invalid_workbench_request");
  const [required, optional] = manualBrowserActions[input.action];
  const keys = Object.keys(input).filter((key) => key !== "action" && key !== "surface");
  if (!required.every((key) => Object.hasOwn(input, key)) ||
      keys.some((key) => !required.includes(key) && !optional.includes(key)) ||
      (Object.hasOwn(input, "surface") && input.surface !== true) ||
      (["frame", "resize", "move"].includes(input.action) && input.surface !== true)) fail(400, "invalid_workbench_request");
  if (["tabId", "frameId"].some((key) => Object.hasOwn(input, key) && !identifier(input[key])) ||
      (Object.hasOwn(input, "url") && (typeof input.url !== "string" || !input.url ||
        Buffer.byteLength(input.url) > 2048 || /\p{Cc}/u.test(input.url))) ||
      (Object.hasOwn(input, "text") && (typeof input.text !== "string" ||
        Buffer.byteLength(input.text) > 2048 || /[\p{Cc}\p{Bidi_Control}]/u.test(input.text))) ||
      (Object.hasOwn(input, "key") && !identifier(input.key) &&
        !(input.surface && ["Shift+Tab", "Meta+A", "Control+A"].includes(input.key))) ||
      (Object.hasOwn(input, "after") && (!Number.isSafeInteger(input.after) || input.after < 0)) ||
      (input.action === "resize" && (!Number.isSafeInteger(input.width) || !Number.isSafeInteger(input.height) ||
        input.width < 320 || input.width > 1440 || input.height < 240 || input.height > 1000)) ||
      ["x", "y", "delta"].some((key) => Object.hasOwn(input, key) && !Number.isFinite(input[key])) ||
      (input.action === "scroll" && Object.hasOwn(input, "x") !== Object.hasOwn(input, "y")))
    fail(400, "invalid_workbench_request");
}

export function validateWorkbenchRequest(value) {
  if (!object(value) || !identifier(value.workspaceId) || !identifier(value.botId) || !object(value.input) ||
      typeof value.operation !== "string" || !Object.hasOwn(operations, value.operation) ||
      Object.keys(value.input).some((key) => !operations[value.operation].includes(key)) ||
      Object.keys(value).some((key) => !["workspaceId", "botId", "operation", "input"].includes(key))) {
    fail(400, "invalid_workbench_request");
  }
  const { input, operation } = value;
  if (operation === "automation.set" && (!automationScopes.has(input.scope) || typeof input.allowed !== "boolean")) {
    fail(400, "invalid_workbench_request");
  }
  if (operation === "browser.manual") validateManualBrowser(input);
  if (operation === "browser.search" && Object.hasOwn(input, "provider") && input.provider !== "bing") fail(400, "invalid_workbench_request");
  if (operation === "browser.search" && !validWebSearchQuery(input.query))
    fail(400, "native_web_search_invalid_query");
  if (operation === "task.browserEmbedded") {
    const { runId, ...surface } = input;
    if (!identifier(runId) || surface.surface !== true || surface.action === "show") fail(400, "invalid_workbench_request");
    validateManualBrowser(surface);
  }
  if (operation === "link.bind" && !identifier(input.existingBotId)) fail(400, "invalid_workbench_request");
  if (operation === "memory.update" && (!identifier(input.documentId) ||
      !Number.isSafeInteger(input.expectedRevision) || input.expectedRevision < 1)) fail(400, "invalid_workbench_request");
  if (operation === "computer.screenUrl" && input.viewOnly !== undefined && typeof input.viewOnly !== "boolean") {
    fail(400, "invalid_workbench_request");
  }
  if (fileOperations.has(operation)) {
    const path = input.path ?? (operation === "computer.files" ? "" : undefined);
    if (typeof path !== "string" || path.length > 4096 || /^[~/]/.test(path) ||
        /[\\\x00-\x1f\x7f]/.test(path) || path.split("/").some((part) => part === "." || part === "..") ||
        ["shared", "bots"].includes(path.split("/")[0]) || (!path && operation !== "computer.files")) {
      fail(400, "invalid_workspace_file_path");
    }
  }
  if (operation === "routines.testRun" && !identifier(input.clientNonce)) fail(400, "invalid_workbench_request");
  if (input.lumiModelId !== undefined && (typeof input.lumiModelId !== "string" || !input.lumiModelId ||
      input.lumiModelId.length > 220)) fail(400, "invalid_workbench_request");
  if (operation === "task.attachModel" &&
      (typeof input.modelId !== "string" || !managedModelReference.test(input.modelId))) {
    fail(400, "invalid_workbench_request");
  }
  if (operation === "task.start" && (typeof input.text !== "string" || !input.text.trim() ||
      typeof input.modelId !== "string" || input.modelId.length > 220 ||
      !identifier(input.clientNonce) || input.clientNonce.length > 100)) fail(400, "invalid_workbench_request");
  if (operation === "task.start") {
    validateAttachments(input.attachments);
    if (input.publicBrowsing !== undefined && typeof input.publicBrowsing !== "boolean") fail(400, "invalid_workbench_request");
    if (input.publicWebSearchEnabled !== undefined && typeof input.publicWebSearchEnabled !== "boolean") fail(400, "invalid_workbench_request");
  }
  if (operation === "task.receipt" && (!identifier(input.clientNonce) || input.clientNonce.length > 100))
    fail(400, "invalid_workbench_request");
  if ((["task.status", "task.cancel"].includes(operation) || operation.startsWith("task.browser")) &&
      !identifier(input.runId)) fail(400, "invalid_workbench_request");
  if (operation === "task.browserAction" &&
      (!["show", "click", "type"].includes(input.action) ||
        (input.action === "show" && (input.target !== undefined || input.text !== undefined)) ||
        (input.action !== "show" && !identifier(input.target)) ||
        (input.action === "type" ? typeof input.text !== "string" || input.text.length > 2048 : input.text !== undefined)))
    fail(400, "invalid_workbench_request");
  if (operation === "task.answer" && (!identifier(input.runId) || !identifier(input.messageId) ||
      !["allow", "deny"].includes(input.decision))) fail(400, "invalid_workbench_request");
  if (operation === "task.artifact" && (!identifier(input.runId) || !identifier(input.artifactId)))
    fail(400, "invalid_workbench_request");
  if (Object.hasOwn(accountTools, operation)) accountArguments(value);
  if (operation === "account.mailSchedule" || operation === "account.mailCancel") {
    if (typeof input.nonce !== "string" || !/^[a-f0-9-]{36}$/i.test(input.nonce)) fail(400, "account_invalid_fields");
    if (operation === "account.mailSchedule") {
      if (!instant(input.sendAt)) fail(400, "account_invalid_fields");
      accountArguments({ ...value, operation: "account.mailSend" });
    }
  }
  return value;
}

export async function boundedJson(response, limit) {
  if (!response.body) fail(502, "invalid_workbench_response");
  const chunks = [];
  let length = 0;
  for await (const chunk of response.body) {
    length += chunk.byteLength;
    if (length > limit) fail(502, "workbench_response_too_large");
    chunks.push(chunk);
  }
  try {
    return JSON.parse(Buffer.concat(chunks));
  } catch {
    fail(502, "invalid_workbench_response");
  }
}

function configuredScreenOrigin() {
  try {
    const file = openSync(screenOriginFile, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    try {
      const info = fstatSync(file);
      if (info.isFile() && info.uid === process.getuid() && (info.mode & 0o022) === 0 && info.size <= 512) {
        return readFileSync(file, "utf8").trim();
      }
    } finally { closeSync(file); }
  } catch { /* The optional alias is absent or not an owner-controlled file. */ }
  return undefined;
}

function screenOriginOf(value) {
  if (!value || typeof value !== "string" || value.length > 512) return undefined;
  try {
    const url = new URL(value);
    if (["http:", "https:"].includes(url.protocol) && !url.username && !url.password &&
        url.pathname === "/" && !url.search && !url.hash) return url.origin;
  } catch { /* An invalid optional alias does not affect the default loopback origins. */ }
  return undefined;
}

function pathForScreen(value, policy, screenOrigin, controlLeaseId) {
  if (value?.url === null) return { url: null };
  if (typeof value?.url !== "string") fail(502, "invalid_workbench_response");
  let url;
  try { url = new URL(value.url, origin); } catch { fail(502, "invalid_workbench_response"); }
  // The alias is matched exactly and never fetched. Clients rebase the relative capability
  // onto their already-authenticated loopback or paired origin.
  if (![origin, "http://localhost:39773", screenOrigin].includes(url.origin) ||
      url.username || url.password || url.hash || !url.pathname.startsWith(`/novnc/session/${policy}/`)) {
    fail(409, "unsupported_screen_route");
  }
  return { url: url.pathname + url.search + url.hash, ...(controlLeaseId ? { controlLeaseId } : {}) };
}

function browserPreview(value) {
  if (value?.state === "empty" || value?.state === "unavailable") return { state: value.state };
  const { state, title, origin: browserOrigin, capturedAt, thumbnail } = value ?? {};
  const captured = typeof capturedAt === "string" && capturedAt.length === 24 ? Date.parse(capturedAt) : NaN;
  if (state !== "visible" || typeof title !== "string" || !title.trim() || title.length > 240 ||
      /[\u0000-\u001f\u007f]/u.test(title) ||
      (browserOrigin !== undefined && (typeof browserOrigin !== "string" || screenOriginOf(browserOrigin) !== browserOrigin)) ||
      !Number.isFinite(captured) || new Date(captured).toISOString() !== capturedAt) {
    fail(502, "invalid_workbench_response");
  }
  const { mimeType, contentBase64, width, height } = thumbnail ?? {};
  if (mimeType !== "image/jpeg" || !Number.isInteger(width) || width < 1 || width > 480 ||
      !Number.isInteger(height) || height < 1 || height > 300 || typeof contentBase64 !== "string" ||
      contentBase64.length > Math.ceil(browserPreviewMaxJPEG / 3) * 4) {
    fail(502, "invalid_workbench_response");
  }
  const bytes = Buffer.from(contentBase64, "base64");
  if (bytes.length < 5 || bytes.length > browserPreviewMaxJPEG || bytes.toString("base64") !== contentBase64 ||
      bytes[0] !== 0xff || bytes[1] !== 0xd8 || bytes[2] !== 0xff || bytes.at(-2) !== 0xff || bytes.at(-1) !== 0xd9) {
    fail(502, "invalid_workbench_response");
  }
  return { state, title, ...(browserOrigin ? { origin: browserOrigin } : {}), capturedAt,
    thumbnail: { mimeType, contentBase64, width, height } };
}

const directLumiRoute = "http://host.docker.internal:8080/v1";
const managedLumiRoute = "http://host.docker.internal:39767/lumi/v1";

async function workbenchLumiModels(call, ready) {
  const credentials = await call("models.credentials", {});
  if (!Array.isArray(credentials)) fail(502, "invalid_workbench_response");
  const result = [];
  for (const model of ready) {
    const expectedRoute = model.source === "lumi" ? directLumiRoute : managedLumiRoute;
    const matching = credentials.filter((entry) => identifier(entry?.id) && entry.computeLocation === "local" &&
      entry.authKind === "openai_compatible" && typeof entry.provider === "string" &&
      typeof entry.baseUrl === "string" && entry.baseUrl.replace(/\/$/, "") === expectedRoute &&
      (entry.modelId === model.rawId || (Array.isArray(entry.enabledModelIds) && entry.enabledModelIds.includes(model.rawId))));
    const credential = matching.find((entry) => entry.isDefault) ?? matching[0];
    if (credential) result.push({ id: model.id, name: model.rawId, credential });
  }
  return result;
}

function modelTransfer(row) {
  if (!row) return null;
  const count = (value) => Number.isSafeInteger(value) && value >= 0 ? value : null;
  const reportedLumiEndpoint = [
    directLumiRoute + "/chat/completions", managedLumiRoute + "/chat/completions",
  ].includes(row.endpoint);
  const confirmed = reportedLumiEndpoint && row.location === "local" && row.coverage === "transport" &&
    Number.isInteger(row.httpStatus) && row.httpStatus >= 200 && row.httpStatus < 300 &&
    row.downloadBytes > 0;
  return { state: row.status, location: row.location,
    sentBytes: count(row.uploadBytes), receivedBytes: count(row.downloadBytes),
    ...(confirmed ? { confirmedDevice: "mac", confirmedEngine: "lumi" } : {}) };
}

async function workbenchTaskReceipt(call, botId, nonce) {
  const receipt = await call("threads.nativeTaskReceipt", { botId, clientNonce: "dapa-native-lumi:" + nonce })
    .catch((error) => {
      if (error.message === "workbench_not_found") fail(409, "workbench_upgrade_required");
      throw error;
    });
  if (receipt === null) return null;
  if (!identifier(receipt?.runId) || !identifier(receipt.taskId)) fail(502, "invalid_workbench_response");
  return { runId: receipt.runId, taskId: receipt.taskId };
}

function purchaseApprovalDetail(receipt, actions) {
  if (!object(receipt) || actions.length !== 2) return null;
  const brief = (value, limit) =>
    typeof value === "string" && value.length <= limit && value.trim().length > 0 && !/[\p{Cc}\p{Cf}]/u.test(value);
  const valid = Object.keys(receipt).every((key) => ["button", "items", "more", "amount", "amountSource", "total"].includes(key)) &&
    ["button", "page"].includes(receipt.amountSource) &&
    Array.isArray(receipt.items) && receipt.items.length > 0 && receipt.items.length <= 30 &&
    receipt.items.every((item) => object(item) && Object.keys(item).length === 2 &&
      brief(item.name, 200) && brief(item.amount, 100)) &&
    brief(receipt.button, 200) &&
    brief(receipt.amount, 100) &&
    (receipt.total === undefined || brief(receipt.total, 100)) &&
    (receipt.more === undefined || (object(receipt.more) && Object.keys(receipt.more).length === 2 &&
      Number.isSafeInteger(receipt.more.count) && receipt.more.count > 0 && receipt.more.count <= 30 &&
      typeof receipt.more.atLeast === "boolean"));
  if (!valid) return null;
  // Match the amounts and order lines in the Worker's structured approval card.
  const { amount, amountSource, button, items, more, total } = receipt;
  return [
    `Button: "${button}"`,
    ...items.map(({ name, amount }) => `${name}: ${amount}`),
    ...(more ? [`and ${more.count}${more.atLeast ? "+" : ""} more`] : []),
    `${amountSource === "button" ? "Amount on the button" : "Total on the page"}: ${amount}`,
    ...(total && total !== amount ? [`Total on the page: ${total}`] : []),
    "Review these checkout details before authorizing payment.",
  ].join("\n");
}

async function workbenchRunState(call, botId, runId) {
  const records = await call("observability.read", { days: "7", botId, runId, cursor: 0, latestForRun: true });
  const run = Array.isArray(records?.runs) && records.runs.find((item) => item?.id === runId && item.botId === botId);
  if (!run) fail(404, "workbench_not_found");
  const observations = await call("observability.requests", { days: "7", botId, runId, location: "all" }).catch(() => null);
  const latest = Array.isArray(observations?.rows) ? observations.rows.find((row) => row.botId === botId && row.runId === runId) : null;
  const transfer = modelTransfer(latest);
  const executionEnvironment = run.executionEnvironment === "docker" ? "docker" : undefined;
  const terminal = ["completed", "failed", "cancelled", "stopped"].includes(run.status);
  let output = null;
  let approvals = [];
  let artifacts = [];
  if (terminal || run.status === "waiting_input") {
    let messages = await call("threads.nativeTaskMessages", { botId, runId }).catch((error) => {
      if (error.message !== "workbench_not_found") throw error;
      return undefined;
    });
    // Runs submitted before the backend was upgraded still have the original message-page view.
    if (messages === undefined) messages = (await call("threads.messages", { botId }))?.messages;
    const results = Array.isArray(messages) ? messages.filter((message) =>
      message.runId === runId && message.role === "bot" && Array.isArray(message.blocks)) : [];
    if (terminal) {
      output = results.flatMap((message) => message.blocks.filter((block) => block?.kind === "text")
        .map((block) => block.text)).join("\n\n").slice(0, 16_000) || null;
      artifacts = (await workbenchRunArtifacts(call, botId, runId)).slice(0, 32)
        .map(({ id, name, mimeType, size }) => ({ id, name, mimeType, size }));
    } else {
      approvals = results.flatMap((message) => {
        const asks = message.blocks.filter((block) => block?.kind === "ask" && block.status === "pending");
        if (asks.length !== 1 || !identifier(message.id)) return [];
        const ask = asks[0];
        const actions = Array.isArray(ask.actions) ? ask.actions.map((row) => row?.id) : [];
        if (!identifier(ask.approvalEffectId) || ask.input === "secret" || ask.credential || ask.loginFields ||
            ask.oneTimeCode || ask.instructionUpdate || ask.settingsUpdate || !actions.includes("allow") ||
            !actions.includes("deny") || actions.some((id) => !["allow", "deny", "always"].includes(id)) ||
            typeof ask.text !== "string" || ask.text.length > 2_000 ||
            (ask.detail != null && (typeof ask.detail !== "string" || ask.detail.length > 12_000))) return [];
        // Older Workers omit the structured receipt when the browser cannot read the checkout.
        const uncheckedPurchase = ask.text === "Complete a payment on this page?" ||
          ask.detail?.split("\n").includes("The page could not be checked, so this may complete a payment.");
        const purchase = ask.receipt !== undefined || uncheckedPurchase;
        if (purchase) {
          const detail = purchaseApprovalDetail(ask.receipt, actions);
          return detail ? [{ id: message.id, title: ask.text, detail, kind: "purchase" }] : [];
        }
        return [{ id: message.id, title: ask.text, detail: ask.detail ?? null }];
      });
    }
  }
  const steps = Array.isArray(records.steps) ? records.steps.slice(-30).map(({ id, type, at, tool }) => ({
    id, type, at, ...(typeof tool === "string" && /^[a-z][a-z0-9_]{0,63}$/.test(tool) ? { tool } : {}),
  })) : [];
  return { runId, status: run.status, model: run.model, steps, output, approvals, artifacts, transfer,
    ...(executionEnvironment ? { executionEnvironment } : {}) };
}

async function workbenchRunArtifacts(call, botId, runId) {
  const files = await call("artifacts.list", { botId });
  if (!Array.isArray(files)) fail(502, "invalid_workbench_response");
  return files.filter((file) => file?.runId === runId && file.botId === botId && identifier(file.id));
}

async function stageTaskAttachments(call, botId, input) {
  const artifactIds = [];
  // Artifact upload nonces are unique across the workspace owner, while task nonces
  // belong to a Bot's thread. Keep attachment retries in the same scope as their task.
  const attachmentScope = createHash("sha256").update(botId).update("\0").update(input.clientNonce).digest("hex");
  for (const [index, attachment] of (input.attachments ?? []).entries()) {
    const result = await call("artifacts.create", { ...attachment, botId,
      clientNonce: `dapa-native-lumi-asset:v2:${attachmentScope}:${index}` });
    if (!identifier(result?.id) || result.botId !== botId) fail(502, "invalid_workbench_response");
    artifactIds.push(result.id);
  }
  return artifactIds;
}

export function createWorkbench({ fetchImpl = fetch, now = Date.now, controlIdleMs = 20_000, getAccountToken = accountBridgeToken, strictMailNonce = false,
  mailDirectory = join(automationDirectory, "scheduled-mail"), screenOrigin = configuredScreenOrigin(), openApp = openInstalledApp, automation = automationPermissionStore() } = {}) {
  const screenAlias = screenOriginOf(screenOrigin);
  const holds = new Map();
  const pending = new Set();
  let session;
  let controlWorkspace;

  function forget(key, hold) {
    clearTimeout(hold.timer);
    if (holds.get(key) === hold) holds.delete(key);
  }

  async function relinquish(key, hold) {
    if (hold.releasing) return hold.releasing;
    clearTimeout(hold.timer);
    hold.releasing = hold.release().catch((error) => {
      if (error.status !== 409 && error.status !== 404) {
        // The Docker lease will expire on its own if the backend is unreachable.
        throw error;
      }
    }).finally(() => forget(key, hold));
    return hold.releasing;
  }

  function touch(key, hold) {
    if (hold.releasing) return;
    clearTimeout(hold.timer);
    hold.timer = setTimeout(() => void relinquish(key, hold).catch(() => {}), controlIdleMs);
    hold.timer.unref();
  }

  async function post(path, payload, { cookie, workspaceId, signal, timeout = 15_000 } = {}) {
    let response;
    try {
      response = await fetchImpl(origin + path, {
        method: "POST", redirect: "error",
        headers: { "Content-Type": "application/json", Origin: origin,
          ...(cookie ? { Cookie: cookie } : {}), ...(workspaceId ? { "x-rakazo-space-id": workspaceId } : {}) },
        body: JSON.stringify(payload),
        signal: signal ? AbortSignal.any([signal, AbortSignal.timeout(timeout)]) : AbortSignal.timeout(timeout),
      });
    } catch {
      fail(503, "workbench_unavailable");
    }
    if (!response.ok) {
      await response.body?.cancel().catch(() => {});
      const codes = { 400: "workbench_invalid_input", 401: "workbench_session_expired", 403: "workbench_forbidden",
        404: "workbench_not_found", 409: "workbench_conflict", 413: "request_too_large", 429: "workbench_busy" };
      fail(Object.hasOwn(codes, response.status) ? response.status : 503, codes[response.status] ?? "workbench_unavailable");
    }
    return response;
  }

  async function rpc(operation, input, scope, time) {
    const response = await post(`/rpc/${operation.replaceAll(".", "/")}`, { json: input }, { ...scope, timeout: time });
    const envelope = await boundedJson(response, operation === "computer.browserPreview" ? browserPreviewMaxReply : workbenchBodyLimit);
    if (!object(envelope) || !Object.hasOwn(envelope, "json")) fail(502, "invalid_workbench_response");
    return envelope.json;
  }

  async function bootstrap(workspaceId) {
    const response = await post("/api/auth/dapa-bootstrap", {}, { timeout: 5000 });
    const cookies = response.headers.getSetCookie().map((value) => value.split(";", 1)[0]);
    const result = await boundedJson(response, 4096);
    if (result?.defaultSpaceId !== workspaceId || cookies.length === 0) fail(409, "workbench_workspace_changed");
    const cookie = cookies.join("; ");
    const actor = await rpc("me", {}, { cookie, workspaceId }, 5000);
    if (actor?.spaceId !== workspaceId || !identifier(actor?.userId)) fail(409, "workbench_workspace_changed");
    return cookie;
  }

  async function scoped(request, signal) {
    const { workspaceId, botId } = request;
    if (controlWorkspace !== workspaceId) {
      for (const [key, hold] of holds) void relinquish(key, hold).catch(() => {});
      controlWorkspace = workspaceId;
    }
    if (session?.workspaceId !== workspaceId) {
      session = { workspaceId, cookie: bootstrap(workspaceId) };
    }
    const current = session;
    const cookie = await current.cookie.catch((error) => {
      if (session === current) session = undefined;
      throw error;
    });
    if (workspaceId !== controlWorkspace) fail(409, "workbench_workspace_changed");
    const scope = { workspaceId, cookie, signal };
    const call = (op, value, timeout) => rpc(op, value, scope, timeout);
    if (request.operation.startsWith("link.")) return { call };
    const backendBot = await call("bots.get", { botId });
    if (backendBot?.id !== botId || backendBot.spaceId !== workspaceId || backendBot.archivedAt) {
      fail(404, "workbench_not_found");
    }
    const detachedCall = (op, value, timeout) => rpc(op, value, { workspaceId, cookie }, timeout);
    return { call, detachedCall, backendBot };
  }

  async function checkedItem(call, list, args, itemId, botId) {
    if (!identifier(itemId)) fail(400, "invalid_workbench_request");
    const records = await call(list, args);
    const record = Array.isArray(records) && records.find((row) => row?.id === itemId && row.botId === botId);
    if (!record) fail(404, "workbench_not_found");
    return record;
  }

  function mailQueue() {
    try { return JSON.parse(readFileSync(join(mailDirectory, "queue.json"), "utf8")); }
    catch (error) { if (error.code === "ENOENT") return []; throw error; }
  }

  function saveMailQueue(queue) {
    mkdirSync(mailDirectory, { recursive: true, mode: 0o700 });
    const staged = join(mailDirectory, randomBytes(16).toString("hex"));
    try {
      writeFileSync(staged, JSON.stringify(queue), { flag: "wx", mode: 0o600 });
      renameSync(staged, join(mailDirectory, "queue.json"));
    } finally { rmSync(staged, { force: true }); }
  }

  function mailSummary({ nonce, subject, sendAt, status, deliveryReceipt }) {
    return { nonce, subject, sendAt, status, ...(deliveryReceipt && { deliveryReceipt }) };
  }

  const signature = row => createHash("sha256").update(JSON.stringify([
    row.sender, row.recipient, row.subject, Date.parse(row.sendAt), row.body,
  ])).digest("hex");

  function manageMail({ workspaceId, botId, operation, input }, device) {
    const queue = mailQueue();
    const scoped = queue.filter(row => row.workspaceId === workspaceId && row.device === device && row.botId === botId);
    if (operation === "account.mailScheduled") return scoped.slice().reverse().map(mailSummary);
    const existing = scoped.find(row => row.nonce === input.nonce);
    if (operation === "account.mailCancel") {
      if (existing?.status !== "scheduled") fail(409, "workbench_conflict");
      existing.status = "cancelled";
      delete existing.body;
      saveMailQueue(queue);
      return mailSummary(existing);
    }
    if (existing) {
      if (strictMailNonce) {
        const previous = existing.signature ?? (typeof existing.body === "string" ? signature(existing) : null);
        if (previous ? previous !== signature(input) : existing.sender !== input.sender || existing.recipient !== input.recipient ||
            existing.subject !== input.subject || Date.parse(existing.sendAt) !== Date.parse(input.sendAt)) fail(409, "workbench_conflict");
      }
      return mailSummary(existing);
    }
    if (Date.parse(input.sendAt) <= now()) fail(400, "account_invalid_fields");
    const job = { ...input, workspaceId, botId, device, status: "scheduled", ...(strictMailNonce && { signature: signature(input) }) };
    saveMailQueue([...queue, job]);
    return mailSummary(job);
  }

  async function execute(request, device, signal, ready = []) {
    const { workspaceId, botId, operation, input } = request;
    const requirePermission = (scope) => {
      if (!automation.read(workspaceId, device)[scope]) fail(403, "automation_permission_required");
    };
    try {
      if (operation === "automation.status") return automation.read(workspaceId, device);
      if (operation === "automation.set") {
        const result = automation.write(workspaceId, device, input.scope, input.allowed);
        if (input.scope === "macApps" && !input.allowed) execute.blockDeviceMail(device, workspaceId);
        return result;
      }
      if (operation.startsWith("account.")) requirePermission("macApps");
      if (operation === "task.start" || operation === "task.answer" && input.decision === "allow") {
        requirePermission("workspace");
      }
      // The native host verifies the linked Bot and authenticated local or paired device before dispatch.
      if (operation === "account.openApp") {
        if (typeof input.name !== "string" || !/^[^/\\:\p{Cc}]{1,120}$/u.test(input.name.normalize("NFKC")) ||
            !appKey(input.name)) fail(400, "account_invalid_fields");
        return await openApp(input.name.trim());
      }
      if (["account.mailSchedule", "account.mailScheduled", "account.mailCancel"].includes(operation))
        return manageMail(request, device);
      if (Object.hasOwn(accountTools, operation)) return await executeAccountAction(request, signal, fetchImpl, getAccountToken);
      if (operation.startsWith("link.") && device !== "local-mac") fail(403, "workbench_link_requires_mac");
      const manageModel = operation === "task.modelOptions" || operation === "task.attachModel";
      if (manageModel && device !== "local-mac") fail(403, "lumi_workbench_attach_requires_mac");
      const { call, detachedCall, backendBot } = await scoped(request, signal);
      if (operation === "link.candidates") {
        const bots = await call("bots.list", {});
        if (!Array.isArray(bots)) fail(502, "invalid_workbench_response");
        return bots.filter((bot) => bot?.spaceId === workspaceId && !bot.archivedAt &&
          identifier(bot.id) && typeof bot.name === "string" && bot.name.length <= 200)
          .map(({ id, name }) => ({ id, name }));
      }
      if (operation === "link.bind") {
        const existing = await call("bots.get", { botId: input.existingBotId });
        if (existing?.id !== input.existingBotId || existing.spaceId !== workspaceId || existing.archivedAt) {
          fail(404, "workbench_not_found");
        }
        return { botId: existing.id };
      }
      if (operation === "link.create") {
        const linked = await call("bots.createNativeLink", { nativeBotId: botId, name: request.linkName }).catch((error) => {
          if (error.message === "workbench_not_found") fail(409, "workbench_upgrade_required");
          throw error;
        });
        if (linked?.spaceId !== workspaceId || linked.id !== linkedWorkbenchBotId(workspaceId, botId)) {
          fail(502, "invalid_workbench_response");
        }
        return { botId: linked.id };
      }
      if (operation === "task.receipt") return workbenchTaskReceipt(call, botId, input.clientNonce);
      if (operation === "task.status") return workbenchRunState(call, botId, input.runId);
      if (operation === "task.artifact") {
        const file = (await workbenchRunArtifacts(call, botId, input.runId)).find(({ id }) => id === input.artifactId);
        if (!file) fail(404, "workbench_not_found");
        if (file.size > maxTaskAttachmentBytes) fail(413, "request_too_large");
        const result = await call("artifacts.get", { botId, artifactId: input.artifactId });
        if (result?.id !== file.id || typeof result.contentBase64 !== "string") fail(502, "invalid_workbench_response");
        const { name, mimeType, contentBase64 } = result;
        return { name, mimeType, contentBase64 };
      }
      if (operation === "task.answer") {
        const current = await workbenchRunState(call, botId, input.runId);
        if (!current.approvals.some(({ id }) => id === input.messageId)) fail(409, "workbench_approval_changed");
        if (input.decision === "allow") requirePermission("workspace");
        return call("threads.answer", { botId, runId: input.runId, messageId: input.messageId, answer: input.decision });
      }
      if (manageModel || operation === "task.models" || operation === "task.start") {
        if (operation === "task.start") {
          const saved = await workbenchTaskReceipt(call, botId, input.clientNonce);
          if (saved) return saved;
        }
        const models = await workbenchLumiModels(call, ready);
        if (operation === "task.models") return models.map(({ id, name }) => ({ id, name }));
        const managed = ready.filter((model) => model.source === "lumi-managed" && managedModelReference.test(model.id)
          && model.id === "lumi-managed:" + model.rawId);
        if (operation === "task.modelOptions") {
          const attached = new Set(models.map(({ id }) => id));
          return {
            connected: models.map(({ id, name }) => ({ id, name })),
            attachable: managed.filter(({ id }) => !attached.has(id)).map(({ id, rawId }) => ({ id, name: rawId })),
          };
        }
        const selected = models.find(({ id }) => id === input.modelId);
        if (operation === "task.attachModel") {
          const model = managed.find(({ id }) => id === input.modelId);
          if (!model) fail(409, "lumi_workbench_model_unavailable");
          if (selected) return { id: selected.id, name: selected.name };
          const result = await call("models.local.attachPrepared", { modelId: model.rawId }, 35_000).catch((error) => {
            if (error.message === "workbench_not_found") fail(409, "workbench_upgrade_required");
            throw error;
          });
          if (result?.modelId !== model.rawId ||
              !(await workbenchLumiModels(call, [model])).some(({ id }) => id === model.id)) {
            fail(502, "invalid_workbench_response");
          }
          return { id: model.id, name: model.rawId };
        }
        if (!selected) fail(409, "lumi_workbench_model_unavailable");
        const computer = await call("computer.status", { botId });
        if (computer?.nativeControlVersion !== 1) fail(409, "workbench_upgrade_required");
        if (computer.botId !== botId || computer.kind !== "docker") fail(409, "docker_computer_unavailable");
        requirePermission("workspace");
        const artifactIds = await stageTaskAttachments(call, botId, input);
        requirePermission("workspace");
        // The worker rechecks this explicit LUMI binding using the stored source message nonce.
        const result = await call("threads.send", { botId, text: input.text,
          clientNonce: "dapa-native-lumi:" + input.clientNonce,
          ...(artifactIds.length ? { artifactIds, imageHandling: "file" } : {}),
          modelOverride: { provider: selected.credential.provider, credentialId: selected.credential.id, modelId: selected.name } }, 35_000)
          .catch((error) => {
            if (error.message === "workbench_conflict") fail(409, "workbench_task_busy");
            throw error;
          });
        if (!identifier(result?.runId) || !identifier(result.taskId)) fail(502, "invalid_workbench_response");
        return { runId: result.runId, taskId: result.taskId };
      }
      const computer = operation.startsWith("computer.");
      const control = controlOperations.has(operation);
      if (computer) {
        const status = await call("computer.status", { botId });
        if (!object(status) || status.botId !== botId) fail(502, "invalid_workbench_response");
        const docker = status.kind === "docker";
        const available = docker && status.nativeControlVersion === 1;
        if (operation === "computer.browserPreview") {
          if (!docker || status.state !== "running") return { state: "unavailable" };
          return browserPreview(await call(operation, { botId }, 8_000).catch((error) => {
            if (error.message === "workbench_not_found") return { state: "unavailable" };
            throw error;
          }));
        }
        const key = `${workspaceId}:${backendBot.computerMode === "team" ? "team" : botId}`;
        const existing = holds.get(key);
        if (existing && (existing.expiresAt <= now() || status?.controlHolder !== "user") && !pending.has(key)) {
          forget(key, existing);
        }
        const owner = holds.get(key);
        const mine = owner?.device === device && owner?.botId === botId && !owner.releasing ? owner : null;
        if (operation === "computer.status") return { ...status, nativeControlsAvailable: available,
          hasNativeControl: Boolean(mine), controlledByOther: status.controlHolder === "user"
            ? !mine : Boolean(status.controlledByOther) };
        if (!docker) fail(409, "docker_computer_unavailable");
        if (!available) fail(409, "workbench_upgrade_required");
        if (!control) return await call(operation, { ...input, path: input.path ?? "", botHomeOnly: true, botId });
        if (requiresControl.has(operation) && !mine) fail(403, "native_control_required");
        if (["computer.release", "computer.heartbeat"].includes(operation) && input.leaseId !== mine?.id) {
          fail(409, "native_control_changed");
        }
        if (operation === "computer.uploadFile" && input.leaseId !== undefined && input.leaseId !== mine?.id) {
          fail(409, "native_control_changed");
        }
        if (operation === "computer.stop" && !mine && status.controlHolder === "user") fail(409, "native_control_in_use");
        if (operation === "computer.takeover") {
          if (status.nativeControlClaimVersion !== 1 || status.nativeControlHeartbeat !== true) {
            fail(409, "workbench_upgrade_required");
          }
          if (pending.has(key) || (!mine && (owner || status.controlHolder === "user"))) fail(409, "native_control_in_use");
          if (mine) return { expiresAt: new Date(mine.expiresAt).toISOString(), leaseId: mine.id };
          pending.add(key);
          try {
            const nativeControlClaim = randomBytes(32).toString("hex");
            const nativeControlClaimHash = createHash("sha256").update(nativeControlClaim).digest("hex");
            const result = await detachedCall(operation, { botId, requireFresh: true, dockerOnly: true,
              nativeLease: true, nativeControlClaimHash });
            const expiresAt = Date.parse(result?.expiresAt);
            if (typeof result?.leaseId !== "string" || nativeControlLease.exec(result.leaseId)?.[1] !== nativeControlClaimHash ||
                !Number.isFinite(expiresAt) || expiresAt <= now()) {
              fail(502, "invalid_workbench_response");
            }
            const proof = { expectedLeaseId: result.leaseId, nativeControlClaim };
            const hold = { botId, device, id: result.leaseId, expiresAt, proof,
              release: () => detachedCall("computer.release", { botId, ...proof, dockerOnly: true }) };
            holds.set(key, hold);
            touch(key, hold);
            if (controlWorkspace !== workspaceId || signal?.aborted) {
              await relinquish(key, hold).catch(() => {});
              fail(409, "native_control_changed");
            }
            return { leaseId: hold.id, expiresAt: result.expiresAt };
          } finally { pending.delete(key); }
        }
        if (operation === "computer.screenUrl") {
          const viewOnly = input.viewOnly !== false;
          if (!viewOnly && !mine) fail(403, "native_control_required");
          const result = await call(operation, { botId, viewOnly, dockerOnly: true,
            ...(status.nativeScreenSurfaces === true ? { nativeClient: true } : {}),
            ...(!viewOnly ? mine.proof : {}) });
          return pathForScreen(result, viewOnly ? "view" : "control", screenAlias, viewOnly ? undefined : mine.id);
        }
        if (operation === "computer.terminalUrl" && status.nativeScreenSurfaces !== true) {
          fail(409, "workbench_upgrade_required");
        }
        const { leaseId: _ignored, ...operationInput } = input;
        const result = await call(operation, { ...operationInput, botId, ...mine?.proof,
          ...(operation === "computer.uploadFile" ? { botHomeOnly: true } : { dockerOnly: true }),
          ...(operation === "computer.stop" && !mine ? { requireNoUserControl: true } : {}),
          ...(operation === "computer.heartbeat" ? { nativeLease: true } : {}),
          ...(operation === "computer.terminalUrl" ? { nativeClient: true } : {}) },
          ["computer.boot", "computer.stop"].includes(operation) ? 90_000 : undefined);
        if (mine && holds.get(key) === mine) {
          if (["computer.release", "computer.stop"].includes(operation)) forget(key, mine);
          if (operation === "computer.heartbeat") {
            const expiresAt = Date.parse(result?.expiresAt);
            if (!Number.isFinite(expiresAt) || expiresAt <= now()) fail(502, "invalid_workbench_response");
            mine.expiresAt = expiresAt;
            touch(key, mine);
          }
        }
        return operation === "computer.terminalUrl" ? pathForScreen(result, "control", screenAlias, mine.id) : result;
      }

      if (operation === "memory.list") return await call(operation, { scope: "bot", botId });
      if (operation === "memory.update") await checkedItem(call, "memory.list", { scope: "bot", botId }, input.documentId, botId);
      let routine;
      if (operation.startsWith("routines.") && !["routines.list", "routines.create"].includes(operation)) {
        routine = await checkedItem(call, "routines.list", { botId }, input.routineId, botId);
      }
      if (["routines.create", "routines.update", "routines.testRun"].includes(operation)) {
        const { lumiModelId, ...routineInput } = input;
        const testing = operation === "routines.testRun";
        if ((input.active === true && !lumiModelId) || (testing && !lumiModelId && !routine?.nativeLumiBound) ||
            (operation === "routines.update" && routine.active && !routine.nativeLumiBound && input.active !== false && !lumiModelId)) {
          fail(409, "lumi_routine_unavailable");
        }
        if (lumiModelId || testing) {
          const crons = input.crons ?? routine?.crons;
          if (!Array.isArray(crons) || !crons.length || crons.some((cron) => typeof cron !== "string" || cron.trim() === "@once") ||
              routine?.webhookEnabled || routine?.githubEnabled || routine?.messageProvider || routine?.emailSenders || routine?.watch) {
            fail(409, "native_routine_schedule_only");
          }
          const support = await call("routines.nativeLumiStatus", { botId }).catch((error) => {
            if (error.message === "workbench_not_found") fail(409, "workbench_upgrade_required");
            throw error;
          });
          if (support?.version !== 1) fail(409, "workbench_upgrade_required");
          if (lumiModelId) {
            const model = (await workbenchLumiModels(call, ready)).find(({ id }) => id === lumiModelId);
            if (!model) fail(409, "lumi_routine_unavailable");
            routineInput.nativeLumi = { credentialId: model.credential.id, modelId: model.name };
          }
        }
        return await call(operation, operation === "routines.create" ? { ...routineInput, botId } : routineInput);
      }
      if (["scratchpad.update", "scratchpad.remove"].includes(operation)) {
        await checkedItem(call, "scratchpad.list", { botId, includeDone: true }, input.itemId, botId);
      }
      const needsBot = ["memory.budget", "routines.list", "scratchpad.list", "scratchpad.create"].includes(operation);
      return await call(operation, needsBot ? { ...input, botId } : input);
    } catch (error) {
      if (session?.workspaceId === workspaceId &&
          (error.message === "workbench_session_expired" || operation === "computer.status" && error.status === 503)) session = undefined;
      throw error;
    }
  }

  execute.sendDueMail = async (workspaceId, allowed, eligible = () => true, recordDelivery) => {
    // Persist the claim before handing mail to the bridge. An interrupted submission stays uncertain.
    for (const candidate of mailQueue().filter(row => row.workspaceId === workspaceId &&
      eligible(row) && row.status === "scheduled" && Date.parse(row.sendAt) <= now())) {
      const queue = mailQueue();
      const matches = row => row.workspaceId === workspaceId && row.botId === candidate.botId &&
        row.device === candidate.device && row.nonce === candidate.nonce;
      const job = queue.find(matches);
      if (job?.status !== "scheduled") continue;
      const permitted = allowed(job.device, job.botId) && (!strictMailNonce || job.signature === signature(job));
      const { sender, recipient, subject, body, nonce } = job;
      job.status = permitted ? "uncertain" : "blocked";
      delete job.body;
      saveMailQueue(queue);
      if (!permitted) continue;
      try {
        const request = { workspaceId, botId: job.botId, operation: "account.mailSend",
          input: { sender, recipient, subject, body, nonce, device: job.device } };
        const send = () => executeAccountAction(request, undefined, fetchImpl, getAccountToken);
        const delivery = recordDelivery ? await recordDelivery(request, send) : null;
        const accepted = recordDelivery ? delivery.receipt.status === "accepted" && !delivery.inFlight :
          (await send()).status === "submitted";
        const latest = mailQueue();
        const item = latest.find(matches);
        if (delivery) item.deliveryReceipt = delivery.receipt;
        item.status = accepted ? "submitted" : ["failed", "cancelled"].includes(delivery?.receipt.status) ? delivery.receipt.status : "uncertain";
        saveMailQueue(latest);
      } catch { /* Keep the persisted uncertain receipt for manual inspection. */ }
    }
  };
  execute.blockDeviceMail = (device, workspaceId) => {
    const jobs = mailQueue();
    const pending = jobs.filter(row => row.device === device && row.status === "scheduled" &&
      (!workspaceId || row.workspaceId === workspaceId));
    if (!pending.length) return;
    for (const job of pending) { job.status = "blocked"; delete job.body; }
    saveMailQueue(jobs);
  };
  execute.revokeDevice = async (device, leaseId) => {
    await Promise.all([...holds].filter(([, hold]) => hold.device === device && (leaseId === undefined || hold.id === leaseId))
      .map(([key, hold]) => relinquish(key, hold)));
  };
  execute.permissionsFor = (workspaceId, device) => automation.read(workspaceId, device);
  return execute;
}
