// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createWindowsMeeting } from "./windows-meeting.mjs";

const id = "1234567890123456789";
const args = { subject: "PA integration", start: "2026-12-12T10:00+08:00", end: "2026-12-12T10:15+08:00" };
const context = { workspaceId: "workspace", requestId: "one-turn" };
const url = "https://meeting.tencent.com/dm/fixture-only";
const response = row => JSON.stringify({ data: { meeting_info_list: [row] } });
const lookupArgs = ["meeting", "get", "--meeting-id", id, "--format", "json"];

test("management paginates the account and rechecks the same meeting before rescheduling, adding an invitee or canceling",async () => {
  let current = {...args,meeting_id:id,join_url:url,start_time:args.start,end_time:args.end};
  const writes = [];
  const invoke = createWindowsMeeting(null,async argv => {
    if (argv[0] === "auth") return "Logged in";
    switch(argv[1]) {
      case "get": return response(current);
      case "list": return JSON.stringify({data:{remaining:0,meeting_info_list:[current]}});
      case "list-ended": return JSON.stringify({data:argv.includes("cursor") ? {has_more:false,meeting_info_list:[{...current,meeting_id:"987"}]} : {has_more:true,next_page_token:"cursor",meeting_info_list:[]}});
      case "update":
        current = {...current,start_time:argv[argv.indexOf("--start")+1],end_time:argv[argv.indexOf("--end")+1]};
        break;
      case "invitees-add": case "cancel": break;
      default: throw Error(argv[1]);
    }
    writes.push(argv[1]);
    return JSON.stringify({data:{}});
  });
  assert.match((await invoke("tencent_meeting_list",{},context)).message,/987/);
  for(const [verb,input] of [["update",{meeting_id:id,start:"2027-02-12T09:00Z",end:"2027-02-12T10:00Z"}],["invite",{meeting_id:id,open_id:"user_a"}],["cancel",{meeting_id:id}]]) {
    const name = "tencent_meeting_"+verb;
    const preview = await invoke(name,input,{...context,preview:true});
    await assert.rejects(invoke(name,input,{...context,reviewed:"stale"}),/变化/);
    assert.equal((await invoke(name,input,{...context,reviewed:preview.revision})).ok,true);
  }
  assert.deepEqual(writes,["update","invitees-add","cancel"]);
});

test("authorization is checked before any booking or lookup and private fields stay in the CLI", async () => {
  for (const output of ["Not logged in. Please use 'tmeet auth login'", "Logged in\n OpenId: private\n RefreshToken: expired (yesterday)"]) {
    const run = createWindowsMeeting(null, async argv => { assert.deepEqual(argv, ["auth", "status"]); return output; });
    for (const [tool, input] of [["status", {}], ["get", { meeting_id: id }], ["schedule", args]]) {
      const result = await run("tencent_meeting_" + tool, input, context);
      assert.equal(result.ok, false);
      assert.match(result.message, /授权/);
      assert.doesNotMatch(result.message, /private/);
    }
  }
});

test("one approved request creates once and re-reads the provider ID after a lookup failure or restart", async t => {
  const directory = await mkdtemp(join(tmpdir(), "lumi-meeting-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  let creates = 0, reads = 0;
  const provider = async argv => {
    if (argv[0] === "auth") return "Logged in\n OpenId: private";
    if (argv[1] === "create") {
      assert.deepEqual(argv, ["meeting", "create", "--subject", args.subject, "--start", args.start, "--end", args.end, "--format", "json"]);
      creates++;
      return response({ meeting_id: id, join_url: "https://unverified.example/" });
    }
    assert.deepEqual(argv, lookupArgs);
    if (++reads === 1) throw Error("temporary failure");
    return response({ meeting_id: id, subject: args.subject, start_time: args.start, end_time: args.end, join_url: url, records: ["private"] });
  };
  const first = await createWindowsMeeting(directory, provider)("tencent_meeting_schedule", args, context);
  assert.equal(first.ok, false);
  assert.match(first.message, new RegExp(id));
  const restarted = createWindowsMeeting(directory, provider);
  const verified = { ok: true, meeting_id: id, subject: args.subject, start: args.start, end: args.end, join_url: url };
  assert.deepEqual(await restarted("tencent_meeting_schedule", args, context), verified);
  assert.deepEqual(await restarted("tencent_meeting_get", { meeting_id: id }, context), verified);
  assert.equal((await restarted("tencent_meeting_schedule", { ...args, subject: "unapproved change" }, context)).ok, false);
  assert.deepEqual([creates, reads], [1, 3]);
});

test("a timed-out create cannot be repeated and a mismatched or untrusted lookup cannot yield a link", async t => {
  const directory = await mkdtemp(join(tmpdir(), "lumi-meeting-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  let writes = 0;
  const run = createWindowsMeeting(directory, async argv => {
    if (argv[0] === "auth") return "Logged in";
    writes++;
    throw Error("timeout");
  });
  for (let i = 0; i < 2; i++) assert.equal((await run("tencent_meeting_schedule", args, context)).ok, false);
  assert.equal(writes, 1);
  for (const row of [{ meeting_id: "9999", join_url: url }, { meeting_id: id, join_url: "https://meeting.tencent.com.example.com/" }]) {
    const get = createWindowsMeeting(null, async argv => argv[0] === "auth" ? "Logged in" : response(row));
    await assert.rejects(get("tencent_meeting_get", { meeting_id: id }, context), /无法核实/);
  }
});
