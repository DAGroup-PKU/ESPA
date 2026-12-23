// SPDX-License-Identifier: MIT
import { syncBuiltinESMExports } from "node:module";
import { homedir } from "node:os";
import { resolve } from "node:path";
import childProcess from "node:child_process";
import dns from "node:dns";
import dgram from "node:dgram";
import net from "node:net";
import { readFileSync } from "node:fs";

// Node 24's file and subprocess permissions alone do not isolate network access.
// Install these guards only in the disposable worker, before importing the tool.
export function lockWorker() {
  return lock("acceptance");
}

export function lockAcceptanceWorker() {
  return lock("development");
}

function lock(denied) {
  const allowed = process.permission?.has;
  if (!allowed || allowed("child") || allowed("fs.write") ||
      allowed("fs.read", homedir()) || allowed("fs.read", resolve("server/espa/fixtures/web", denied, "index.mjs")) ||
      process.env.DAPA_BAIDU_SEARCH_API_KEY !== "offline-fixture") {
    throw new Error("Run node server/espa/web-replay.mjs to start an isolated replay");
  }

  const attempts = [];
  function deny(name) {
    return () => {
      attempts.push(name);
      throw new Error("Forbidden during offline replay: " + name);
    };
  }
  for (const api of [dns, dns.promises, dns.Resolver.prototype, dns.promises.Resolver.prototype]) {
    for (const key of Object.getOwnPropertyNames(api)) {
      if (/^(lookup|resolve|reverse)/.test(key)) api[key] = deny("dns");
    }
  }
  net.Socket.prototype.connect = deny("socket");
  dgram.createSocket = deny("socket");
  globalThis.fetch = deny("fetch");
  for (const key of ["spawn", "spawnSync", "exec", "execSync", "execFile", "execFileSync", "fork"]) {
    childProcess[key] = deny("child");
  }
  syncBuiltinESMExports();
  return attempts;
}

export function probe(attempts, denied = "acceptance") {
  // Invalid inputs cannot start a real request even if a guard is accidentally removed.
  for (const [name, run] of [
    ["dns", () => dns.promises.lookup()], ["socket", () => new net.Socket().connect()],
    ["fetch", () => fetch()], ["child", () => childProcess.execFile()],
  ]) {
    try { run(); } catch { /* Check the guard's own record below. */ }
    if (attempts.pop() !== name) throw new Error("Guard did not intercept " + name);
  }
  for (const path of [resolve(homedir(), "synthetic.json"), resolve("server/espa/fixtures/web", denied, ".probe")]) {
    try { readFileSync(path); } catch (error) {
      if (error.code === "ERR_ACCESS_DENIED") continue;
      throw error;
    }
    throw new Error("Unexpected filesystem permission");
  }
}
