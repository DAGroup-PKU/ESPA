// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { once } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import http from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { COOKIE, createGateway } from "../mobile-gateway/gateway.mjs";
import { openStore } from "../mobile-gateway/store.mjs";
import { botProfileStore, createHost } from "./host.mjs";
import { createResourceReader, gpuMetric } from "./resources.mjs";
import { automationPermissionStore, nativeAppTool, createWorkbench, linkedWorkbenchBotId, validateWorkbenchRequest } from "./workbench.mjs";

const botId = "fixture-bot";
const workspaceId = "fixture-space";
const fixedTime = 1_800_000_000_000;
const preapproved = { read: () => ({ macApps: true, workspace: true }) };

test("automation permission is opt-in and isolated by device, workspace and operation", async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "dapa-automation-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const calls = [];
  const options = {
    openApp: async (name) => { calls.push(name); return { status: "opened" }; },
    fetchImpl: async () => { throw new Error("Unexpected backend call"); },
  };
  let bridge = createWorkbench({ ...options, automation: automationPermissionStore(directory) });
  const phone = "00000000-0000-4000-8000-000000000001";
  const run = (operation, input = {}, device = "local-mac", space = workspaceId) =>
    bridge(validateWorkbenchRequest({ workspaceId: space, botId, operation, input }), device);
  const empty = { macApps: false, workspace: false };
  assert.deepEqual(await run("automation.status"), empty);
  assert.throws(() => run("automation.set", { scope: "all", allowed: true }), /invalid_workbench_request/);
  await assert.rejects(() => run("account.openApp", { name: "Calendar" }), /automation_permission_required/);
  await assert.rejects(() => run("task.start", { modelId: "lumi", clientNonce: "one", text: "Read a page" }), /automation_permission_required/);
  await assert.rejects(() => run("task.answer", { runId: "run", messageId: "approval", decision: "allow" }), /automation_permission_required/);
  assert.deepEqual(await run("automation.set", { scope: "macApps", allowed: true }), { ...empty, macApps: true });
  assert.deepEqual(await run("automation.status", {}, phone), empty);
  assert.deepEqual(await run("automation.set", { scope: "workspace", allowed: true }, phone), { ...empty, workspace: true });
  assert.deepEqual(await run("automation.status", {}, "local-mac", "other-space"), empty);
  await assert.rejects(() => run("account.openApp", { name: "Calendar" }, phone), /automation_permission_required/);
  assert.deepEqual(await run("account.openApp", { name: "Calendar" }), { status: "opened" });
  await assert.rejects(() => run("task.start", { modelId: "lumi", clientNonce: "one", text: "Read a page" }), /automation_permission_required/);
  bridge = createWorkbench({ ...options, automation: automationPermissionStore(directory) });
  assert.deepEqual(await run("automation.status"), { ...empty, macApps: true });
  assert.deepEqual(await run("automation.set", { scope: "macApps", allowed: false }), empty);
  await assert.rejects(() => run("account.openApp", { name: "Calendar" }), /automation_permission_required/);
  assert.deepEqual(calls, ["Calendar"]);
});

test("opening a Mac app accepts an installed name without paths or launch arguments", async () => {
  const names = [];
  const run = createWorkbench({ automation: preapproved, openApp: async (name) => {
    names.push(name);
    return { status: "opened", appName: name };
  } });
  const open = (name) => run(validateWorkbenchRequest({
    workspaceId, botId, operation: "account.openApp", input: { name },
  }), "local-mac");
  assert.deepEqual(await open(" Calendar.app "), { status: "opened", appName: "Calendar.app" });
  await assert.rejects(() => open("/Applications/Calendar.app"), /account_invalid_fields/);
  await assert.rejects(() => open("Calendar＼extra"), /account_invalid_fields/);
  await assert.rejects(() => open("https://example.test/"), /account_invalid_fields/);
  assert.deepEqual(names, ["Calendar.app"]);
});

test("native account actions use the fixed signed-in bridge and reuse the same write receipt key", async () => {
  const calls = [];
  const run = createWorkbench({ automation: preapproved, getAccountToken: () => "fixture-only-auth", fetchImpl: async (url, options) => {
    assert.equal(url, "http://127.0.0.1:8766/mcp");
    assert.equal(options.headers.Authorization, "Bearer fixture-only-auth");
    const { params } = JSON.parse(options.body);
    calls.push(params);
    return Response.json({ jsonrpc: "2.0", id: 1, result: { content: [{ type: "text", text: '{"status":"submitted"}' }] } });
  } });
  const send = (input) => validateWorkbenchRequest({ workspaceId, botId, operation: "account.mailSend", input });
  const input = { sender: "source@example.test", recipient: "target@example.test", subject: "Fixture", body: "Hello" };
  assert.throws(() => send({ ...input, password: "fixture-secret" }), /invalid_workbench_request/);
  assert.throws(() => send({ ...input, recipient: "target@example.test\nattacker@example.test" }), /account_invalid_fields/);
  for (let attempt = 0; attempt < 2; attempt++) {
    assert.deepEqual(await run(send(input), "local-mac", undefined), { status: "submitted" });
  }
  assert.equal(calls[0].name, "mac_mail_send");
  assert.deepEqual(calls[0], calls[1]);
  assert.deepEqual(calls[0].arguments.to, ["target@example.test"]);
  assert.match(calls[0].arguments.request_id, /^native_[a-f0-9]{64}$/);
});

test("a confirmed post-authorization retry gets a fresh meeting receipt but transport retries reuse it", async () => {
  const ids = [];
  const run = createWorkbench({ automation: preapproved, getAccountToken: () => "fixture", fetchImpl: async (_, request) => {
    const { arguments: args } = JSON.parse(request.body).params;
    assert.deepEqual(Object.keys(args).sort(), ["end", "request_id", "start", "subject"]);
    ids.push(args.request_id);
    const status = ids.length === 1 ? "authorization_required" : "verified";
    return Response.json({ jsonrpc: "2.0", id: 1, result: { content: [{ type: "text", text: JSON.stringify({ status }) }] } });
  } });
  const input = { subject: "Review", start: "2030-01-01T14:00:00+08:00", end: "2030-01-01T15:00:00+08:00" };
  const submit = fields => run(validateWorkbenchRequest({ workspaceId, botId, operation: "account.meetingSchedule", input: fields }), "phone");
  assert.equal((await submit(input)).status, "authorization_required");
  const retry = { ...input, nonce: "00000000-0000-4000-8000-000000000001" };
  assert.equal((await submit(retry)).status, "verified");
  await submit(retry);
  assert.notEqual(ids[0], ids[1]);
  assert.equal(ids[1], ids[2]);
});

test("confirmed scheduled mail survives restart, respects cancellation, and submits once when due", async t => {
  const mailDirectory = mkdtempSync(join(tmpdir(), "dapa-mail-"));
  t.after(() => rmSync(mailDirectory, { recursive: true, force: true }));
  let now = fixedTime;
  const sent = [];
  const options = { mailDirectory, automation: preapproved, now: () => now, getAccountToken: () => "fixture",
    fetchImpl: async (_, request) => {
      sent.push(JSON.parse(request.body).params);
      return Response.json({ jsonrpc: "2.0", id: 1, result: { content: [{ type: "text", text: '{"status":"submitted"}' }] } });
    } };
  let bridge = createWorkbench(options);
  const run = (operation, input = {}, device = "phone") => bridge(validateWorkbenchRequest({ workspaceId, botId, operation, input }), device);
  const job = { sender: "from@example.test", recipient: "to@example.test", subject: "Subject", body: "Body",
    sendAt: new Date(now + 60000).toISOString().replace(".000Z", "Z"), nonce: "00000000-0000-4000-8000-000000000001" };
  const cancelled = { ...job, nonce: job.nonce.replace(/1$/, "2") };
  await run("account.mailSchedule", job);
  await run("account.mailSchedule", job);
  await run("account.mailSchedule", cancelled);
  await run("account.mailCancel", { nonce: cancelled.nonce });
  await run("account.mailSchedule", job, "revoked");
  bridge.blockDeviceMail("revoked");
  assert.deepEqual(await run("account.mailScheduled", {}, "another-phone"), []);
  await bridge.sendDueMail(workspaceId, () => true);
  assert.equal(sent.length, 0);
  bridge = createWorkbench(options);
  now += 60000;
  await Promise.all([bridge.sendDueMail(workspaceId, () => true), bridge.sendDueMail(workspaceId, () => true)]);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].name, "mac_mail_send");
  assert.deepEqual(sent[0].arguments.to, [job.recipient]);
  assert.deepEqual((await run("account.mailScheduled")).map(row => row.status), ["cancelled", "submitted"]);
  assert.equal((await run("account.mailScheduled", {}, "revoked"))[0].status, "blocked");
});

function fixture({ nativeControlVersion = 1, kind = "docker", ready = [], waiting = false,
  nativeRoutinesVersion = 1, routineConfig = {}, nativeHeartbeat = true, nativeControlClaimVersion = 1, controlIdleMs,
  confirmedTransfer = false, loseTaskReply = false, oldTasks = false, nativeScreen = true, screenOrigin,
  backendScreenOrigin, computerState = "running", browserPreview, oldModelAttachment = false } = {}) {
  const calls = [];
  let holder = "none";
  let next = 0;
  let leaseId;
  let leaseHash;
  function verifyClaim(args) {
    assert.equal(args.expectedLeaseId, leaseId);
    assert.match(args.nativeControlClaim, /^[a-f0-9]{64}$/);
    assert.equal(createHash("sha256").update(args.nativeControlClaim).digest("hex"), leaseHash);
  }
  const receipts = new Map();
  const attached = new Set();
  const bridge = createWorkbench({ automation: preapproved, now: () => fixedTime, controlIdleMs, screenOrigin, fetchImpl: async (urlValue, req) => {
    const url = new URL(urlValue);
    assert.equal(url.origin, "http://127.0.0.1:5173");
    assert.equal(req.redirect, "error");
    const operation = url.pathname;
    const args = JSON.parse(req.body).json;
    calls.push({ operation, args });
    if (operation === "/api/auth/dapa-bootstrap") {
      assert.equal(req.headers.Cookie, undefined);
      return Response.json({ defaultSpaceId: workspaceId }, { headers: { "Set-Cookie": "fixture=session; Path=/" } });
    }
    assert.equal(req.headers.Cookie, "fixture=session");
    assert.equal(req.headers["x-rakazo-space-id"], workspaceId);
    assert.equal(req.headers.Origin, "http://127.0.0.1:5173");
    const result = (json) => Response.json({ json });
    switch (operation) {
      case "/rpc/me": return result({ spaceId: workspaceId, userId: "owner" });
      case "/rpc/bots/get": return result({ id: args.botId, spaceId: args.botId === "foreign-candidate" ? "foreign" : workspaceId, computerMode: "team" });
      case "/rpc/bots/list": return result([
        { id: botId, spaceId: workspaceId, name: "Imported" },
        { id: "candidate", spaceId: workspaceId, name: "Existing candidate" },
        { id: "foreign-candidate", spaceId: "foreign", name: "Foreign" },
        { id: "archived-candidate", spaceId: workspaceId, name: "Archived", archivedAt: "2025-12-10" },
      ]);
      case "/rpc/bots/createNativeLink": return result({ id: linkedWorkbenchBotId(workspaceId, args.nativeBotId), spaceId: workspaceId });
      case "/rpc/computer/status": return result({ kind, state: computerState, nativeControlVersion, botId: args.botId, controlHolder: holder,
        nativeControlClaimVersion,
        ...(nativeHeartbeat ? { nativeControlHeartbeat: true } : {}),
        ...(nativeScreen ? { nativeScreenSurfaces: true } : {}) });
      case "/rpc/computer/browserPreview": {
        assert.deepEqual(args, { botId });
        return browserPreview === undefined ? new Response(null, { status: 404 }) : result(browserPreview);
      }
      case "/rpc/computer/takeover": {
        assert.equal(args.requireFresh, true);
        assert.equal(holder, "none");
        assert.equal(args.nativeLease, true);
        assert.match(args.nativeControlClaimHash, /^[a-f0-9]{64}$/);
        assert.equal(args.nativeControlClaim, undefined);
        holder = "user";
        leaseHash = args.nativeControlClaimHash;
        leaseId = `native-v1-00000000-0000-4000-8000-${String(++next).padStart(12, "0")}-${leaseHash}`;
        return result({ leaseId, expiresAt: new Date(fixedTime + 60_000).toISOString() });
      }
      case "/rpc/computer/release": {
        verifyClaim(args);
        holder = "none";
        return result({ ok: true });
      }
      case "/rpc/computer/heartbeat": {
        verifyClaim(args);
        assert.equal(Boolean(args.nativeLease), nativeHeartbeat);
        return result({ ok: true, ...(nativeHeartbeat ? { expiresAt: new Date(fixedTime + 90_000).toISOString() } : {}) });
      }
      case "/rpc/computer/uploadFile": {
        verifyClaim(args);
        return result({ ok: true });
      }
      case "/rpc/computer/screenUrl": {
        assert.equal(args.expectedLeaseId, args.viewOnly ? undefined : leaseId);
        if (args.viewOnly) assert.equal(args.nativeControlClaim, undefined);
        else verifyClaim(args);
        return result({ url: `${backendScreenOrigin ?? "http://127.0.0.1:5173"}/novnc/session/${args.viewOnly ? "view" : "control"}/123.cap/embed.html` });
      }
      case "/rpc/computer/terminalUrl": {
        verifyClaim(args);
        assert.equal(args.nativeClient, true);
        return result({ url: `${backendScreenOrigin ?? "http://localhost:5173"}/novnc/session/control/123.cap/terminal.html` });
      }
      case "/rpc/computer/files": {
        assert.equal(args.path, "");
        assert.equal(args.botHomeOnly, true);
        return result([{ path: "README.md", kind: "file", size: 12 }]);
      }
      case "/rpc/memory/list": return result([{ id: "local-memory", botId }, { id: "other-memory", botId: "other-bot" }]);
      case "/rpc/memory/update": return result({ id: args.documentId, revision: args.expectedRevision + 1 });
      case "/rpc/routines/list": return result([{ id: "local-routine", botId, active: true, crons: ["0 9 * * 1-5"], ...routineConfig }]);
      case "/rpc/routines/nativeLumiStatus": return nativeRoutinesVersion ? result({ version: nativeRoutinesVersion }) : new Response(null, { status: 404 });
      case "/rpc/routines/create": return result({ id: "new-routine", botId, active: args.active, nativeLumiBound: Boolean(args.nativeLumi) });
      case "/rpc/routines/update": return result(args);
      case "/rpc/routines/testRun": return result({ runId: "test-run" });
      case "/rpc/scratchpad/list": return result([{ id: "local-item", botId }]);
      case "/rpc/scratchpad/remove": return result({ ok: true });
      case "/rpc/models/credentials": return result([
        { id: "paired-lumi", provider: "fixture-compatible", authKind: "openai_compatible", computeLocation: "local",
          baseUrl: "http://host.docker.internal:8767/lumi/v1", enabledModelIds: ["prepared"] },
        { id: "cloud", provider: "fixture-compatible", authKind: "openai_compatible", computeLocation: "local",
          baseUrl: "https://outside.invalid/v1", enabledModelIds: ["unprepared"] },
        ...Array.from(attached, (modelId) => ({
          id: "attached-lumi", provider: "fixture-compatible", authKind: "openai_compatible", computeLocation: "local",
          baseUrl: "http://host.docker.internal:8767/lumi/v1", enabledModelIds: [modelId],
        })),
      ]);
      case "/rpc/models/local/attachPrepared":
        if (oldModelAttachment) return new Response(null, { status: 404 });
        attached.add(args.modelId);
        return result({ modelId: args.modelId });
      case "/rpc/threads/nativeTaskReceipt":
        return oldTasks ? new Response(null, { status: 404 }) : result(receipts.get(args.botId + args.clientNonce) ?? null);
      case "/rpc/threads/send": {
        const receipt = { runId: "one-run", taskId: "one-task" };
        receipts.set(args.botId + args.clientNonce, receipt);
        if (loseTaskReply) throw new TypeError("response lost");
        return result(receipt);
      }
      case "/rpc/observability/read": return result({
        runs: [{ id: "one-run", botId, status: waiting ? "waiting_input" : "completed", model: "prepared", executionEnvironment: "docker" }],
        steps: [{ id: "step", type: "tool.result", at: new Date(fixedTime).toISOString(), detail: "internal" }],
      });
      case "/rpc/observability/requests": return result({ rows: [
        { runId: "one-run", botId, status: "completed", location: "local", uploadBytes: 400, downloadBytes: null,
          endpoint: confirmedTransfer ? "http://host.docker.internal:8767/lumi/v1/chat/completions" : "internal",
          coverage: "transport", httpStatus: 200, ...(confirmedTransfer ? { downloadBytes: 25 } : {}),
          requestBody: "hidden" },
      ] });
      case "/rpc/threads/nativeTaskMessages": return result([
        { runId: "one-run", role: "bot", blocks: [{ kind: "text", text: "current result" }] },
        { runId: "different-run", role: "bot", blocks: [{ kind: "text", text: "previous result" }] },
        ...["normal", "secret", "payment"].map((kind) => ({
          id: kind, runId: "one-run", role: "bot", blocks: [{ kind: "ask", text: kind,
            status: "pending", approvalEffectId: "fixture-effect", actions: [{ id: "allow" }, { id: "deny" }, { id: "always" }],
            ...(kind === "secret" ? { input: "secret" } : {}), ...(kind === "payment" ? { receipt: {} } : {}),
          }],
        })),
        ...[
          { id: "order", detail: "Obsolete itinerary: $1", receipt: {
            button: "Pay now", items: [{ name: "Fixture flight", amount: "$18" }],
            amount: "$18", amountSource: "button", total: "$36", more: { count: 1, atLeast: false },
          } },
          { id: "payment-always", always: true, receipt: { button: "Pay now",
            items: [{ name: "Fixture flight", amount: "$18" }], amount: "$18", amountSource: "page" } },
          { id: "unchecked-payment", title: "Complete a payment on this page?" },
          { id: "unchecked-card-payment", title: "Pay with fixture card?",
            detail: "The page could not be checked, so this may complete a payment." },
          { id: "payment-no-amount", receipt: { button: "Pay now", items: [{ name: "Fixture flight", amount: "$18" }],
            amountSource: "page" } },
          { id: "payment-no-items", receipt: { button: "Pay now", items: [], amount: "$18", amountSource: "page" } },
          { id: "payment-no-button", receipt: { items: [{ name: "Fixture flight", amount: "$18" }],
            amount: "$18", amountSource: "page" } },
          { id: "payment-private", receipt: { button: "Pay now", items: [{ name: "Fixture flight", amount: "$18" }],
            amount: "$18", amountSource: "page", hidden: "forged" } },
          { id: "payment-other-run", run: "foreign-run", receipt: { button: "Pay now",
            items: [{ name: "Fixture flight", amount: "$18" }], amount: "$18", amountSource: "page" } },
        ].map(({ id, always, receipt, run, title, detail }) => ({
          id, runId: run ?? "one-run", role: "bot", blocks: [{ kind: "ask", text: title ?? "Pay at fixture?",
            detail: detail ?? "Fixture train: $18\nAmount on the button: $18", status: "pending",
            approvalEffectId: "fixture-purchase", receipt,
            actions: ["allow", "deny", ...(always ? ["always"] : [])].map((id) => ({ id })),
          }],
        })),
      ]);
      case "/rpc/threads/answer": return result({ ok: true });
      case "/rpc/artifacts/create": return result({ id: "uploaded-file", botId: args.botId });
      case "/rpc/artifacts/list": return result([
        { id: "output-file", botId, name: "answer.txt", mimeType: "text/plain", size: 3, runId: "one-run" },
        { id: "old-output", botId, name: "previous.txt", mimeType: "text/plain", size: 3, runId: "different-run" },
      ]);
      case "/rpc/artifacts/get": return result({ id: args.artifactId, name: "answer.txt", mimeType: "text/plain", contentBase64: "b2t5" });
      default: assert.fail(`Unexpected backend operation ${operation}`);
    }
  } });
  return {
    calls,
    bridge,
    send: (operation, input = {}, device = "local-mac", id = botId) =>
      bridge(validateWorkbenchRequest({ operation, input, workspaceId, botId: id }), device, undefined, ready),
  };
}

test("linking sends only the native identity and display name and maps later operations", async (t) => {
  const token = "bc".repeat(32);
  const directory = mkdtempSync(join(tmpdir(), "dapa-bot-link-"));
  const nativeId = "native-13c2ad5b-59a1-4761-ad01-54793daf67a0";
  const mappedId = linkedWorkbenchBotId(workspaceId, nativeId);
  assert.match(mappedId, /^c[a-z0-9]{24}$/);
  assert.notEqual(mappedId, linkedWorkbenchBotId("other-space", nativeId));
  const profiles = botProfileStore(directory);
  profiles.write({ workspaceId, created: [{ id: nativeId, name: "Local Fixture", instructions: "private local fixture" }], overrides: {} });
  let workspace = { workspaceId, bots: [{ id: botId, name: "Imported" }], imported: true };
  const otherNativeId = "native-1021fe85-e6d1-4a7a-a4da-88174aee1cac";
  const local = profiles.read(workspaceId);
  local.created.push({ id: otherNativeId, name: "New native Bot" });
  profiles.write(local);
  const { bridge, calls } = fixture();
  const host = createHost({ token, providers: [], profiles, roster: () => workspace, workbench: bridge });
  host.listen(0, "127.0.0.1");
  await once(host, "listening");
  t.after(async () => {
    host.closeAllConnections();
    await new Promise((resolve) => host.close(resolve));
    rmSync(directory, { recursive: true, force: true });
  });
  const endpoint = `http://127.0.0.1:${host.address().port}/__dapa/native/v1/`;
  const request = (path, body, extra = {}) => fetch(`${endpoint}${path}`, {
    method: body ? "POST" : "GET", headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json", ...extra },
    body: body ? JSON.stringify(body) : undefined,
  });
  const link = { workspaceId, botId: nativeId, operation: "link.create", input: {} };
  assert.equal((await (await request("catalog")).json()).nativeWorkbenchLink, true);
  assert.equal((await request("workbench", link, { "x-dapa-native-workbench-device": "3f9dd0c3-951c-4ca1-9135-ea4f35125112" })).status, 403);
  assert.equal((await request("workbench", { ...link, botId })).status, 404);
  assert.equal((await request("workbench", { ...link, input: { name: "Override" } })).status, 400);
  assert.equal(calls.length, 0);
  for (let attempt = 0; attempt < 2; attempt++) {
    assert.deepEqual(await (await request("workbench", link)).json(), { result: { ok: true } });
  }
  const creations = calls.filter(({ operation }) => operation === "/rpc/bots/createNativeLink");
  assert.deepEqual(creations.map(({ args }) => args), [
    { nativeBotId: nativeId, name: "Local Fixture" }, { nativeBotId: nativeId, name: "Local Fixture" },
  ]);
  assert.equal(profiles.read(workspaceId).created[0].workbenchBotId, mappedId);
  assert.equal(profiles.read(workspaceId).created[0].instructions, "private local fixture");
  const candidates = { ...link, botId: otherNativeId, operation: "link.candidates" };
  const bind = { ...candidates, operation: "link.bind", input: { existingBotId: "candidate" } };
  const pairedEditor = { "x-dapa-native-workbench-device": "3f9dd0c3-951c-4ca1-9135-ea4f35125112",
    "x-dapa-native-bot-editor": "1" };
  assert.deepEqual(await (await request("workbench", candidates, pairedEditor)).json(),
    { result: [{ id: "candidate", name: "Existing candidate" }] });
  assert.equal((await request("workbench", { ...bind, input: { existingBotId: botId } }, pairedEditor)).status, 409);
  assert.equal((await request("workbench", { ...bind, input: { existingBotId: "foreign-candidate" } }, pairedEditor)).status, 404);
  assert.deepEqual(await (await request("workbench", bind, pairedEditor)).json(), { result: { ok: true } });
  assert.deepEqual(await (await request("workbench", bind, pairedEditor)).json(), { result: { ok: true } });
  assert.equal(profiles.read(workspaceId).created[1].workbenchBotId, "candidate");
  assert.equal((await request("workbench", { ...link, botId: otherNativeId })).status, 409);
  assert.equal((await request("workbench", { ...link, operation: "computer.status" })).status, 200);
  assert.deepEqual(calls.at(-1).args, { botId: mappedId });
  workspace = { ...workspace, bots: [...workspace.bots, { id: mappedId, name: "From next import" }] };
  const catalog = await (await request("catalog")).json();
  assert.deepEqual(catalog.bots.map(({ id }) => id), [botId, nativeId, otherNativeId]);
  assert.equal(catalog.bots[1].workbenchLinked, true);
  assert.equal(catalog.bots[1].workbenchBotId, undefined);
});

test("explicit LUMI workbench tasks bind a ready local credential and scope progress to the Bot", async () => {
  const { send, calls } = fixture({ ready: [
    { id: "lumi-managed:prepared", rawId: "prepared", source: "lumi-managed" },
    { id: "lumi:unprepared", rawId: "unprepared", source: "lumi" },
  ] });
  assert.deepEqual(await send("task.models"), [{ id: "lumi-managed:prepared", name: "prepared" }]);
  await assert.rejects(send("task.start", { modelId: "lumi:unprepared", clientNonce: "unique", text: "fixture" }),
    /lumi_workbench_model_unavailable/);
  assert.deepEqual(await send("task.start", { modelId: "lumi-managed:prepared", clientNonce: "unique", text: "fixture" }),
    { runId: "one-run", taskId: "one-task" });
  assert.deepEqual(calls.find(({ operation }) => operation === "/rpc/threads/send").args, {
    botId, text: "fixture", clientNonce: "dapa-native-lumi:unique",
    modelOverride: { provider: "fixture-compatible", credentialId: "paired-lumi", modelId: "prepared" },
  });
  const status = await send("task.status", { runId: "one-run" });
  assert.equal(status.output, "current result");
  assert.deepEqual(status.transfer, { state: "completed", location: "local", sentBytes: 400, receivedBytes: null });
  assert.equal(status.steps[0].detail, undefined);
  await assert.rejects(send("task.status", { runId: "one-run" }, "local-mac", "other-bot"), /workbench_not_found/);
});

test("Mac can attach a prepared workspace model once and submit a task through that credential", async () => {
  const modelId = "lumi-managed:dapa/new-ftw";
  const option = { id: modelId, name: "dapa/new-ftw" };
  const ready = [
    { id: modelId, rawId: option.name, source: "lumi-managed" },
    { id: "lumi:dapa/other", rawId: "dapa/other", source: "lumi" },
  ];
  const { send, calls } = fixture({ ready });
  assert.deepEqual(await send("task.models"), []);
  assert.deepEqual(await send("task.modelOptions"), { connected: [], attachable: [option] });
  const paired = "3f9dd0c3-951c-4ca1-9135-ea4f35125112";
  await assert.rejects(send("task.modelOptions", {}, paired), /lumi_workbench_attach_requires_mac/);
  await assert.rejects(send("task.attachModel", { modelId }, paired), /lumi_workbench_attach_requires_mac/);
  await assert.rejects(send("task.attachModel", { modelId: "lumi-managed:dapa/unavailable" }),
    /lumi_workbench_model_unavailable/);
  assert.deepEqual(await send("task.attachModel", { modelId }), option);
  assert.deepEqual(await send("task.attachModel", { modelId }), option);
  assert.deepEqual(await send("task.modelOptions"), { connected: [option], attachable: [] });
  assert.deepEqual(await send("task.models"), [option]);
  await send("task.start", { modelId, clientNonce: "attached", text: "fixture" });
  assert.deepEqual(calls.filter(({ operation }) => operation === "/rpc/models/local/attachPrepared"),
    [{ operation: "/rpc/models/local/attachPrepared", args: { modelId: option.name } }]);
  assert.deepEqual(calls.find(({ operation }) => operation === "/rpc/threads/send").args.modelOverride,
    { provider: "fixture-compatible", credentialId: "attached-lumi", modelId: option.name });

  const old = fixture({ ready, oldModelAttachment: true });
  await assert.rejects(old.send("task.attachModel", { modelId }), /workbench_upgrade_required/);
  assert.ok(!old.calls.some(({ operation }) => operation === "/rpc/models/local/connectPrepared"));
});

test("a committed task can be recovered without resending its payload or calling a model", async () => {
  const ready = [{ id: "lumi-managed:prepared", rawId: "prepared", source: "lumi-managed" }];
  const { send, calls } = fixture({ ready, loseTaskReply: true, confirmedTransfer: true });
  const clientNonce = "recover";
  assert.equal(await send("task.receipt", { clientNonce }), null);
  const submission = { modelId: "lumi-managed:prepared", clientNonce, text: "fixture" };
  await assert.rejects(send("task.start", submission), /workbench_unavailable/);
  const receipt = { runId: "one-run", taskId: "one-task" };
  assert.deepEqual(await send("task.receipt", { clientNonce }), receipt);
  assert.equal(await send("task.receipt", { clientNonce }, "local-mac", "other-bot"), null);
  assert.deepEqual(await send("task.start", submission), receipt);
  assert.equal(calls.filter(({ operation }) => operation === "/rpc/threads/send").length, 1);
  const status = await send("task.status", { runId: receipt.runId });
  assert.equal(status.executionEnvironment, "docker");
  assert.deepEqual(status.transfer, { state: "completed", location: "local", sentBytes: 400, receivedBytes: 25,
    confirmedDevice: "mac", confirmedEngine: "lumi" });
  const old = fixture({ ready, oldTasks: true });
  await assert.rejects(old.send("task.receipt", { clientNonce }), /workbench_upgrade_required/);
  await assert.rejects(old.send("task.start", submission), /workbench_upgrade_required/);
  assert.equal(old.calls.some(({ operation }) => operation === "/rpc/threads/send"), false);
});

test("device removal and idle timeout release only the corresponding Docker lease", async () => {
  const { send, bridge, calls } = fixture({ nativeHeartbeat: true, controlIdleMs: 20 });
  const first = await send("computer.takeover", {}, "paired-phone");
  const refreshed = await send("computer.heartbeat", { leaseId: first.leaseId }, "paired-phone");
  assert.equal(refreshed.expiresAt, new Date(fixedTime + 90_000).toISOString());
  await bridge.revokeDevice("another-phone");
  await bridge.revokeDevice("paired-phone", "unrelated-lease");
  assert.equal((await send("computer.status", {}, "paired-phone")).hasNativeControl, true);
  await bridge.revokeDevice("paired-phone", first.leaseId);
  assert.equal((await send("computer.status")).controlHolder, "none");
  const next = await send("computer.takeover");
  await new Promise((resolve) => setTimeout(resolve, 60));
  assert.equal((await send("computer.status")).controlHolder, "none");
  assert.deepEqual(calls.filter(({ operation }) => operation === "/rpc/computer/release").map(({ args }) => args.expectedLeaseId),
    [first.leaseId, next.leaseId]);
});

test("native approvals are scoped and permit only a displayed single-use decision", async () => {
  const { send, calls } = fixture({ waiting: true });
  const status = await send("task.status", { runId: "one-run" });
  assert.deepEqual(status.approvals, [
    { id: "normal", title: "normal", detail: null },
    { id: "order", title: "Pay at fixture?", kind: "purchase", detail: [
      'Button: "Pay now"', "Fixture flight: $18", "and 1 more", "Amount on the button: $18",
      "Total on the page: $36", "Review these checkout details before authorizing payment.",
    ].join("\n") },
  ]);
  for (const messageId of ["secret", "payment", "payment-always", "unchecked-payment", "unchecked-card-payment",
    "payment-no-amount", "payment-no-items", "payment-no-button", "payment-private", "payment-other-run", "unknown"]) {
    await assert.rejects(send("task.answer", { runId: "one-run", messageId, decision: "allow" }), /workbench_approval_changed/);
  }
  await assert.rejects(async () => send("task.answer", { runId: "one-run", messageId: "order", decision: "always" }),
    /invalid_workbench_request/);
  assert.equal((await send("task.answer", { runId: "one-run", messageId: "normal", decision: "deny" })).ok, true);
  assert.equal((await send("task.answer", { runId: "one-run", messageId: "order", decision: "allow" })).ok, true);
  assert.deepEqual(calls.filter(({ operation }) => operation === "/rpc/threads/answer").map(({ args }) => args),
    [{ botId, runId: "one-run", messageId: "normal", answer: "deny" },
     { botId, runId: "one-run", messageId: "order", answer: "allow" }]);
});

test("task attachments are staged with stable upload nonces and results stay scoped to the run", async () => {
  const { send, calls } = fixture({ ready: [{ id: "lumi-managed:prepared", rawId: "prepared", source: "lumi-managed" }] });
  const attachment = { name: "draft.txt", mimeType: "text/plain", contentBase64: "YWJj" };
  const base = { clientNonce: "task-123", modelId: "lumi-managed:prepared", text: "read the selected file" };
  await assert.rejects(async () => send("task.start", { ...base, attachments: [{ ...attachment, name: "../private" }] }),
    /invalid_workbench_attachments/);
  assert.equal(calls.some(({ operation }) => operation === "/rpc/artifacts/create"), false);
  for (let retry = 0; retry < 2; retry++) await send("task.start", { ...base, attachments: [attachment] });
  const uploads = () => calls.filter(({ operation }) => operation === "/rpc/artifacts/create").map(({ args }) => args.clientNonce);
  assert.equal(uploads().length, 1);
  assert.match(uploads()[0], /^dapa-native-lumi-asset:v2:[a-f0-9]{64}:0$/);
  const submitted = calls.find(({ operation }) => operation === "/rpc/threads/send").args;
  assert.deepEqual(submitted.artifactIds, ["uploaded-file"]);
  assert.equal(submitted.imageHandling, "file");
  await send("task.start", { ...base, attachments: [attachment] }, "local-mac", "other-bot");
  assert.equal(uploads().length, 2);
  assert.notEqual(...uploads());
  const status = await send("task.status", { runId: "one-run" });
  assert.deepEqual(status.artifacts.map(({ id }) => id), ["output-file"]);
  assert.equal((await send("task.artifact", { runId: "one-run", artifactId: "output-file" })).contentBase64, "b2t5");
  await assert.rejects(send("task.artifact", { runId: "one-run", artifactId: "old-output" }), /workbench_not_found/);
});

test("forced viewer capabilities and device-bound lease mutations across shared Bot computer", async () => {
  const { send, calls } = fixture();
  assert.equal((await send("computer.status")).nativeControlsAvailable, true);
  assert.match((await send("computer.screenUrl")).url, /^\/novnc\/session\/view\//);
  await assert.rejects(send("computer.screenUrl", { viewOnly: false }), /native_control_required/);
  const first = await send("computer.takeover");
  assert.deepEqual(Object.keys(first).sort(), ["expiresAt", "leaseId"]);
  assert.equal((await send("computer.status")).hasNativeControl, true);
  assert.equal((await send("computer.status", {}, "paired-phone")).hasNativeControl, false);
  assert.equal((await send("computer.status", {}, "paired-phone")).controlledByOther, true);
  assert.match((await send("computer.screenUrl", {}, "paired-phone")).url, /^\/novnc\/session\/view\//);
  assert.match((await send("computer.screenUrl", { viewOnly: false })).url, /^\/novnc\/session\/control\//);
  assert.match((await send("computer.terminalUrl")).url, /^\/novnc\/session\/control\//);
  await assert.rejects(send("computer.terminalUrl", {}, "paired-phone"), /native_control_required/);
  await assert.rejects(send("computer.takeover", {}, "paired-phone", "other-bot"), /native_control_in_use/);
  await assert.rejects(send("computer.stop", {}, "paired-phone"), /native_control_in_use/);
  await assert.rejects(send("computer.release", { leaseId: first.leaseId }, "paired-phone"), /native_control_required/);
  assert.equal((await send("computer.heartbeat", { leaseId: first.leaseId })).ok, true);
  await send("computer.release", { leaseId: first.leaseId });
  const latest = await send("computer.takeover");
  assert.notEqual(first.leaseId, latest.leaseId);
  await assert.rejects(send("computer.release", { leaseId: first.leaseId }), /native_control_changed/);
  assert.equal((await send("computer.uploadFile", { path: "example.txt", contentBase64: "ZXhhbXBsZQ==" })).ok, true);
  assert.equal(calls.filter(({ operation }) => operation === "/api/auth/dapa-bootstrap").length, 1);
});

test("upgraded lease contract is required and desktop host access stays separate", async () => {
  const old = fixture({ nativeControlVersion: null });
  assert.equal((await old.send("computer.status")).nativeControlsAvailable, false);
  await assert.rejects(old.send("computer.files"), /workbench_upgrade_required/);
  await assert.rejects(old.send("computer.screenUrl"), /workbench_upgrade_required/);
  assert.equal(old.calls.some(({ operation }) => operation === "/rpc/computer/screenUrl"), false);
  const noClaim = fixture({ nativeControlClaimVersion: null });
  assert.match((await noClaim.send("computer.screenUrl")).url, /session\/view/);
  await assert.rejects(noClaim.send("computer.takeover"), /workbench_upgrade_required/);
  assert.equal(noClaim.calls.some(({ operation }) => operation === "/rpc/computer/takeover"), false);
  const current = fixture();
  assert.equal((await current.send("computer.files"))[0].path, "README.md");
  for (const path of ["/file.txt", "shared/file.txt", "bots/other/file.txt", "~/file.txt", "nested/../file.txt", "..\\file.txt"]) {
    await assert.rejects(async () => current.send("computer.readFile", { path }), /invalid_workspace_file_path/);
  }
  const MacHost = fixture({ kind: "desktop" });
  await assert.rejects(MacHost.send("computer.files"), /docker_computer_unavailable/);
  await assert.rejects(MacHost.send("computer.boot"), /docker_computer_unavailable/);
});

test("only the configured screen response origin joins the loopback allowlist", async () => {
  const screenOrigin = "http://192.0.2.44:5173";
  const backendScreenOrigin = screenOrigin;
  const unconfigured = fixture({ backendScreenOrigin });
  await assert.rejects(unconfigured.send("computer.screenUrl"), /unsupported_screen_route/);
  const configured = fixture({ screenOrigin, backendScreenOrigin });
  assert.deepEqual(await configured.send("computer.screenUrl"), { url: "/novnc/session/view/123.cap/embed.html" });
  const { leaseId } = await configured.send("computer.takeover");
  assert.deepEqual(await configured.send("computer.terminalUrl"), {
    url: "/novnc/session/control/123.cap/terminal.html", controlLeaseId: leaseId,
  });
  await configured.send("computer.release", { leaseId });
  for (const wrongOrigin of ["http://192.0.2.45:5173", "http://192.0.2.44:5174", "https://192.0.2.44:5173"]) {
    await assert.rejects(fixture({ screenOrigin, backendScreenOrigin: wrongOrigin }).send("computer.screenUrl"), /unsupported_screen_route/);
  }
  const invalid = fixture({ screenOrigin: screenOrigin + "/unexpected", backendScreenOrigin });
  await assert.rejects(invalid.send("computer.screenUrl"), /unsupported_screen_route/);
});

test("browser preview forwards only scoped read-only requests and safe display metadata", async () => {
  const contentBase64 = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0xff, 0xd9]).toString("base64");
  const preview = { state: "visible", title: "Fixture browser", origin: "https://example.test",
    capturedAt: "2026-10-30T10:20:30.000Z", thumbnail: { mimeType: "image/jpeg", width: 320, height: 200, contentBase64 } };
  const observed = fixture({ browserPreview: { ...preview, url: "https://ignored.test/path", screenshot: "ignored" } });
  assert.deepEqual(await observed.send("computer.browserPreview", {}, "paired-phone"), preview);
  assert.equal(observed.calls.some(({ operation }) => operation === "/rpc/computer/takeover"), false);
  await assert.rejects(async () => observed.send("computer.browserPreview", { path: "/outside" }), /invalid_workbench_request/);
  await assert.rejects(observed.send("computer.browserPreview", {}, "paired-phone", "foreign-candidate"), /workbench_not_found/);
  assert.equal(observed.calls.filter(({ operation }) => operation === "/rpc/computer/browserPreview").length, 1);

  assert.deepEqual(await fixture().send("computer.browserPreview"), { state: "unavailable" });
  const suspended = fixture({ computerState: "suspended", browserPreview: preview });
  assert.deepEqual(await suspended.send("computer.browserPreview"), { state: "unavailable" });
  assert.equal(suspended.calls.some(({ operation }) => operation === "/rpc/computer/browserPreview"), false);
  assert.deepEqual(await fixture({ browserPreview: { state: "empty", title: "ignored" } }).send("computer.browserPreview"), { state: "empty" });

  for (const bad of [
    { ...preview, origin: "https://example.test/private?token=fixture" },
    { ...preview, capturedAt: "2026-02-30T10:20:30.000Z" },
    { ...preview, thumbnail: { ...preview.thumbnail, width: 481 } },
    { ...preview, thumbnail: { ...preview.thumbnail, contentBase64: "aGVsbG8=" } },
  ]) {
    await assert.rejects(fixture({ browserPreview: bad }).send("computer.browserPreview"), /invalid_workbench_response/);
  }
  const large = fixture({ browserPreview: { ...preview, ignored: "x".repeat(257 * 1024) } });
  await assert.rejects(large.send("computer.browserPreview"), /workbench_response_too_large/);
});

test("allowlist rejects nested Bot identity, foreign records and unsafe routine activation", async () => {
  const { send, calls } = fixture();
  await assert.rejects(async () => send("threads.send", { text: "fixture" }), /invalid_workbench_request/);
  await assert.rejects(async () => send("memory.list", { botId: "victim" }), /invalid_workbench_request/);
  await assert.rejects(send("memory.update", { documentId: "other-memory", expectedRevision: 1, content: "fixture" }), /workbench_not_found/);
  assert.equal((await send("memory.update", { documentId: "local-memory", expectedRevision: 2, content: "fixture" })).revision, 3);
  await assert.rejects(send("scratchpad.remove", { itemId: "foreign-item" }), /workbench_not_found/);
  assert.equal((await send("scratchpad.remove", { itemId: "local-item" })).ok, true);
  await assert.rejects(send("routines.testRun", { routineId: "local-routine", clientNonce: "unique" }), /lumi_routine_unavailable/);
  await assert.rejects(send("routines.update", { routineId: "local-routine", name: "Rename" }), /lumi_routine_unavailable/);
  assert.equal((await send("routines.update", { routineId: "local-routine", active: false })).active, false);
  assert.equal(calls.some(({ operation }) => operation === "/rpc/routines/testRun" || operation === "/rpc/threads/send"), false);
});

test("routine activation and test runs carry only a ready local LUMI binding over the upgraded RPC", async () => {
  const ready = [{ id: "lumi-managed:prepared", rawId: "prepared", source: "lumi-managed" }];
  const { send, calls } = fixture({ ready, routineConfig: { nativeLumiBound: true } });
  const active = { active: true, lumiModelId: "lumi-managed:prepared" };
  const binding = { credentialId: "paired-lumi", modelId: "prepared" };
  const created = await send("routines.create", { ...active, name: "Weekday summary", prompt: "Summarize fixture", crons: ["0 9 * * 1-5"] });
  assert.deepEqual(created, { id: "new-routine", botId, active: true, nativeLumiBound: true });
  assert.deepEqual(calls.at(-1).args.nativeLumi, binding);
  assert.equal(calls.at(-1).args.lumiModelId, undefined);
  assert.deepEqual((await send("routines.update", { ...active, routineId: "local-routine" })).nativeLumi, binding);
  const test = { routineId: "local-routine", clientNonce: "manual-check" };
  assert.deepEqual(await send("routines.testRun", { ...test, lumiModelId: active.lumiModelId }), { runId: "test-run" });
  assert.deepEqual(calls.at(-1).args.nativeLumi, binding);
  assert.deepEqual(await send("routines.testRun", test), { runId: "test-run" });
  assert.equal(calls.at(-1).args.nativeLumi, undefined);
  await assert.rejects(send("routines.update", { ...active, routineId: "local-routine", lumiModelId: "lumi:unprepared" }), /lumi_routine_unavailable/);
  await assert.rejects(fixture({ ready, routineConfig: { webhookEnabled: true } }).send("routines.update", {
    ...active, routineId: "local-routine",
  }), /native_routine_schedule_only/);
  await assert.rejects(fixture({ ready, nativeRoutinesVersion: 0 }).send("routines.update", {
    ...active, routineId: "local-routine",
  }), /workbench_upgrade_required/);
});

test("resource snapshot is a bounded numeric allowlist and preserves stale sampling", async () => {
  let now = fixedTime;
  const read = createResourceReader({ tokenReader: async () => "fixture-token", now: () => now,
    fallback: async () => ({ state: "unavailable", at: null, metrics: [], thermal: null }),
    readDisk: async () => ({ key: "diskUsedPercent", value: 40, unit: "%" }),
    fetchImpl: async (url, options) => {
      assert.equal(url, "http://127.0.0.1:5174/metrics");
      assert.equal(options.headers.Authorization, "Bearer fixture-token");
      return Response.json({ samples: [{ at: new Date(fixedTime).toISOString(), host: "private-device", thermal: "严重热压力",
        metrics: [{ key: "cpu", unit: "%", value: 20, reason: "fixture" }, { key: "gpu", unit: "%", value: 110 },
          { key: "memory", unit: "unknown", value: 1 }, { key: "hostname", unit: "MB", value: 1 }] }] });
    } });
  assert.deepEqual(await read(), { at: new Date(fixedTime).toISOString(), state: "live", thermal: "严重热压力",
    metrics: [{ key: "cpu", unit: "%", value: 20 }, { key: "diskUsedPercent", value: 40, unit: "%" }] });
  now += 6100;
  assert.equal((await read()).state, "stale");
  assert.deepEqual((await read()).metrics.map((metric) => metric.key), ["cpu"]);
  const fallback = await createResourceReader({ tokenReader: async () => null })();
  assert.equal(fallback.state, "live");
  assert.ok(fallback.metrics.some((metric) => metric.key === "memoryTotal" && metric.value > 0));
  assert.equal(fallback.thermal, null);
  const newerHost = { state: "live", at: new Date(now).toISOString(), thermal: null,
    metrics: [{ key: "diskUsedPercent", value: 32, unit: "%" }] };
  const live = createResourceReader({ tokenReader: async () => "fixture-token", now: () => now,
    fallback: async () => newerHost, fetchImpl: async () => Response.json({ samples: [{
      at: new Date(fixedTime).toISOString(), metrics: [{ key: "gpu", value: 94, unit: "%" }],
    }] }) });
  assert.deepEqual(await live(), newerHost);
});

test("Windows keeps the first utilization sample after an idle GPU wakes", { skip: process.platform !== "win32" }, async () => {
  const sample = await gpuMetric(async (_file, _args, { timeout }) => {
    if (timeout < 3000) throw new Error("GPU wake timed out");
    return { stdout: "NVIDIA RTX Laptop GPU, 0\r\n" };
  });
  assert.deepEqual(sample, { key: "gpu", value: 0, unit: "%" });
});

test("NVIDIA utilization ignores the NPU and requires one identifiable GPU", { skip: !["win32", "linux"].includes(process.platform) }, async () => {
  const sample = stdout => gpuMetric(async (_file, args) => {
    assert.ok(args.includes("--query-gpu=name,utilization.gpu"));
    return { stdout };
  });
  assert.deepEqual(await sample("NVIDIA NPU, 0\r\nNVIDIA RTX Spark N1X, 37\r\n"), {key:"gpu",value:37,unit:"%"});
  for (const rows of ["NVIDIA NPU, 0", "RTX A, 10\nRTX B, 20", "RTX A, [N/A]", "RTX A, 101"])
    assert.equal(await sample(rows), null);
});

test("native resource replies include only usable gauges and preserve measurements when disk is missing", async () => {
  const at = new Date(fixedTime).toISOString();
  const hostSample = { state: "live", at, metrics: [{ key: "cpu", value: 12, unit: "%" }], thermal: null };
  const supplementary = [
    { key: "app", value: 230, unit: "MB" },
    { key: "service", value: 41, unit: "MB" },
    { key: "disk", value: 17, unit: "MB/s" },
  ];
  const snapshot = (metrics) => createResourceReader({
    now: () => fixedTime, tokenReader: async () => "fixture-token",
    fallback: async () => hostSample, readDisk: async () => null,
    fetchImpl: async () => Response.json({ samples: [{ at, metrics }] }),
  })();
  const incompleteMemory = { key: "memoryTotal", value: 32, unit: "GB" };
  assert.deepEqual(await snapshot([...supplementary, incompleteMemory]), hostSample);
  const gpu = { key: "gpu", value: 0, unit: "%" };
  const used = { key: "memory", value: 10, unit: "GB" };
  assert.deepEqual((await snapshot([...supplementary, gpu, used, incompleteMemory])).metrics,
    [gpu, used, incompleteMemory]);
});

test("paired noVNC routes bind the capability to the requesting device and revoke its lease", async (t) => {
  const token = "da".repeat(32);
  const directory = mkdtempSync(join(tmpdir(), "dapa-workbench-screen-"));
  const store = openStore(directory);
  const origin = "https://paired.example.test";
  store.init(origin);
  const first = store.pair(store.issue().code, "Fixture phone", "fixture-first");
  const second = store.pair(store.issue().code, "Other fixture", "fixture-second");
  const screenOrigin = "http://192.0.2.44:5173";
  const { bridge, calls } = fixture({ nativeHeartbeat: true, screenOrigin, backendScreenOrigin: screenOrigin });
  const host = createHost({ token, providers: [], roster: () => ({ workspaceId, imported: true, bots: [{ id: botId }] }),
    workbench: bridge });
  const listen = async (server) => {
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    return server.address().port;
  };
  const paths = [];
  const screen = http.createServer((req, res) => { paths.push(req.url); res.end("screen"); });
  const [nativePort, upstreamPort] = await Promise.all([listen(host), listen(screen)]);
  const gateway = createGateway({ store, nativePort, nativeToken: () => token, upstreamPort, revocationInterval: 10 });
  const port = await listen(gateway.server);
  t.after(async () => {
    await gateway.close();
    await Promise.all([host, screen].map((server) => {
      server.closeAllConnections();
      return new Promise((resolve) => server.close(resolve));
    }));
    store.close();
    rmSync(directory, { recursive: true, force: true });
  });
  const request = (device, path, operation, input = {}) => new Promise((resolve, reject) => {
    const headers = { Host: new URL(origin).host, Origin: origin, Cookie: `${COOKIE}=${device.token}`,
      "Content-Type": "application/json" };
    const req = http.request({ hostname: "127.0.0.1", port, path, headers,
      method: operation ? "POST" : "GET" }, async (res) => {
      const chunks = [];
      for await (const chunk of res) chunks.push(chunk);
      resolve({ status: res.statusCode, text: Buffer.concat(chunks).toString() });
    });
    req.on("error", reject);
    req.end(operation ? JSON.stringify({ workspaceId, botId, operation, input }) : undefined);
  });
  const workbench = "/__dapa/native/v1/workbench";
  assert.equal((await request(first, workbench, "computer.takeover")).status, 200);
  const screenReply = await request(first, workbench, "computer.screenUrl", { viewOnly: false });
  const path = JSON.parse(screenReply.text).result.url;
  assert.match(path, /^\/novnc\/session\/control\/native\./);
  assert.equal(path.includes("123.cap"), false);
  assert.equal((await request(second, path)).status, 403);
  assert.equal(paths.length, 0);
  assert.equal((await request(first, path)).text, "screen");
  assert.deepEqual(paths, ["/novnc/session/control/123.cap/embed.html"]);
  store.revoke(first.id);
  assert.equal((await request(first, path)).status, 401);
  for (let elapsed = 0; elapsed < 200 && !calls.some(({ operation }) => operation === "/rpc/computer/release"); elapsed += 10) {
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  const release = calls.find(({ operation }) => operation === "/rpc/computer/release").args;
  assert.equal(release.botId, botId);
  assert.equal(release.dockerOnly, true);
  assert.match(release.expectedLeaseId, /^native-v1-/);
  assert.equal((await request(second, workbench, "computer.takeover")).status, 200);
});

test("paired gateway routes only exact Workbench and resource methods and replaces a forged device ID", async (t) => {
  const token = "5a".repeat(32);
  const origin = "https://paired-fixture.test";
  const directory = mkdtempSync(join(tmpdir(), "dapa-workbench-paired-"));
  const store = openStore(directory);
  const seen = [];
  const listen = async (server) => {
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    return server.address().port;
  };
  const host = createHost({ token, providers: [], roster: () => ({ workspaceId, imported: true, bots: [{ id: botId }] }),
    workbench: async (request, device) => {
      seen.push({ request, device });
      return [];
    },
    resources: async () => ({ state: "unavailable", at: null, metrics: [], thermal: null }),
  });
  const nativePort = await listen(host);
  store.init(origin);
  const device = store.pair(store.issue().code, "Fixture phone", "synthetic-device");
  const gateway = createGateway({ store, nativePort, nativeToken: () => token, upstreamPort: 1 });
  const port = await listen(gateway.server);
  t.after(async () => {
    await gateway.close();
    host.closeAllConnections();
    await new Promise((resolve) => host.close(resolve));
    store.close();
    rmSync(directory, { recursive: true, force: true });
  });
  const call = (path, data, paired = true) => new Promise((resolve, reject) => {
    const request = http.request({ hostname: "127.0.0.1", port, path: "/__dapa/native/v1/" + path,
      method: data ? "POST" : "GET", headers: { Host: new URL(origin).host, Origin: origin,
        "Content-Type": "application/json", "x-dapa-native-workbench-device": "00000000-0000-0000-0000-000000000000",
        ...(paired ? { Cookie: `${COOKIE}=${device.token}` } : {}) } }, (response) => {
      response.resume();
      response.once("end", () => resolve(response.statusCode));
    });
    request.on("error", reject);
    request.end(data ? JSON.stringify(data) : undefined);
  });
  const valid = { workspaceId, botId, operation: "scratchpad.list", input: {} };
  assert.equal(await call("workbench", valid, false), 401);
  assert.equal(await call("resources", undefined, false), 401);
  assert.equal(await call("workbench"), 404);
  assert.equal(await call("resources", {}), 404);
  assert.equal(await call("workbench", { ...valid, workspaceId: "wrong" }), 409);
  assert.equal(await call("workbench", valid), 200);
  assert.equal(await call("resources"), 200);
  assert.deepEqual(seen, [{ request: valid, device: device.id }]);
  store.revoke(device.id);
  assert.equal(await call("workbench", valid), 401);
});

test("a phone-scheduled message reaches the Mail bridge on the host timer without another phone request", async t => {
  const root = mkdtempSync(join(tmpdir(), "dapa-mail-paired-"));
  const token = "6b".repeat(32);
  const origin = "https://paired-mail.test";
  const store = openStore(join(root, "gateway"));
  store.init(origin);
  const phone = store.pair(store.issue().code, "Fixture phone", "fixture-phone");
  let notify;
  const dispatched = new Promise(resolve => { notify = resolve; });
  const bridge = createWorkbench({ mailDirectory: join(root, "mail"), automation: automationPermissionStore(join(root, "automation")),
    getAccountToken: () => "fixture",
    fetchImpl: async (_, request) => {
      notify(JSON.parse(request.body).params);
      return Response.json({ jsonrpc: "2.0", id: 1, result: { content: [{ type: "text", text: '{"status":"submitted"}' }] } });
    } });
  const host = createHost({ token, workbench: bridge, providers: [], localWorkspaceDirectory: join(root, "workspace"),
    localRoutines: { scheduled: async () => {} }, roster: () => ({ workspaceId, bots: [{ id: botId, name: "Fixture" }] }) });
  host.listen(0, "127.0.0.1");
  await once(host, "listening");
  const gateway = createGateway({ store, nativePort: host.address().port, nativeToken: () => token, upstreamPort: 1 });
  gateway.server.listen(0, "127.0.0.1");
  await once(gateway.server, "listening");
  t.after(async () => {
    await gateway.close();
    host.closeAllConnections();
    await new Promise(resolve => host.close(resolve));
    store.close();
    rmSync(root, { recursive: true, force: true });
  });
  async function rpc(operation, input) {
    const response = await new Promise((resolve, reject) => {
      const req = http.request({ hostname: "127.0.0.1", port: gateway.server.address().port, path: "/__dapa/native/v1/workbench",
        method: "POST", headers: { Host: new URL(origin).host, Origin: origin, Cookie: COOKIE + "=" + phone.token,
          "Content-Type": "application/json" } }, resolve);
      req.on("error", reject);
      req.end(JSON.stringify({ workspaceId, botId, operation, input }));
    });
    let raw = "";
    for await (const chunk of response) raw += chunk;
    assert.equal(response.statusCode, 200, raw);
    const value = JSON.parse(raw);
    return value.result;
  }
  await rpc("automation.set", { scope: "macApps", allowed: true });
  const job = { sender: "from@example.test", recipient: "to@example.test", subject: "Pairing", body: "Test",
    nonce: "00000000-0000-4000-8000-000000000007", sendAt: new Date(Date.now() + 3000).toISOString().replace(/\.\d{3}Z$/, "Z") };
  assert.equal((await rpc("account.mailSchedule", job)).status, "scheduled");
  let timer;
  try {
    const write = await Promise.race([dispatched, new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error("Host did not dispatch scheduled mail")), 20000);
    })]);
    assert.equal(write.name, "mac_mail_send");
    assert.deepEqual(write.arguments.to, [job.recipient]);
    assert.equal(write.arguments.body, job.body);
    assert.equal((await rpc("account.mailScheduled", {}))[0].status, "submitted");
  } finally { clearTimeout(timer); }
});

test("daily mail preserves approved fields, reuses receipts and surfaces MCP errors", async () => {
  const requests = [];
  const options = {
    getToken: () => "fixture",
    fetchImpl: async (_, request) => {
      requests.push(JSON.parse(request.body).params.arguments);
      return Response.json({ jsonrpc: "2.0", id: 1, result: {
        isError: true, content: [{ type: "text", text: "Mail permission required" }],
      } });
    },
  };
  const input = { sender: "one@example.com", recipient: "two@example.com", subject: "Meeting", body: "Thursday" };
  for (let i = 0; i < 2; i++) {
    const result = await nativeAppTool("mac_mail_send", input, { runId: "fixture" }, new AbortController().signal, options);
    assert.equal(result, "Application tool failed: Mail permission required");
  }
  const { recipient, ...fields } = input;
  assert.match(requests[0].request_id, /^native_[0-9a-f]{64}$/);
  assert.deepEqual(requests[0], { ...fields, to: [recipient], request_id: requests[0].request_id });
  assert.deepEqual(requests[0], requests[1]);
});

test("Tencent Meeting accepts ISO minute precision and explains invalid times before sending", async () => {
  const input = { subject: "Progress", start: "2026-12-03T08:00+08:00", end: "2026-12-03T08:30+08:00" };
  let calls = 0;
  const options = {
    getToken: () => "fixture",
    fetchImpl: async (_, request) => {
      calls++;
      const args = JSON.parse(request.body).params.arguments;
      assert.equal(args.start, input.start);
      assert.equal(args.end, input.end);
      return Response.json({ jsonrpc: "2.0", id: 1, result: { content: [{ type: "text", text: "verified" }] } });
    },
  };
  const call = (args) => nativeAppTool("tencent_meeting_schedule", args, { runId: "fixture" }, new AbortController().signal, options);
  assert.equal(await call(input), "verified");
  assert.match(await call({ ...input, start: "08:00" }), /No meeting request was sent/);
  assert.equal(calls, 1);
});
