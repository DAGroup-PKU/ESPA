// SPDX-License-Identifier: MIT
import { qualifier } from "../tools/web/excerpts.mjs";
import { requestedItems, requestedRepositories } from "./chat-plan.mjs";

export function isContextRanking(question) {
  return /github/i.test(question) && /stars?|星标|星数/i.test(question) &&
    /最[高多]|第一|榜首|\b(?:most|highest|top)\b/i.test(question) && requestedItems(question) <= 1;
}

const order = /^(?:github (?:repo(?:s|sitory|sitories)? by stars|stars? (?:ranking|leaderboard)|星标排行(?:榜)?)|most starred github (?:repos|repositories))$/i;
const table = /^(?:rank|#|排名) (?:repository|repo|仓库)( (?:description|描述))? (?:stars?|星标数?)$/i;
const repository = /\b[\w.-]+\/[\w.-]+\b/g;
const amount = /^(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+[kmb万亿]|[kmb万亿])?$/i;
const medals = ["🥇", "🥈", "🥉"];
const explicit = /^(?:GitHub\s*Stars?\s*(?:排名第一的|数最[高多]的)(?:仓库|项目)?是|GitHub's most starred (?:repo|repository) is)\s*([\w.-]+\/[\w.-]+)(?:\s*[，,]\s*共| with)\s*([\d.,]+[kmb万亿]?)\s*Stars?[。.]?$/i;

function rankedLine(text, header) {
  const entry = /^(?:(🥇|🥈|🥉)\uFE0F?|#?(\d+)[.)]?|第(\d+)名)\s+([\w.-]+\/[\w.-]+)\s+(.+)$/su.exec(text);
  if (!entry || text.match(repository)?.length !== 1 || /\brank\s*\d|第\d+名/i.test(entry[5])) return;
  const [, medal, number, place, name, tail] = entry;
  const rank = medal ? medals.indexOf(medal) + 1 : Number(number ?? place);
  let stars;
  if (header) {
    const fields = tail.split(/\s+/);
    if (!!header[1] !== (fields.length > 1)) return;
    stars = fields.pop();
    if (fields.some(field => /\d/.test(field))) return;
  } else {
    const field = /(?:^|\s)(?:(?:stars?|星标数?)\s*[:：=]\s*(\S+)|(\S+)\s+stars?)(?:\s+Forks?=\d[\d,]*)?$/i.exec(tail);
    if (!field || /stars?|星标/i.test(tail.slice(0, field.index))) return;
    stars = field[1] ?? field[2];
  }
  if (amount.test(stars)) return { rank, repository: name, stars };
}

// The tool returns either one whole table, or a single row with its own bound header and notes.
function rankedEntries(row) {
  const { unit } = row;
  const sentence = explicit.exec(unit);
  if (sentence && amount.test(sentence[2])) return [{ ...row, rank: 1, repository: sentence[1], stars: sentence[2] }];
  if (!order.test(row.heading)) return [];
  const lines = unit.split("\n");
  if (row.subject != null || row.metric != null || row.value != null) {
    const { rank, subject, metric, value } = row;
    const i = lines.indexOf(row.text);
    const header = /^(?:rank|排名|名次) (?:repository|project|仓库|项目) (stars?)$/i.exec(lines[i - 1]);
    const cells = row.text.split(" | ");
    if (!header || header[1] !== metric || !amount.test(value) || !Number.isSafeInteger(rank) || rank < 1 ||
        !/^[\w.-]+\/[\w.-]+$/.test(subject) || unit.match(repository)?.length !== 1 ||
        cells[0] !== rank + " " + subject || cells.at(-1) !== metric + "=" + value ||
        /\b(?:forks?|stars?|rank)\b|排名|星标|分叉/i.test(cells.slice(1, -1).join(" ")) ||
        lines.some(line => /\bforks?\b|分叉/i.test(line))) return [];
    return [{ ...row, repository: subject, stars: value }];
  }
  const index = lines.findIndex(line => table.test(line));
  if (index < 0) {
    if (!row.card && lines.length > 1) return [];
    const fields = rankedLine(unit);
    return fields ? [{ ...row, ...fields }] : [];
  }
  const entries = [];
  const header = table.exec(lines[index]);
  for (const line of lines.slice(index + 1)) {
    const fields = rankedLine(line, header);
    if (!fields) return [];
    let source = row;
    if (lines.length > index + 2 && fields.rank === 1) {
      if (entries.length || unit !== row.text || index !== 0) return [];
      const text = lines[0] + "\n" + line;
      source = excerpt(row, text, row.locator.start);
    }
    entries.push({ ...source, ...fields });
  }
  return entries;
}

function magnitude(stars) {
  const scale = { k: 1e3, m: 1e6, b: 1e9, 万: 1e4, 亿: 1e8 };
  return Number.parseFloat(stars.replaceAll(",", "")) * (scale[stars.at(-1).toLowerCase()] ?? 1);
}

function restricted(row) {
  const scoped = /\b(?:only includes?|restricted to|filtered by|last (?:week|month|year)|weekly|monthly|excluded?|archived only)\b|筛选|限定|仅限|上周|本周|周榜|月榜|最近|近\d+天/i;
  const stamp = /^(?:as of|(?:last )?updated|截至|更新)[\s:：]*\d{4}[-年/]\d{1,2}[-月/]\d{1,2}日?$/i;
  if (row.disputed || row.unit.split("\n").some(line => limit(line) || scoped.test(line) ||
      /^(?:scope|统计口径|sort(?: by)?|排序)\s*[:：]/i.test(line) && !/[:：]\s*(?:all )?(?:stars?|星标)$/i.test(line) ||
      /^(?:as of|(?:last )?updated|截至|更新)/i.test(line) && !stamp.test(line))) return true;
  for (const [, year, month, day] of row.unit.matchAll(/(\d{4})[-年/](\d{1,2})[-月/](\d{1,2})日?/g)) {
    const stamp = [year, month.padStart(2, "0"), day.padStart(2, "0")].join("-");
    if (stamp !== row.retrievedAt?.slice(0, 10)) return true;
  }
  return false;
}

function rankings(rows) {
  const pages = Map.groupBy(rows.filter(r => r.snapshot && r.unit && !r.search && !r.tag), r => r.snapshot);
  const selected = [];
  for (const page of pages.values()) {
    if (page.some(restricted)) continue;
    const entries = page.flatMap(rankedEntries);
    const [first] = entries;
    if (first?.rank !== 1) continue;
    if (entries.some(e => e.rank !== 1 && magnitude(e.stars) > magnitude(first.stars))) return [];
    if (entries.some(e => e.rank === 1 && (e.repository !== first.repository || e.stars !== first.stars))) return [];
    if (selected.some(e => e.repository !== first.repository || e.stars !== first.stars)) return [];
    selected.push(first);
  }
  return selected;
}

const page = /^\[Page (\d{1,5})\]\r?\n/i;
const end = /[。！？.!?]["'”’)]?$/;
const limit = text => qualifier.test(text) || /^(?:限制|例外|限制条件|restrictions?:|limitations?:|but\b)/i.test(text);
const plain = text => text.replace(/[\p{Cc}\p{Bidi_Control}\u2028\u2029]+/gu, " ").trim()
  .replace(/[\[\]<>*_`\\]/gu, "\\$&");

function excerpt(row, unit, start) {
  const locator = { ...row.locator, start, end: start + [...unit].length };
  return { ...row, text: unit, unit, locator, line: "（原文摘录）" + plain(unit) + "\n" + row.url };
}

// Keep code, tables and unmarked preformatted blocks whole. Within paginated prose every returned span is contiguous.
function paragraphs(row) {
  if (!row.snapshot || row.tag || row.disputed || row.segments || row.unit !== row.text || row.locator?.start !== 0 ||
      !page.test(row.text) || /[\t{}|]|^\s*(?:#|\/\/)/m.test(row.text)) return [row];
  const text = row.text;
  const parts = [...text.matchAll(/\S[^]*?(?=\r?\n[ \t]*\r?\n|$)/g)];
  const output = [];
  let current = 0, offset = 0, points = 0;
  for (let i = 0; i < parts.length; i++) {
    let first = i;
    while (first && limit(parts[first - 1][0])) first--;
    const start = parts[first].index;
    const marker = page.exec(parts[i][0]);
    if (marker) {
      const number = Number(marker[1]);
      if (number !== current + 1) break;
      current = number;
    }
    if (!end.test(parts[i][0])) {
      // Never join arbitrary neighboring blocks or borrow a continuation from a different capture.
      if (!/[,，、]$/.test(parts[i][0]) || Number(page.exec(parts[i + 1]?.[0])?.[1]) !== current + 1 ||
          !end.test(parts[i + 1][0])) continue;
      i++;
      current++;
    }
    while (parts[i + 1] && limit(parts[i + 1][0])) i++;
    if (!end.test(parts[i][0])) continue;
    const stop = parts[i].index + parts[i][0].length;
    const unit = text.slice(start, stop);
    points += [...text.slice(offset, start)].length;
    output.push(excerpt(row, unit, points));
    offset = start;
  }
  return output;
}

// A split preformatted document has one locator per paragraph. Reuse the page
// boundary checks, then map each selected range back to whole, adjacent originals.
function paginatedBlocks(rows) {
  const [first] = rows;
  if (!first.heading || !first.text.includes(first.heading) || !/^\[Page 1\]\r?\n/i.test(first.text)) return;
  if (new Set(rows.map(row => row.id)).size !== rows.length) return;
  const starts = new Map(), ends = new Map();
  let offset = 0;
  for (const [i, row] of rows.entries()) {
    const { locator } = row;
    if (!row.id || row.disputed || row.card || row.segments || row.heading !== first.heading ||
        row.url !== first.url || row.retrievedAt !== first.retrievedAt || locator?.block !== i ||
        locator.start !== 0 || locator.end !== [...row.text].length || locator.page != null) return;
    const before = rows[i - 1]?.text, after = rows[i + 1]?.text;
    const unit = [before && qualifier.test(before) && before, row.text, after && qualifier.test(after) && after];
    if (row.unit !== unit.filter(Boolean).join("\n")) return;
    starts.set(offset, i);
    ends.set(offset + locator.end, i + 1);
    offset += locator.end + 2;
  }
  const text = rows.map(row => row.text).join("\n\n");
  const document = { ...first, text, unit: text };
  const units = [];
  for (const part of paragraphs(document)) {
    if (part === document) return;
    const left = starts.get(part.locator.start), right = ends.get(part.locator.end);
    if (left == null || right == null) return;
    const source = rows.slice(left, right);
    const segments = source.map(({ id, locator }) => ({ id, locator }));
    units.push({ ...part, id: source[0].id, locator: source[0].locator, segments,
      itemBlocks: segments.map(segment => segment.locator.block) });
  }
  return { row: document, units };
}

// Prefer a complete copy only when the shorter capture ends at its page break.
// The surviving units all point to one real receipt. Another origin grants no access to that receipt.
function documentRows(rows) {
  const blocks = [], editions = [];
  for (const [snapshot, group] of Map.groupBy(rows, row => row.snapshot)) {
    if (!snapshot || group.some(row => row.segments) || !group.some(row => !row.tag && page.test(row.text))) {
      blocks.push({ units: group.flatMap(paragraphs) });
      continue;
    }
    // A reviewed find is separate evidence, never a substitute for a missing original block.
    const originals = group.filter(row => !row.tag);
    const distinct = [...new Map(originals.map(row =>
      [JSON.stringify([row.id, row.locator, row.url, row.heading, row.text, row.unit, row.disputed]), row])).values()];
    const [first] = distinct;
    const entry = distinct.length === 1 ? { row: first, units: paragraphs(first) } : paginatedBlocks(distinct);
    // A missing block can be a continuation or a qualification. Never promote the unfinished clause.
    blocks.push(entry ?? { units: distinct.filter(r => r.disputed || !page.test(r.text) && end.test(r.text)) });
    if (originals.length < group.length) blocks.push({ units: group.filter(row => row.tag) });
    if (entry?.units.length >= 2 && first.heading && entry.units[0].text.includes(first.heading) &&
        /\b(?:published|issued|released)[: ]+\d{4}-\d\d-\d\d\b/i.test(entry.units[0].text)) editions.push(entry);
  }
  for (const entry of editions) {
    const { row } = entry;
    const numbers = [...row.text.matchAll(/^\[Page (\d+)\]$/gim)];
    if (numbers.length < 2 || numbers.some((m, i) => Number(m[1]) !== i + 1)) continue;
    const prefix = row.text + "\n\n[Page " + (numbers.length + 1) + "]\n";
    if (editions.some(other => other.row.snapshot !== row.snapshot && other.row.heading === row.heading &&
        other.row.text.startsWith(prefix) && other.units.length > entry.units.length &&
        entry.units.every((unit, i) => other.units[i].text === unit.text))) entry.units = [];
  }
  return blocks.flatMap(entry => entry.units);
}

const segmenter = new Intl.Segmenter("zh", { granularity: "word" });
function relevance(question) {
  const terms = new Set();
  for (const part of segmenter.segment(question.toLowerCase().replace(/https?:\/\/[^\s，。；）]+/gi, ""))) {
    if (part.isWordLike && part.segment.length >= 2) terms.add(part.segment);
    if (terms.size === 24) break;
  }
  const date = /日期|发布|何时|时间|\b(?:date|when)\b/i.test(question);
  const types = /类型|类别|类值|\btypes?\b/i.test(question);
  const repos = !!requestedRepositories(question);
  return row => {
    const text = (row.unit ?? row.text).toLowerCase();
    let score = row.disputed ? 100 : row.search ? -100 : 0;
    for (const term of terms) if (text.includes(term)) score++;
    if (date && /\b(?:published|released|issued|publication date)\b|发布|发行/i.test(text)) score += 4;
    if (types && /\b(?:types?|categories)\b|类型|类别/i.test(text)) score += 4;
    if (repos && /\b(?:mobile|on-device|local(?:ly)?|android|ios|inference)\b|端侧|部署/i.test(text)) score += 2;
    if (text.split("\n").some(limit)) score++;
    return score;
  };
}

// Input consists only of rows from this run's reviewed receipts. Never join evidence across snapshots.
export function contextRows(question, rows) {
  if (isContextRanking(question)) return rankings(rows);
  const score = relevance(question);
  const seen = new Set(), groups = new Map();
  for (const row of documentRows(rows)) {
    const key = JSON.stringify([row.snapshot, row.url, row.disputed, row.search, row.unit ?? row.text]);
    if (seen.has(key)) continue;
    seen.add(key);
    if (!groups.has(row.url)) groups.set(row.url, []);
    groups.get(row.url).push({ row, score: score(row) });
  }
  const ordered = [];
  for (const group of groups.values()) {
    group.sort((a, b) => b.score - a.score);
    group.forEach((entry, index) => ordered.push({ ...entry, index }));
  }
  return ordered.sort((a, b) => Number(!!a.row.search) - Number(!!b.row.search) ||
    a.index - b.index || b.score - a.score).map(entry => entry.row);
}
