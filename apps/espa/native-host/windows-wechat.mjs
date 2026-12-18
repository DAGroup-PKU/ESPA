// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { createHash } from "node:crypto";
import { currentToolTraffic } from "./tool-traffic.mjs";
import { runWindows, validWindowsArgs, weChatMessageArgsError } from "./windows-actions.mjs";

const unknown = "发送结果待核实，请先到对应微信聊天中查看，以免重复发送。";

export function createWindowsDesktop(path, run = runWindows) {
  return async (name, args, { workspaceId, requestId, preview, reviewed, image, files = [] }, signal) => {
    const native = (resumeDraft = false, onSubmitted) => run("./windows-desktop.ps1", {name,args,preview,reviewed,resumeDraft,
      ...(!preview && image && {image:image.slice("data:image/jpeg;base64,".length)}),
      ...(!preview && files.length && {files})},signal,onSubmitted);
    if (name !== "wechat_send_message") return native();
    if (!args?.contact || !validWindowsArgs(name,args) || Boolean(args.image_index) !== Boolean(image) ||
        (image && !image.startsWith("data:image/jpeg;base64,")) || files.length !== (args.file_indices?.length || 0))
      return {ok:false,message:weChatMessageArgsError};
    if (!preview && !reviewed) return {ok:false,message:"请先核对联系人和正文并确认发送。"};
    const { DatabaseSync } = await import("node:sqlite");
    const db = new DatabaseSync(path);
    const parts = [args.contact,args.text?.replace(/\r\n/g,"\n") || ""];
    if (image) parts.push(["image",image]);
    for (const f of files) parts.push(["file",f.name,f.contentBase64]);
    const signature = createHash("sha256").update(JSON.stringify(parts)).digest("hex");
    try {
      db.exec("CREATE TABLE IF NOT EXISTS sends(workspace TEXT, request TEXT, signature TEXT NOT NULL, verified INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(workspace,request))");
      if (preview) {
        const previous = db.prepare("SELECT verified FROM sends WHERE workspace=? AND request=? AND signature=?")
          .get(workspaceId,requestId,signature);
        return await native(previous?.verified === -1);
      }
      const inserted = db.prepare("INSERT OR IGNORE INTO sends(workspace,request,signature) VALUES(?,?,?)").run(workspaceId,requestId,signature);
      if (!inserted.changes) {
        const row = db.prepare("SELECT * FROM sends WHERE workspace=? AND request=?").get(workspaceId,requestId);
        if (row.signature !== signature) return {ok:false,message:"同一请求的联系人或正文发生了变化，请重新核对。"};
        if (row.verified === 1) return {ok:true,message:"本次消息已经在「" + args.contact + "」聊天中核对过。"};
        // Only an explicit pre-click failure can release a reservation for another approved attempt.
        const retry = db.prepare("UPDATE sends SET verified=0 WHERE workspace=? AND request=? AND signature=? AND verified=-1")
          .run(workspaceId,requestId,signature);
        if (!retry.changes) return {ok:false,deliveryStatus:"待核实",message:unknown};
      }
      const sizes = [];
      if (args.text) sizes.push(Buffer.byteLength(args.text));
      if (image) sizes.push(Buffer.byteLength(image.slice("data:image/jpeg;base64,".length),"base64"));
      for (const file of files) sizes.push(Buffer.byteLength(file.contentBase64,"base64"));
      const submitted = new Set();
      const report = currentToolTraffic();
      const onSubmitted = index => {
        if (!Number.isInteger(index) || index < 0 || index >= sizes.length || submitted.has(index)) return;
        submitted.add(index);
        if (sizes[index]) report?.(sizes[index],0);
      };
      try {
        const result = await native(!inserted.changes,onSubmitted);
        if (result.ok && result.verified === true) {
          sizes.forEach((_,index) => onSubmitted(index));
          db.prepare("UPDATE sends SET verified=1 WHERE workspace=? AND request=?").run(workspaceId,requestId);
          return result;
        }
        if (!submitted.size && result.ok === false && result.submitted === false) {
          db.prepare("UPDATE sends SET verified=-1 WHERE workspace=? AND request=?").run(workspaceId,requestId);
          return {ok:false,message:result.message};
        }
        return {ok:false,deliveryStatus:result.partial ? "部分已发送" : "待核实",message:result.message || unknown};
      } catch { return {ok:false,deliveryStatus:"待核实",message:unknown}; }
    } finally { db.close(); }
  };
}
