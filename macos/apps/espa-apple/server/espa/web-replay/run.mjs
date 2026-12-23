// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import { mock } from "node:test";
import { performance } from "node:perf_hooks";
import { callTool, tools } from "../../../macos/tools/web-tools.mjs";
import { webTraffic } from "../../../macos/agent/chat.mjs";
import { fingerprint, sha256, version } from "../fixtures/web/model.mjs";
import { scoreSearch } from "./ranking.mjs";
import { scoreReading } from "./reading.mjs";
import { exchange } from "./transport.mjs";
import { render, summarize } from "./report.mjs";

const read = name => readFileSync(new URL(name, import.meta.url), "utf8");
const registry = new Map(tools.map(tool => [tool.name, tool.inputSchema.properties]));

function validate(development) {
  const file = read("../fixtures/web/development/manifest.sha256");
  if (development.length !== 80 || !development.every(row => row.split === "development") ||
      development.map(row => row.id + " " + fingerprint(row) + "\n").join("") !== file) {
    throw new Error("Frozen development inputs or annotations changed");
  }
  return { version, split: "development", manifest: sha256(file), ...toolIdentity() };
}

function toolIdentity() {
  const modules = ["web-tools", "web/contracts", "web/providers", "web/search-apis", "web/search", "web/transport",
    "web/time-window",
    "web/candidates", "web/identity", "web/rank", "web/document-request", "web/excerpts",
    "web/parse-document", "web/pdf", "web/reader", "web/find", "web/focus", "web/passages", "web/compute", "web/worker"];
  const hashes = Object.fromEntries(modules.map(name => [name, sha256(read("../../../macos/tools/" + name + ".mjs"))]));
  return { modules: hashes,
    tool: fingerprint(hashes), consumer: sha256(read("../../../macos/agent/chat.mjs")) };
}

function observed(step, response, score) {
  const { result, error } = response;
  if (error) return error === "AbortError" ? "cancelled" : "exception";
  if (!result) return "unavailable";
  if (result.web?.version === 1 && result.web.operation === step.operation) {
    const { outcome, matches } = result.web.execution;
    return outcome === "completed" ? matches : outcome;
  }
  if (result.isError) return "failed";
  if (step.operation === "web_search") {
    if (score.displayed.length) return "hits";
    return result.text.includes("没有找到“") ? "empty" : "unrecognized";
  }
  return score.kind === "body" ? "hits" : score.kind;
}

// The legacy result cannot substantiate a structured reason, even when the broad status is correct.
function reason(text) {
  if (/不能读取本机或局域网地址|不支持该端口/.test(text)) return "blocked";
  if (text.includes("页面没有可读文本")) return "empty_body";
  if (text.includes("不是网页")) return "unsupported_type";
  if (text.includes("无法解析域名")) return "dns_error";
  if (text.includes("请提供搜索关键词")) return "invalid_input";
  return null;
}

function measureTraffic(step, trace, text, issues) {
  const delivered = trace.events.filter(e => e.type === "response").map(e => ({
    site: new URL(step.requests[e.route].url).hostname, sent: e.sent, received: e.received,
  }));
  const visible = webTraffic(text);
  const keys = rows => rows.map(r => [r.site, r.sent, r.received].join("/")).sort();
  if (JSON.stringify(keys(visible)) !== JSON.stringify(keys(delivered))) issues.add("traffic_mismatch");
  if (visible.some(r => step.forbiddenMetrics?.includes(r.site))) issues.add("forged_traffic");
  if (step.operation === "web_search" && step.expect.matches === "empty" &&
      visible.some(r => r.result === "失败")) issues.add("empty_marked_failed");
  return { count: visible.length, sent: visible.reduce((n, r) => n + r.sent, 0),
    received: visible.reduce((n, r) => n + r.received, 0) };
}

function analyze(row, step, response, timing) {
  const { result, error, servedRoutes, trace } = response;
  const { operation, args, expect } = step;
  const { outcome, matches, coverage, reasons, isError } = expect;
  const target = outcome === "completed" ? matches : outcome;
  const text = result?.text ?? "";
  const search = operation === "web_search";
  const score = search ? scoreSearch(row, step, text, servedRoutes) : scoreReading(step, result, servedRoutes);
  const actual = observed(step, response, score);
  const issues = new Set([...response.issues, ...score.issues]);
  const unsupported = new Set(score.unsupported);
  const properties = registry.get(operation);
  if (!properties) unsupported.add(operation);
  else for (const key of Object.keys(args)) if (!Object.hasOwn(properties, key)) unsupported.add(key);
  if (step.saveAs && !result?.web?.evidence?.documents?.[0]?.snapshot_id) unsupported.add("snapshot_id");
  if (step.context?.allows === false && operation === "web_search" && !result?.web) unsupported.add("authorization_context");
  const traffic = measureTraffic(step, trace, text, issues);
  const interrupted = error === "AbortError";
  if (properties && actual !== target) {
    issues.add(actual === "empty" && target === "failed" ? "failure_as_empty" : "status_mismatch");
  }
  if (result && Boolean(result.isError) !== isError) issues.add("error_flag_mismatch");
  if (error && !interrupted) issues.add("unexpected_exception");
  if (search && expect.forbidden.some(value => text.includes(value))) issues.add("forbidden_output");
  if (step.context?.allows === false && trace.requests) issues.add("denied_request");
  if (trace.aborted && !interrupted && !result?.isError) issues.add("cancel_ignored");
  const chars = [...text].length;
  if (chars > row.budget.outputChars) issues.add("output_over_budget");
  if (reasons.includes("too_large") && text.includes("HTTP 200")) issues.add("size_as_http_200");
  const output = {
    state: actual, isError: result?.isError ?? null, exception: error, structured: Boolean(result?.web),
    reasonHint: result?.web?.version === 1 ? result.web.execution.reasons[0] ?? null :
      actual === "failed" || actual === "empty" ? reason(text) : null,
    chars, bytes: Buffer.byteLength(text), hash: result ? sha256(text) : null,
  };
  const material = expect.required[0];
  const location = material && {
    url: material.url, sha256: material.sha256,
    ranges: expect.required.map(({ page, start, end }) => ({ page, start, end })),
  };
  return {
    operation, target: { state: target, coverage, reasons, isError, requests: step.requests.length,
      dns: step.dns.length, location },
    output, traffic, trace, ...(timing !== undefined && { wallMs: timing }),
    [search ? "search" : "reading"]: score, issues: [...issues], unsupported: [...unsupported],
  };
}

async function replay(row, measured) {
  process.env.TZ = row.timezone;
  const steps = [];
  let time = Date.parse(row.clock);
  for (const [index, step] of row.steps.entries()) {
    if (row.independentSteps) time = Date.parse(row.clock);
    const start = time;
    const runId = row.independentSteps ? row.id + "-" + index : row.id;
    const context = { workspaceId: "offline-" + row.id, conversationId: row.id, runId,
      callId: "step-" + index, botId: step.context?.botId, allows: step.context?.allows ?? true,
      budget: { ...row.budget }, deadline: start + row.budget.deadlineMsPerCall, timezone: row.timezone };
    mock.timers.enable({ apis: ["Date"], now: start });
    try {
      const before = performance.now();
      const response = await exchange(step, row.budget, deps => {
        // A nonexistent snapshot cannot be replaced by a fixture alias or a synthetic denial.
        if (!registry.has(step.operation)) return null;
        // Keep the compatibility probe on the advertised schema. Score unsupported fields separately.
        const args = Object.fromEntries(Object.entries(step.args).filter(([k]) => Object.hasOwn(registry.get(step.operation), k)));
        return callTool(step.operation, structuredClone(args), {
          ...deps, context, baiduKey: "offline-fixture", first: step.first?.slice(), fallback: step.fallback?.slice(),
        });
      }, ms => mock.timers.setTime(start + ms));
      const duration = performance.now() - before;
      steps.push(analyze(row, step, response, measured ? duration : undefined));
      time += response.trace.elapsedMs;
    } finally {
      mock.timers.reset();
    }
  }
  return { id: row.id, topic: row.topic, inputHash: fingerprint(row), clock: row.clock, timezone: row.timezone,
    budget: row.budget, steps };
}

export async function run(argv) {
  const measured = argv.includes("--timing");
  const json = argv.includes("--json");
  const args = argv.filter(a => a !== "--json" && a !== "--timing");
  const topics = args.includes("--topics-v1");
  if (topics && (args.length !== 1 || measured)) throw Error("Usage: --topics-v1 [--json] (full topic split only)");
  const development = topics ? null : (await import("../fixtures/web/development/index.mjs")).default;
  const baseline = topics ? { split: "topics", ...toolIdentity() } : validate(development);
  const commands = new Map([
    ["--topics-v1", async () => (await import("./topics-v1.mjs")).runTopicsV1()],
    ["--runtime-v1", async () => (await import("./reliability-v1.mjs")).runReliabilityV1({ timing: measured })],
    ["--cancellation-v1", async () => (await import("./cancellation-v1.mjs")).runCancellationV1()],
    ["--search-v1", async () => (await import("./search-v1.mjs")).runSearchV1()],
    ["--fetch-v1", async () => (await import("./fetch-v1.mjs")).runFetchV1({ timing: measured })],
    ["--find-v1", async () => (await import("./find-v1.mjs")).runFindV1({ timing: measured })],
    ["--evidence-v1", async () => (await import("./evidence-v1.mjs")).runEvidenceV1()],
  ]);
  const [flag] = args;
  if (args.length === 1 && commands.has(flag) && (!measured || ["--fetch-v1", "--find-v1", "--runtime-v1"].includes(flag))) {
    const report = await commands.get(flag)();
    if (!report.summary.passed) process.exitCode = 1;
    const policy = JSON.parse(read("./policy-v1.json"));
    const evaluation = { contract: policy.contract, scoring: policy.scoring, policy: policy.policy,
      policyHash: sha256(read("./policy-v1.json")), scorer: sha256(read("./" + flag.slice(2) + ".mjs")),
      ...(flag === "--search-v1" ? { ranking: sha256(read("./ranking.mjs")), quality: sha256(read("./quality.mjs")) } :
        { parsers: ["document-1", "pdf-1"] }) };
    if (flag === "--topics-v1") {
      const { policy } = await import("../fixtures/web/topics-v1.mjs");
      baseline.version = policy.version;
      baseline.manifest = sha256(read("../fixtures/web/topics-v1.sha256"));
      baseline.modules["web/topics"] = sha256(read("../../../macos/tools/web/topics.mjs"));
      baseline.genericTool = baseline.tool;
      baseline.tool = fingerprint(baseline.modules);
      evaluation.scoring = policy.scoring;
      evaluation.topics = {
        policy: fingerprint(policy), transport: sha256(read("./transport.mjs")),
        generic: sha256(read("./topic-generic.mjs")), legacy: sha256(read("./topic-legacy.mjs")),
        providers: Object.fromEntries(["daily-news", "public-web-search"].map(name =>
          [name, sha256(read("../../shared/" + name + ".mjs"))])),
      };
    }
    if (flag === "--evidence-v1") {
      evaluation.scorers = Object.fromEntries(["fetch", "find", "long"].map(name =>
        [name, sha256(read("./" + name + "-v1.mjs"))]));
    }
    if (flag === "--runtime-v1") {
      evaluation.dependencies = Object.fromEntries(["reliability-v1", "search-v1", "evidence-v1", "fetch-v1",
        "find-v1", "long-v1", "quality", "ranking", "transport"].map(name => [name, sha256(read("./" + name + ".mjs"))]));
      if (measured) {
        JSON.stringify({ baseline, evaluation, ...report });
        report.peakRssKiB = process.resourceUsage().maxRSS;
      }
    }
    return JSON.stringify(json ? { baseline, evaluation, ...report } : report.summary, null, json ? 0 : 2) + "\n";
  }
  const selected = args.length ? development.filter(row => row.id === args[1]) : development;
  if (!selected.length || (args.length && (args.length !== 2 || args[0] !== "--case"))) {
    throw new Error("Usage: node server/espa/web-replay.mjs [--search-v1 | --fetch-v1 | --find-v1 | --evidence-v1 | --runtime-v1 | --cancellation-v1 | --topics-v1 | --case CN01] [--json] [--timing] (development only)");
  }
  const cases = [];
  for (const row of selected) cases.push(await replay(row, measured));
  const report = { baseline, summary: summarize(cases), cases };
  if (measured) report.peakRssKiB = process.resourceUsage().maxRSS;
  return json ? JSON.stringify(report) + "\n" : render(report);
}
