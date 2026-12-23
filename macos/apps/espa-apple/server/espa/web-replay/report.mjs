// SPDX-License-Identifier: MIT
const total = (items, value) => items.reduce((n, item) => n + value(item), 0);
const fraction = (n, d) => d ? n / d : null;
const mean = values => fraction(total(values, n => n), values.length);
const unique = values => [...new Set(values)];
function tally(values) {
  const counts = {};
  for (const value of values) counts[value] = (counts[value] ?? 0) + 1;
  return counts;
}

function latency(values) {
  const sorted = values.toSorted((a, b) => a - b);
  const at = p => sorted[Math.ceil(values.length * p) - 1] ?? null;
  return { n: values.length, p50: at(0.5), p95: at(0.95) };
}

function ranking(scores) {
  const metrics = {};
  for (const k of [3, 6]) {
    const rows = scores.flatMap(s => s.at[k] ?? []);
    metrics[k] = { n: rows.length, recall: mean(rows.map(r => r.recall)),
      precision: mean(rows.map(r => r.precision)), ndcg: mean(rows.map(r => r.ndcg)) };
  }
  return {
    n: scores.length, poolRecall: mean(scores.map(s => s.poolRecall)), at: metrics,
    coveredGroups: total(scores, s => s.coveredGroups), directGroups: total(scores, s => s.directGroups),
  };
}

function evidence(cases) {
  const perCase = cases.map(row => {
    const readings = row.steps.flatMap(s => s.reading ?? []);
    return { required: total(readings, r => r.required), retained: total(readings, r => r.retained) };
  }).filter(r => r.required);
  const steps = cases.flatMap(row => row.steps).filter(s => s.reading?.required);
  return {
    cases: perCase.length, macroRecall: mean(perCase.map(r => r.retained / r.required)),
    steps: steps.length, complete: steps.filter(s => !s.reading.missing.length).length,
    required: total(perCase, r => r.required), retained: total(perCase, r => r.retained),
  };
}

function quality(cases) {
  const searches = cases.flatMap(row => row.steps.flatMap(s => s.search ?? []));
  const dates = searches.flatMap(s => s.dates ?? []);
  const negative = cases.map(row => row.steps.filter(s => s.target.state !== "hits")).filter(group => group.length);
  const matches = group => group.filter(s => s.output.state === s.target.state).length;
  return {
    regular: ranking(searches.filter(s => s.cohort === "regular")),
    small: ranking(searches.filter(s => s.cohort === "small")),
    excluded: tally(searches.flatMap(s => s.displayed.map(d => d.excludedBy).filter(Boolean))),
    dates: { n: dates.length, valid: total(dates, d => d.valid), total: total(dates, d => d.total),
      windowDays: tally(searches.flatMap(s => s.displayed.map(d => d.windowDay).filter(Boolean))),
      macro: mean(dates.map(d => d.ratio).filter(x => x !== null)) },
    evidence: evidence(cases),
    nonPositive: { cases: negative.length, steps: negative.flat().length, stateMatches: matches(negative.flat()),
      macro: mean(negative.map(group => matches(group) / group.length)) },
  };
}

export function summarize(cases) {
  const steps = cases.flatMap(row => row.steps);
  const executed = steps.filter(s => s.output.state !== "unavailable");
  const groups = Object.groupBy(cases, row => row.id.slice(0, -2));
  const timing = {};
  for (const operation of ["web_search", "web_fetch"]) {
    const calls = executed.filter(s => s.operation === operation);
    timing[operation] = { simulatedMs: latency(calls.map(s => s.trace.elapsedMs)) };
    if (calls[0]?.wallMs !== undefined) timing[operation].wallMs = latency(calls.map(s => s.wallMs));
  }
  return {
    cases: cases.length, steps: steps.length, invoked: executed.length, operations: tally(executed.map(s => s.operation)),
    structured: executed.filter(s => s.output.structured).length,
    ...quality(cases),
    groups: Object.fromEntries(Object.entries(groups).map(([name, rows]) => [name, quality(rows)])),
    issues: tally(steps.flatMap(s => s.issues)), unsupported: tally(steps.flatMap(s => s.unsupported)),
    transport: {
      expectedRequests: total(steps, s => s.target.requests), attempts: total(steps, s => s.trace.requests),
      delivered: total(steps, s => s.trace.events.filter(e => e.type === "response").length),
      expectedDns: total(steps, s => s.target.dns), dns: total(steps, s => s.trace.dns),
      sent: total(steps, s => s.trace.sent), received: total(steps, s => s.trace.received),
      displayed: total(steps, s => s.traffic.count), displayedSent: total(steps, s => s.traffic.sent),
      displayedReceived: total(steps, s => s.traffic.received),
      maxConcurrency: Math.max(...steps.map(s => s.trace.peakConcurrency)),
    },
    output: { chars: total(steps, s => s.output.chars), bytes: total(steps, s => s.output.bytes) }, timing,
  };
}

const percent = n => n === null ? "—" : (100 * n).toFixed(1) + "%";
const labels = { hits: "有内容", empty: "空", failed: "失败", cancelled: "取消",
  unavailable: "未执行", exception: "异常", unrecognized: "未识别" };
const operation = { web_search: "搜", web_fetch: "读", find_in_page: "查" };

function observations(steps) {
  const groups = [];
  for (const s of steps) {
    const expected = s.target.state, actual = s.output.state;
    const label = operation[s.operation] + " " + labels[actual] + (expected === actual ? "" : "←" + labels[expected]);
    const prior = groups.at(-1);
    if (prior?.label === label) prior.count++;
    else groups.push({ label, count: 1 });
  }
  return groups.map(g => g.label + (g.count > 1 ? "×" + g.count : "")).join("，");
}

function line(row) {
  const { steps } = row;
  const search = steps.find(s => s.search)?.search;
  const rank = search?.cohort ? [3, 6].map(k => percent(search.at[k]?.recall ?? null)).join(" / ") : "—";
  const ev = evidence([row]);
  const requests = total(steps, s => s.trace.requests) + "/" + total(steps, s => s.target.requests);
  const flags = key => unique(steps.flatMap(s => s[key])).map(k => "`" + k + "`").join(" ") || "—";
  return [row.id + " " + row.topic, observations(steps), rank, ev.required ? ev.retained + "/" + ev.required : "—",
    requests, total(steps, s => s.trace.elapsedMs), flags("issues"), flags("unsupported")].join(" | ");
}

export function render({ baseline, cases, summary: s, peakRssKiB }) {
  const lines = [
    "# 联网 Tool 旧入口开发集逐题回放", "",
    "版本 `" + baseline.version + "`，开发清单 `" + baseline.manifest + "`。",
    "工具 `" + baseline.tool + "`，聊天计量解析 `" + baseline.consumer + "`。", "",
    "共 " + s.cases + " 题，直接调用 " + s.invoked + "/" + s.steps + " 步。必需证据保留 " +
      s.evidence.retained + "/" + s.evidence.required + " 处。所有请求均在内存中模拟。", "",
    "箭头左侧为实测，右侧为目标。搜、读、查分别代表检索、网页读取、页内查找。" +
      "有内容只说明返回了候选或正文。读取按预定网址单独测试。搜索优先读原始 web.execution，其余按文本、错误标志或取消异常判读。", "",
    "此处只传旧工具清单允许的字段，未支持的题设参数另列。批查、硬过滤和来源链的验收请运行 --search-v1。", "",
    "R3 / R6 为每题前 3、6 条的直接来源组召回率。证据和请求分别按保留数/标注数、尝试数/计划数列出。" +
      "模拟毫秒为各步虚拟耗时总和，包含并行调度。空栏表示无适用项或未观察到该类差异。", "",
    "| 题目 | 操作与状态 | R3 / R6 | 证据 | 请求 | 模拟毫秒 | 观察到的差异 | 未支持项 |",
    "| --- | --- | --- | ---: | ---: | ---: | --- | --- |",
    ...cases.map(row => "| " + line(row) + " |"),
  ];
  if (peakRssKiB) lines.push("", "本次进程峰值 RSS 为 " + peakRssKiB + " KiB。", "",
    ...Object.entries(s.timing).filter(([, t]) => t.wallMs).map(([name, t]) =>
      name + " 墙钟耗时 P50 / P95 为 " + t.wallMs.p50.toFixed(3) + " / " + t.wallMs.p95.toFixed(3) + " ms。"));
  return lines.join("\n") + "\n";
}
