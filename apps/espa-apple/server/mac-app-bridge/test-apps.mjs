import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import vm from "node:vm";

const source = readFileSync(new URL("./apps.js", import.meta.url), "utf8");
function targeted(query, result) {
  const collection = () => { throw new Error("Full collection reads are forbidden in readback"); };
  collection.whose = (actual) => {
    assert.deepEqual(JSON.parse(JSON.stringify(actual)), query);
    return () => result;
  };
  collection.push = () => { throw new Error("Readback must never write"); };
  return collection;
}
function run(operation, app, args) {
  const sandbox = { Application: () => app, Date };
  vm.runInNewContext(source, sandbox);
  return JSON.parse(sandbox.run([JSON.stringify({ app: "fixture", operation, arguments: args })]));
}
test("mail reads only the selected inbox and returns a bounded newest-first preview", () => {
  const dates = Array.from({ length: 10 }, (_, index) => new Date(Date.UTC(2026, 10, index + 1)));
  const messages = dates.map((date, index) => ({
    dateReceived: () => date, sender: () => "sender@example.test", subject: () => "Message " + index,
    content: () => "x".repeat(1000),
  }));
  messages.dateReceived = () => dates;
  const app = { accounts: () => [
    { enabled: () => true, emailAddresses: () => ["other@example.test"], mailboxes: () => { throw new Error("Wrong inbox"); } },
    { enabled: () => true, emailAddresses: () => ["chosen@example.test"], mailboxes: () => [{ name: () => "INBOX", messages }] },
  ] };
  const result = run("mail_recent", app, { address: "chosen@example.test" });
  assert.equal(result.status, "found");
  assert.equal(result.messages.length, 8);
  assert.equal(result.messages[0].subject, "Message 9");
  assert.equal(result.messages[0].excerpt.length, 800);
  assert.throws(() => run("mail_recent", app, { address: "absent@example.test" }), /configured Mail account/);
});
const calendarArgs = { calendar_id: "calendar-one", event_id: "event-one" };
function calendarFixture(events) {
  return { calendars: targeted({ calendarIdentifier: "calendar-one" }, [{
    calendarIdentifier: () => "calendar-one",
    events: targeted({ uid: "event-one" }, events),
  }]) };
}
test("calendar readback queries only the requested UID and returns actual event/alert values", () => {
  const event = {
    uid: () => "event-one", summary: () => "Changed in Calendar",
    startDate: () => new Date("2026-11-18T06:00:00Z"), endDate: () => new Date("2026-11-18T06:30:00Z"),
    displayAlarms: () => [{ triggerInterval: () => -5 }],
  };
  assert.deepEqual(run("calendar_get", calendarFixture([event]), calendarArgs), {
    status: "found", calendar_id: "calendar-one", id: "event-one", title: "Changed in Calendar",
    start: "2026-11-18T06:00:00.000Z", end: "2026-11-18T06:30:00.000Z", reminder_minutes: [5],
  });
});
test("deleted event returns not_found instead of a cached successful create", () => {
  assert.equal(run("calendar_get", calendarFixture([]), calendarArgs).status, "not_found");
});
test("an unavailable alarm interval is not falsely reported as an at-start reminder", () => {
  const event = {
    uid: () => "event-one", summary: () => "Actual title",
    startDate: () => new Date("2026-11-18T06:00:00Z"), endDate: () => new Date("2026-11-18T06:30:00Z"),
    displayAlarms: () => [{ triggerInterval: () => null }],
  };
  assert.deepEqual(run("calendar_get", calendarFixture([event]), calendarArgs).reminder_minutes, [null]);
});
test("missing calendar is reported without reading other calendars", () => {
  assert.equal(run("calendar_get", { calendars: targeted({ calendarIdentifier: "calendar-one" }, []) }, calendarArgs).status, "not_found");
});
test("ambiguous event identity is refused", () => {
  assert.throws(() => run("calendar_get", calendarFixture([{}, {}]), calendarArgs), /ambiguous/);
});
const reminderArgs = { list_id: "list-one", reminder_id: "reminder-one" };
function reminderFixture(reminders) {
  return { lists: targeted({ id: "list-one" }, [{
    id: () => "list-one", reminders: targeted({ id: "reminder-one" }, reminders),
  }]) };
}
test("reminder readback verifies exact ID, due date, alert date, and actual completion state", () => {
  const reminder = {
    id: () => "reminder-one", name: () => "Actual title", completed: () => true,
    dueDate: () => new Date("2026-11-18T06:00:00Z"), remindMeDate: () => new Date("2026-11-18T05:55:00Z"),
  };
  assert.deepEqual(run("reminder_get", reminderFixture([reminder]), reminderArgs), {
    status: "found", list_id: "list-one", id: "reminder-one", title: "Actual title", completed: true,
    due: "2026-11-18T06:00:00.000Z", remind_at: "2026-11-18T05:55:00.000Z",
  });
});
test("cleared dates stay null rather than fabricating the original requested dates", () => {
  const reminder = { id: () => "reminder-one", name: () => "Actual", completed: () => false, dueDate: () => null, remindMeDate: () => null };
  const result = run("reminder_get", reminderFixture([reminder]), reminderArgs);
  assert.equal(result.due, null);
  assert.equal(result.remind_at, null);
});
test("missing reminder does not fall back to reading the whole list", () => {
  assert.equal(run("reminder_get", reminderFixture([]), reminderArgs).status, "not_found");
});
