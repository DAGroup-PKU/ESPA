// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import test from "node:test";
import assert from "node:assert/strict";
import { formatTime, meetingPlan, parseTime, scheduleMeeting } from "./meeting.mjs";

const now = new Date(2026, 11, 6, 18, 30);

test("meeting times: full dates, today's clock times, and checks", () => {
  assert.equal(formatTime(parseTime("2026-12-06 22:00", now)), "2026-12-06 22:00");
  assert.equal(formatTime(parseTime("2026/12/7 9:30", now)), "2026-12-07 09:30");
  assert.equal(formatTime(parseTime("22点", now)), "2026-12-06 22:00");
  assert.equal(parseTime("2026-02-30 10:00", now), null);
  const plan = meetingPlan({ subject: "测试", start: "2026-12-06 22:00" }, now);
  assert.equal(formatTime(plan.end), "2026-12-06 23:00", "one hour by default");
  assert.match(meetingPlan({ subject: "测试", start: "2026-12-06 10:00" }, now).error, /已经过去/);
  assert.match(meetingPlan({ subject: "测试", start: "2026-12-06 22:00", end: "2026-12-06 21:00" }, now).error, /晚于/);
  assert.match(meetingPlan({ subject: " ", start: "2026-12-06 22:00" }, now).error, /主题/);
});

// A fake meeting.tencent.com page: `loggedIn` decides where the booking URL lands.
function fakeSite({ loggedIn = true, result = { code: "123456789", link: "https://meeting.tencent.com/dm/abc", formOpen: false } } = {}) {
  const state = { url: "about:blank", subject: "", clicked: false, loggedIn, filledWith: null };
  const page = {
    context: () => ({ pages: () => [page] }),
    url: () => state.url,
    goto: async (url) => { state.url = state.loggedIn ? url : "https://meeting.tencent.com/login.html?redirect_link=x"; },
    locator: (sel) => ({ first: () => ({
      isVisible: async () => state.loggedIn && sel.includes("会议名称"),
      fill: async (v) => { state.subject = v; },
      inputValue: async () => state.subject,
      click: async () => { state.clicked = true; },
    }), innerText: async () => "" }),
    evaluate: async (fn, arg) => {
      if (fn.name === "fillTimes") {
        state.filledWith = arg;
        const show = (d, h, m) => `${d[0]}/${String(d[1]).padStart(2, "0")}/${String(d[2]).padStart(2, "0")} ${h}:${m}`;
        return { start: show(arg.startDate, arg.startHour, arg.startMinute), end: show(arg.endDate, arg.endHour, arg.endMinute) };
      }
      if (fn.name === "readResult") return state.clicked ? result : { formOpen: true };
      return null;
    },
  };
  return { page, state };
}
const ioFor = (site, extra = {}) => ({ now: () => now, withPage: (fn) => fn(site.page), step: () => {},
  confirm: async () => true, handoff: async () => true, ...extra });

test("meeting_schedule books after the confirmation card and returns the number and link", async () => {
  const site = fakeSite();
  const result = await scheduleMeeting(ioFor(site), { subject: "测试", start: "2026-12-06 22:00", end: "2026-12-06 23:00" });
  assert.equal(result.isError, undefined);
  assert.match(result.text, /会议号 123 456 789/);
  assert.match(result.text, /meeting\.tencent\.com\/dm\/abc/);
  assert.match(result.text, /后续步骤/, "invites the next step of a chained request");
  assert.equal(site.state.subject, "测试");
  assert.equal(site.state.filledWith.startHour, "22");
});

test("meeting_schedule: cancelled or edited cards, and a login handed to the user", async () => {
  const cancelled = fakeSite();
  assert.match((await scheduleMeeting(ioFor(cancelled, { confirm: async () => false }), { subject: "测试", start: "22:00" })).text, /取消/);
  assert.equal(cancelled.state.clicked, false, "nothing is booked when the user cancels");

  const edited = fakeSite();
  await scheduleMeeting(ioFor(edited, { confirm: async () => ({ values: { subject: "周会", start: "2026-12-07 09:00", end: "2026-12-07 09:30" } }) }),
    { subject: "测试", start: "22:00" });
  assert.equal(edited.state.subject, "周会");
  assert.equal(edited.state.filledWith.endMinute, "30");

  const login = fakeSite({ loggedIn: false });
  let asked = "";
  const result = await scheduleMeeting(ioFor(login, { handoff: async (reason) => { asked = reason; login.state.loggedIn = true; return true; } }),
    { subject: "测试", start: "22:00" });
  assert.match(asked, /扫码登录/);
  assert.match(result.text, /已预约/);
});

test("meeting_schedule reports a booking the site refused", async () => {
  const site = fakeSite({ result: { code: null, link: null, formOpen: true, notes: "开始时间不能早于当前时间" } });
  const result = await scheduleMeeting(ioFor(site), { subject: "测试", start: "22:00" });
  assert.equal(result.isError, true);
  assert.match(result.text, /开始时间不能早于当前时间/);
});

test("the meeting invitation goes into a message in place of the placeholder", async () => {
  const { withInvitation } = await import("./meeting.mjs");
  const invite = "张大力 邀请您参加腾讯会议\n会议主题：测试\nhttps://meeting.tencent.com/dm/FhR4Jj9NP9dC\n\n#腾讯会议：129-321-124";
  assert.equal(withInvitation("这是今天的腾讯会议链接：\n{{会议邀请}}", invite), "这是今天的腾讯会议链接：\n" + invite);
  assert.equal(withInvitation("腾讯会议预约信息：主题「测试」。会议号请在会议列表中查看。", invite), invite, "a summary without the link becomes the invitation");
  assert.equal(withInvitation("晚上一起吃饭吗", invite), "晚上一起吃饭吗", "other messages are left alone");
  assert.equal(withInvitation("见 {{会议邀请}}", null), "见");
});
