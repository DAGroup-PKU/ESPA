// SPDX-License-Identifier: MIT
// Booking a Tencent Meeting (腾讯会议) in one tool call (meeting_schedule). The model gives the subject and the times;
// ESPA shows an editable confirmation card, then fills meeting.tencent.com's "预定会议" form in its own Chromium (the
// profile keeps the user's login), presses 预定会议 and reads back the meeting number and link. A login (QR scan) is
// handed to the user in the takeover panel. A small model would need a dozen browser steps for the same form.
const SCHEDULE_URL = "https://meeting.tencent.com/user-center/user-meeting-list/schedule?t=schedule";
const LIST_URL = "https://meeting.tencent.com/user-center/user-meeting-list";
const SUBJECT = 'input[placeholder="请输入会议名称"]';
const SUBMIT = "button.meeting-button-area-confirm";

export const meetingToolSchema = {
  name: "meeting_schedule",
  description: "Book (预约/预定) a Tencent Meeting (腾讯会议) for the user in one step. ESPA shows the user a confirmation card, " +
    "fills the booking form on meeting.tencent.com with the user's own account and returns the meeting number and join link.",
  inputSchema: { type: "object", properties: {
    subject: { type: "string", description: "Meeting subject (会议主题)" },
    start: { type: "string", description: "Start time, YYYY-MM-DD HH:mm in local time" },
    end: { type: "string", description: "End time, YYYY-MM-DD HH:mm (default: one hour after start)" },
  }, required: ["subject", "start"], additionalProperties: false },
};

const pad = (n) => String(n).padStart(2, "0");
export const formatTime = (d) => `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;

// "2026-12-06 22:00", "2026/12/6 22:00", "22:00" or "22点" (today) -> local Date; null when unreadable.
export function parseTime(value, now = new Date()) {
  const text = String(value ?? "").trim().replace(/[点時时]/, ":").replace(/[：]/g, ":").replace(/:$/, ":00");
  let m = /^(\d{4})[-/.年](\d{1,2})[-/.月](\d{1,2})日?[ T]+(\d{1,2}):(\d{2})(?::\d{2})?$/.exec(text);
  if (m) {
    const d = new Date(+m[1], +m[2] - 1, +m[3], +m[4], +m[5]);
    return d.getMonth() === +m[2] - 1 && +m[4] < 24 && +m[5] < 60 ? d : null;
  }
  m = /^(\d{1,2}):(\d{2})$/.exec(text);
  if (m && +m[1] < 24 && +m[2] < 60) return new Date(now.getFullYear(), now.getMonth(), now.getDate(), +m[1], +m[2]);
  return null;
}

// Checks the request; returns { subject, start, end } or { error }.
export function meetingPlan(args, now = new Date()) {
  const subject = String(args.subject ?? "");
  if (subject.length > 100 || /[\u0000-\u001f\u007f]/.test(subject) || !subject.trim())
    return { error: "请核对会议主题和长度。" };
  const start = parseTime(args.start, now);
  if (!start) return { error: `看不懂开始时间「${args.start ?? ""}」，请用 YYYY-MM-DD HH:mm 格式再调用 meeting_schedule。` };
  const end = args.end ? parseTime(args.end, start) : new Date(start.getTime() + 3600_000);
  if (!end) return { error: `看不懂结束时间「${args.end}」，请用 YYYY-MM-DD HH:mm 格式再调用 meeting_schedule。` };
  if (end <= start) return { error: `结束时间（${formatTime(end)}）要晚于开始时间（${formatTime(start)}）。` };
  if (start.getTime() < now.getTime() - 5 * 60_000) return { error: `开始时间 ${formatTime(start)} 已经过去了（现在是 ${formatTime(now)}），请和用户确认时间。` };
  if (end - start > 24 * 3600_000) return { error: "腾讯会议单场最长 24 小时，请确认结束时间。" };
  return { subject, start, end };
}

const loggedOut = (url) => /\/login\.html|\/sso|passport|choose-account|select-account/i.test(url) || !/meeting\.tencent\.com/.test(url);

// Runs in the page: sets the dates and times on the 预定会议 form (calendar popups and 30-minute lists; other minutes
// are typed into the editable hour/minute boxes) and reads them back.
async function fillTimes(times) {
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const openCalendar = () => [...document.querySelectorAll(".met-calendar")].find((c) => c.offsetParent);
  const dates = document.querySelectorAll('input[placeholder="选择日期"]');
  const pickers = document.querySelectorAll("section.custom-time-picker");
  if (dates.length < 2 || pickers.length < 2) return { error: "no-time-fields" };
  async function pickDate(input, [y, m, d]) {
    if (input.value === `${y}/${String(m).padStart(2, "0")}/${String(d).padStart(2, "0")}`) return;
    if (openCalendar()) { document.body.click(); await sleep(200); }
    input.click(); await sleep(400);
    const cal = openCalendar();
    if (!cal) throw new Error("calendar did not open");
    for (let i = 0; i < 36; i++) {
      const [cy, cm] = [...cal.querySelectorAll(".met-calendar__caption .op-item")].map((s) => parseInt(s.textContent, 10));
      const diff = (y - cy) * 12 + (m - cm);
      if (!diff) break;
      cal.querySelector(diff > 0 ? ".met-pagination__next-monthbtn" : ".met-pagination__pre-monthbtn").click();
      await sleep(150);
    }
    const cell = [...cal.querySelectorAll(".met-calendar__cell--date")]
      .find((c) => !c.className.includes("outside") && c.textContent.trim() === String(d));
    if (!cell || cell.className.includes("is-disabled")) throw new Error("date not selectable");
    cell.click(); await sleep(300);
  }
  async function pickTime(section, hh, mm) {
    const own = (sel) => section.querySelector(`:scope > ${sel}`);
    if (own(".hour").value === hh && own(".minute").value === mm) return;
    section.click(); await sleep(300);
    const item = [...section.querySelectorAll("li")].find((li) => li.querySelector(".hour")?.value === hh && li.querySelector(".minute")?.value === mm);
    if (item) { item.scrollIntoView({ block: "center" }); item.click(); await sleep(300); }
    if (own(".hour").value === hh && own(".minute").value === mm) return;
    if (section.querySelector(".list:not(.hide)")) { document.body.click(); await sleep(200); }
    const set = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value").set;
    for (const [sel, value] of [[".hour", hh], [".minute", mm]]) {
      const input = own(sel);
      input.focus(); set.call(input, value);
      input.dispatchEvent(new Event("input", { bubbles: true })); input.dispatchEvent(new Event("change", { bubbles: true }));
      input.blur(); await sleep(150);
    }
  }
  try {
    await pickDate(dates[0], times.startDate);
    await pickTime(pickers[0], times.startHour, times.startMinute);
    await pickDate(dates[1], times.endDate);
    await pickTime(pickers[1], times.endHour, times.endMinute);
  } catch (error) { return { error: String(error.message ?? error) }; }
  const read = (i) => `${dates[i].value} ${pickers[i].querySelector(":scope > .hour").value}:${pickers[i].querySelector(":scope > .minute").value}`;
  return { start: read(0), end: read(1) };
}

// Runs in the page after 预定会议: the meeting number and link if the page shows them, else any message or dialog text.
function readResult() {
  const visible = (e) => e && e.offsetParent !== null;
  const text = document.body.innerText;
  const code = /会议号[：:\s]*((?:\d[\s-]?){8,11}\d)/.exec(text)?.[1]?.replace(/[\s-]/g, "") ?? null;
  const link = /https:\/\/meeting\.tencent\.com\/(?:dm|p|l|s)\/[A-Za-z0-9_-]+/.exec(text)?.[0] ??
    [...document.querySelectorAll("a[href*='meeting.tencent.com/'], input")].map((e) => e.href || e.value || "")
      .find((v) => /^https:\/\/meeting\.tencent\.com\/(?:dm|p|l|s)\//.test(v)) ?? null;
  const notes = [...document.querySelectorAll("[class*=message],[class*=toast],[class*=dialog],[class*=modal],[class*=error]")]
    .filter(visible).map((e) => e.innerText.trim()).filter(Boolean).join(" | ").slice(0, 300);
  // The meeting list (where the site may return to) shows other meetings' numbers: those are not this booking's.
  const onList = /\/user-meeting-list\/?$/.test(location.pathname);
  return { code: onList ? null : code, link: onList ? null : link, notes, url: location.href, onList, formOpen: visible(document.querySelector('button.meeting-button-area-confirm')) };
}

function readMeetingFields() {
  const dates = document.querySelectorAll('input[placeholder="选择日期"]');
  const pickers = document.querySelectorAll("section.custom-time-picker");
  const read = i => dates[i]?.value + " " + pickers[i]?.querySelector(":scope > .hour")?.value +
    ":" + pickers[i]?.querySelector(":scope > .minute")?.value;
  return { subject: document.querySelector('input[placeholder="请输入会议名称"]')?.value, start: read(0), end: read(1) };
}

const timesFor = (start, end) => ({
  startDate: [start.getFullYear(), start.getMonth() + 1, start.getDate()], startHour: pad(start.getHours()), startMinute: pad(start.getMinutes()),
  endDate: [end.getFullYear(), end.getMonth() + 1, end.getDate()], endHour: pad(end.getHours()), endMinute: pad(end.getMinutes()),
});
const formShows = (d) => `${d.getFullYear()}/${pad(d.getMonth() + 1)}/${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// io: { withPage(fn), handoff(reason) -> bool, step(label, status), confirm({ subject, start, end }) -> true|false|null|{values},
//       trace, snapshot(label), now }
export async function scheduleMeeting(io, args) {
  const restore = { size: null };
  try { return await book(io, args, restore); } finally {
    if (restore.size) await io.withPage((page) => page.setViewportSize(restore.size)).catch(() => {});
  }
}

async function book(io, args, restore) {
  const now = io.now?.() ?? new Date();
  let plan = meetingPlan(args, now);
  if (plan.error) return { isError: true, text: plan.error };
  const trace = io.trace ?? (() => {});

  io.step("确认会议信息", "running");
  const answer = await io.confirm({ subject: plan.subject, start: formatTime(plan.start), end: formatTime(plan.end) });
  if (answer === null) { io.step("确认会议信息", "failed"); return { isError: true, text: "这里无法显示确认卡片，会议没有预约。请在 Mac 上的 ESPA 里再试。" }; }
  if (!answer) { io.step("确认会议信息", "已取消"); return { status: "cancelled", isError: true, text: "用户取消了，会议没有预约。" }; }
  if (answer !== true && !answer.values) return { status: "cancelled", isError: true, text: "未获本次预约授权。" };
  if (typeof answer === "object" && answer.values) {
    plan = meetingPlan({ subject: answer.values.subject ?? plan.subject, start: answer.values.start ?? formatTime(plan.start),
      end: answer.values.end ?? formatTime(plan.end) }, now);
    if (plan.error) { io.step("确认会议信息", "failed"); return { isError: true, text: "修改后的会议信息有问题：" + plan.error + "会议没有预约。" }; }
    trace("meeting edited in the confirmation card");
  }
  io.step("确认会议信息", "done");
  const { subject, start, end } = plan;
  const permitted = () => !io.approved || io.approved({ subject, start: formatTime(start), end: formatTime(end) });
  const cancelled = { status: "cancelled", isError: true, text: "请核对预约权限、会议主题和时间，未预约。" };
  if (!permitted()) return cancelled;

  // 1. The booking form, logging in first when needed.
  io.step("打开腾讯会议", "running");
  // The site leaves the form area blank below about 1200px wide (ESPA's panel is narrower): book in a desktop-sized
  // page and give the panel its size back afterwards.
  let viewport;
  const open = () => io.withPage(async (page) => {
    for (const other of page.context().pages()) {
      if (!permitted()) return "revoked";
      if (other !== page) await other.close().catch(() => {});
    }
    if (!permitted()) return "revoked";
    if (viewport === undefined) viewport = page.viewportSize?.() ?? null;
    const wide = async (on) => { if (viewport && viewport.width < 1280) await page.setViewportSize(on ? { width: 1400, height: Math.max(viewport.height, 900) } : viewport).catch(() => {}); };
    await page.goto(SCHEDULE_URL, { waitUntil: "domcontentloaded", timeout: 30000 }).catch(() => {});
    for (let i = 0; i < 40; i++) {
      if (!permitted()) return "revoked";
      // The login page is shown to the user in the takeover panel at the panel's own size.
      if (loggedOut(page.url())) { await wide(false); return "login"; }
      if (i === 0) await wide(true);
      if (await page.locator(SUBJECT).first().isVisible().catch(() => false)) return "form";
      await sleep(500);
    }
    return /选择账号/.test(await page.locator("body").innerText().catch(() => "")) ? "login" : "unknown";
  });
  let state = await open();
  restore.size = viewport && viewport.width < 1280 ? viewport : null;
  trace(`meeting page: ${state}`);
  if (state === "revoked" || !permitted()) return cancelled;
  if (state === "login") {
    io.step("打开腾讯会议", "需要登录");
    const resumed = await io.handoff("请在下方用微信或腾讯会议 App 扫码登录腾讯会议（出现「选择账号」时选好要用的账号）。登录后点「交还」，ESPA 会接着预约会议。");
    if (!resumed) { io.step("打开腾讯会议", "failed"); return { status: "cancelled", isError: true, text: "用户没有完成腾讯会议登录，会议没有预约。" }; }
    if (!permitted()) return cancelled;
    state = await open();
    trace(`meeting page after login: ${state}`);
    if (state === "revoked" || !permitted()) return cancelled;
  }
  if (state !== "form") {
    await io.snapshot?.("meeting-" + state);
    io.step("打开腾讯会议", "failed");
    return { isError: true, text: state === "login" ? "腾讯会议还没有登录成功，会议没有预约。请让用户登录后再试。"
      : "腾讯会议的预定会议页面没有正常打开，会议没有预约。请稍后再试。" };
  }
  io.step("打开腾讯会议", "done");

  // 2. Fill in subject and times, and check what the form now shows.
  io.step("填写会议信息", "running");
  const filled = await io.withPage(async (page) => {
    if (!permitted() || new URL(page.url()).origin !== new URL(SCHEDULE_URL).origin) return { error: "blocked" };
    const box = page.locator(SUBJECT).first();
    await box.fill(subject);
    if (!permitted()) return { error: "blocked" };
    const times = await page.evaluate(fillTimes, timesFor(start, end));
    return { ...times, subject: await box.inputValue().catch(() => "") };
  });
  trace(`meeting form: ${filled.error ?? "filled"}`);
  if (filled.error || filled.subject !== subject || filled.start !== formShows(start) || filled.end !== formShows(end)) {
    await io.snapshot?.("meeting-fill");
    io.step("填写会议信息", "failed");
    return { isError: true, text: `ESPA 没能在腾讯会议页面上准确填好时间（页面显示 ${filled.start ?? "?"} – ${filled.end ?? "?"}），为避免订错，会议没有预约。` +
      "请告诉用户可以稍后再试，或在腾讯会议里手动预约。" };
  }
  io.step("填写会议信息", "done");

  // 3. Book it and read the meeting number (from the result page, or from the meeting list).
  io.step("预定会议", "running");
  let result = await io.withPage(async (page) => {
    const final = await page.evaluate(readMeetingFields);
    if (!permitted() || new URL(page.url()).origin !== new URL(SCHEDULE_URL).origin ||
        final?.subject !== subject || final.start !== formShows(start) || final.end !== formShows(end)) return false;
    await page.locator(SUBMIT).first().click();
    let last = null;
    for (let i = 0; i < 24; i++) {
      await sleep(500);
      last = await page.evaluate(readResult).catch(() => last);
      if (last?.code || (last && !last.formOpen && i >= 3)) break;
    }
    return last;
  });
  if (result === false) return cancelled;
  trace(`meeting submit: code=${result?.code ? "yes" : "no"} link=${result?.link ? "yes" : "no"} form=${result?.formOpen}`);
  if (result?.formOpen && !result.code) {
    await io.snapshot?.("meeting-submit");
    io.step("预定会议", "failed");
    return { isError: true, text: `腾讯会议没有接受这次预约${result.notes ? `（页面提示：${result.notes}）` : ""}，会议没有预约。请把提示告诉用户。` };
  }
  // The site's own invitation (subject, time, join link, meeting number), from the meeting's detail page.
  const details = await readInvitation(io, subject, formatTime(start).slice(11)).catch(() => null);
  trace(`meeting invitation: ${details?.invitation ? "read" : "not found"}`);
  result = { ...(result ?? {}), code: details?.code ?? result?.code ?? null, link: details?.link ?? result?.link ?? null };
  io.step("预定会议", "done");
  const when = `${formatTime(start)} – ${start.toDateString() === end.toDateString() ? formatTime(end).slice(11) : formatTime(end)}`;
  const code = result?.code ? result.code.replace(/^(\d{3})(\d{3})(\d+)$/, "$1 $2 $3") : null;
  const invitation = details?.invitation ?? null;
  if (!code && !result.link) {
    return { status: "uncertain", uncertain: true, text: "腾讯会议预约结果待核实。没能读到会议号或入会链接，请在会议列表核实；本次不会自动重新预约或转发。" };
  }
  const summary = `腾讯会议已预约：主题「${subject}」，时间 ${when}` + (code ? `，会议号 ${code}` : "") +
    (result.link ? `，入会链接 ${result.link}` : "") + "。";
  return { status: "succeeded", invitation: invitation || summary, receiptMessage: summary, text: summary +
    (invitation ? `\n\n腾讯会议生成的邀请原文：\n${invitation}\n\n如果用户还要求把会议信息发给别人（微信或邮件），消息内容里写 ${INVITATION_PLACEHOLDER} ，ESPA 会换成上面的邀请原文；` +
      `用户要求附带的话（例如「这是今天的腾讯会议链接」）写在 ${INVITATION_PLACEHOLDER} 前面。`
      : "如果用户还要求把会议信息发给别人，消息里写上主题、时间" + (code ? "、会议号" : "") + (result?.link ? "和链接" : "") + "。") +
    "现在就用工具接着做后续步骤；全部做完后再用一两句话告诉用户结果。" };
}

export const INVITATION_PLACEHOLDER = "{{会议邀请}}";
// Puts the invitation into a message: in place of the placeholder; or, when the model wrote its own summary of the
// meeting without the join link, after that text. Messages unrelated to the meeting are left alone.
export function withInvitation(text, invitation) {
  const value = String(text ?? "");
  if (!invitation) return value.replaceAll(INVITATION_PLACEHOLDER, "").trim();
  if (value.includes(INVITATION_PLACEHOLDER)) return value.replaceAll(INVITATION_PLACEHOLDER, invitation).trim();
  const link = /https:\/\/meeting\.tencent\.com\/\S+/.exec(invitation)?.[0];
  if (link && !value.includes(link) && /腾讯会议|会议号|meeting/i.test(value)) return invitation;
  return value;
}

// Meeting list -> the booked row (subject and start time) -> its detail page -> 邀请 -> the invitation text.
async function readInvitation(io, subject, at) {
  return io.withPage(async (page) => {
    await page.goto(LIST_URL, { waitUntil: "domcontentloaded", timeout: 30000 }).catch(() => {});
    let detail = null;
    for (let i = 0; i < 60 && !detail; i++) {
      detail = await page.evaluate(([name, time]) => {
        const row = [...document.querySelectorAll("tr")].find((r) => r.querySelector(".meeting-subject-btn")?.innerText.trim() === name && r.innerText.includes(time));
        if (!row) return null;
        // The subject opens the detail page in a new tab: take its address instead.
        let opened = null;
        const original = window.open;
        window.open = (url) => { opened = String(url); return null; };
        try { row.querySelector(".meeting-subject-btn").click(); } finally { window.open = original; }
        return opened;
      }, [subject, at]).catch(() => null);
      if (!detail) await sleep(500);
    }
    if (!detail) return null;
    const target = new URL(detail, LIST_URL);
    if (target.origin !== new URL(LIST_URL).origin) return null;
    await page.goto(target.href, { waitUntil: "domcontentloaded", timeout: 30000 }).catch(() => {});
    const invite = page.locator("button", { hasText: /^邀请$/ }).first();
    for (let i = 0; i < 40 && !await invite.isVisible().catch(() => false); i++) await sleep(500);
    const fields = await page.evaluate(() => {
      const text = document.body.innerText;
      return { code: /会议号\s*((?:\d[\s-]?){8,11}\d)/.exec(text)?.[1]?.replace(/[\s-]/g, "") ?? null,
        link: /https:\/\/meeting\.tencent\.com\/(?:dm|p|l|s)\/[A-Za-z0-9_-]+/.exec(text)?.[0] ?? null };
    }).catch(() => ({}));
    let invitation = null;
    if (await invite.isVisible().catch(() => false)) {
      await invite.click().catch(() => {});
      const box = page.locator(".invite-text").first();
      for (let i = 0; i < 20 && !await box.isVisible().catch(() => false); i++) await sleep(300);
      invitation = (await box.innerText().catch(() => "")).trim() || null;
      await page.locator(".met-dialog__inner button", { hasText: /^取消$/ }).first().click().catch(() => {});
    }
    return { ...fields, invitation };
  });
}
