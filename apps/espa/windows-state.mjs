// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { execFileSync } from "node:child_process";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export function checkWindowsState(path, { file = false } = {}) {
  const shell = join(process.env.SystemRoot, "System32/WindowsPowerShell/v1.0/powershell.exe");
  const script = fileURLToPath(new URL("./windows-state.ps1", import.meta.url));
  execFileSync(shell, ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
    "-File", script, "-Directory", resolve(path), ...(file ? ["-CheckFile"] : [])],
    { windowsHide: true, timeout: 10000, stdio: "pipe" });
}
