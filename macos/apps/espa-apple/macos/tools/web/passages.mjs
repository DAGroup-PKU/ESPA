// SPDX-License-Identifier: MIT
import { createHash } from "node:crypto";
import { escape, itemNote, preamble, rowContext, unboundCounter } from "./excerpts.mjs";

const size = text => [...text].length;
const atomic = new Set(["code", "table", "json"]);
const compact = text => text.normalize("NFKC").toLowerCase().replace(/\s+/gu, " ").trim();
const words = /[\p{Script=Han}]+|[[\p{L}\p{N}]--\p{Script=Han}]+(?:[.\-][[\p{L}\p{N}]--\p{Script=Han}]+)*/gv;
const common = new Set("a an and are as at by for from how in is it of on or the to what when where which with".split(" "));

function* terms(text) {
  for (const [word] of text.matchAll(words)) {
    if (!/^\p{Script=Han}/u.test(word)) {
      if (!common.has(word)) yield word;
      continue;
    }
    let last;
    for (const c of word) {
      if (last) yield last + c;
      last = c;
    }
    if (word === last) yield word;
  }
}

// Count distinct query terms. A repeated word cannot outrank a more complete match.
function relevance(query) {
  const phrase = compact(query);
  const wanted = new Set(terms(phrase));
  return text => {
    const normalized = compact(text);
    if (normalized.includes(phrase)) return wanted.size + 1;
    if (!wanted.size) return 0;
    const found = new Set();
    for (const term of terms(normalized)) if (wanted.has(term)) found.add(term);
    return found.size;
  };
}

function* sentences(text) {
  const boundary = /[。！？\n]|[.?!](?=\s|$)/gu;
  let start = 0;
  for (const match of text.matchAll(boundary)) {
    const end = match.index + 1;
    if (match[0] === "." && /\b(?:jan|feb|mar|apr|jun|jul|aug|sep|sept|oct|nov|dec|fig|no|vol|dr|mr|mrs|prof|e\.g|i\.e)\.$/i
      .test(text.slice(Math.max(0, end - 8), end))) continue;
    yield { start, end };
    start = end;
  }
  if (start < text.length) yield { start, end: text.length };
}

function* ranked(blocks, { position, limit }, score, stages, wall) {
  const begin = Date.now(), began = performance.now();
  // A citation label alone takes over 30 characters. Keep at most one page plus lookahead per score.
  const max = Math.floor(limit / 30) + 2;
  const buckets = new Map();
  let skip = position.offset;
  function offer(block, start, end) {
    const row = blocks[block];
    if (!atomic.has(row.kind) && row.text.length > 400) {
      while (start < end && /\s/.test(row.text[start])) start++;
      while (end > start && /\s/.test(row.text[end - 1])) end--;
    }
    const value = score(row.text.slice(start, end));
    if (!value || position.index && value > position.index) return;
    if (value === position.index && skip) { skip--; return; }
    if (!buckets.has(value)) buckets.set(value, []);
    const group = buckets.get(value);
    if (group.length < max) {
      const offset = group.length + (value === position.index ? position.offset : 0);
      group.push({ block, start, end, position: { index: value, offset } });
    }
  }
  for (const [block, { text, kind }] of blocks.entries()) {
    if (unboundCounter(blocks, blocks[block])) continue;
    if (atomic.has(kind) || text.length <= 400) offer(block, 0, text.length);
    else for (const { start, end } of sentences(text)) offer(block, start, end);
  }
  const order = [...buckets.keys()].sort((a, b) => b - a);
  stages.rank = Date.now() - begin;
  if (wall) wall.rank = performance.now() - began;
  for (const value of order) yield* buckets.get(value);
}

// Advance a single code point, even when two literal occurrences overlap.
function* literal(blocks, query, position) {
  for (let block = position.index; block < blocks.length; block++) {
    if (unboundCounter(blocks, blocks[block])) continue;
    const { text, kind } = blocks[block];
    const offset = block === position.index ? position.offset : 0;
    let at = text.indexOf(query, offset);
    if (at === -1) continue;
    const parts = !atomic.has(kind) && text.length > 400 ? sentences(text) : null;
    let part = parts?.next().value;
    while (at >= 0) {
      while (part && part.end <= at) part = parts.next().value;
      let start = part?.start ?? 0;
      let end = part?.end ?? text.length;
      if (end < at + query.length) {
        for (const range of sentences(text.slice(end))) {
          if (end + range.end >= at + query.length) { end += range.end; break; }
        }
      }
      // In a line with no sentence breaks, keep complete words around the literal, marked as local context.
      const originalStart = start, originalEnd = end, after = at + query.length;
      if (parts && end - start > 400) {
        const left = text.slice(Math.max(start, at - 72), at);
        const right = text.slice(after, Math.min(end, after + 72));
        const beforeWord = left.match(/[\s\p{Script=Han}]/u);
        const afterWord = right.match(/[\s\p{Script=Han}](?=[^\s\p{Script=Han}]*$)/u)?.index;
        if (at - start > 72 && beforeWord) start = at - left.length + beforeWord.index + beforeWord[0].length;
        if (end - after > 72 && afterWord !== undefined) end = after + afterWord;
      }
      const partial = start !== originalStart || end !== originalEnd;
      yield { block, start, end, at, partial, position: { index: block, offset: at } };
      at = text.indexOf(query, at + (text.codePointAt(at) > 65535 ? 2 : 1));
    }
  }
}

const qualifier = /^(?:仅|只适用|不含|不适用|排除|不得|但|除非|统计不含|条件[：:]|注意[：:]|适用范围|only\b|except\b|unless\b|not\b|excludes?\b|applies\b|note:|conditions?:)/i;
function contextFor(blocks, index, matches) {
  const row = blocks[index];
  if (row.tableHeader !== undefined) return rowContext(blocks, row)?.filter(i => i !== index);
  if (row.kind === "table" && row.page) {
    let header = index;
    while (blocks[header - 1]?.kind === "table" && blocks[header - 1].page === row.page) header--;
    const context = header < index ? [header] : [];
    if (blocks[header - 1]?.page === row.page && /^(?:table|表)\s*\d/i.test(blocks[header - 1].text)) {
      context.unshift(header - 1);
    }
    return context;
  }
  if (row.kind === "heading" && !row.item) return [];
  const start = row.item?.[0] ?? index, end = row.item?.at(-1) ?? index;
  const context = [start - 1, end + 1].filter(i => {
    const adjacent = blocks[i];
    if (!adjacent || adjacent.page !== row.page || unboundCounter(blocks, adjacent)) return false;
    if (row.item) return itemNote(adjacent);
    if (i < index && adjacent.kind === "heading") return true;
    return !atomic.has(adjacent.kind) && adjacent.text.length <= 400 &&
      qualifier.test(adjacent.text.trimStart()) && !matches(adjacent.text);
  });
  return row.item ? context.concat(row.item.filter(i => i !== index)).sort((a, b) => a - b) : context;
}

// Convert UTF-16 indexes incrementally. Hundreds of tail hits should not rescan a large prefix.
function offsetsFor(blocks) {
  const positions = new Map();
  return (index, offset) => {
    let current = positions.get(index);
    if (!current || current.offset > offset) current = { offset: 0, count: 0 };
    for (const _ of blocks[index].text.slice(current.offset, offset)) current.count++;
    current.offset = offset;
    positions.set(index, current);
    return current.count;
  };
}

function excerpt(snapshot, unit, query, context, role, offset) {
  const { block, start, end, at } = unit;
  const row = snapshot.blocks[block];
  const text = row.text.slice(start, end);
  const left = offset(block, start);
  const locator = { block, start: left, end: left + size(text), ...(row.page && { page: row.page }) };
  const position = at === undefined ? null : left + size(row.text.slice(start, at));
  const match = position === null ? undefined : { start: position, end: position + size(query) };
  const evidence_id = createHash("sha256").update(JSON.stringify([snapshot.snapshot_id, locator, match, role]))
    .digest("base64url").slice(0, 22);
  return { evidence_id, source_id: snapshot.source_id, snapshot_id: snapshot.snapshot_id,
    kind: "document_excerpt", role, text, locator, ...(match && { match }), context_blocks: context,
    ...(row.tableHeader !== undefined && { table_header: row.tableHeader }),
    ...(unit.partial && { partial_context: true }) };
}

function render(p) {
  const { block, page } = p.locator;
  const label = p.role === "context" ? "上下文" : p.partial_context ? "局部证据" : "证据";
  const location = (page ? "第 " + page + " 页 · " : "") + "块 " + block;
  return "〔" + label + " " + p.evidence_id + " · " + location + "〕\n" + escape(p.text);
}

export const footer = token => "\n\n（还有匹配，下一页游标 " + token + "）";
const footerChars = size(footer("x".repeat(32)));

export function findPassages(snapshot, params, stages, wall) {
  const { blocks } = snapshot;
  const { mode, query, limit, position } = params;
  const header = preamble({ url: snapshot.final_url, title: snapshot.title, traffic: [] });
  let remaining = limit - size(header);
  const offset = offsetsFor(blocks);
  const matches = mode === "passage" ? relevance(query) : text => text.includes(query);
  const units = mode === "passage" ? ranked(blocks, params, matches, stages, wall) : literal(blocks, query, position);
  const passages = [], sections = [], shown = new Set();
  let step = units.next(), nextPosition;
  if (step.done) {
    const text = header + "（快照中没有匹配的内容）";
    return size(text) <= limit ? { text, passages } : null;
  }
  while (!step.done) {
    const unit = step.value;
    const following = units.next();
    const context = contextFor(blocks, unit.block, matches);
    if (!context) break;
    const needed = context.filter(index => !shown.has(index));
    if (unit.end - unit.start > remaining * 2 || needed.some(i => blocks[i].text.length > remaining * 2)) break;
    const batch = needed.map(block => excerpt(snapshot,
      { block, start: 0, end: blocks[block].text.length }, query, [], "context", offset));
    batch.push(excerpt(snapshot, unit, query, context, "match", offset));
    batch.sort((a, b) => a.locator.block - b.locator.block);
    const section = (sections.length ? "\n\n" : "") + batch.map(render).join("\n\n");
    const chars = size(section);
    if (chars + (following.done ? 0 : footerChars) > remaining) break;
    for (const p of batch) shown.add(p.locator.block);
    passages.push(...batch);
    sections.push(section);
    remaining -= chars;
    nextPosition = following.value?.position;
    step = following;
  }
  if (!passages.length) return null;
  return { text: header + sections.join(""), passages, nextPosition };
}
