// SPDX-License-Identifier: MIT
import { spawnSync } from "node:child_process";
import { closeSync, mkdtempSync, openSync, rmdirSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { sha256 } from "./fixtures/web/model.mjs";
import { prefix, read, root, seal } from "./web-replay/candidate-v1.mjs";
import { evaluator, regressions } from "./web-replay/release-v1.mjs";

function independent(identity) {
  const home = mkdtempSync(join(tmpdir(), "espa-web-acceptance-"));
  const allowed = [
    "server/espa/web-replay", "macos/agent", "macos/tools", "macos/lumi", "server/shared/model-protocol.mjs",
    prefix + "-evaluator.json", ...["acceptance", "model.mjs", "pdf.mjs", "search.mjs"].map(f => "server/espa/fixtures/web/" + f),
  ];
  try {
    const child = spawnSync(process.execPath, [
      "--permission", ...allowed.map(f => "--allow-fs-read=" + resolve(root, f)),
      "server/espa/web-replay/acceptance-worker.mjs", identity.evaluator,
    ], { cwd: root, timeout: 60000, maxBuffer: 8 * 1024 * 1024, encoding: "utf8",
      env: { HOME: home, TMPDIR: home, TZ: "UTC", DAPA_BAIDU_SEARCH_API_KEY: "offline-fixture" } });
    if (child.status !== 0) {
      process.stderr.write(child.stderr ?? "");
      return { ...identity, workerFailure: child.error?.code ?? child.signal ?? child.status };
    }
    return { ...identity, ...JSON.parse(child.stdout) };
  } finally {
    rmdirSync(home);
  }
}

function acceptance(first) {
  const identity = evaluator();
  const reference = JSON.parse(read(prefix + "-regressions.json"));
  if (reference.evaluator !== identity.evaluator || reference.candidate !== identity.candidate ||
      !reference.development.summary.passed || !reference.topics.summary.passed) throw Error("Run regressions first");
  const file = prefix + ".json";
  if (!first) {
    const previous = JSON.parse(read(file));
    if (previous.evaluator !== identity.evaluator || previous.candidate !== identity.candidate ||
        !previous.summary) throw Error("No complete first report for this candidate");
  }
  // Reserve the archive before reading the split, even if the worker fails.
  const fd = first ? openSync(resolve(root, file), "wx") : null;
  let report;
  try {
    report = independent(identity);
    const raw = JSON.stringify(report) + "\n";
    if (first) writeFileSync(fd, raw);
    if (raw !== read(file)) throw Error("Replay differs from the first independent result");
    evaluator();
    console.log(sha256(raw), JSON.stringify(report.summary ?? report));
  } finally {
    if (first) closeSync(fd);
  }
  if (!report.summary?.passed) process.exitCode = 1;
}

const mode = process.argv.length === 3 && process.argv[2];
if (mode === "--freeze-evaluator") console.log(evaluator(true));
else if (mode === "--check") console.log(evaluator());
else if (mode === "--regressions" || mode === "--verify-regressions") {
  console.log(seal(prefix + "-regressions.json", regressions(), mode === "--regressions"));
} else if (mode === "--first" || mode === "--verify") acceptance(mode === "--first");
else throw Error("Usage: web-acceptance.mjs --freeze-evaluator|--check|--regressions|--verify-regressions|--first|--verify");
