// SPDX-License-Identifier: MIT
import { fork } from "node:child_process";

// A permission-restricted replay cannot create children. Its inputs still obey the same byte caps.
export function isolate(bytes, rows = 0) {
  return (bytes > 128 * 1024 || rows > 256) && process.permission?.has("child") !== false;
}

export function compute(task, data, { signal, onCompute }, end) {
  if (signal.aborted) return { reason: "cancelled" };
  if (Date.now() >= end) return { reason: "timeout" };
  return new Promise(resolve => {
    let child;
    try {
      child = fork(new URL("./worker.mjs", import.meta.url), [], {
        env: {}, execArgv: ["--permission", "--allow-fs-read=" + import.meta.dirname, "--max-old-space-size=128"],
        serialization: "advanced", stdio: ["ignore", "ignore", "ignore", "ipc"], windowsHide: true,
      });
    } catch { return resolve({ reason: "parse_error" }); }
    let reason, result, peakRssKiB = null;
    const stop = cause => {
      if (reason) return;
      reason = cause;
      if (child.pid && child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
    };
    const cancel = () => stop("cancelled");
    const failed = () => stop("parse_error");
    signal.addEventListener("abort", cancel, { once: true });
    const timer = setTimeout(() => stop("timeout"), Math.max(0, end - Date.now()));
    child.on("error", failed);
    child.on("message", message => {
      peakRssKiB = message.peakRssKiB;
      if (reason) return;
      if (message.event === "started") onCompute?.({ event: "started", task, pid: child.pid, peakRssKiB });
      if (message.event === "done") result = message.result;
    });
    // Wait for the process and IPC channel to close, including when the final packet races an abort.
    child.once("close", (exitCode, exitSignal) => {
      clearTimeout(timer);
      signal.removeEventListener("abort", cancel);
      onCompute?.({ event: "closed", task, pid: child.pid, peakRssKiB, exitCode, exitSignal });
      if (signal.aborted) reason = "cancelled";
      else if (Date.now() >= end) reason = "timeout";
      if (exitCode !== 0 || !result) reason ??= "parse_error";
      resolve(reason ? { reason } : result);
    });
    try { child.send({ task, data }, error => { if (error) failed(); }); }
    catch { failed(); }
  });
}
