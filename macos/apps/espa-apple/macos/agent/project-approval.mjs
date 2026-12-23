// SPDX-License-Identifier: MIT
import { lstatSync, realpathSync, statSync } from "node:fs";
import { dirname, resolve, sep } from "node:path";
import { isDeepStrictEqual } from "node:util";
import { approvalDecision } from "./chat-approval.mjs";
import { assertBusiness } from "./privacy-masking.mjs";
import { chatCallIdentity } from "./tool-receipts.mjs";

const actions = new Map([
  ["read", { title: "读取项目文件或目录", risk: "read" }],
  ["glob", { title: "查找项目文件", risk: "read" }],
  ["grep", { title: "检索项目内容", risk: "read" }],
  ["write", { title: "写入项目文件", risk: "confirm" }],
  ["edit", { title: "修改项目文件", risk: "confirm" }],
  ["shell", { title: "终端命令", risk: "confirm" }],
]);

export const projectTools = Object.freeze([...actions.keys()]);

export function projectPermissions(project) {
  return projectTools.filter(name => project.mode === "build" || actions.get(name).risk === "read")
    .map(action => ({ action, resource: "*", effect: "ask" }));
}

const scoped = (root, path) => path === root || path.startsWith(root + sep);
const safePath = path => typeof path === "string" && path.length > 0 &&
  !/[\p{Cc}\p{Bidi_Control}]/u.test(path) && !path.split(sep).includes("..");
const filter = pattern => safePath(pattern) && !pattern.startsWith(sep) && !pattern.startsWith("~");
const key = (message, step) => JSON.stringify([message, step]);

// A shell program can change directory or access the network even with an approved cwd.
function localCommand(args) {
  return typeof args.command === "string" && !args.background && !/[\p{Cc}]/u.test(args.command) &&
    /^(?:pwd(?: -P)?|ls(?: -[la]+)?(?: \.)?|printf [a-zA-Z0-9_.-]+)$/.test(args.command);
}

function target(root, directory, name, args) {
  try {
    const { path, pattern, workdir, include } = args;
    const search = name === "glob" || name === "grep";
    if (name === "shell" && !localCommand(args)) return;
    if (search && (typeof pattern !== "string" || !pattern || (name === "glob" && !filter(pattern)) ||
        (include != null && !filter(include)))) return;
    const value = name === "shell" ? workdir ?? "." : search ? path ?? "." : path;
    if (!safePath(value) || value.startsWith("~") || realpathSync(directory) !== root.path) return;
    const now = statSync(directory);
    if (root.dev !== now.dev || root.ino !== now.ino) return;
    const file = resolve(directory, value);
    if (!scoped(directory, file) && !scoped(root.path, file)) return;
    const destination = file === directory ? root.path : resolve(root.path, file.slice(
      (scoped(directory, file) ? directory : root.path).length + 1));
    const info = lstatSync(file, { throwIfNoEntry: false });
    if (!info) {
      if (name !== "write" || realpathSync(dirname(file)) !== dirname(destination)) return;
      const parent = statSync(dirname(file));
      return { destination, dev: parent.dev, ino: parent.ino, creating: true };
    }
    if (info.isSymbolicLink() || realpathSync(file) !== destination) return;
    if (name === "shell" || search) {
      if (!info.isDirectory()) return;
    } else if (!info.isFile() && !(info.isDirectory() && name === "read")) return;
    if (info.isFile() && info.nlink > 1) return;
    return { destination, dev: info.dev, ino: info.ino, revision: info.isFile() ? info.ctimeMs : null };
  } catch { return; }
}

// OpenCode reports write as an edit permission. Extra resources never inherit the original card.
function matchesPermission(d, entry, directory) {
  if (d.action !== (entry.name === "write" ? "edit" : entry.name) ||
      !Array.isArray(d.resources) || d.resources.length !== 1) return false;
  const [resource] = d.resources;
  if (d.action === "shell") return resource === entry.args.command;
  if (d.action === "glob" || d.action === "grep")
    return resource === entry.args.pattern && safePath(d.metadata?.root) &&
      resolve(directory, d.metadata.root) === resolve(directory, entry.args.path ?? ".");
  return safePath(resource) && resolve(directory, resource) === resolve(directory, entry.args.path);
}

export function createProjectApproval({ project, directory, sessionID, mode, signal, channel, current, ask, progress, decline, attempt, beforeWrite }) {
  const grants = new Map();
  const { dev, ino } = statSync(directory);
  const root = { path: realpathSync(directory), dev, ino };
  const active = entry => !signal.aborted && !entry.abort.aborted && current() && Date.now() < entry.expiresAt &&
    isDeepStrictEqual(entry.target, target(root, directory, entry.name, entry.args));

  function identity(d, call) {
    const entry = grants.get(key(d.assistantMessageID, d.id));
    if (!entry || entry.name !== call?.name || d.sessionID !== sessionID ||
        d.assistantMessageID !== call.assistantMessageID || !isDeepStrictEqual(entry.args, call.input)) return;
    entry.finished = true;
    return { ...entry.id, declined: !entry.approved };
  }

  function permission(d, call) {
    const entry = grants.get(key(d.source?.messageID ?? call?.assistantMessageID, d.source?.id));
    if (!entry?.approved || entry.finished || entry.id.permissionId) return "reject";
    if (d.sessionID !== sessionID || !d.id || (d.source.type && d.source.type !== "tool") ||
        entry.id.engineMessageId !== call?.assistantMessageID || entry.name !== call.name ||
        !isDeepStrictEqual(entry.args, call.input) || !matchesPermission(d, entry, directory) || !active(entry)) {
      entry.approved = false;
      return "reject";
    }
    if (entry.name === "write" || entry.name === "edit") {
      try { beforeWrite(entry.target.destination); }
      catch { entry.approved = false; return "reject"; }
    }
    entry.id.permissionId = d.id;
    progress(entry.id, "executing");
    return "once";
  }

  async function authorize({ tool, args, sessionId, callId: callbackId, step }, abort) {
    if (!actions.has(tool) || sessionId !== sessionID || abort.aborted || signal.aborted || !current()) return { allowed: false };
    const { callId, engine } = chatCallIdentity(sessionID, step, callbackId);
    const id = { callId, ...engine, operation: "coding." + tool };
    const slot = key(step.messageID, step.id);
    // This callback releases a native execute function. A replay must never release a second one.
    const previous = grants.get(slot);
    if (previous) {
      if (previous.name === tool && isDeepStrictEqual(previous.args, args))
        attempt(id, previous.finished ? "replayed" : "pending");
      return { allowed: false };
    }
    const entry = { id, name: tool, args, abort, expiresAt: Date.now() + 300_000 };
    grants.set(slot, entry);
    attempt(id, "new");
    const { risk, title } = actions.get(tool);
    let privacy = true;
    try { assertBusiness(args); } catch { privacy = false; }
    const allowed = project.mode === "build" || risk === "read";
    if (allowed && privacy) entry.target = target(root, directory, tool, args);
    const decision = approvalDecision({ risk, mode, allowed, channel, privacy, target: !!entry.target });
    if (decision.action === "deny") {
      progress(id, "denied", { reason: decision.reason });
      decline(decision.reason === "no_channel" ? "缺少项目审批通道，未执行操作。" :
        !privacy ? "项目参数含高敏信息或占位符，已停止。" :
        !allowed ? "规划模式下不能改写文件或运行命令。" :
        tool === "shell" ? "只能确认本地 pwd、ls 或输出简单文字的 printf 命令，不支持后台或任意程序。" :
        "项目目标无效、已变化或超出授权目录，未执行操作。");
      return { allowed: false };
    }
    const preview = tool === "shell" ? args.command : JSON.stringify(args, null, 2);
    const card = { kind: "chat-app", workingDirectory: directory, title, detail: title, preview, allowsAlways: false };
    if (decision.action === "confirm" && !await ask(id, card, AbortSignal.any([signal, abort]))) {
      decline();
      return { allowed: false };
    }
    entry.approved = active(entry);
    if (!entry.approved) {
      progress(id, "denied", { reason: "revoked" });
      decline("项目目标或授权已变化，未执行操作。");
    }
    return { allowed: entry.approved };
  }
  return { authorize, permission, identity };
}
