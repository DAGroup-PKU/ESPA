// SPDX-License-Identifier: MIT
// A private inherited socket, never a TCP endpoint or a caller-supplied command.
import { Socket } from "node:net";
import { createInterface } from "node:readline";
import { once } from "node:events";
import { setTimeout as delay } from "node:timers/promises";
import { statfsSync } from "node:fs";
import { homedir } from "node:os";
import { bundledPackageOptions } from "./package-catalog.mjs";

// Sizes only. The launcher cannot create new choices or relax hardware gates.
export function deliveryOptions(options, state, freeBytes) {
  return options.map(row => {
    const info = state.delivery?.[row.combinationId];
    if (!info) return row;
    const { packageBytes, scratchBytes } = info;
    const downloadBytes = packageBytes + (row.localManifest || state.localWeightsOnly ? 0 : row.weightBytes);
    const requiredBytes = downloadBytes + scratchBytes + row.requiredBytes - row.downloadBytes;
    if (![packageBytes, scratchBytes, downloadBytes, requiredBytes].every(n => Number.isSafeInteger(n) && n >= 0))
      throw new Error("invalid_catalog");
    const blockers = row.blockers.filter(reason => reason !== "disk");
    if (freeBytes < requiredBytes) blockers.push("disk");
    return { ...row, packageBytes, downloadBytes, requiredBytes, blockers,
      ...(info.dualSource === true ? { dualSource: true, offlineMirror: state.offlineMirror === true } : {}),
      ...(info.bundledCore === true ? { bundledCore: true } : {}) };
  });
}

// LUMI omits blocked models from data and reports their IDs in modelIssues.
// A recognized rejection accounts for an absent binding but never creates a route.
export function matchesPackageBindings(bindings, rows, rejections = new Map()) {
  const seen = new Set();
  for (const row of rows) {
    if (!row || seen.has(row.id) || rejections.has(row.id)) return false;
    seen.add(row.id);
    const expected = bindings[row.id];
    if (!expected) {
      if (row.generationId || row.combinationId) return false;
    } else if (row.owned_by !== "LUMI" ||
               Object.entries(expected).some(([key, value]) => row[key] !== value)) return false;
  }
  return Object.keys(bindings).every(id => seen.has(id) || rejections.has(id));
}

export async function packageInstaller(fd, catalog) {
  const socket = new Socket({ fd, readable: true, writable: true });
  const lines = createInterface({ input: socket });
  const pending = new Map();
  let next = 1, state, closed = false, draining = false;
  const write = value => socket.write(JSON.stringify(value) + "\n");
  const service = {
    get available() { return !closed && !!state; },
    get localWeightsOnly() { return state?.localWeightsOnly === true; },
    get ready() { return service.available && state.manager && !state.switching; },
    get blocked() { return closed || state?.switching; },
    get generation() { return state?.active?.current; },
    binding: id => state?.bindings?.[id],
    matches: (rows, rejections) => matchesPackageBindings(state.bindings, rows, rejections),
    busy: () => true,
    async request(body) {
      if (!service.available || pending.size >= 32) throw Object.assign(new Error("runtime_unavailable"), { status: 503 });
      const id = next++;
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => {
          pending.delete(id);
          reject(Object.assign(new Error("package_timeout"), { status: 504 }));
        }, body.action === "packageCheckUpdates" ? 30000 : 15000);
        pending.set(id, value => {
          clearTimeout(timer);
          pending.delete(id);
          if (value.error) reject(Object.assign(new Error(value.error), { status: value.status }));
          else resolve(value.value);
        });
        write({ id, body });
      });
    },
  };
  async function drain() {
    draining = true;
    while (!closed && state.switching && service.busy()) await delay(100);
    if (!closed && state.switching) write({ idle: true });
    draining = false;
  }
  socket.on("error", () => socket.destroy());
  socket.on("close", () => {
    closed = true;
    for (const finish of pending.values()) finish({ status: 503, error: "runtime_unavailable" });
  });
  const initial = once(lines, "line", { signal: AbortSignal.timeout(5000) });
  lines.on("line", line => {
    const message = JSON.parse(line);
    if (message.state) {
      const start = !state?.switching && message.state.switching;
      const incoming = message.state;
      if (incoming.signedUpdate && incoming.digest !== state?.digest) {
        try {
          const options = bundledPackageOptions(undefined, { ...incoming.signedUpdate, digest: incoming.digest });
          const { bavail, bsize } = statfsSync(homedir());
          catalog.packageOptions = deliveryOptions(options, incoming, bavail * bsize);
        } catch {
          socket.destroy();
          return;
        }
      }
      state = incoming;
      if (start && !draining) void drain();
    }
    pending.get(message.id)?.(message);
  });
  await initial;
  if (catalog.packageOptions?.length && state?.delivery && !state.signedUpdate) {
    const { bavail, bsize } = statfsSync(homedir());
    catalog.packageOptions = deliveryOptions(catalog.packageOptions, state, bavail * bsize);
    // The isolated layer mirror contains no historical monolithic archives.
    if (state.offlineMirror === true) catalog.packageOptions = catalog.packageOptions.filter(row => row.dualSource);
  }
  const inventory = catalog.inventory;
  catalog.inventory = async () => {
    if (closed) return { ready: [], unavailable: [], error: "model_catalog_offline" };
    if (!service.ready) return { ready: [], unavailable: [] };
    const generation = service.generation;
    const result = await inventory();
    if (service.blocked || generation !== service.generation)
      return { ready: [], unavailable: [], error: "model_catalog_offline" };
    return result;
  };
  catalog.packages = service;
  return service;
}
