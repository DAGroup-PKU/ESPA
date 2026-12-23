// SPDX-License-Identifier: MIT
import { createHash, randomUUID } from "node:crypto";
import { closeSync, openSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { fail } from "./bots.mjs";
import { replayFrame } from "./run-events.mjs";

export const active = (status) => status === "queued" || status === "running";
const fields = "runId, workspaceId, conversationId, requestId, status, lastSequence, replayAvailable, webEnabled, revokedAfter";
const day = 24 * 60 * 60 * 1000;

function fingerprint(turn) {
  const ordered = (key, value) => value && typeof value === "object" && !Array.isArray(value)
    ? Object.fromEntries(Object.keys(value).sort().map((name) => [name, value[name]])) : value;
  return createHash("sha256").update(JSON.stringify(turn, ordered)).digest("hex");
}

export function openRunJournal(file) {
  if (file !== ":memory:") closeSync(openSync(file, "a", 0o600));
  const db = new DatabaseSync(file);
  db.exec(`
    PRAGMA journal_mode = WAL;
    PRAGMA synchronous = NORMAL;
    PRAGMA secure_delete = ON;
    CREATE TABLE IF NOT EXISTS runs (
      runId TEXT PRIMARY KEY, workspaceId TEXT NOT NULL, conversationId TEXT NOT NULL,
      requestId TEXT NOT NULL, fingerprint TEXT NOT NULL, status TEXT NOT NULL, lastSequence INTEGER NOT NULL DEFAULT 0,
      finishedAt INTEGER, replayAvailable INTEGER NOT NULL DEFAULT 1, webEnabled INTEGER, revokedAfter INTEGER,
      UNIQUE (workspaceId, conversationId, requestId)
    );
    CREATE TABLE IF NOT EXISTS deletedConversations (digest TEXT PRIMARY KEY);
    CREATE TABLE IF NOT EXISTS events (
      runId TEXT NOT NULL, sequence INTEGER NOT NULL, frame TEXT NOT NULL, PRIMARY KEY (runId, sequence)
    );
  `);
  const columns = db.prepare("PRAGMA table_info(runs)").all().map((row) => row.name);
  if (!columns.includes("finishedAt")) db.exec("ALTER TABLE runs ADD COLUMN finishedAt INTEGER");
  if (!columns.includes("replayAvailable")) db.exec("ALTER TABLE runs ADD COLUMN replayAvailable INTEGER NOT NULL DEFAULT 1");
  if (!columns.includes("webEnabled")) db.exec("ALTER TABLE runs ADD COLUMN webEnabled INTEGER");
  if (!columns.includes("revokedAfter")) db.exec("ALTER TABLE runs ADD COLUMN revokedAfter INTEGER");
  if (!columns.includes("progressVersion")) db.exec("ALTER TABLE runs ADD COLUMN progressVersion INTEGER");
  db.exec("CREATE INDEX IF NOT EXISTS expiringRuns ON runs(finishedAt) WHERE replayAvailable = 1");
  db.prepare("UPDATE runs SET finishedAt = ? WHERE finishedAt IS NULL AND status NOT IN ('queued','running')").run(Date.now());
  const byId = db.prepare(`SELECT ${fields} FROM runs WHERE runId = ?`);
  const byRequest = db.prepare(`SELECT ${fields}, fingerprint FROM runs WHERE workspaceId = ? AND conversationId = ? AND requestId = ?`);
  const byConversation = db.prepare(`SELECT ${fields} FROM runs WHERE workspaceId = ? AND conversationId = ? ORDER BY rowid DESC`);
  const insert = db.prepare("INSERT INTO runs(runId, workspaceId, conversationId, requestId, fingerprint, webEnabled, progressVersion, status) VALUES(?, ?, ?, ?, ?, ?, ?, 'queued')");
  const legacy = db.prepare("SELECT progressVersion IS NULL AND webEnabled IS NOT 0 AS old FROM runs WHERE runId = ?");
  const withdraw = db.prepare("UPDATE runs SET revokedAfter = lastSequence WHERE runId = ? AND revokedAfter IS NULL");
  const advance = db.prepare("UPDATE runs SET status = ?, finishedAt = ?, lastSequence = lastSequence + 1 WHERE runId = ? RETURNING lastSequence");
  const addEvent = db.prepare("INSERT INTO events(runId, sequence, frame) VALUES(?, ?, ?)");
  const replay = db.prepare("SELECT sequence, frame FROM events WHERE runId = ? AND sequence > ? ORDER BY sequence LIMIT 128");

  const saveAnswer = db.prepare("UPDATE events SET frame = ? WHERE runId = ? AND sequence = ?");
  const running = db.prepare("UPDATE runs SET status = 'running' WHERE runId = ? AND status = 'queued'");
  const deleted = db.prepare("SELECT 1 FROM deletedConversations WHERE digest = ?");
  function admit(turn) {
    expireReplay();
    const conversation = fingerprint([turn.workspaceId, turn.conversationId]);
    if (deleted.get(conversation)) fail(410, "conversation_deleted");
    const signature = fingerprint(turn);
    const key = [turn.workspaceId, turn.conversationId, turn.requestId];
    const existing = byRequest.get(...key);
    if (existing) {
      if (existing.fingerprint !== signature) fail(409, "run_request_conflict");
      return { existing };
    }
    const runId = randomUUID();
    insert.run(runId, ...key, signature, Number(turn.publicWebSearchEnabled === true), turn.coding || turn.botId ? 0 : 1);
    return { runId };
  }

  function append(runId, frame, status, execution) {
    db.exec("BEGIN IMMEDIATE");
    try {
      const { lastSequence } = advance.get(status, active(status) ? null : Date.now(), runId);
      if (execution && frame.type === "delta") {
        execution.deltas.set(lastSequence, frame);
        frame = { type: "reasoning", text: "" };
      }
      // Live subscribers see streaming text. Only the completed chat answer belongs in history.
      if (frame.type === "error" && execution?.deltas.size) {
        const [sequence, delta] = [...execution.deltas].at(-1);
        if (delta.replace) saveAnswer.run(JSON.stringify(delta), runId, sequence);
      }
      if (frame.type === "done" && execution?.deltas.size) {
        let text = "", last;
        for (const [sequence, delta] of execution.deltas) {
          text = (delta.replace ? "" : text) + delta.text;
          last = sequence;
        }
        const answer = { type: "delta", text: frame.answer ?? text };
        if (execution.deltas.size > 1 || execution.deltas.get(last).replace) answer.replace = true;
        saveAnswer.run(JSON.stringify(answer), runId, last);
      }
      addEvent.run(runId, lastSequence, JSON.stringify(replayFrame(frame)));
      db.exec("COMMIT");
    } catch (error) {
      db.exec("ROLLBACK");
      throw error;
    }
  }

  for (const { runId } of db.prepare("SELECT runId FROM runs WHERE status IN ('queued','running')").all()) {
    append(runId, { type: "error", error: "run_interrupted" }, "interrupted");
  }

  function expireReplay() {
    const cutoff = Date.now() - 30 * day;
    const expired = "replayAvailable = 1 AND finishedAt <= ?";
    if (!db.prepare(`SELECT 1 FROM runs WHERE ${expired} LIMIT 1`).get(cutoff)) return;
    db.exec("BEGIN IMMEDIATE");
    try {
      db.prepare(`DELETE FROM events WHERE runId IN (SELECT runId FROM runs WHERE ${expired})`).run(cutoff);
      db.prepare(`UPDATE runs SET replayAvailable = 0 WHERE ${expired}`).run(cutoff);
      db.exec("COMMIT");
    } catch (error) {
      db.exec("ROLLBACK");
      throw error;
    }
  }
  expireReplay();
  const expiryTimer = setInterval(expireReplay, day);
  expiryTimer.unref();

  function forget(workspaceId, conversationId) {
    const ids = byConversation.all(workspaceId, conversationId).map((row) => row.runId);
    db.exec("BEGIN IMMEDIATE");
    try {
      db.prepare("INSERT OR IGNORE INTO deletedConversations(digest) VALUES(?)").run(fingerprint([workspaceId, conversationId]));
      db.prepare("DELETE FROM events WHERE runId IN (SELECT runId FROM runs WHERE workspaceId = ? AND conversationId = ?)").run(workspaceId, conversationId);
      db.prepare("DELETE FROM runs WHERE workspaceId = ? AND conversationId = ?").run(workspaceId, conversationId);
      db.exec("COMMIT");
    } catch (error) {
      db.exec("ROLLBACK");
      throw error;
    }
    db.exec("PRAGMA wal_checkpoint(TRUNCATE)");
    return ids;
  }

  return {
    admit, append, expireReplay, forget,
    get: id => byId.get(id),
    lookup: (workspace, conversation, request) => byRequest.get(workspace, conversation, request),
    list: (workspace, conversation) => byConversation.all(workspace, conversation),
    markRunning: id => running.run(id),
    withdraw: id => withdraw.run(id),
    legacy: id => legacy.get(id).old,
    page: (id, after) => replay.all(id, after),
    close() {
      clearInterval(expiryTimer);
      db.close();
    },
  };
}
