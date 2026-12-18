// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createLocalCalendar } from "./local-calendar.mjs";

test("offline events survive reopening, stay within the workspace and overlap the requested time interval", async t => {
  const directory = await mkdtemp(join(tmpdir(), "espa-calendar-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const path = join(directory, "calendar.sqlite3");
  const calendar = createLocalCalendar(path);
  const context = { workspaceId: "ws", requestId: "first" };
  const span = { start: "2026-11-28T10:00:00+08:00", end: "2026-11-28T10:30:00+08:00" };
  const event = { ...span, title: "测试日程", location: "办公室" };
  const result = await calendar("calendar_create", event, context);
  const event_id = result.message.match(/日程 ID：([0-9a-f-]+)/)[1];
  assert.deepEqual(await createLocalCalendar(path)("calendar_get", { event_id }, context), result);
  assert.deepEqual(await calendar("calendar_create", event, context), result);
  assert.equal((await calendar("calendar_create", { ...event, title: "different" }, context)).ok, false);
  assert.equal((await calendar("calendar_get", { event_id }, { ...context, workspaceId: "other" })).ok, false);
  assert.match((await calendar("calendar_list", { start: "2026-11-28T02:10Z", end: "2026-11-28T02:11Z" }, context)).message, /办公室/);
  assert.match((await calendar("calendar_list", { start: span.end, end: "2026-11-29T00:00Z" }, context)).message, /没有/);
  for (const invalid of [{ start: "2026-11-28T10:00" }, { start: span.end }, { location: 7 }, { title: "bad\nfield" }])
    assert.equal((await calendar("calendar_create", { ...event, ...invalid }, context)).ok, false);
});

test("review binds an exact event version and reminder delivery survives reopen without duplication", async t => {
  const dir = await mkdtemp(join(tmpdir(),"espa-alert-"));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const path = join(dir,"events.db");
  const calendar = createLocalCalendar(path);
  const ctx = {workspaceId:"ws",requestId:"one"};
  const event = {title:"exam",start:"2027-01-01T10:00Z",end:"2027-01-01T11:00Z",reminder_minutes:5};
  const {message} = await calendar("calendar_create",event,ctx);
  const target = message.match(/日程 ID：([\w-]+)/)[1];
  const change = {target,title:"exam review"};
  const preview = await calendar("calendar_update",change,{...ctx,preview:true});
  assert.equal((await calendar("calendar_update",change,{...ctx,reviewed:preview.revision})).ok,true);
  assert.equal((await calendar("calendar_delete",{target},{...ctx,reviewed:preview.revision})).ok,false);
  const delivered = [];
  for (const at of ["09:54","09:55","09:56"])
    await createLocalCalendar(path).deliverDue(row=>delivered.push(row.title),Date.parse("2027-01-01T"+at+"Z"));
  assert.deepEqual(delivered,["exam review"]);
  const deletion = await calendar("calendar_delete",{target},{...ctx,preview:true});
  assert.equal((await calendar("calendar_delete",{target},{...ctx,reviewed:deletion.revision})).ok,true);
  assert.equal((await calendar("calendar_get",{event_id:target},ctx)).ok,false);
});
