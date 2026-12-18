// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { execFile } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { existsSync } from "node:fs";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { isAbsolute, join } from "node:path";
import { promisify } from "node:util";
import { validateWorkbenchRequest } from "./workbench.mjs";
import { meetingManagement, validWindowsArgs } from "./windows-actions.mjs";
import { recordToolTraffic } from "./tool-traffic.mjs";

const execute = promisify(execFile);
const isID = id => typeof id === "string" && /^\d{1,32}$/.test(id);
const authRequired = "腾讯会议尚未授权或登录已过期。请点击对话框旁的「授权腾讯会议」，在腾讯官方页面完成登录后再试。";
const meetingError = message => Object.assign(new Error(message), { meetingMessage: message });

function executable() {
  const { LUMI_TMEET_EXE, APPDATA, LOCALAPPDATA } = process.env;
  if (process.platform === "linux") {
    if (LUMI_TMEET_EXE && !isAbsolute(LUMI_TMEET_EXE)) throw meetingError("LUMI_TMEET_EXE 需要使用绝对路径。");
    return LUMI_TMEET_EXE || "tmeet";
  }
  const binary = [LUMI_TMEET_EXE,
    APPDATA && join(APPDATA, "npm/node_modules/@tencentcloud/tmeet/dist/tmeet-Windows-x86_64.exe"),
    LOCALAPPDATA && join(LOCALAPPDATA, "LUMI/tools/tencent-meeting/tmeet.exe"),
  ].find(path => path && isAbsolute(path) && existsSync(path));
  if (!binary) throw meetingError("请安装腾讯会议官方 CLI（npm install -g @tencentcloud/tmeet），再重试。");
  return binary;
}

async function officialCLI(args, signal) {
  const binary = executable();
  try {
    const { stdout, stderr } = await execute(binary, args, { windowsHide: true, signal, timeout: 45_000, maxBuffer: 1024 * 1024 });
    if (args.includes("--format") && args.at(-1) === "json") {
      const receipt = JSON.parse(stdout);
      const outbound = ["create","update","cancel","invitees-add"].includes(args[1])
        ? args.slice(2,-2).filter((_,i) => i % 2 === 1).reduce((n,s) => n + Buffer.byteLength(s),0) : 0;
      recordToolTraffic(outbound, receipt.data == null ? 0 : Buffer.byteLength(JSON.stringify(receipt.data)));
    }
    return args[0] === "auth" ? stdout + "\n" + stderr : stdout;
  } catch (error) {
    signal?.throwIfAborted();
    if (error.code === "ENOENT") throw meetingError("请安装腾讯会议官方 CLI（npm install -g @tencentcloud/tmeet），或设置 LUMI_TMEET_EXE 的绝对路径。");
    if (/500269/.test(error.stderr || "")) throw meetingError("当前腾讯账号不支持按邮箱查询联系人，请提供受邀人的腾讯会议 open_id，或用邮箱发送入会链接。");
    if (/500246/.test(error.stderr || "")) throw meetingError("腾讯会议账号的 MCP/CLI 调用额度已用完（500246）。请在腾讯会议客户端中核对，或在额度恢复后重试。");
    throw meetingError("腾讯会议 CLI 调用失败，请检查本机登录状态和网络。");
  }
}

function meetingInfo(raw) {
  const rows = JSON.parse(raw)?.data?.meeting_info_list;
  if (rows?.length !== 1 || !isID(rows[0]?.meeting_id)) throw meetingError("腾讯会议回执缺少可核对的会议 ID。");
  return rows[0];
}

function meetingTime(value) {
  if (/^\d{9,11}$/.test(String(value))) return new Date(Number(value) * 1000).toISOString();
  return typeof value === "string" && Number.isFinite(Date.parse(value)) ? value : null;
}

export function createWindowsMeeting(directory, run = officialCLI) {
  async function status(signal) {
    const text = await run(["auth", "status"], signal);
    if (/^\s*Logged in\s*$/im.test(text) && !/RefreshToken:\s*expired/i.test(text)) return { ok: true, message: "腾讯会议已登录。" };
    if (/not logged in|RefreshToken:\s*expired/i.test(text)) return { ok: false, message: authRequired };
    throw meetingError("无法确认腾讯会议 CLI 的登录状态。");
  }

  async function lookup(id, signal) {
    const row = meetingInfo(await run(["meeting", "get", "--meeting-id", id, "--format", "json"], signal));
    const url = URL.parse(row.join_url);
    if (row.meeting_id !== id || url?.protocol !== "https:" || url.username || url.password || url.port ||
        !["meeting.tencent.com", "wemeet.qq.com", "voovmeeting.com"].some(host => url.hostname === host || url.hostname.endsWith("." + host)))
      throw meetingError("腾讯会议查询结果中的会议 ID 或入会链接无法核实。");
    return { ok: true, meeting_id: id, subject: row.subject, start: meetingTime(row.start_time), end: meetingTime(row.end_time), join_url: url.href };
  }

  async function schedule(args, { workspaceId, requestId }, signal) {
    validateWorkbenchRequest({ workspaceId: "local", botId: "meeting", operation: "account.meetingSchedule", input: args });
    const { subject, start, end } = args;
    const fingerprint = createHash("sha256").update(JSON.stringify([subject, Date.parse(start), Date.parse(end)])).digest("hex");
    const key = createHash("sha256").update(JSON.stringify([workspaceId, requestId])).digest("hex");
    await mkdir(directory, { recursive: true, mode: 0o700 });
    const receipt = join(directory, key + ".json");
    let id;
    try {
      await writeFile(receipt, JSON.stringify({ fingerprint }), { flag: "wx", mode: 0o600 });
    } catch (error) {
      if (error.code !== "EEXIST") throw error;
      const previous = JSON.parse(await readFile(receipt, "utf8"));
      if (previous.fingerprint !== fingerprint || !isID(previous.id))
        return { ok: false, message: "本次请求已有预约记录，结果尚待核对。请在腾讯会议中查看后再操作，以免重复预约。" };
      id = previous.id;
    }
    if (!id) {
      try {
        const row = meetingInfo(await run(["meeting", "create", "--subject", subject, "--start", start, "--end", end, "--format", "json"], signal));
        id = row.meeting_id;
        const temporary = receipt + "." + randomUUID();
        await writeFile(temporary, JSON.stringify({ fingerprint, id }), { flag: "wx", mode: 0o600 });
        await rename(temporary, receipt);
      } catch {
        return { ok: false, message: id ? "腾讯已返回会议 ID " + id + "，本机保存回执失败。请按此 ID 查询。" :
          "未取得腾讯会议的预约回执，预约结果未知。请先在腾讯会议中核对，避免重复创建。" };
      }
    }
    try {
      const verified = await lookup(id, signal);
      if (verified.subject !== subject || Date.parse(verified.start) !== Date.parse(start) || Date.parse(verified.end) !== Date.parse(end))
        return { ok: false, message: "腾讯会议 ID " + id + " 的详情与已确认的预约不一致，请按此 ID 核对。" };
      return verified;
    }
    catch { return { ok: false, message: "腾讯已返回会议 ID " + id + "，暂未查回入会链接。请按此 ID 重试查询。" }; }
  }

  const tool = async (name, args, context, signal) => {
    const auth = await status(signal);
    if (!auth.ok || name === "tencent_meeting_status") return auth;
    if (name === "tencent_meeting_get" && isID(args.meeting_id)) return lookup(args.meeting_id, signal);
    if (name === "tencent_meeting_schedule") return schedule(args, context, signal);
    if (Object.hasOwn(meetingManagement,name) && validWindowsArgs(name,args)) {
      async function command(argv) {
        const packet = JSON.parse(await run([...argv,"--format","json"],signal));
        if (packet.error_info?.error_code || packet.code || (!Object.hasOwn(packet,"data") && !/^success$/i.test(packet.message || ""))) throw meetingError("腾讯会议未确认此次操作。");
        return packet.data || {};
      }
      if (name === "tencent_meeting_list") {
        const events = new Map();
        for (const status of args.status && args.status !== "all" ? [args.status] : ["pending","ended"]) {
          let token;
          const seen = new Set();
          do {
            const argv = ["meeting",status === "ended" ? "list-ended" : "list","--page-size","20"];
            if (token) argv.push("--page-token",token);
            if (args.start) argv.push("--start",args.start,"--end",args.end);
            const data = await command(argv);
            for (const row of data.meeting_info_list || data.meeting_list || []) {
              if (isID(row.meeting_id)) events.set(row.meeting_id, [row.subject,meetingTime(row.start_time),"ID " + row.meeting_id].filter(Boolean).join(" · "));
            }
            if (!(data.has_more || Number(data.remaining) > 0)) break;
            token = String(data.next_page_token || data.next_cursory || data.next_pos || "");
            if (!token || seen.has(token) || seen.size >= 100) throw meetingError("腾讯会议分页未能完整返回，请缩小查询时段。");
            seen.add(token);
          } while (token);
        }
        return { ok:true,message: (args.start ? "指定时段" : "腾讯会议（已结束会议默认最近 30 天）") + "\n" + ([...events.values()].join("\n") || "未查到会议。") };
      }
      const details = meetingInfo(await run(["meeting","get","--meeting-id",args.meeting_id,"--format","json"],signal));
      if (details.meeting_id !== args.meeting_id) throw meetingError("会议 ID 不匹配。");
      if (Number(details.meeting_type) === 1) throw meetingError("系列会议请在腾讯会议中选择具体场次。");
      const revision = JSON.stringify([details.meeting_id,details.subject,details.start_time,details.end_time]);
      if (context.preview) return { ok:true, message:[details.subject,meetingTime(details.start_time),meetingTime(details.end_time)].join("\n"),revision };
      if (context.reviewed !== revision) throw meetingError("会议已变化，请重新确认。");
      const idArg = ["--meeting-id",args.meeting_id];
      if (name === "tencent_meeting_update") {
        await command(["meeting","update",...idArg,"--start",args.start,"--end",args.end]);
        const actual = await lookup(args.meeting_id,signal);
        if (Date.parse(actual.start) !== Date.parse(args.start) || Date.parse(actual.end) !== Date.parse(args.end)) throw meetingError("已提交改期，但查回时间与请求不一致。");
        return actual;
      }
      if (name === "tencent_meeting_cancel") {
        await command(["meeting","cancel",...idArg]);
        return { ok:true,message:"腾讯已确认取消会议：" + details.subject + "（" + args.meeting_id + "）" };
      }
      let target = args.open_id;
      if (!target) {
        const found = await command(["contact","lookup-by-email","--emails",args.email]);
        const matches = Object.values(found).flat().filter(row => row && row.email?.toLowerCase() === args.email.toLowerCase() && /^[\w-]+$/.test(row.open_id));
        if (matches.length !== 1) throw meetingError("未找到唯一受邀人，请提供腾讯会议 open_id。");
        target = matches[0].open_id;
      }
      await command(["meeting","invitees-add",...idArg,"--invitees",target]);
      return { ok:true,message:"腾讯已接受添加受邀人的请求：" + (args.email || target) + "。如需邮件邀请，请发送入会链接。" };
    }
    return { ok: false, message: "请提供腾讯会议回执中的完整会议 ID。" };
  };
  let login;
  tool.authorize = async signal => {
    const auth = await status(signal);
    if (auth.ok) return auth;
    if (!login) {
      const child = execFile(executable(), ["auth", "login"], { windowsHide: true, timeout: 310_000 }, () => { login = null; });
      login = child;
      await new Promise((resolve, reject) => { child.once("spawn", resolve); child.once("error", reject); });
    }
    return { message: "腾讯官方登录已启动，请在浏览器中完成授权，再回到对话。" };
  };
  return tool;
}
