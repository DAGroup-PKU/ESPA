// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { test } from "node:test";
import assert from "node:assert/strict";
import { signInWindowArgs } from "./chromium-browser.mjs";

// Playwright's persistent context runs with a mock keychain; the Google sign-in window must use the same cookie key,
// or the automated context cannot read the sign-in cookies and Gmail stays signed out.
test("sign-in window uses Playwright's cookie keychain and the profile's cookie settings", () => {
  const args = signInWindowArgs("/tmp/profile", "https://accounts.google.com/");
  assert.ok(args.includes("--user-data-dir=/tmp/profile"));
  assert.ok(args.includes("--use-mock-keychain"));
  assert.ok(args.includes("--password-store=basic"));
  assert.ok(args.some((arg) => arg.startsWith("--disable-features=") && arg.includes("ThirdPartyStoragePartitioning")));
  assert.equal(args.at(-1), "https://accounts.google.com/");
});

test("Google sign-in pages (and the automated-browser refusal) are recognised; Gmail itself is not", async () => {
  const { isGoogleSignInURL, gmailSignInURL } = await import("./agent-browser.mjs");
  assert.ok(isGoogleSignInURL("https://accounts.google.com/v3/signin/rejected?continue=https%3A%2F%2Fmail.google.com"));
  assert.ok(isGoogleSignInURL("https://accounts.google.com/v3/signin/identifier?flowName=GlifWebSignIn"));
  assert.ok(isGoogleSignInURL("https://accounts.google.com/ServiceLogin?service=mail"));
  assert.ok(isGoogleSignInURL(gmailSignInURL("a@gmail.com")));
  assert.ok(!isGoogleSignInURL("https://mail.google.com/mail/u/0/#inbox"));
  assert.ok(!isGoogleSignInURL("https://myaccount.google.com/apppasswords"));
  assert.ok(!isGoogleSignInURL("https://accounts.google.com.evil.example/signin"));
  assert.ok(!isGoogleSignInURL("not a url"));
});

test("a sign-in opened from the panel continues to the Google page it was headed for", async () => {
  const { googleSignInFor, gmailSignInURL } = await import("./agent-browser.mjs");
  const rejected = "https://accounts.google.com/v3/signin/rejected?continue=https://myaccount.google.com/apppasswords&flowName=WebLiteSignIn";
  assert.equal(googleSignInFor(rejected), "https://accounts.google.com/ServiceLogin?continue=" + encodeURIComponent("https://myaccount.google.com/apppasswords"));
  assert.equal(googleSignInFor("https://accounts.google.com/v3/signin/rejected?continue=https://evil.example/"), gmailSignInURL());
  assert.equal(googleSignInFor("https://accounts.google.com/v3/signin/identifier"), gmailSignInURL());
});
