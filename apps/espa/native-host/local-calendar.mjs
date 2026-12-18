// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { randomUUID } from "node:crypto";

const word = { type: "string" };
const time = { type: "string", description: "ISO 8601 date and time with an explicit time zone" };
function tool(description, properties, required = Object.keys(properties)) {
  return { description, parameters: { type: "object", properties, required, additionalProperties: false } };
}
export const calendarTools = {
  calendar_create: tool("Save a personal ESPA event. The desktop alerts at the start by default. reminder_minutes is minutes before start.",
    { title: word, start: time, end: time, location: word, reminder_minutes: { type: "integer" } }, ["title", "start", "end"]),
  calendar_list: tool("List local ESPA calendar events that overlap a requested time range.", { start: time, end: time }),
  calendar_get: tool("Read one local ESPA event by its exact event ID or existing title.", { event_id: word }),
  calendar_update: tool("Change a local event by exact existing title or event ID. Supply only changed fields. To reschedule supply both times.",
    { target: word, title: word, start: time, end: time, location: word, reminder_minutes: { type: "integer" } }, ["target"]),
  calendar_delete: tool("Delete one local event by exact title or event ID.", { target: word }),
};
const instant = value => typeof value === "string" && /^\d{4}-\d\d-\d\dT\d\d:\d\d(?::\d\d(?:\.\d{1,3})?)?(?:Z|[+-]\d\d:\d\d)$/.test(value) && Number.isFinite(Date.parse(value));
const field = value => typeof value === "string" && value.trim().length && value.length <= 160 && !/[\p{Cc}]/u.test(value);
export function validCalendarArguments(name, args) {
  const schema = calendarTools[name]?.parameters;
  if (!schema || !args || typeof args !== "object" || !schema.required.every(key => Object.hasOwn(args, key)) ||
      !Object.keys(args).every(key => Object.hasOwn(schema.properties, key))) return false;
  if (name === "calendar_get") return field(args.event_id);
  if ("target" in args && !field(args.target)) return false;
  if ("reminder_minutes" in args && !(Number.isInteger(args.reminder_minutes) && args.reminder_minutes >= 0 && args.reminder_minutes <= 40320)) return false;
  if (name === "calendar_delete") return true;
  if (name === "calendar_update") {
    return Object.keys(args).length > 1 && (!("title" in args) || field(args.title)) &&
      (!("location" in args) || args.location === "" || field(args.location)) &&
      (!("start" in args || "end" in args) || (instant(args.start) && instant(args.end) && Date.parse(args.end) > Date.parse(args.start)));
  }
  if (!instant(args.start) || !instant(args.end) || Date.parse(args.end) <= Date.parse(args.start)) return false;
  return name === "calendar_list" || (field(args.title) && (args.location === undefined || args.location === "" || field(args.location)));
}

function describe(event) {
  return [event.title, event.start + " 至 " + event.end, event.location, "日程 ID：" + event.event_id].filter(Boolean).join("\n");
}

export function createLocalCalendar(path) {
  async function open() {
    const { DatabaseSync } = await import("node:sqlite");
    const db = new DatabaseSync(path);
      db.exec(`CREATE TABLE IF NOT EXISTS events (
        workspace TEXT NOT NULL, request TEXT NOT NULL, event_id TEXT PRIMARY KEY,
        title TEXT NOT NULL, start TEXT NOT NULL, end TEXT NOT NULL, location TEXT NOT NULL,
        starts_at INTEGER NOT NULL, ends_at INTEGER NOT NULL, UNIQUE(workspace, request));
        CREATE INDEX IF NOT EXISTS events_by_time ON events(workspace, starts_at);
        CREATE TABLE IF NOT EXISTS alerts(event_id TEXT PRIMARY KEY, minutes INTEGER NOT NULL, delivered INTEGER NOT NULL DEFAULT 0)`);
    if (db.prepare("PRAGMA user_version").get().user_version === 0) {
      db.exec("BEGIN IMMEDIATE");
      db.prepare("INSERT OR IGNORE INTO alerts(event_id,minutes) SELECT event_id,0 FROM events WHERE ends_at>?").run(Date.now());
      db.exec("PRAGMA user_version=1; COMMIT");
    }
    return db;
  }
  const calendar = async (name, args, { workspaceId, requestId, reviewed, preview }) => {
    if (!validCalendarArguments(name, args)) return { ok: false, message: "日程参数无效。请核对日程 ID，或提供带时区的有效起止时间。" };
    const db = await open();
    try {
      db.exec("BEGIN IMMEDIATE");
      if (name === "calendar_list") {
        const events = db.prepare("SELECT * FROM events WHERE workspace=? AND starts_at<? AND ends_at>? ORDER BY starts_at,event_id LIMIT 51")
          .all(workspaceId, Date.parse(args.end), Date.parse(args.start));
        const text = events.slice(0, 50).map(describe).join("\n\n");
        return { ok: true, message: text ? "ESPA 本地日程\n" + text + (events.length > 50 ? "\n还有更多日程，请缩短查询范围。" : "") : "这段时间没有 ESPA 本地日程。" };
      }
      let row;
      if (name === "calendar_create") {
        const location = args.location || "";
        const inserted = db.prepare("INSERT INTO events(workspace,request,event_id,title,start,end,location,starts_at,ends_at) VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(workspace,request) DO NOTHING")
          .run(workspaceId, requestId, randomUUID(), args.title, args.start, args.end, location, Date.parse(args.start), Date.parse(args.end));
        row = db.prepare("SELECT * FROM events WHERE workspace=? AND request=?").get(workspaceId, requestId);
        if (inserted.changes) db.prepare("INSERT INTO alerts(event_id,minutes) VALUES(?,?)").run(row.event_id, args.reminder_minutes ?? 0);
        if (row.title !== args.title || row.location !== location || row.starts_at !== Date.parse(args.start) || row.ends_at !== Date.parse(args.end))
          return { ok: false, message: "本次请求已有一条不同的日程。如需新增，请另发一条消息。" };
      } else if (name === "calendar_delete" || name === "calendar_update") {
        const rows = db.prepare("SELECT e.*,a.minutes FROM events e LEFT JOIN alerts a USING(event_id) WHERE workspace=? AND (event_id=? OR title=?) ORDER BY starts_at LIMIT 2").all(workspaceId, args.target, args.target);
        if (rows.length !== 1) return { ok: false, message: rows.length ? "存在同名日程，请提供准确的日程 ID。\n" + rows.map(describe).join("\n\n") : "未查到对应日程。" };
        row = rows[0];
        const revision = JSON.stringify(row);
        if (preview) return { ok: true, message: describe(row), revision };
        if (reviewed !== revision) return { ok: false, message: "日程已变化，请重新确认。" };
        if (name === "calendar_delete") {
          db.prepare("DELETE FROM alerts WHERE event_id=?").run(row.event_id);
          db.prepare("DELETE FROM events WHERE event_id=?").run(row.event_id);
          db.exec("COMMIT");
          return { ok: true, message: "已删除日程\n" + describe(row) };
        }
        const updated = { ...row, ...args };
        db.prepare("UPDATE events SET title=?,start=?,end=?,location=?,starts_at=?,ends_at=? WHERE event_id=?")
          .run(updated.title, updated.start, updated.end, updated.location, Date.parse(updated.start), Date.parse(updated.end), row.event_id);
        if (args.reminder_minutes !== undefined || updated.start !== row.start)
          db.prepare("INSERT OR REPLACE INTO alerts(event_id,minutes,delivered) VALUES(?,?,0)").run(row.event_id, args.reminder_minutes ?? row.minutes ?? 0);
        row = updated;
      } else {
        const matches = db.prepare("SELECT * FROM events WHERE workspace=? AND (event_id=? OR title=?) ORDER BY starts_at LIMIT 2").all(workspaceId,args.event_id,args.event_id);
        if (matches.length > 1) return {ok:false,message:"有同名日程，请选择具体 ID。\n" + matches.map(describe).join("\n")};
        row = matches[0];
      }
      db.exec("COMMIT");
      return row ? { ok: true, message: "ESPA 本地日程\n" + describe(row) } : { ok: false, message: "此工作区未查到这个日程 ID。" };
    } finally { db.close(); }
  };
  calendar.deliverDue = async (notify, now = Date.now()) => {
    const db = await open();
    try {
      const rows = db.prepare("SELECT e.*,a.minutes FROM events e JOIN alerts a USING(event_id) WHERE a.delivered=0 AND starts_at-a.minutes*60000<=? AND ends_at>? ORDER BY starts_at LIMIT 8").all(now, now);
      for (const row of rows) {
        if (!db.prepare("UPDATE alerts SET delivered=1 WHERE event_id=? AND delivered=0").run(row.event_id).changes) continue;
        try { await notify(row); }
        catch { db.prepare("UPDATE alerts SET delivered=0 WHERE event_id=? AND minutes=? AND EXISTS(SELECT 1 FROM events WHERE event_id=? AND starts_at=?)").run(row.event_id,row.minutes,row.event_id,row.starts_at); }
      }
    } finally { db.close(); }
  };
  return calendar;
}
