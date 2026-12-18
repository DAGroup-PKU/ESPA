// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { createHash, randomUUID } from "node:crypto";

const pairedDevice = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/;
const identity = /^phone:[a-f0-9]{64}$/;
const nonce = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;
const toolName = /^[A-Za-z0-9_-]{1,64}$/;
const errors = new Set(["model_unavailable", "context_exceeded", "interrupted", "inference_failed",
  "invalid_request", "invalid_tool_call", "busy"]);
const engines = { llamaCpp: "llama.cpp", mlx: "MLX" };
const object = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
const text = (value, max) => typeof value === "string" && Buffer.byteLength(value) <= max;

function error(status, message) {
  return Object.assign(new Error(message), { status });
}

function validResult(value, tools) {
  if (!object(value) || !text(value.content, 32 * 1024) ||
      !["stop", "length", "tool_calls"].includes(value.reason) || !Array.isArray(value.calls) ||
      value.calls.length > 8 || Boolean(value.calls.length) !== (value.reason === "tool_calls")) return false;
  const seen = new Set();
  return value.calls.every((call) => {
    if (!object(call) || !text(call.id, 128) || !call.id || seen.has(call.id) || call.type !== "function" ||
        !object(call.function) || typeof call.function.name !== "string" || !toolName.test(call.function.name) ||
        !Object.hasOwn(tools, call.function.name) || !text(call.function.arguments, 32 * 1024)) return false;
    seen.add(call.id);
    try { return object(JSON.parse(call.function.arguments)); }
    catch { return false; }
  });
}

export function createPhoneInference({ pickupTimeoutMs = 90_000, generationTimeoutMs = 12 * 60_000,
  leaseMs = 75_000, now = Date.now } = {}) {
  const rounds = new Map();
  const keyFor = (workspaceId, device) => workspaceId + "\0" + device;

  function modelFor(workspaceId, device, value, requested, clientNonce) {
    if (!pairedDevice.test(device)) throw error(403, "model_requires_iphone");
    if (!object(value) || Object.keys(value).sort().join(",") !== "engine,id,model,name,variant" ||
        !identity.test(requested) || value.id !== requested || !text(value.model, 240) || !value.model ||
        !text(value.variant, 512) || !value.variant || /[\p{Cc}\p{Cf}]/u.test(value.model + value.variant) ||
        !text(value.name, 200) || !value.name.trim() || /[\p{Cc}\p{Cf}]/u.test(value.name) ||
        !Object.hasOwn(engines, value.engine)) throw error(400, "invalid_phone_model");
    const exact = "phone:" + createHash("sha256").update(value.model + "\0" + value.variant).digest("hex");
    if (exact !== requested) throw error(400, "invalid_phone_model");
    return { id: exact, name: value.name, engine: engines[value.engine], imageLimit: 0, tools: true,
      phoneDevice: device, workspaceId, registration: { ...value },
      ...(typeof clientNonce === "string" && nonce.test(clientNonce) ? { clientNonce } : {}) };
  }

  async function infer(model, messages, tools, signal, transfer) {
    const key = keyFor(model.workspaceId, model.phoneDevice);
    if (rounds.has(key)) throw error(409, "phone_inference_busy");
    const request = {
      messages,
      tools: Object.entries(tools).map(([name, definition]) => ({
        type: "function", function: { name, ...definition },
      })),
      max_tokens: 512,
    };
    const packet = { roundId: randomUUID(), model: model.registration, request,
      ...(model.clientNonce ? { clientNonce: model.clientNonce } : {}) };
    const requestBytes = Buffer.byteLength(JSON.stringify(packet));
    if (requestBytes > 240 * 1024) throw error(413, "phone_inference_context_exceeded");
    return await new Promise((resolve, reject) => {
      if (signal.aborted) return reject(error(409, "phone_inference_interrupted"));
      const timedOut = () => settle(null, error(409, "phone_inference_timeout"));
      let timer = setTimeout(timedOut, pickupTimeoutMs);
      const settle = (value, failure) => {
        clearTimeout(timer);
        rounds.delete(key);
        signal.removeEventListener("abort", cancel);
        if (failure) return reject(failure);
        transfer.confirmedDevice = "iphone";
        transfer.confirmedEngine = model.engine;
        transfer.sentBytes += requestBytes;
        transfer.receivedBytes += Buffer.byteLength(JSON.stringify(value));
        resolve(value);
      };
      const cancel = () => settle(null, error(409, "phone_inference_interrupted"));
      const beginGeneration = () => {
        clearTimeout(timer);
        timer = setTimeout(timedOut, generationTimeoutMs);
      };
      signal.addEventListener("abort", cancel, { once: true });
      rounds.set(key, { packet, tools, settle, beginGeneration, workerId: null, expires: 0, device: model.phoneDevice });
    });
  }

  function handle(workspaceId, device, operation, input) {
    if (!pairedDevice.test(device)) throw error(403, "model_requires_iphone");
    if (typeof input.workerId !== "string" || !nonce.test(input.workerId))
      throw error(400, "invalid_phone_inference_request");
    const round = rounds.get(keyFor(workspaceId, device));
    if (operation === "phoneInference.next") {
      if (!round || (round.workerId && round.workerId !== input.workerId && round.expires > now())) return null;
      if (!round.workerId) round.beginGeneration();
      round.workerId = input.workerId;
      round.expires = now() + leaseMs;
      return round.packet;
    }
    const mine = round && round.workerId === input.workerId && round.packet.roundId === input.roundId &&
      round.expires > now();
    if (operation === "phoneInference.alive") {
      if (mine) round.expires = now() + leaseMs;
      return { ok: Boolean(mine) };
    }
    if (operation !== "phoneInference.complete") throw error(400, "invalid_phone_inference_request");
    if (!mine) return { ok: false };
    if (input.modelId !== round.packet.model.id) throw error(409, "runtime_model_mismatch");
    if (errors.has(input.error) && input.result === undefined) {
      round.settle(null, error(409, "phone_inference_" + input.error));
    } else {
      if (input.error !== undefined || !validResult(input.result, round.tools))
        throw error(400, "invalid_phone_inference_result");
      round.settle(input.result);
    }
    return { ok: true };
  }

  function revokeDevice(device) {
    for (const round of rounds.values()) {
      if (round.device === device) round.settle(null, error(403, "device_pairing_required"));
    }
  }

  return { modelFor, infer, handle, revokeDevice };
}
