// SPDX-License-Identifier: MIT
// A disposable real workbench shares only ESPA 2's authenticated local model endpoint.
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { createAgentControl } from "../../macos/agent/extensions/control.mjs";
import { botProfileStore } from "../../macos/agent/bots.mjs";
import { createServer } from "./server.mjs";
import { createMacWorkbench } from "./api/workbench.mjs";

const [root, modelId] = process.argv.slice(2);
const dataDir = homedir();
assert(root?.endsWith("/Library/Application Support/ESPA2-Dev") && dataDir.startsWith(root + "/home/tmp/p5-"));
assert(modelId.startsWith("lumi-managed:dapa/source-qwen3-6-35b-a3b-mlx-affine-4bit-"));
const workspaceId = randomUUID(), botId = "p5-test", token = randomUUID(), conversation = randomUUID();
const roster = () => ({ workspaceId, bots: [{ id: botId, name: "Local", instructions: "只回答最后的数字。" }] });
const profiles = botProfileStore(join(dataDir, "profiles"));
const agentControl = createAgentControl(join(dataDir, "controls.json"), () => workspaceId);
const macWorkbench = createMacWorkbench({ dataDir, profiles, roster, agentControl,
  managerToken: () => readFileSync(join(root, "local-model-manager/token"), "utf8").trim(),
  runAppTool: () => assert.fail("Unexpected app action"), searchWeb: () => assert.fail("Unexpected network action") });
const server = createServer({ token, roster, profiles, agentControl, macWorkbench, internalToken: randomUUID(),
  catalog: {}, humanSessions: new Map(), runsFile: join(dataDir, "runs.sqlite") });
server.listen(0, "127.0.0.1");
await once(server, "listening");

async function post(path, body, headers = {}, status = 200) {
  const response = await fetch(`http://127.0.0.1:${server.address().port}/__dapa/native/v1/${path}`, {
    method: "POST", headers: { authorization: "Bearer " + token, "content-type": "application/json", ...headers },
    body: JSON.stringify({ workspaceId, ...body }), signal: AbortSignal.timeout(20000),
  });
  const value = await response.json();
  assert.equal(response.status, status, path + " " + body.operation + " " + value.error);
  return value;
}
const rpc = (operation, input = {}, options = {}) => post("workbench", { operation, botId, input }, {
  "x-espa-run-id": options.run ?? randomUUID(), "x-espa-call-id": options.call ?? randomUUID(),
  ...(options.conversation && { "x-espa-conversation-id": options.conversation }),
}, options.status);
const state = () => post("agent-control", { action: "state" });
async function wait(runId, expected, conversation) {
  for (let i = 0; i < 500; ++i) {
    const { result } = await rpc("task.status", { runId }, { conversation });
    if (["queued", "running"].includes(result.status)) { await sleep(300); continue; }
    console.log(runId, result.status, result.transfer, result.output?.slice(-120));
    assert.equal(result.status, "completed");
    assert.equal(result.transfer.confirmedEngine, "LUMI");
    assert.equal(result.transfer.confirmedDevice, "mac");
    assert(result.output.includes(expected));
    return;
  }
  assert.fail("Task timeout");
}
try {
  const models = (await rpc("task.models")).result;
  console.log("Local workbench models:", models.map(m => m.id));
  assert(models.some(m => m.id === modelId));
  await rpc("automation.set", { scope: "workspace", allowed: true });
  const input = { clientNonce: randomUUID(), modelId, text: "计算 78 乘以 3 再加 17。只回复阿拉伯数字。",
    approvalMode: "ask", workspaceApprovalVersion: 1, publicWebSearchEnabled: false };
  const opts = { conversation, run: randomUUID(), call: randomUUID() };
  await rpc("task.start", { ...input, modelId: "cloud:test" }, { conversation, status: 409 });
  const { result, receipt } = await rpc("task.start", input, opts);
  assert.equal(receipt.status, "accepted");
  assert((await rpc("task.start", input, opts)).replayed);
  assert.equal((await rpc("task.start", input, { conversation })).result.runId, result.runId);
  await rpc("task.start", { ...input, text: "changed" }, { conversation, status: 409 });
  assert((await state()).execution.running.some(job => job.id === result.runId));
  await wait(result.runId, "251", conversation);
  const routine = (await rpc("routines.create", { name: "P5", crons: ["0 12 * * *"], timezone: "UTC",
    prompt: "计算 31 乘以 8 再减去 23。只回复阿拉伯数字。", active: false, notify: false, lumiModelId: modelId })).result;
  const args = { routineId: routine.id, clientNonce: randomUUID() };
  const task = (await rpc("routines.testRun", args)).result;
  assert.equal((await rpc("routines.testRun", args)).result.runId, task.runId);
  await wait(task.runId, "225");
  assert.equal((await rpc("routines.history", { routineId: routine.id })).result.runs.length, 1);
  await rpc("routines.remove", { routineId: routine.id });
  const stopped = (await rpc("task.start", { ...input, clientNonce: randomUUID(), text: "介绍世界各地 50 种植物。" }, { conversation })).result;
  const current = await state();
  const stop = { action: "stopTask", id: stopped.runId, revision: current.revision };
  await post("agent-control", stop);
  for (let i = 0; i < 100 && (await state()).execution.running.length; i++) await sleep(100);
  assert.equal((await rpc("task.status", { runId: stopped.runId }, { conversation })).result.status, "cancelled");
  await post("agent-control", stop, {}, 409);
  const board = (await state()).execution;
  assert(board.receipts.some(row => row.operation === "task.start" && row.status === "accepted"));
  assert(board.finished.some(row => row.id === task.runId && row.routine && row.status === "completed"));
  assert(board.finished.some(row => row.id === stopped.runId && row.status === "cancelled"));
  assert(!JSON.stringify(board).includes("计算"));
  console.log("Verified local task, routine, cancellation, duplicate recovery, cloud rejection and redacted receipts.");
} finally {
  server.close();
  server.closeAllConnections();
  await server.resourcesClosed;
}
