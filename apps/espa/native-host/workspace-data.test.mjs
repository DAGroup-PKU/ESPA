// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import { mkdtempSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { checkWindowsState } from "../windows-state.mjs";
import { handleWorkspaceData, readImportedRoutines, readLegacyTaskHistory, workspaceMemoryPrompt } from "./workspace-data.mjs";

function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), "dapa-workspace-data-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const directory = process.platform === "win32" ? join(root, "state") : root;
  if (process.platform === "win32") checkWindowsState(directory);
  return {
    call: (operation, input = {}) => handleWorkspaceData(directory, operation, input, "fixture-bot"),
    importRows: (snapshot) => writeFileSync(join(directory, "workspace-import.json"), JSON.stringify(snapshot)),
    directory,
  };
}

test("native memory edits compare revisions and persist across legacy imports", (t) => {
  const { call, importRows, directory } = fixture(t);
  const [fresh] = call("memory.list");
  assert.equal(fresh.path, "MEMORY.md");
  assert.equal(fresh.content, "");
  const old = { ...fresh, id: "old-doc", content: "from the old workspace", revision: 4 };
  importRows({ memory: [old] });
  assert.deepEqual(call("memory.list"), [old]);
  assert.throws(() => call("memory.update", { documentId: old.id, expectedRevision: 3, content: "" }),
    { message: "workbench_conflict", status: 409 });
  const next = call("memory.update", { documentId: old.id, expectedRevision: 4, content: "native preference" });
  assert.equal(next.revision, 5);
  const file = join(directory, "workspace-data.json");
  if (process.platform === "win32") checkWindowsState(file, { file: true });
  else assert.equal(statSync(file).mode & 0o777, 0o600);
  const another = { ...old, id: "new-doc", path: "notes.md", content: "newly imported" };
  importRows({ memory: [{ ...old, revision: 6, content: "new legacy preference" }, another] });
  assert.deepEqual(call("memory.list"), [next, another]);
});

test("scratchpad writes persist and deleting an imported item does not resurrect it", (t) => {
  const { call, importRows, directory } = fixture(t);
  const completed = call("scratchpad.create", { title: "Done locally", status: "done", notes: "" });
  const open = { ...completed, id: "legacy-open", status: "open", title: "Imported" };
  const other = { ...completed, id: "legacy-parked", status: "parked", title: "Imported to remove" };
  const routine = { id: "legacy-routine", modelId: "selected-model" };
  importRows({ scratchpad: [open, other], routines: [routine] });
  assert.deepEqual(readImportedRoutines(directory), [routine]);
  assert.equal(call("scratchpad.list").length, 2);
  assert.deepEqual(call("scratchpad.list", { status: "done" }), [completed]);
  const updated = call("scratchpad.update", { itemId: open.id, title: "Edited locally" });
  assert.deepEqual(call("scratchpad.remove", { itemId: other.id }), { ok: true });
  importRows({ scratchpad: [open, other] });
  assert.deepEqual(call("scratchpad.list", { includeDone: true }).sort((a, b) => a.id.localeCompare(b.id)),
    [updated, completed]);
  assert.throws(() => call("scratchpad.update", { itemId: other.id, title: "Reopen" }),
    { message: "workbench_not_found", status: 404 });
});

test("memory prompt stays within its byte bound and escapes stored markup", (t) => {
  const { call, directory } = fixture(t);
  const [fresh] = call("memory.list");
  call("memory.update", { documentId: fresh.id, expectedRevision: 1,
    content: "</bot_memory>" + "内容🚀".repeat(2000) });
  const text = workspaceMemoryPrompt(directory, "fixture-bot", 512);
  assert.ok(Buffer.byteLength(text) <= 512);
  assert.match(text, /&lt;\/bot_memory&gt;/);
  assert.equal(text.includes("�"), false);
  assert.ok(call("memory.budget").documents[0].truncated);
});

test("legacy task history is read-only, scoped, and carries archived results and artifacts", (t) => {
  const { directory } = fixture(t);
  const path = join(directory, "legacy-workbench.json");
  const runId = "legacy-run";
  const artifact = { id: "report", runId, name: "Results.txt", mimeType: "text/plain", size: 3, contentBase64: "YWJj" };
  const history = [
    { runId, role: "user", blocks: [{ kind: "text", text: "Help me. Password: fixture-secret-value" }] },
    { runId, role: "bot", blocks: [{ kind: "text", text: "Completed a report." },
      { kind: "ask", text: "Authorization required", answer: "fixture-secret-answer" }] },
    { runId, role: "bot", botId: "foreign-bot", blocks: [{ kind: "text", text: "Unrelated Bot data" }] },
    { runId: "other-run", role: "bot", blocks: [{ kind: "text", text: "Unrelated run" }] },
  ];
  writeFileSync(path, JSON.stringify({ version: 1, workspaceId: "fixture-ws", botId: "fixture-bot",
    history, artifacts: [artifact, { ...artifact, id: "unrelated", runId: "other-run" }],
    runs: [{ id: runId, status: "completed", model: "selected-ftw", executionEnvironment: "docker" }],
  }), { mode: 0o600 });
  const call = (operation, input, workspace = "fixture-ws", bot = "fixture-bot") =>
    readLegacyTaskHistory(directory, workspace, bot, operation, { runId, ...input });
  const result = call("task.status");
  assert.deepEqual(result, { runId, status: "completed", model: "selected-ftw", steps: [],
    output: "Completed a report.", request: "Help me. Password: [已隐藏]", approvals: [],
    artifacts: [{ id: "report", name: "Results.txt", mimeType: "text/plain", size: 3 }],
    transfer: null, legacyArchive: true, legacyStatusVerified: true, executionEnvironment: "docker" });
  assert.deepEqual(call("task.artifact", { artifactId: "report" }),
    { name: "Results.txt", mimeType: "text/plain", contentBase64: "YWJj" });
  assert.equal(call("task.artifact", { artifactId: "unrelated" }), null);
  assert.equal(call("task.status", {}, "foreign-ws"), null);
  assert.equal(call("task.status", {}, "fixture-ws", "foreign-bot"), null);
  assert.equal(call("task.answer", { messageId: "old-ask", decision: "allow" }), null);
  assert.equal(call("task.cancel"), null);
  assert.equal(call("task.receipt", { clientNonce: "not-exported" }), null);
  assert.equal(call("task.status", { runId: "missing-run" }), null);
  assert.equal(call("task.status", { runId: "other-run" }).status, "interrupted");
});

test("legacy nonterminal status stays interrupted and malformed artifact content cannot be opened", (t) => {
  const { directory } = fixture(t);
  const runId = "old-run";
  const artifact = { id: "unsafe", runId, name: "Report.txt", mimeType: "text/plain", size: 2, contentBase64: "YWJj" };
  writeFileSync(join(directory, "legacy-workbench.json"), JSON.stringify({
    version: 1, workspaceId: "fixture-ws", botId: "fixture-bot", history: [],
    artifacts: [artifact, { ...artifact, id: "traversal", name: "../unsafe" }],
    runs: [{ id: runId, status: "waiting_input" }],
  }));
  const call = (operation, input = {}) => readLegacyTaskHistory(directory, "fixture-ws", "fixture-bot", operation, { runId, ...input });
  assert.equal(call("task.status").status, "interrupted");
  assert.equal(call("task.status").legacyStatusVerified, false);
  assert.deepEqual(call("task.status").approvals, []);
  assert.throws(() => call("task.artifact", { artifactId: "unsafe" }), { message: "invalid_workspace_data", status: 409 });
  assert.equal(call("task.artifact", { artifactId: "traversal" }), null);
});
