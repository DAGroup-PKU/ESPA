// SPDX-License-Identifier: MIT
import { lookup } from "node:dns/promises";
import { isIP } from "node:net";
import { bounded, isPublicAddress, pinnedRequest } from "./web/transport.mjs";

const record = value => value !== null && typeof value === "object" && !Array.isArray(value);
const taskID = value => typeof value === "string" && /^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$/.test(value);
const statuses = new Set(["accepted", "queued", "running", "succeeded", "failed", "cancelled"]);
const reserved = /^(?:host|connection|content-.*|proxy-.*|te|trailer|transfer-encoding|upgrade|expect|accept|accept-encoding|idempotency-key|cookie|forwarded|x-forwarded-.*|x-http-method-override)$/i;

function permitted(address, url, allowPrivate) {
  if (!isIP(address) || address.includes("%")) return false;
  if (address === "100.100.100.200" || address === "168.63.129.16") return false;
  if (isPublicAddress(address)) return url.protocol === "https:";
  if (!allowPrivate) return false;
  if (isIP(address) === 6) {
    const ip = new URL("http://[" + address + "]/").hostname;
    return ip === "[::1]" || (/^\[f[cd][0-9a-f]{2}:/.test(ip) && ip !== "[fd00:ec2::254]");
  }
  const [a, b] = address.split(".").map(Number);
  return a === 127 || a === 10 || (a === 192 && b === 168) || (a === 172 && b >= 16 && b <= 31) ||
    (a === 100 && b >= 64 && b <= 127);
}

function baseURL(value, allowPrivate) {
  const text = typeof value === "string" && value.trim();
  const url = text && URL.parse(text);
  if (!url || text.length > 2048 || url.href.length > 2048 || !/^https?:\/\/[^/@]/i.test(text) ||
      /[\s\\?#\p{Cc}\p{Bidi_Control}]/u.test(text) ||
      url.username || url.password || url.port === "0") throw Error("请填写不含凭据、查询参数和片段的机器人 API 基础地址。");
  const host = url.hostname.replace(/^\[|\]$|\.$/g, "");
  if (!host || ["metadata.google.internal", "metadata.goog"].includes(host) ||
      (!allowPrivate && (url.protocol !== "https:" || /(?:^|\.)(?:localhost|local|internal)$/.test(host))) ||
      (isIP(host) && !permitted(host, url, allowPrivate))) throw Error("机器人地址不在允许的网络范围内。");
  return url.href.replace(/\/+$/, "");
}

export function validateRobotConfig(config) {
  const { name, enabled = false, allowPrivate = false, auth = { type: "none" }, capabilities } = config ?? {};
  if (typeof name !== "string" || !name.trim() || name.trim().length > 120 || /[\p{Cc}\p{Bidi_Control}]/u.test(name) ||
      typeof enabled !== "boolean" || typeof allowPrivate !== "boolean") throw Error("请检查机器人名称和连接选项。");
  const baseUrl = baseURL(config.baseUrl, allowPrivate);
  if (!["none", "bearer", "header"].includes(auth?.type)) throw Error("不支持此机器人认证方式。");
  const normalizedAuth = { type: auth.type };
  if (auth.type === "header") {
    const header = typeof auth.name === "string" && auth.name.trim();
    if (!header || !/^[A-Za-z][A-Za-z0-9_-]{0,119}$/.test(header) || reserved.test(header))
      throw Error("请提供有效的机器人 API 密钥请求头名称。");
    normalizedAuth.name = header;
  }
  if (!Array.isArray(capabilities) || !capabilities.length || capabilities.length > 40)
    throw Error("请配置 1 至 40 项机器人能力。");
  const ids = new Set();
  const allowed = capabilities.map(item => {
    const id = typeof item?.id === "string" && item.id.trim();
    const { description = "" } = item ?? {};
    if (!id || !/^[a-z][a-z0-9_.-]{0,63}$/.test(id) || ids.has(id) || typeof description !== "string" ||
        description.trim().length > 500 || /\p{Bidi_Control}/u.test(description))
      throw Error("请检查机器人能力标识、重复项和说明。");
    ids.add(id);
    return { id, description: description.trim() };
  });
  return { name: name.trim(), baseUrl, enabled, allowPrivate, auth: normalizedAuth, capabilities: allowed };
}

export function validateRobotArgs(config, tool, args) {
  if (config?.enabled !== true) throw Error("机器人连接已停用。");
  if (!record(args)) throw Error("机器人任务参数无效。");
  if (tool === "robot_get_task" || tool === "robot_cancel_task") {
    if (Object.keys(args).length !== 1 || !taskID(args.task_id)) throw Error("请检查机器人任务编号。");
    return { task_id: args.task_id };
  }
  if (tool !== "robot_submit_task") throw Error("不支持此机器人操作。");
  const capability = typeof args.capability === "string" && args.capability.trim();
  const instruction = typeof args.instruction === "string" && args.instruction.trim();
  if (!config.capabilities.some(item => item.id === capability)) throw Error("机器人尚未授权此能力。");
  if (!instruction || instruction.length > 8000 || /\p{Bidi_Control}/u.test(instruction) ||
      Object.keys(args).some(key => !["capability", "instruction", "parameters"].includes(key)) ||
      (args.parameters !== undefined && !record(args.parameters))) throw Error("请检查机器人任务指令和参数。");
  return { capability, instruction, ...(args.parameters && { parameters: args.parameters }) };
}

function parseResponse(response, expectedId, credential) {
  const { taskId, status, message, result } = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(response.body));
  if (!taskID(taskId) || (expectedId && taskId !== expectedId) || !statuses.has(status) ||
      (response.status === 202 && status === "succeeded") ||
      (message !== undefined && (typeof message !== "string" || message.length > 2000)) ||
      (credential && taskId.includes(credential))) throw Error("invalid_robot_response");
  const value = { taskId, status };
  if (message !== undefined) value.message = credential ? message.replaceAll(credential, "[已隐藏]") : message;
  // A controller may echo authorization in a nested result, including its keys.
  if (result !== undefined && !(credential && JSON.stringify(result).includes(JSON.stringify(credential).slice(1, -1))))
    value.result = result;
  return value;
}

export async function executeRobotApiOperation({ config, tool, args, credential, requestId, runId, botId, signal,
  resolve = lookup, send = pinnedRequest }) {
  const settings = validateRobotConfig(config);
  const { auth, baseUrl, allowPrivate } = settings;
  const input = validateRobotArgs(settings, tool, args);
  const headers = ["Accept: application/json"];
  if (auth.type !== "none") {
    if (typeof credential !== "string" || !/^[\x21-\x7e]{1,4096}$/.test(credential)) throw Error("请检查机器人凭据。");
    headers.push(auth.type === "bearer" ? "Authorization: Bearer " + credential : auth.name + ": " + credential);
  }
  const path = input.task_id ? "/" + encodeURIComponent(input.task_id) : "";
  const url = new URL(baseUrl + "/tasks" + path + (tool === "robot_cancel_task" ? "/cancel" : ""));
  const write = tool !== "robot_get_task";
  let body;
  if (write) {
    if (typeof requestId !== "string" || !/^[\x21-\x7e]{1,500}$/.test(requestId)) throw Error("缺少机器人请求标识。");
    headers.push("Content-Type: application/json", "Idempotency-Key: " + requestId);
    const context = { requestId, ...(runId && { runId }), ...(botId && { botId }) };
    body = JSON.stringify({ ...(input.task_id ? {} : input), context });
    if (Buffer.byteLength(body) > 64_000) throw Error("机器人请求内容过大。");
  }
  const timeout = AbortSignal.timeout(30_000);
  const deadline = signal ? AbortSignal.any([signal, timeout]) : timeout;
  const host = url.hostname.replace(/^\[|\]$/g, "");
  let addresses;
  try {
    addresses = isIP(host) ? [{ address: host }] :
      await bounded(() => resolve(host, { all: true, order: "ipv4first" }), deadline);
  } catch {
    throw Error("无法解析机器人地址，未发送请求。");
  }
  if (!addresses.length || !addresses.every(({ address }) => permitted(address, url, allowPrivate)))
    throw Error("机器人地址不在允许的网络范围内。");
  if (deadline.aborted) throw Error("已中止机器人请求。");
  // Pin a single checked address for this call. Never retry a write after the socket may have sent it.
  let response;
  try {
    response = await send(url.href, { address: addresses[0].address, document: true, maxBytes: 100_000,
      method: write ? "POST" : "GET", headers, body, signal: deadline });
    if (response.ok && response.status !== 206) return parseResponse(response, input.task_id, credential);
  } catch { /* Discard transport and parsing details that could contain credentials. */ }
  const code = response?.status;
  if (code >= 400 && code < 500 && code !== 408) throw Error("机器人拒绝了请求（HTTP " + code + "）。");
  if (!write) throw Error("未能确认机器人任务状态。");
  throw Object.assign(Error("机器人可能已受理请求，请先核对状态，不要重复提交。"), { uncertain: true });
}
