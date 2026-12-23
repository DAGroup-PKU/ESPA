// SPDX-License-Identifier: MIT
import { createHash, createHmac, randomBytes, randomUUID } from "node:crypto";
import { closeSync, constants, fstatSync, openSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { fail } from "./bots.mjs";
import { isChatWebTool } from "../tools/web-tools.mjs";
import { mailAccepted, mailUncertain } from "./chat-mail.mjs";

const owners = new Set();
const idPattern = /^[a-zA-Z0-9][a-zA-Z0-9._:-]{0,255}$/;
const operationPattern = /^[a-zA-Z][a-zA-Z0-9._:-]{0,95}$/;

// The same engine call may arrive through a new MCP process after a lost response.
export function chatCallIdentity(sessionId, step, callbackId) {
  if (!step || step.sessionID !== sessionId ||
      ![sessionId, step.messageID, step.id, callbackId].every(id => typeof id === "string" && idPattern.test(id)))
    fail(400, "invalid_chat_step");
  const callId = createHash("sha256").update(JSON.stringify([sessionId, step.messageID, step.id])).digest("hex");
  return { callId, engine: { engineMessageId: step.messageID, engineStepId: step.id, callbackId } };
}
const messages = Object.freeze({
  succeeded: "操作已完成。",
  accepted: "请求已受理，执行结果待确认。",
  cancelled: "操作已取消。",
  failed: "操作失败。",
  uncertain: "操作结果待核对，请先核实实际状态。",
});

function validScopeId(value) {
  return typeof value === "string" && value.length > 0 && value.length <= 256 && !/[\u0000-\u001f\u007f]/.test(value);
}

function conversationKey(id) {
  return /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i.test(id) ? id.toLowerCase() : id;
}

function scopeOf(spec) {
  if (!validScopeId(spec?.workspaceId) || !validScopeId(spec.runId) || !validScopeId(spec.callId) ||
      !idPattern.test(spec.runId) || !idPattern.test(spec.callId)) fail(400, "invalid_tool_receipt_scope");
  const scope = { workspaceId: spec.workspaceId, runId: spec.runId, callId: spec.callId };
  for (const key of ["botId", "conversationId", "deviceId"]) {
    if (spec[key] == null) continue;
    if (!validScopeId(spec[key])) fail(400, "invalid_tool_receipt_scope");
    scope[key] = key === "conversationId" ? conversationKey(spec[key]) : spec[key];
  }
  return scope;
}

function identityOf(spec) {
  const scope = scopeOf(spec);
  if (typeof spec.operation !== "string" || !operationPattern.test(spec.operation) ||
      !["read", "write"].includes(spec.effect)) fail(400, "invalid_tool_receipt_operation");
  return { ...scope, operation: spec.operation, effect: spec.effect };
}

// Use only host-owned operation identifiers and fixed status messages in durable history.
export function makeToolReceipt(spec, status) {
  if (typeof status !== "string" || !Object.hasOwn(messages, status)) fail(400, "invalid_tool_receipt_status");
  const mail = spec.operation === "mail_send";
  const message = mail && status === "accepted" ? mailAccepted : mail && status === "uncertain" ? mailUncertain : messages[status];
  return { version: 1, ...identityOf(spec), status, message };
}

function orderedJSON(value) {
  const seen = new Set();
  function ordered(item) {
    if (item == null || typeof item === "string" || typeof item === "boolean" || Number.isFinite(item)) return item;
    if (typeof item !== "object" || seen.has(item)) fail(400, "invalid_tool_receipt_arguments");
    seen.add(item);
    let result;
    if (Array.isArray(item)) result = item.map(ordered);
    else {
      const prototype = Object.getPrototypeOf(item);
      if (prototype !== Object.prototype && prototype !== null) fail(400, "invalid_tool_receipt_arguments");
      result = Object.create(null);
      for (const key of Object.keys(item).sort()) {
        if (item[key] !== undefined) result[key] = ordered(item[key]);
      }
    }
    seen.delete(item);
    return result;
  }
  return JSON.stringify(ordered(value));
}

function ownerAlive(pid, ownerId) {
  if (pid === process.pid) return owners.has(ownerId);
  try { process.kill(pid, 0); return true; } catch (error) { return error.code !== "ESRCH"; }
}

function rowReceipt(row) {
  if (row.status === "pending") return { ...makeToolReceipt(row, "accepted"), message: "请求正在执行，请等待结果。" };
  const receipt = makeToolReceipt(row, row.status);
  if (row.privacy) receipt.privacy = JSON.parse(row.privacy);
  if (row.webReport) {
    const { web, message } = JSON.parse(row.webReport);
    if (web) receipt.web = web;
    receipt.message = message;
  }
  return receipt;
}

function sameScope(row, scope) {
  return ["workspaceId", "botId", "conversationId", "deviceId"].every((key) => (row[key] ?? null) === (scope[key] ?? null));
}

function checkOperationAndArgs(row, id, argsHash) {
  if (row.operation !== id.operation || row.effect !== id.effect || row.digest !== argsHash) fail(409, "tool_receipt_conflict");
}

export function createToolReceiptStore(file = ":memory:") {
  if (file !== ":memory:") {
    const fd = openSync(file, constants.O_CREAT | constants.O_RDWR | constants.O_NOFOLLOW | constants.O_NONBLOCK, 0o600);
    try { if (!fstatSync(fd).isFile()) fail(500, "invalid_tool_receipt_store"); } finally { closeSync(fd); }
  }
  const db = new DatabaseSync(file);
  const owner = randomUUID();
  let closed = false;
  try {
    db.exec(`
      PRAGMA busy_timeout = 3000;
      PRAGMA journal_mode = WAL;
      PRAGMA synchronous = FULL;
      PRAGMA secure_delete = ON;
      CREATE TABLE IF NOT EXISTS toolReceipts (
        runId TEXT NOT NULL, callId TEXT NOT NULL, workspaceId TEXT NOT NULL, botId TEXT, conversationId TEXT, deviceId TEXT,
        operation TEXT NOT NULL, effect TEXT NOT NULL, digest TEXT NOT NULL, status TEXT NOT NULL,
        ownerId TEXT, ownerPid INTEGER, webReport TEXT, PRIMARY KEY (runId,callId)
      );
      CREATE INDEX IF NOT EXISTS toolReceiptConversations ON toolReceipts(workspaceId,conversationId);
      CREATE TABLE IF NOT EXISTS localTasks (
        workspaceId TEXT NOT NULL, runId TEXT PRIMARY KEY, conversationId TEXT, createdAt TEXT NOT NULL,
        status TEXT NOT NULL, routine INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS taskTimeline ON localTasks(workspaceId,createdAt DESC);
      CREATE TABLE IF NOT EXISTS toolReceiptKey (id INTEGER PRIMARY KEY CHECK(id=1), secret BLOB NOT NULL);
      CREATE TABLE IF NOT EXISTS toolReceiptForgotten (digest TEXT PRIMARY KEY);
    `);
    if (!db.prepare("PRAGMA table_info(toolReceipts)").all().some(row => row.name === "webReport"))
      db.exec("ALTER TABLE toolReceipts ADD COLUMN webReport TEXT");
    if (!db.prepare("PRAGMA table_info(toolReceipts)").all().some(row => row.name === "privacy"))
      db.exec("ALTER TABLE toolReceipts ADD COLUMN privacy TEXT");
    if (!db.prepare("PRAGMA table_info(toolReceipts)").all().some(row => row.name === "startedAt"))
      db.exec("ALTER TABLE toolReceipts ADD COLUMN startedAt INTEGER");
    db.exec("CREATE INDEX IF NOT EXISTS receiptTimeline ON toolReceipts(workspaceId, deviceId, startedAt DESC)");
    db.prepare("INSERT OR IGNORE INTO toolReceiptKey VALUES(1,?)").run(randomBytes(32));
    // A second live host may open the database while the first still owns a call.
    const recover = db.prepare(`UPDATE toolReceipts SET status=CASE effect WHEN 'write' THEN 'uncertain' ELSE 'failed' END,
      ownerId=NULL, ownerPid=NULL WHERE ownerId=? AND status='pending'`);
    for (const row of db.prepare("SELECT DISTINCT ownerId,ownerPid FROM toolReceipts WHERE status='pending'").all()) {
      if (!ownerAlive(row.ownerPid, row.ownerId)) recover.run(row.ownerId);
    }
  } catch (error) { db.close(); throw error; }
  owners.add(owner);

  const secret = db.prepare("SELECT secret FROM toolReceiptKey WHERE id=1").get().secret;
  const digest = (domain, value) => createHmac("sha256", secret).update(domain).update("\0").update(orderedJSON(value)).digest("hex");
  const byCall = db.prepare("SELECT * FROM toolReceipts WHERE runId=? AND callId=?");
  const tombstone = db.prepare("SELECT 1 FROM toolReceiptForgotten WHERE digest=?");
  const insert = db.prepare(`INSERT INTO toolReceipts
    (runId,callId,workspaceId,botId,conversationId,deviceId,operation,effect,digest,status,ownerId,ownerPid,startedAt)
    VALUES(?,?,?,?,?,?,?,?,?,'pending',?,?,?)`);
  const finish = db.prepare(`UPDATE toolReceipts SET status=?, webReport=?, privacy=?, ownerId=NULL, ownerPid=NULL
    WHERE runId=? AND callId=? AND ownerId=? AND workspaceId=? AND conversationId IS ?`);

  function transaction(action) {
    if (closed) fail(503, "tool_receipt_store_closed");
    db.exec("BEGIN IMMEDIATE");
    try { const result = action(); db.exec("COMMIT"); return result; }
    catch (error) { db.exec("ROLLBACK"); throw error; }
  }

  function scopedRow(scope) {
    if (closed) fail(503, "tool_receipt_store_closed");
    const row = byCall.get(scope.runId, scope.callId);
    return row && sameScope(row, scope) ? row : null;
  }

  function get(spec) {
    const row = scopedRow(scopeOf(spec));
    return row ? rowReceipt(row) : null;
  }

  function getMatching(spec) {
    const id = identityOf(spec);
    const row = scopedRow(id);
    if (!row) return null;
    checkOperationAndArgs(row, id, digest("args", spec.args ?? null));
    return rowReceipt(row);
  }

  async function execute(spec, handler, canPublishRead) {
    const id = identityOf(spec);
    if (typeof handler !== "function") fail(400, "invalid_tool_receipt_handler");
    const argsHash = digest("args", spec.args ?? null);
    const prior = transaction(() => {
      if (id.conversationId && tombstone.get(digest("conversation", [id.workspaceId, id.conversationId]))) fail(410, "conversation_deleted");
      const row = byCall.get(id.runId, id.callId);
      if (row) {
        if (!sameScope(row, id)) fail(409, "tool_receipt_conflict");
        checkOperationAndArgs(row, id, argsHash);
        return row;
      }
      insert.run(id.runId, id.callId, id.workspaceId, id.botId ?? null, id.conversationId ?? null, id.deviceId ?? null,
        id.operation, id.effect, argsHash, owner, process.pid, Date.now());
      return null;
    });
    if (prior) return { receipt: rowReceipt(prior), replayed: true, inFlight: prior.status === "pending" };

    let outcome;
    try {
      outcome = await handler();
      if (!outcome || typeof outcome.status !== "string" || !Object.hasOwn(messages, outcome.status)) throw new Error("invalid_tool_outcome");
    } catch (error) {
      // After dispatch the generic layer has no proof that a write failed before changing the target.
      outcome = { status: id.effect === "write" && error?.notDispatched !== true ? "uncertain" : "failed", error };
    }
    if (closed) fail(503, "tool_receipt_store_closed");
    // A read can lose permission between the handler resolving and this synchronous commit.
    if (id.effect === "read" && canPublishRead && !canPublishRead()) outcome = { status: "cancelled" };
    // Only the host's fixed report goes to disk. The tool's result stays in the live session.
    const webReport = outcome.webReport && id.effect === "read" && isChatWebTool(id.operation)
      ? JSON.stringify(outcome.webReport) : null;
    const privacy = spec.review ? JSON.stringify(spec.review.finish(outcome.result)) : null;
    if (finish.run(outcome.status, webReport, privacy, id.runId, id.callId, owner, id.workspaceId, id.conversationId ?? null).changes !== 1)
      fail(410, "tool_receipt_removed");
    const envelope = { receipt: rowReceipt({ ...id, status: outcome.status, webReport, privacy }), replayed: false, inFlight: false };
    if (Object.hasOwn(outcome, "result")) envelope.result = outcome.result;
    if (Object.hasOwn(outcome, "error")) envelope.error = outcome.error;
    return envelope;
  }

  function forgetConversation(workspaceId, conversationId) {
    if (!validScopeId(workspaceId) || !validScopeId(conversationId)) fail(400, "invalid_tool_receipt_scope");
    conversationId = conversationKey(conversationId);
    transaction(() => {
      db.prepare("INSERT OR IGNORE INTO toolReceiptForgotten VALUES(?)").run(digest("conversation", [workspaceId, conversationId]));
      db.prepare("DELETE FROM localTasks WHERE workspaceId=? AND conversationId=?").run(workspaceId, conversationId);
      db.prepare("DELETE FROM toolReceipts WHERE workspaceId=? AND conversationId=?").run(workspaceId, conversationId);
    });
    db.exec("PRAGMA wal_checkpoint(TRUNCATE)");
  }

  function close() {
    if (closed) return;
    db.prepare(`UPDATE toolReceipts SET status=CASE effect WHEN 'write' THEN 'uncertain' ELSE 'failed' END,
      ownerId=NULL, ownerPid=NULL WHERE ownerId=? AND status='pending'`).run(owner);
    db.close();
    owners.delete(owner);
    closed = true;
  }

  // Fixed metadata only. In particular, never project the payload, privacy report or raw tool result.
  function recent(workspaceId) {
    return db.prepare(`SELECT rowid AS id, operation, effect, status, startedAt,
      substr(runId,1,12) AS run, substr(conversationId,1,8) AS conversation
      FROM toolReceipts WHERE workspaceId=? AND deviceId='local-mac' AND startedAt IS NOT NULL
      ORDER BY startedAt DESC, rowid DESC LIMIT 50`).all(workspaceId);
  }
  // These are observations of completed engine calls, never authorization to dispatch one.
  function recordProject(runId, receipt) {
    if (!/^coding\.(read|glob|grep|edit|write|shell)$/.test(receipt.operation) ||
        !["succeeded", "cancelled", "failed", "uncertain"].includes(receipt.status)) return;
    const id = identityOf({ ...receipt, runId });
    transaction(() => {
      const submit = byCall.get(runId, "submit");
      if (submit?.operation !== "coding.submit" || submit.status !== "accepted" || submit.deviceId !== "local-mac" ||
          !sameScope(submit, id) || byCall.get(runId, id.callId)) return;
      insert.run(runId, id.callId, id.workspaceId, id.botId ?? null, id.conversationId, id.deviceId,
        id.operation, id.effect, digest("observed", id), owner, process.pid, Date.now());
      finish.run(receipt.status, null, null, runId, id.callId, owner, id.workspaceId, id.conversationId);
    });
  }

  function taskChanged(workspaceId, run, routine) {
    if (closed || run.device !== "local-mac") return;
    transaction(() => {
      if (run.conversationId && tombstone.get(digest("conversation", [workspaceId, conversationKey(run.conversationId)]))) return;
      db.prepare(`INSERT OR REPLACE INTO localTasks VALUES(?,?,?,?,?,?)`)
        .run(workspaceId, run.runId, run.conversationId ? conversationKey(run.conversationId) : null,
          run.createdAt, run.status, Number(routine));
      db.prepare(`DELETE FROM localTasks WHERE runId IN (SELECT runId FROM localTasks
        WHERE workspaceId=? ORDER BY createdAt DESC LIMIT -1 OFFSET 50)`).run(workspaceId);
    });
  }
  function finished(workspaceId, running) {
    const active = new Set(running.map(job => job.id));
    return db.prepare(`SELECT runId AS id, substr(conversationId,1,8) AS conversation, createdAt, status, routine
      FROM localTasks WHERE workspaceId=? ORDER BY createdAt DESC LIMIT 50`).all(workspaceId)
      .filter(job => !active.has(job.id)).map(job => ({ ...job, routine: !!job.routine,
        status: ["completed", "failed", "cancelled"].includes(job.status) ? job.status : "interrupted" }));
  }
  return { execute, get, getMatching, forgetConversation, close, recent, recordProject, taskChanged, finished };
}
