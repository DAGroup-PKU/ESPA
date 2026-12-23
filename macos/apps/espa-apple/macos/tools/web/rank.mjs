// SPDX-License-Identifier: MIT
const common = new Set("a an and are as at by did do does for from how in is it of on or the to was what when where which who with".split(" "));
const han = /^\p{Script=Han}/u;
const words = /[\p{Script=Han}]+|[[\p{Letter}\p{Number}]--\p{Script=Han}]+(?:[._\-][[\p{Letter}\p{Number}]--\p{Script=Han}]+)*/gv;
const directions = [
  ["导入", "导出"], ["编码", "解码"], ["上传", "下载"], ["加密", "解密"], ["发送", "接收"],
  ["import", "export"], ["encode", "decode"], ["upload", "download"], ["encrypt", "decrypt"], ["send", "receive"],
];
const translations = /译本|翻译自|译自|translated from|edition of|translation of/i;
const documentTypes = [
  [/弃用|迁移|升级|breaking changes?|deprecat|migration/i, /变更记录|迁移指南|升级指南|发行说明|changelog|migration|release notes/i,
    /故障排查|失败排查|报错|troubleshooting|workaround/i],
  [/兼容|支持哪些|系统要求|compatib|system requirements/i, /兼容表|功能矩阵|平台支持|compatibility|system requirements/i],
  [/实测|复测|跑分|基准测试|benchmark|measured|measurement/i, /实验室|复测|基准|测试报告|测试日志|原始数据|benchmark|test results|measurements/i,
    /演示|预告|预测|估算|demo|preview|estimate/i],
  [/上限|最多|限额|配额|最大|quota|maximum|\blimits?\b/i, /容量表|限额|限制|上限|配额|quota|\blimits?\b/i],
  [/命令|参数|配置|configuration|command|parameter/i, /命令参考|参数表|配置参考|手册|reference|manual/i],
  [/实况|现场|当日|结果|决赛|actual|results?/i, /实录|现场|实况|结果|results?|report/i, /预告|前瞻|preview/i],
  [/最早|首次|哪一?个?版本|when was|first release/i, /变更记录|发布档案|发行说明|版本历史|changelog|release notes/i],
];
const fold = s => s.normalize("NFKC").toLowerCase();

function tokens(text) {
  const terms = new Map();
  let previous;
  for (const [word] of text.normalize("NFKC").matchAll(words)) {
    if (han.test(word)) {
      let last;
      for (const char of word) {
        if (!/[的是在了和与中有从到]/.test(char)) terms.set(char, 0.18);
        if (last) terms.set(last + char, 1);
        last = char;
      }
      previous = null;
      continue;
    }
    const key = word.toLowerCase();
    if (common.has(key)) { previous = null; continue; }
    const stem = key.replace(/(?<=[a-z]{3})s$/, "");
    terms.set(stem, 1.3);
    if (previous) terms.set(previous + " " + stem, 0.6);
    if (/\d/.test(word) && /[a-z_.-]/i.test(word)) terms.set("=" + word, 1.5);
    previous = stem;
  }
  return terms;
}

function queryFeatures(term) {
  const phrases = Array.from(term.matchAll(/"([^"]+)"|“([^”]+)”/g), m => fold(m[1] ?? m[2]).trim()).filter(Boolean);
  const date = /\b(\d{4})(?:\s*年\s*|[-/])(0?[1-9]|1[012])(?:\s*月|\b)/.exec(term);
  const terms = tokens(term), opposites = [];
  for (const [a, b] of directions) {
    if (terms.has(a) !== terms.has(b)) opposites.push(terms.has(a) ? [a, b] : [b, a]);
  }
  return { terms, phrases: new Set(phrases), opposites,
    month: date ? date[1] + "-" + date[2].padStart(2, "0") : null,
    types: documentTypes.filter(([intent]) => intent.test(term)),
    original: /首发|首次发布|不(?:含|要)转载|排除.{0,8}转载|\boriginal publication\b/i.test(term),
    bilingual: /双语|中英文|译本|bilingual|translation/i.test(term),
    newest: /最新|最近|\b(?:latest|newest|recent)\b/i.test(term),
    editions: /转载|\b(?:editions|reprint)\b/i.test(term) };
}

function content(text) {
  const value = text.slice(0, 2048);
  return { text: fold(value), terms: tokens(value) };
}

function relevance(query, title, excerpt) {
  // Count a term once. A repeated snippet or a keyword-stuffed title should not buy more votes.
  let score = 0;
  if (query.terms.size <= title.terms.size + excerpt.terms.size) {
    for (const [term, weight] of query.terms) {
      if (title.terms.has(term)) score += weight;
      else if (excerpt.terms.has(term)) score += weight * 0.6;
    }
  } else {
    for (const term of title.terms.keys()) score += query.terms.get(term) ?? 0;
    for (const term of excerpt.terms.keys()) {
      if (!title.terms.has(term)) score += (query.terms.get(term) ?? 0) * 0.6;
    }
  }
  for (const phrase of query.phrases) {
    if (title.text.includes(phrase) || excerpt.text.includes(phrase)) score += 2;
  }
  const contains = pattern => pattern.test(title.text) || pattern.test(excerpt.text);
  if (score >= 1) {
    if (query.types.some(([, type]) => contains(type))) score += 3;
    else if (query.types.some(([, , contrary]) => contrary?.test(title.text))) score *= 0.5;
  }
  if (query.bilingual && contains(translations)) score += 1;
  if (query.original && contains(/转载|转刊|reprint|republished/i)) score *= 0.3;
  for (const [want, other] of query.opposites) {
    if (title.terms.has(other) && !title.terms.has(want) && !excerpt.terms.has(want)) score *= 0.35;
  }
  return score;
}

function candidate(source, features, input, month) {
  const host = new URL(source.url).hostname.replace(/\.$/, "");
  const preferred = input.preferred_domains?.some(d => host === d || host.endsWith("." + d));
  const contentByText = new Map(), byQuery = new Map();
  function parse(text) {
    if (!contentByText.has(text)) contentByText.set(text, content(text));
    return contentByText.get(text);
  }
  for (const origin of source.origins) {
    const id = origin.query_id;
    if (!byQuery.has(id)) byQuery.set(id, { best: 0, ranks: new Map() });
    const match = byQuery.get(id);
    // The earliest listing owns this feed's vote, including its actual title and snippet.
    if (match.ranks.has(origin.provider)) continue;
    match.ranks.set(origin.provider, origin.rank);
    const query = features.get(id);
    const title = parse(origin.title ?? source.title), excerpt = parse(origin.snippet);
    let score = relevance(query, title, excerpt);
    if (query.month && source.date_precision === "instant" &&
        query.month === month.format(Date.parse(source.published_at))) score += Math.min(score, 3);
    if (query.newest && input.from !== undefined) {
      score += 0.5 * (Date.parse(source.published_at) - input.from) / (input.before - input.from);
    }
    if (!match.origin || score > match.best) {
      match.best = score;
      match.origin = origin;
    }
  }
  let best;
  for (const [id, match] of byQuery) {
    match.score = match.best + (preferred ? 0.6 : 0);
    for (const rank of match.ranks.values()) match.score += 1 / (3 + rank);
    if (!best || match.score > best.score) best = { id, score: match.score };
  }
  return { source, host, byQuery, best };
}

// The first origin supplies the visible title, URL and excerpt. Preserve the other feeds verbatim.
function representative({ source, byQuery, best }, id = best.id) {
  const { origin } = byQuery.get(id);
  if (source.origins[0] === origin) return source;
  const title = origin.title ?? source.title;
  if (title !== source.title) {
    for (const hit of source.origins) hit.title ??= source.title;
  }
  source.origins.splice(source.origins.indexOf(origin), 1);
  source.origins.unshift(origin);
  source.url = origin.url;
  source.title = title;
  return source;
}

export function rankSources(sources, input, queries, timezone) {
  const features = new Map();
  for (const q of queries) {
    if (!q.alias_of) features.set(q.query_id, queryFeatures(input.terms[q.input_index]));
  }
  const editions = [...features.values()].some(q => (q.bilingual || q.editions) && !q.original);
  const month = [...features.values()].some(q => q.month) &&
    new Intl.DateTimeFormat("sv-SE", { timeZone: timezone, year: "numeric", month: "2-digit" });
  const remaining = sources.map(s => candidate(s, features, input, month));
  const covered = new Set(), groups = new Set(), hosts = new Set();
  const ranked = [];
  // Reserve early positions for uncovered queries. Keep plan order as the final tie breaker.
  while (remaining.length && ranked.length < input.limit) {
    let winner, gain = -Infinity, coversNew = false;
    for (const [i, entry] of remaining.entries()) {
      let fresh;
      for (const [id, { score }] of entry.byQuery) {
        if (!covered.has(id) && (!fresh || score > fresh.score)) fresh = { id, score };
      }
      const novel = !!fresh;
      const { id, score } = fresh ?? entry.best;
      let value = score;
      if (!editions && groups.has(entry.source.content_group_id)) value *= 0.25;
      if (hosts.has(entry.host)) value -= 0.15;
      if (novel && !coversNew || novel === coversNew && value > gain) {
        winner = { i, id };
        gain = value;
        coversNew = novel;
      }
    }
    const [entry] = remaining.splice(winner.i, 1);
    ranked.push(representative(entry, winner.id));
    groups.add(entry.source.content_group_id);
    hosts.add(entry.host);
    covered.add(winner.id);
    // A syndicated match in multiple lists does not by itself satisfy each query.
    for (const [id, { score }] of entry.byQuery) {
      if (!remaining.some(other => other.byQuery.get(id)?.score > score)) covered.add(id);
    }
  }
  return ranked.concat(remaining.sort((a, b) => b.best.score - a.best.score).map(c => representative(c)));
}
