// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { execFile,spawn } from "node:child_process";
import { once } from "node:events";
import { existsSync } from "node:fs";
import { readFile,stat,writeFile } from "node:fs/promises";
import { connect } from "node:net";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { createHash,randomUUID } from "node:crypto";
import { delimiter, dirname, isAbsolute, join } from "node:path";
import { runWindows, validWindowsArgs } from "./windows-actions.mjs";
import { recordToolTraffic } from "./tool-traffic.mjs";

const execute = promisify(execFile);
const hash = value => createHash("sha256").update(JSON.stringify(value)).digest("hex");
const success = message => ({ ok:true,message });
const failure = message => ({ ok:false,message });
async function google(action, params, body, signal) {
  const argv = ["calendar","events",action,"--params",JSON.stringify(params)];
  if (body) argv.push("--json",JSON.stringify(body));
  const windows = process.platform === "win32";
  const { stdout } = await execute(windows ? "gws.exe" : "gws",argv,{ cwd:windows ? join(process.env.SystemRoot,"System32") : "/",windowsHide:true,signal,timeout:30000,maxBuffer:4_000_000 });
  const result = stdout.trim() ? JSON.parse(stdout) : {};
  if (result.error) throw Error("Google Calendar error");
  recordToolTraffic(body ? Buffer.byteLength(JSON.stringify(body)) : 0, Buffer.byteLength(stdout.trim()));
  return result;
}
async function graph(method,path,body,account,signal) {
  const r = await runWindows("./graph.ps1",{method,path,body,account},signal);
  if (!r.ok) throw Error(r.reason);
  return r;
}
const stamp = value => new Date(value).toISOString().replace(/Z$/,"");
const argsFor = (a,google) => google ? { start:{dateTime:a.start},end:{dateTime:a.end},...(a.title && {summary:a.title}) } :
  { start:{dateTime:stamp(a.start),timeZone:"UTC"},end:{dateTime:stamp(a.end),timeZone:"UTC"},...(a.title && {subject:a.title}) };
function describe(row) {
  const time = t => t?.dateTime ? t.dateTime + (t.timeZone === "UTC" && !t.dateTime.endsWith("Z") ? "Z" : "") : t?.date;
  return [row.subject || row.summary,time(row.start),time(row.end),"ID " + row.id].filter(Boolean).join(" · ");
}

export function createWindowsCloud(path, { ms, gcal=google, now=Date.now }={}) {
  const pipe = "lumi-espa-outlook-" + randomUUID();
  const statusFile = path && join(dirname(path),"outlook-login.status");
  async function session(method,path,body,account,signal) {
    const request = {method,path,body,account};
    const raw = await new Promise((resolve,reject)=>{
      const socketPath = process.platform === "linux" ? join(tmpdir(),"CoreFxPipe_" + pipe) : "\\\\.\\pipe\\" + pipe;
      const socket = connect({path:socketPath,signal});
      socket.setEncoding("utf8");
      socket.setTimeout(45000,()=>socket.destroy(Error("Graph timeout")));
      socket.on("error",reject);
      let response="";
      socket.on("connect",()=>socket.write(JSON.stringify(request)+"\n"));
      socket.on("data",chunk=>{
        response+=chunk;
        if(response.length>4000000) socket.destroy(Error("Graph result too large"));
        else if(response.includes("\n")) { resolve(response.trim()); socket.end(); }
      });
      socket.on("close",()=>reject(Error("Graph session closed")));
    }).catch(err=>{
      if (err.code === "ENOENT") return null;
      throw err;
    });
    if (raw === null) return graph(method,path,body,account,signal);
    const result=JSON.parse(raw);
    if (!result.ok) throw Error(result.reason);
    return result;
  }
  const microsoftRequest = ms ?? session;
  ms = async (...args) => {
    const result = await microsoftRequest(...args);
    recordToolTraffic(result?.uploaded || 0, result?.downloaded || 0);
    return result;
  };
  async function open() {
    const { DatabaseSync } = await import("node:sqlite");
    const db = new DatabaseSync(path);
    db.exec("CREATE TABLE IF NOT EXISTS outbox(id TEXT PRIMARY KEY, workspace TEXT NOT NULL,account TEXT NOT NULL,recipient TEXT NOT NULL,subject TEXT NOT NULL,body TEXT NOT NULL,due INTEGER NOT NULL,state TEXT NOT NULL)");
    return db;
  }
  async function deliver(id,signal) {
    const db = await open();
    try {
      const row = db.prepare("UPDATE outbox SET state='submitting' WHERE id=? AND state='pending' RETURNING *").get(id);
      if (!row) return;
      try { await ms("GET","/me?$select=id",null,row.account,signal); }
      catch {
        db.prepare("UPDATE outbox SET state='pending' WHERE id=?").run(id);
        return;
      }
      try {
        await ms("POST","/me/sendMail",{message:{subject:row.subject,body:{contentType:"Text",content:row.body},toRecipients:[{emailAddress:{address:row.recipient}}]}},row.account,signal);
        db.prepare("UPDATE outbox SET state='accepted' WHERE id=?").run(id);
      } catch {
        db.prepare("UPDATE outbox SET state='unconfirmed' WHERE id=?").run(id);
      }
    } finally { db.close(); }
  }
  const labels = { pending:"等待发送",submitting:"提交中或回执未知",accepted:"微软已接受发送请求",unconfirmed:"发送未获确认，请核对已发送邮件" };
  const service = async (name,a,ctx,signal) => {
    if (!validWindowsArgs(name,a)) return failure("参数无效。");
    try {
      if (name.startsWith("cloud_calendar_")) {
        const g = a.provider === "google";
        const id = a.event_id;
        const params = { calendarId:"primary", ...(id && {eventId:id}) };
        const base = "/me/calendar/events";
        const item = base + "/" + encodeURIComponent(id || "");
        if (name.endsWith("_list")) {
          const rows = [];
          let next;
          const seen = new Set();
          do {
            if (next && (seen.has(next) || seen.size >= 100)) return failure("日程太多，请缩短查询范围。");
            seen.add(next);
            const batch = g ? await gcal("list",{...params,timeMin:a.start,timeMax:a.end,singleEvents:true,orderBy:"startTime",maxResults:100,...(next && {pageToken:next})},null,signal) :
              (await ms("GET",next || "/me/calendarView?" + new URLSearchParams({startDateTime:a.start,endDateTime:a.end,"$top":"100","$select":"id,subject,start,end"}),null,null,signal)).data;
            rows.push(...(g ? batch.items || [] : batch.value));
            next = g ? batch.nextPageToken : batch["@odata.nextLink"];
            if (!g && next) {
              const url = new URL(next);
              if (url.origin !== "https://graph.microsoft.com" || !/^\/v1\.0\/me\/calendarView$/i.test(url.pathname)) throw Error("invalid continuation");
              next = url.pathname.slice(5) + url.search;
            }
          } while (next);
          return success(a.provider + "\n" + (rows.map(describe).join("\n") || "没有日程。"));
        }
        if (id) {
          const row = g ? await gcal("get",params,null,signal) : (await ms("GET",item,null,null,signal)).data;
          if (row.id !== id) return failure("日程 ID 不一致。");
          if (row.attendees?.length || row.recurrence || row.type === "seriesMaster" || row.recurringEventId)
            return failure("此日程有其他参与者或属于系列，请在日历客户端中管理。");
          const revision = hash([id,row.etag || row.changeKey,row.start,row.end]);
          if (ctx.preview) return { ...success(describe(row)),revision };
          if (ctx.reviewed !== revision) return failure("云日程已变化，请重新确认。");
        }
        const key = hash([ctx.workspaceId,ctx.requestId,a.provider]);
        if (name.endsWith("_delete")) {
          if (g) await gcal("delete",params,null,signal);
          else await ms("DELETE",item,null,null,signal);
          return success("已删除 " + a.provider + " 日程 " + id);
        }
        const body = argsFor(a,g);
        if (!id) Object.assign(body,g ? {id:key} : {transactionId:key});
        const result = g ? await gcal(id ? "patch" : "insert",params,body,signal) : (await ms(id ? "PATCH" : "POST",id ? item : base,body,null,signal)).data;
        return result?.id ? success(describe(result)) : failure("未取得日程回执。");
      }
      if (name === "outlook_inbox" || name === "outlook_read") {
        const folder = "/me/mailFolders/inbox/messages";
        const single = name === "outlook_read";
        const query = single ? "/" + encodeURIComponent(a.event_id) + "?$select=id,subject,from,receivedDateTime,body" :
          "?" + new URLSearchParams({"$top":String(a.count ?? 10),"$orderby":"receivedDateTime desc","$select":"id,subject,from,receivedDateTime,bodyPreview"});
        const { data } = await ms("GET",folder + query,null,null,signal);
        return success((single ? [data] : data.value).map(row=>[row.subject,row.from?.emailAddress?.address,row.receivedDateTime,row.body?.content?.slice(0,32000) || row.bodyPreview,"ID " + row.id].filter(Boolean).join("\n")).join("\n\n") || "收件箱为空。");
      }
      const db = await open();
      try {
        if (name === "outlook_scheduled") {
          const rows = db.prepare("SELECT recipient,subject,due,state FROM outbox WHERE workspace=? ORDER BY due DESC LIMIT 50").all(ctx.workspaceId);
          return success(rows.map(r=>[labels[r.state],new Date(r.due).toISOString(),r.recipient,r.subject].join(" · ")).join("\n") || "没有发信记录。");
        }
        const { account,data } = await ms("GET","/me?$select=mail,userPrincipalName",null,null,signal);
        const recipient = a.recipient === "self" ? data.mail || data.userPrincipalName : a.recipient;
        if (!recipient || !account) return failure("无法确定发件账号或收件人。");
        const revision = hash([account,recipient,a]);
        if (ctx.preview) return { ...success("发件账号 " + account + "\n收件人 " + recipient),revision };
        if (revision !== ctx.reviewed) return failure("邮件账号已变化，请重新确认。");
        if (a.send_at && Date.parse(a.send_at) <= now()) return failure("定时发送需要未来时间。");
        const id = hash([ctx.workspaceId,ctx.requestId]);
        db.prepare("INSERT OR IGNORE INTO outbox VALUES(?,?,?,?,?,?,?,'pending')").run(id,ctx.workspaceId,account,recipient,a.subject,a.body,a.send_at ? Date.parse(a.send_at) : now());
        const row = db.prepare("SELECT * FROM outbox WHERE id=?").get(id);
        if (row.account !== account || row.recipient !== recipient || row.subject !== a.subject || row.body !== a.body || (a.send_at && row.due !== Date.parse(a.send_at))) return failure("本请求已关联另一封邮件。");
        if (!a.send_at) await deliver(id,signal);
        const {state} = db.prepare("SELECT state FROM outbox WHERE id=?").get(id);
        return {ok:["pending","accepted"].includes(state),message:labels[state] + " · " + recipient + " · " + a.subject + (a.send_at ? " · " + a.send_at : "")};
      } finally { db.close(); }
    } catch {
      return failure(a.provider === "google" ? "Google Calendar 未返回可用回执。请配置 gws 并运行 gws auth login 后重试查询。" :
        "Microsoft Graph 未返回可用回执。请核对 PowerShell 7、Graph 登录、相应权限及网络。");
    }
  };
  service.deliverDue = async () => {
    const db = await open();
    try { for (const {id} of db.prepare("SELECT id FROM outbox WHERE state='pending' AND due<=? ORDER BY due LIMIT 8").all(now())) await deliver(id); }
    finally { db.close(); }
  };
  let login;
  service.status = async () => {
    try {
      const verified = await ms("GET","/me?$select=id",null,null);
      if (verified.data?.id) return {ok:true,message:"Outlook 已连接，微软已返回账号回执。"};
    } catch {}
    const state = await readFile(statusFile,"utf8").catch(()=>"");
    const waiting = ["starting","waiting"].includes(state) && Date.now()-(await stat(statusFile)).mtimeMs<180000;
    return {ok:false,waiting,message:waiting ? "微软登录正在等待操作，请查看 ESPA Outlook 终端。" :
      state === "module_required" ? "请在 PowerShell 7 安装 Microsoft.Graph.Authentication 模块。" :
      "PA 尚未取得微软账号回执，请从「登录 Outlook」打开授权窗口。"};
  };
  service.authorize = async () => {
    const status = await service.status();
    if (status.ok || status.waiting) return status;
    if (!login) {
      const file = fileURLToPath(new URL("./connect-outlook.ps1",import.meta.url));
      if (process.platform === "linux") {
        await execute("pwsh", ["-NoProfile","-NonInteractive","-Command","if (!(Get-Module -ListAvailable Microsoft.Graph.Authentication)) { exit 1 }"], {timeout:12000})
          .catch(() => { throw Object.assign(Error(), {meetingMessage:"请先安装 PowerShell 7 和 Microsoft.Graph.Authentication 模块。"}); });
        const terminal = (process.env.PATH || "").split(delimiter).filter(isAbsolute)
          .flatMap(dir => ["x-terminal-emulator","gnome-terminal","konsole","xterm"].map(bin=>join(dir,bin))).find(existsSync);
        if (!terminal) throw Object.assign(Error(), {meetingMessage:"请安装 x-terminal-emulator、gnome-terminal、konsole 或 xterm 以打开微软授权窗口。"});
        await writeFile(statusFile,"starting",{mode:0o600});
        const child = spawn(terminal,[terminal.endsWith("/gnome-terminal") ? "--" : "-e","pwsh","-NoProfile","-File",file,"-PipeName",pipe,"-HostProcess",String(process.pid),"-StatusPath",statusFile],
          {cwd:"/",detached:true,stdio:"ignore"});
        login = child;
        child.once("close",()=>{ login = null; });
        await once(child,"spawn");
        child.unref();
        return {message:"请在桌面终端中完成微软登录，再返回 ESPA 检查授权。"};
      }
      const pwsh = (process.env.PATH || "").split(delimiter).filter(isAbsolute).map(dir=>join(dir,"pwsh.exe")).find(existsSync);
      if (!pwsh) throw Error("PowerShell 7 unavailable");
      const terminal = join(process.env.LOCALAPPDATA,"Microsoft/WindowsApps/wt.exe");
      await writeFile(statusFile,"starting",{mode:0o600});
      const child = spawn(terminal,["-w","new","new-tab","--title","ESPA Outlook",pwsh,"-NoLogo","-NoProfile","-ExecutionPolicy","RemoteSigned","-File",file,"-PipeName",pipe,"-HostProcess",String(process.pid),"-StatusPath",statusFile],
        {cwd:join(process.env.SystemRoot,"System32"),detached:true,windowsHide:false,stdio:"ignore"});
      login = child;
      child.once("close",()=>{ login = null; });
      await once(child,"spawn");
      child.unref();
    }
    return {message:"请在新打开的终端中完成微软登录；显示 Outlook connected 后返回 ESPA。"};
  };
  return service;
}
