// SPDX-License-Identifier: MIT
import { createHash, randomUUID } from "node:crypto";
import { readFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";

export const reminderToolSchema = {
  name: "mac_reminder_create",
  description: "Create a timed reminder in macOS Reminders after the user confirms its list, title and time. Use an ISO 8601 due time with an explicit timezone. Ask for the list when ambiguous.",
  inputSchema: { type: "object", additionalProperties: false, required: ["title", "due"], properties: {
    title: { type: "string", maxLength: 256 }, due: { type: "string" },
    list: { type: "string", maxLength: 512, description: "Exact Reminders list name or ID, if the user specified one." },
  } },
};

const failed = (text) => ({ isError: true, text });
const unavailable = () => failed("未能读取 Mac 提醒事项连接。请打开 DAPA Pairing，检查「Mac 应用控制」和「授权提醒事项」。");
const identifier = (value, limit) => typeof value === "string" && value.trim().length > 0 && value.length <= limit
  && !/[\p{Cc}\p{Bidi_Control}]/u.test(value);
const uncertain = () => ({ status: "uncertain", uncertain: true, isError: true, text: "提醒事项可能已写入，但未能按项目 ID 核对。请在 Mac 提醒事项中检查，本轮请勿重新创建。" });

function parseDue(value) {
  const parts = typeof value === "string" && /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2})(:\d{2})?(Z|[+-]\d{2}:\d{2})$/.exec(value);
  if (!parts) return null;
  const local = parts[1] + (parts[2] ?? ":00");
  const instant = Date.parse(local + parts[3]);
  const wall = Date.parse(local + "Z");
  const year = Number(local.slice(0, 4));
  if (year < 1970 || year > 2200 || !Number.isFinite(instant) || !Number.isFinite(wall)
    || new Date(wall).toISOString().slice(0, 19) !== local) return null;
  return { display: local + parts[3], utc: new Date(instant).toISOString() };
}

export function macReminderBridge({ fetchImpl = fetch,
  tokenFile = join(homedir(), "Library/Application Support/ESPA2-Dev/AppBridge/token") } = {}) {
  return async (name, args, signal) => {
    const token = (await readFile(tokenFile, "utf8")).trim();
    if (!/^[A-Za-z0-9_-]{32,256}$/.test(token)) throw new Error("bridge_token_unavailable");
    const timeout = AbortSignal.timeout(45_000);
    const id = randomUUID();
    const response = await fetchImpl("http://127.0.0.1:39766/mcp", { method: "POST", redirect: "error",
      signal: signal ? AbortSignal.any([signal, timeout]) : timeout,
      headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id, method: "tools/call", params: { name, arguments: args } }) });
    if (!response.ok) throw new Error("bridge_unavailable");
    const envelope = await response.json();
    if (envelope.id !== id || envelope.result?.isError || envelope.result?.content?.[0]?.type !== "text")
      throw new Error("bridge_operation_failed");
    return JSON.parse(envelope.result.content[0].text);
  };
}

export function reminderTool(callBridge = macReminderBridge()) {
  const attempts = new WeakMap();
  return async (args, turn, isActive, signal) => {
    if (!turn?.durableRun || !turn.canConfirm || !turn.requestId || typeof turn.ask !== "function" || !isActive())
      return failed("请在新版 ESPA 的 Mac 普通聊天中确认并创建提醒事项。");
    if (!args || Object.keys(args).some((name) => !Object.hasOwn(reminderToolSchema.inputSchema.properties, name)))
      return failed("提醒事项工具只接受标题、到期时间和可选清单。");
    if (!identifier(args?.title, 256) || (args.list !== undefined && !identifier(args.list, 512)))
      return failed("请提供提醒标题，以及要使用的清单名称。");
    const due = parseDue(args.due);
    if (!due) return failed("请提供真实日期、时间和明确的时区，例如 2027-01-08T09:30:00+08:00。");
    const title = args.title.trim();
    const active = () => !signal?.aborted && isActive();
    const bridge = (name, input) => {
      if (!active()) throw new Error("turn_ended");
      return callBridge(name, input, signal);
    };
    try {
      const status = await bridge("mac_apps_status", {});
      if (status?.writeOperationsEnabled !== true || status.automationAuthorization?.reminders !== "allowed")
        return failed("Mac 提醒事项尚未授权写入。请在 DAPA Pairing 中启用 Mac 应用控制，再点「授权提醒事项」检查权限。");
      const rows = await bridge("mac_reminder_lists", {});
      if (!Array.isArray(rows)) return unavailable();
      const lists = rows.filter((row) => identifier(row?.id, 512) && identifier(row.name, 512));
      if (!lists.length) return failed("Mac 提醒事项中没有可选择的清单。");
      const choice = args.list?.trim();
      const matches = choice ? lists.filter((row) => row.id === choice || row.name === choice) : lists;
      if (matches.length !== 1) {
        const options = (matches.length ? matches : lists).map((row) =>
          lists.some((other) => other.id !== row.id && other.name === row.name) ? row.name + " (" + row.id + ")" : row.name);
        return failed("请用户选择一个明确的提醒事项清单：" + options.join("、"));
      }
      const list = matches[0];
      const key = createHash("sha256").update(JSON.stringify(["espa-reminder", turn.workspaceId, turn.conversationId,
        turn.requestId, list.id, title, due.utc])).digest("hex");
      let scoped = attempts.get(turn);
      if (!scoped) { scoped = new Map(); attempts.set(turn, scoped); }
      if (!scoped.has(key)) scoped.set(key, execute());
      return await scoped.get(key);

      async function execute() {
        const description = `清单：${list.name}（${list.id}）\n标题：${title}\n到期及提醒时间：${due.display}`;
        let receipt = await bridge("mac_action_receipt", { request_id: key });
        if (receipt?.status === "not_found" && receipt.request_id === key) {
          const approved = await turn.ask({ title: "创建 Mac 提醒事项", heading: "在提醒事项中添加这一项？",
            detail: title, preview: description, confirmLabel: "确认创建", cancelLabel: "取消", exactConfirmation: true });
          if (approved !== true || !active()) return { status: "cancelled", ...failed("本次提醒事项未获确认，已取消。") };
          try {
            receipt = await bridge("mac_reminder_create", { request_id: key, list_id: list.id, title, due: due.utc });
          } catch {
            // The bridge records the request before calling Reminders. Recover only by reading its receipt.
            try { receipt = await bridge("mac_action_receipt", { request_id: key }); } catch { return uncertain(); }
          }
        }
        if (receipt?.status !== "created" || receipt.request_id !== key || receipt.list_id !== list.id || !identifier(receipt.id, 512))
          return uncertain();
        let item;
        try { item = await bridge("mac_reminder_get", { list_id: list.id, reminder_id: receipt.id }); } catch { return uncertain(); }
        if (item?.status !== "found" || item.list_id !== list.id || item.id !== receipt.id || item.title !== title
          || item.completed !== false || Date.parse(item.due) !== Date.parse(due.utc) || Date.parse(item.remind_at) !== Date.parse(due.utc))
          return uncertain();
        return { status: "succeeded", receiptMessage: `已创建并回读核对提醒「${title}」（${list.name}，${due.display}）。`, text: "已在 Mac 提醒事项中创建并回读核对。\n" + description + "\n项目 ID：" + item.id };
      }
    } catch { return unavailable(); }
  };
}
