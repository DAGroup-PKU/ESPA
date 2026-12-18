// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { randomUUID } from "node:crypto";
import assert from "node:assert/strict";
import test from "node:test";
import { createPhoneInference } from "./phone-inference.mjs";

test("a claimed phone round outlives the pickup limit and retains an absolute generation limit", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const inference = createPhoneInference({ pickupTimeoutMs: 100, generationTimeoutMs: 300 });
  const workspaceId = "workspace";
  const phoneDevice = randomUUID();
  const workerId = randomUUID();
  const model = { workspaceId, phoneDevice, registration: { id: "exact-model" }, engine: "llama.cpp" };
  const run = (signal = new AbortController().signal, transfer = {}) =>
    inference.infer(model, [], {}, signal, transfer);
  const call = (operation, input = {}) =>
    inference.handle(workspaceId, phoneDevice, "phoneInference." + operation, { workerId, ...input });

  const missed = assert.rejects(run(), { message: "phone_inference_timeout" });
  t.mock.timers.tick(100);
  await missed;

  const transfer = { sentBytes: 0, receivedBytes: 0 };
  const working = run(undefined, transfer);
  const { roundId } = call("next");
  t.mock.timers.tick(150);
  assert.deepEqual(call("alive", { roundId }), { ok: true });
  const result = { content: "579", reason: "stop", calls: [] };
  assert.deepEqual(call("complete", { roundId, modelId: model.registration.id, result }), { ok: true });
  assert.deepEqual(await working, result);
  assert.equal(transfer.confirmedDevice, "iphone");
  assert.equal(transfer.confirmedEngine, "llama.cpp");

  const tooLong = assert.rejects(run(), { message: "phone_inference_timeout" });
  const delayed = call("next");
  t.mock.timers.tick(250);
  assert.deepEqual(call("alive", { roundId: delayed.roundId }), { ok: true });
  t.mock.timers.tick(50);
  await tooLong;
  assert.deepEqual(call("alive", { roundId: delayed.roundId }), { ok: false });

  const controller = new AbortController();
  const interrupted = assert.rejects(run(controller.signal), { message: "phone_inference_interrupted" });
  assert.ok(call("next"));
  controller.abort();
  await interrupted;
  assert.equal(call("next"), null);
});
