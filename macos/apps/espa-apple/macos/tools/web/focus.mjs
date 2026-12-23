// SPDX-License-Identifier: MIT
const normalize = text => text.normalize("NFKC").toLowerCase().replace(/\s+/gu, " ").trim();
const word = /[\p{L}\p{N}_]/u;
const han = /\p{Script=Han}/u;

export function comparison(focus) {
  return /比较|对比|相比|差异|各自|所有|全部|\b(?:compar\w*|contrast|both|versus|vs|all|differences?)\b/iu.test(focus);
}

// Match literal names, not substrings of longer identifiers or decimal versions.
function boundary(text, at) {
  if (!at || at === text.length) return true;
  const left = text[at - 1], right = text[at];
  if (han.test(left) || han.test(right)) return true;
  if (word.test(left) && word.test(right)) return false;
  if (word.test(left) && /[-.]/.test(right) && word.test(text[at + 1] ?? "")) return false;
  if (word.test(right) && /[-.]/.test(left) && word.test(text[at - 2] ?? "")) return false;
  return true;
}

// Longest non-overlapping names in the question win. Keep every occurrence in the document.
export function named(focus, labels) {
  const query = normalize(focus);
  const names = labels.map(normalize);
  const starts = new Map();
  for (const label of new Set(names)) {
    if (label.length < 2 || label.length > query.length || !/\p{L}/u.test(label)) continue;
    for (let at = query.indexOf(label); at >= 0; at = query.indexOf(label, at + 1)) {
      if (!boundary(query, at) || !boundary(query, at + label.length)) continue;
      if ((starts.get(at)?.length ?? 0) < label.length) starts.set(at, label);
    }
  }
  const selected = new Set();
  for (let i = 0; i < query.length;) {
    const hit = starts.get(i);
    if (hit) selected.add(hit);
    i += hit?.length ?? 1;
  }
  if (!selected.size || (comparison(query) && selected.size < 2)) return [];
  return names.flatMap((name, i) => selected.has(name) ? [i] : []);
}

// Short parallel titles can have a stable frame and a single distinguishing name.
// Do not relax a decimal version, an identifier or an explicitly directional label.
function titleTerms(value) {
  if (value.length > 96 || /\b(?:to|from|via|before|after|not|no|without|versus|vs)\b/iu.test(value)) return;
  const terms = value.split(" ");
  if (terms.length < 2 || terms.length > 6 || new Set(terms).size !== terms.length ||
      terms.some(t => !/^\p{L}+(?:-\p{L}+)*$/u.test(t))) return;
  return terms;
}

export function pdfNames(focus, options) {
  const exact = named(focus, options.map(o => o.name)).map(i => options[i]);
  if (comparison(focus) || exact.some(o => o.via !== "heading")) return exact;
  const tokens = normalize(focus).match(/[\p{L}\p{N}_]+(?:[.-][\p{L}\p{N}_]+)*/gu) ?? [];
  const words = new Map(tokens.map((term, i) => [term, i]));
  const explicitTitle = exact.some(o => o.title);
  const reordered = [], frames = new Map();
  for (const option of options) {
    if (option.via !== "heading" || (exact.length && !option.title)) continue;
    const terms = titleTerms(option.name);
    if (!terms) continue;
    const positions = terms.map(term => words.get(term));
    if (!positions.includes(undefined) && Math.max(...positions) - Math.min(...positions) <= terms.length + 2) {
      reordered.push({ ...option, via: "words" });
    }
    if (!option.title) continue;
    for (const [i, term] of terms.entries()) {
      if (term.length < 3) continue;
      const frame = terms.with(i, "*").join(" ");
      if (!frames.has(frame)) frames.set(frame, new Map());
      const names = frames.get(frame);
      if (!names.has(term)) names.set(term, []);
      names.get(term).push(option);
    }
  }
  const subjects = new Map();
  for (const names of frames.values()) {
    if (names.size < 2) continue;
    for (const [term, rows] of names) {
      if (!words.has(term)) continue;
      for (const row of rows) subjects.set(row.i, { ...row, name: term, via: "subject" });
    }
  }
  const inferred = [...subjects.values()];
  if (new Set(inferred.map(o => o.name)).size > 1 && new Set(exact.filter(o => o.title).map(o => o.name)).size < 2) {
    return inferred.map(o => ({ ...o, via: "ambiguous" }));
  }
  if (explicitTitle) return exact;
  if (new Set(reordered.map(o => o.name)).size > 1) {
    return reordered.map(o => ({ ...o, via: "ambiguous" }));
  }
  return exact.concat(reordered.length ? reordered : inferred);
}

export function tableRanges(block, focus) {
  const rows = block.rows;
  if (!rows?.length || rows.some(row => !row.length)) return;
  const first = rows[0].length === 1 && !rows[0][0].header ? 1 : 0;
  let body = first;
  while (body < rows.length && rows[body].every(c => c.header)) body++;
  if (body === first || body === rows.length) return;
  const width = rows[first].reduce((n, c) => n + c.colspan, 0);
  // Do not drop a row that provides part of another row's label or value.
  if (rows.slice(first, body).some((row, i) => row.some(c => first + i + c.rowspan > body))) return;
  const data = rows.slice(body);
  if (data.some(row => row.length !== width || row.some(c => c.rowspan !== 1 || c.colspan !== 1))) return;
  const chosen = new Set(named(focus, data.map(row => row[0].text)));
  if (!chosen.size) return;
  if (chosen.size === data.length) return [{ start: 0, text: block.text }];

  const lines = block.text.split("\n");
  if (lines.length !== rows.length) return;
  const ranges = [];
  let offset = 0, from, start;
  for (let i = 0; i < lines.length; i++) {
    if (i < body || chosen.has(i - body)) {
      if (from === undefined) {
        from = i;
        start = offset;
      }
    } else if (from !== undefined) {
      ranges.push({ start, text: lines.slice(from, i).join("\n") });
      from = undefined;
    }
    for (const _ of lines[i]) offset++;
    offset++;
  }
  if (from !== undefined) ranges.push({ start, text: lines.slice(from).join("\n") });
  return ranges;
}
