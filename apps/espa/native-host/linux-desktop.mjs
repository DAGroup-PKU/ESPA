// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { execFile } from "node:child_process";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";

const desktopHelper = fileURLToPath(new URL("./linux_desktop.py", import.meta.url));
export function runLinuxDesktop(_script, data, signal, onSubmitted) {
  return new Promise((resolve, reject) => {
    const timeout = data.name === "wechat_send_message" ? 180000 + (data.files?.length || 0) * 60000 : 120000;
    const child = execFile("/usr/bin/python3", ["-E", "-s", desktopHelper],
      { signal, timeout, maxBuffer: 512 * 1024 }, (error, stdout) => {
        if (error) return reject(error);
        try { resolve(JSON.parse(stdout)); } catch (parseError) { reject(parseError); }
      });
    if (onSubmitted) createInterface({input:child.stderr}).on("line", line => {
      const match = /^ESPA_WECHAT_SUBMITTED (\d+)$/.exec(line);
      if (match) onSubmitted(Number(match[1]));
    });
    child.stdin.on("error", () => {});
    child.stdin.end(JSON.stringify(data));
  });
}
