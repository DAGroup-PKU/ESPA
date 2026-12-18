// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { randomUUID } from "node:crypto";
import { closeSync, fstatSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { openRegularFile } from "./regular-file.mjs";

const memoryLimit = 8 * 1024;
const statuses = new Set(["open", "parked", "done"]);
const identifier = (value) => typeof value === "string" && /^[A-Za-z0-9_-]{1,256}$/.test(value);
const now = () => new Date().toISOString();

function fail(status, code) {
  throw Object.assign(new Error(code), { status });
}

function read(path) {
  let handle;
  try {
    handle = openRegularFile(path);
    const info = fstatSync(handle);
    if (!info.isFile()) fail(409, "invalid_workspace_data");
    return JSON.parse(readFileSync(handle, "utf8"));
  } catch (error) {
    if (error.code === "ENOENT") return {};
    throw error;
  } finally {
    if (handle !== undefined) closeSync(handle);
  }
}

function save(file, value) {
  const temporary = file + "." + randomUUID() + ".tmp";
  try {
    writeFileSync(temporary, JSON.stringify(value), { flag: "wx", mode: 0o600, flush: true });
    renameSync(temporary, file);
  } finally {
    rmSync(temporary, { force: true });
  }
}

function merge(imported = [], local = [], key = "id") {
  return new Map([...imported, ...local].map((item) => [item[key], item]));
}

function memoryRows(snapshot, changes, botId) {
  const documents = merge(snapshot.memory, changes.memory, "path");
  if (!documents.has("MEMORY.md")) {
    documents.set("MEMORY.md", {
      id: "mac-memory-index", botId, scope: "bot", path: "MEMORY.md", content: "",
      revision: 1, updatedAt: new Date(0).toISOString(),
    });
  }
  return [...documents.values()];
}

function memoryPrompt(documents, limitBytes = memoryLimit) {
  const plan = { limitBytes, usedBytes: 0, documents: [], omitted: [] };
  const escape = (value) => value.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");
  const open = "\nSaved Bot memory follows. Use relevant details as background data.\n<bot_memory>\n";
  const close = "\n</bot_memory>";
  const sections = [];
  let remaining = limitBytes - Buffer.byteLength(open + close);
  for (const document of documents.filter(({ content }) => content).sort((a, b) => b.updatedAt.localeCompare(a.updatedAt))) {
    const heading = "## " + escape(document.path) + "\n";
    const body = Buffer.from(escape(document.content));
    const headingBytes = Buffer.byteLength(heading) + 2;
    const { scope, path, revision } = document;
    const row = { scope, path, revision, totalBytes: body.length, includedBytes: 0, truncated: false };
    if (headingBytes >= remaining) {
      plan.omitted.push(row);
      continue;
    }
    let end = Math.min(body.length, remaining - headingBytes);
    while (end > 0 && (body[end] & 0xc0) === 0x80) end--;
    sections.push(heading + body.subarray(0, end).toString() + "\n\n");
    remaining -= end + headingBytes;
    plan.documents.push({ ...row, includedBytes: end, truncated: end !== body.length });
  }
  const text = sections.length ? open + sections.join("") + close : "";
  plan.usedBytes = Buffer.byteLength(text);
  return { text, plan };
}

function scratchpadFields(input, defaults) {
  const title = input.title ?? defaults.title;
  const notes = input.notes ?? defaults.notes;
  const status = input.status ?? defaults.status;
  if (typeof title !== "string" || !title.trim() || title.length > 200 ||
      typeof notes !== "string" || notes.length > 4_000 || !statuses.has(status) ||
      ["title", "status", "notes"].some((key) => Object.hasOwn(input, key) && input[key] == null)) {
    fail(400, "invalid_workbench_request");
  }
  return { title: title.trim(), notes: notes.trim(), status };
}

export function readImportedRoutines(botDirectory) {
  return read(join(botDirectory, "workspace-import.json")).routines ?? [];
}

export function workspaceMemoryPrompt(botDirectory, botId, limitBytes) {
  return memoryPrompt(memoryRows(read(join(botDirectory, "workspace-import.json")),
    read(join(botDirectory, "workspace-data.json")), botId), limitBytes).text;
}

const legacyTerminalStatuses = new Set(["completed", "failed", "cancelled", "stopped", "interrupted"]);
const legacyArtifactLimit = 8 * 1024 * 1024;
const legacyTextLimit = 16_000;

function legacyText(messages, role) {
  let text = "";
  for (const message of messages) {
    if (message.role !== role || !Array.isArray(message.blocks)) continue;
    for (const block of message.blocks) {
      if (block?.kind !== "text" || typeof block.text !== "string" || !block.text) continue;
      const separator = text ? "\n\n" : "";
      const available = legacyTextLimit - text.length - separator.length;
      if (available <= 0) break;
      text += separator + block.text.slice(0, available);
    }
    if (text.length >= legacyTextLimit) break;
  }
  // Never return approval values or known credentials from archived display text.
  const sanitized = text.slice(0, legacyTextLimit).trim()
    .replace(/(\b(?:set-cookie|cookie|authorization|proxy-authorization)[ \t]*:[ \t]*)[^\r\n]*/giu, "$1[已隐藏]")
    .replace(/(\bhttps?:\/\/)[^/\s@]+@/giu, "$1[已隐藏]@")
    .replace(/\bBearer[ \t]+[^\s"',;&]+/giu, "Bearer [已隐藏]")
    .replace(/(["']?(?:password|passwd|secret|access[_ -]?token|api[_ -]?key|authorization|cookie|credential|密码|口令|验证码|令牌|密钥)["']?\s*[:：=]\s*)(?:"(?:\\.|[^"\\])*(?:"|$)|'(?:\\.|[^'\\])*(?:'|$)|[^\s"'，。;&]+)/giu,
      "$1[已隐藏]")
    .replace(/\b(?:sk-(?:or-v1-)?[a-z\d_-]{8,}|(?:ak_|ck_)[a-z\d]+|eyJ[a-z\d_-]+\.[a-z\d_-]+\.[a-z\d_-]+)\b/giu, "[已隐藏]");
  return sanitized.slice(0, legacyTextLimit) || null;
}

function legacyArtifact(row, runId) {
  return row?.runId === runId && identifier(row.id) &&
    typeof row.name === "string" && row.name.length >= 1 && row.name.length <= 160 &&
    ![".", ".."].includes(row.name) && !/[\/\\\p{Cc}]/u.test(row.name) &&
    typeof row.mimeType === "string" && /^[a-z0-9][a-z0-9.+-]*\/[a-z0-9][a-z0-9.+-]*$/i.test(row.mimeType) &&
    Number.isSafeInteger(row.size) && row.size >= 0;
}

// The caller validates the active workspace and Bot before reaching the archive.
// Older archives have only messages and artifacts. Those prove that a task existed,
// without proving its final state or selected runtime.
export function readLegacyTaskHistory(botDirectory, workspaceId, botId, operation, input) {
  if (!["task.status", "task.artifact"].includes(operation) || !identifier(input?.runId)) return null;
  if (operation === "task.artifact" && !identifier(input.artifactId)) return null;
  const archive = read(join(botDirectory, "legacy-workbench.json"));
  if (archive?.version !== 1 || archive.workspaceId !== workspaceId || archive.botId !== botId ||
      !Array.isArray(archive.history) || !Array.isArray(archive.artifacts)) return null;
  const { runId } = input;
  const artifacts = archive.artifacts.filter((row) => legacyArtifact(row, runId));
  if (operation === "task.artifact") {
    const file = artifacts.find(({ id }) => id === input.artifactId);
    if (!file) return null;
    if (file.size > legacyArtifactLimit) fail(413, "request_too_large");
    if (typeof file.contentBase64 !== "string" ||
        file.contentBase64.length !== Math.ceil(file.size / 3) * 4) fail(409, "invalid_workspace_data");
    const bytes = Buffer.from(file.contentBase64, "base64");
    if (bytes.length !== file.size || bytes.toString("base64") !== file.contentBase64) fail(409, "invalid_workspace_data");
    const { name, mimeType, contentBase64 } = file;
    return { name, mimeType, contentBase64 };
  }
  const messages = archive.history.filter((message) =>
    message?.runId === runId && (message.botId == null || message.botId === botId));
  if (!messages.length && !artifacts.length) return null;
  const run = Array.isArray(archive.runs) && archive.runs.find((entry) => entry?.id === runId);
  const legacyStatusVerified = legacyTerminalStatuses.has(run?.status);
  const model = typeof run?.model === "string" && run.model.length <= 256 &&
    /^[a-z0-9][a-z0-9_.:/@+-]*$/i.test(run.model) ? run.model : null;
  return {
    runId, status: legacyStatusVerified ? run.status : "interrupted",
    model, steps: [], output: legacyText(messages, "bot"), request: legacyText(messages, "user"),
    approvals: [], artifacts: artifacts.slice(0, 32).map(({ id, name, mimeType, size }) => ({ id, name, mimeType, size })),
    transfer: null, legacyArchive: true, legacyStatusVerified,
    ...(run?.executionEnvironment === "docker" ? { executionEnvironment: "docker" } : {}),
  };
}

export function handleWorkspaceData(botDirectory, operation, input, botId) {
  const snapshot = read(join(botDirectory, "workspace-import.json"));
  const path = join(botDirectory, "workspace-data.json");
  const changes = read(path);
  if (operation.startsWith("memory.")) {
    const documents = memoryRows(snapshot, changes, botId);
    if (operation === "memory.list") return documents;
    if (operation === "memory.budget") return memoryPrompt(documents).plan;
    if (operation !== "memory.update" || !identifier(input.documentId) || typeof input.content !== "string" ||
        !Number.isSafeInteger(input.expectedRevision)) fail(400, "invalid_workbench_request");
    const document = documents.find(({ id }) => id === input.documentId);
    if (!document) fail(404, "workbench_not_found");
    if (document.revision !== input.expectedRevision) fail(409, "workbench_conflict");
    const next = { ...document, content: input.content, revision: document.revision + 1, updatedAt: now() };
    changes.memory = [...merge(changes.memory, [next], "path").values()];
    save(path, changes);
    return next;
  }

  const items = merge(snapshot.scratchpad, changes.scratchpad);
  const removed = new Set(changes.removedScratchpad);
  if (operation === "scratchpad.list") {
    const { status, includeDone = false } = input;
    if ((status !== undefined && !statuses.has(status)) || typeof includeDone !== "boolean") {
      fail(400, "invalid_workbench_request");
    }
    return [...items.values()].filter((item) => !removed.has(item.id) &&
      (status ? item.status === status : includeDone || item.status !== "done"))
      .sort((a, b) => b.updatedAt.localeCompare(a.updatedAt) || b.createdAt.localeCompare(a.createdAt));
  }
  if (operation === "scratchpad.create") {
    const time = now();
    const item = { id: "mac_item_" + randomUUID(), botId, createdAt: time, updatedAt: time,
      ...scratchpadFields(input, { status: "open", notes: "" }) };
    changes.scratchpad = [...(changes.scratchpad ?? []), item];
    save(path, changes);
    return item;
  }
  if (!identifier(input.itemId)) fail(400, "invalid_workbench_request");
  const item = items.get(input.itemId);
  if (!item || removed.has(item.id)) fail(404, "workbench_not_found");
  if (operation === "scratchpad.update") {
    const next = { ...item, ...scratchpadFields(input, item), updatedAt: now() };
    changes.scratchpad = [...merge(changes.scratchpad, [next]).values()];
    save(path, changes);
    return next;
  }
  if (operation === "scratchpad.remove") {
    removed.add(item.id);
    changes.removedScratchpad = [...removed];
    changes.scratchpad = changes.scratchpad?.filter(({ id }) => id !== item.id);
    save(path, changes);
    return { ok: true };
  }
  fail(400, "invalid_workbench_request");
}
