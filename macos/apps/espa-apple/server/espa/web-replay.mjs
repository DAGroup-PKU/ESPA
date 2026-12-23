// SPDX-License-Identifier: MIT
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const root = resolve(import.meta.dirname, "../..");
const home = mkdtempSync(join(tmpdir(), "espa-web-replay-"));
const topicFiles = ["server/shared/daily-news.mjs", "server/shared/public-web-search.mjs",
  "server/espa/fixtures/web/topics-v1.mjs", "server/espa/fixtures/web/topics-v1.sha256"];
const developmentFiles = [
  "docs/verification/macos-web-tool-phase-0-3.json", "docs/verification/macos-web-tool-phase-1.json",
  ...[2, "7-1-fetch", "7-1-evidence"].map(i => "docs/verification/macos-web-tool-phase-" + i + ".json"),
  ...["development", "long-v1.mjs", "long-v1.sha256", "phase-0-1.mjs", "pdf.mjs", "search.mjs"]
    .map(file => "server/espa/fixtures/web/" + file),
];
const allowed = [
  "server/espa/web-replay", "server/shared/model-protocol.mjs", "macos/agent", "macos/tools", "macos/lumi",
  "server/espa/fixtures/web/model.mjs", ...(process.argv.includes("--topics-v1") ? topicFiles : developmentFiles),
];

try {
  const child = spawnSync(process.execPath, [
    "--permission", ...allowed.map(path => "--allow-fs-read=" + resolve(root, path)),
    "server/espa/web-replay/main.mjs", ...process.argv.slice(2),
  ], {
    cwd: root, stdio: ["ignore", "inherit", "inherit"], timeout: 60000,
    env: { HOME: home, TMPDIR: home, TZ: "UTC", DAPA_BAIDU_SEARCH_API_KEY: "offline-fixture" },
  });
  if (child.error) throw child.error;
  process.exitCode = child.status ?? 1;
} finally {
  rmdirSync(home);
}
