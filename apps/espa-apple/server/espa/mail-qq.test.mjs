// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { test } from "node:test";
import assert from "node:assert/strict";
import { providerFor } from "./mail.mjs";

// New QQ Mail shows /home/index?sid=… for a moment even with an expired session: the URL alone is not "logged in".
test("QQ Mail: logged in is decided by the page (写信 button), not the new web app's URL", () => {
  const qq = providerFor("someone@qq.com");
  assert.equal(qq.id, "qq");
  assert.equal(qq.loggedIn("https://wx.mail.qq.com/home/index?sid=abc#/list/1"), false);
  assert.equal(qq.loggedIn("https://mail.qq.com/cgi-bin/frame_html?sid=abc"), true);
  assert.ok(qq.inbox.includes("div.frame-sidebar-compose-btn"));
  // The generic composer typed the subject into QQ's recipient chips: QQ hands over instead.
  assert.equal(qq.noGenericFallback, true);
  assert.equal(providerFor("a@foxmail.com").id, "qq");
});
