// SPDX-License-Identifier: MIT
import { inflateSync } from "node:zlib";
import { comparison, named, pdfNames } from "./focus.mjs";

const limit = 3 * 1024 * 1024;
const reference = Symbol("ref"), stream = Symbol("stream");
const utf16 = new TextDecoder("utf-16be", { fatal: true });
const winAnsi = new TextDecoder("windows-1252");
const drawing = new Set(("w J j M d ri i gs m l c v y h re S s f F f* B B* b b* n W W* " +
  "CS cs SC SCN sc scn G g RG rg K k sh MP DP BMC BDC EMC BX EX").split(" "));
function check(condition, reason = "parse_error") {
  if (!condition) throw new Error(reason);
}

function literal(s) {
  const codes = { n: 10, r: 13, t: 9, b: 8, f: 12 };
  const bytes = [];
  let nesting = 1;
  while (s.pos < s.text.length) {
    const c = s.text[s.pos++];
    if (c === ")" && !--nesting) return Buffer.from(bytes);
    if (c === "(") nesting++;
    if (c === "\\") {
      const next = s.text[s.pos++];
      if (next === "\r" && s.text[s.pos] === "\n") s.pos++;
      if (next === "\r" || next === "\n") continue;
      if (/[0-7]/.test(next)) {
        let value = next;
        while (value.length < 3 && /[0-7]/.test(s.text[s.pos])) value += s.text[s.pos++];
        bytes.push(parseInt(value, 8));
      } else bytes.push(codes[next] ?? next.charCodeAt(0));
    } else {
      if (c === "\r" && s.text[s.pos] === "\n") s.pos++;
      bytes.push(c === "\r" ? 10 : c.charCodeAt(0));
    }
  }
  check(false);
}

function lexer(text, budget, pos = 0) {
  const s = { text, pos };
  function scan(re) {
    re.lastIndex = s.pos;
    const match = re.exec(text);
    if (match) s.pos = re.lastIndex;
    return match;
  }
  function read(depth = 0) {
    check(--budget.tokens >= 0 && depth < 32, "too_large");
    scan(/(?:[\x00\t\n\f\r ]+|%[^\r\n]*)*/y);
    if (s.pos === text.length && !depth) return;
    if (scan(/<</y)) {
      const obj = Object.create(null);
      for (;;) {
        const key = read(depth + 1);
        if (key === ">>") return obj;
        check(typeof key === "string" && key[0] === "/" && !Object.hasOwn(obj, key.slice(1)));
        obj[key.slice(1)] = read(depth + 1);
      }
    }
    if (scan(/\[/y)) {
      const values = [];
      for (;;) {
        const value = read(depth + 1);
        if (value === "]") return values;
        values.push(value);
      }
    }
    if (scan(/\(/y)) return literal(s);
    const hex = scan(/<([a-fA-F0-9\s]*)>/y);
    if (hex) {
      const bytes = hex[1].replace(/\s/g, "");
      return Buffer.from(bytes.length % 2 ? bytes + "0" : bytes, "hex");
    }
    const token = scan(/>>|\]|\/?[^\x00\t\r\n\f ()<>\[\]{}%/]+/y)?.[0];
    check(token);
    if (token.startsWith("/")) return token.replace(/#([\da-f]{2})/gi, (_, h) => String.fromCharCode(parseInt(h, 16)));
    if (!/^[+-]?(?:\d+\.?\d*|\.\d+)$/.test(token)) return token;
    const number = Number(token);
    check(Number.isFinite(number));
    const pair = depth && scan(/\s+(\d+)\s+R\b/y);
    return pair ? { [reference]: number + " " + Number(pair[1]) } : number;
  }
  return { read, scan, s };
}

// Only follow objects reachable through the trailer. Unreferenced streams can be stale or arbitrary data.
function openPdf(raw, budget) {
  const text = raw.toString("latin1");
  check(/^%PDF-\d\.\d/.test(text));
  const tail = /^startxref\s+(\d+)\s+%%EOF\s*$/.exec(text.slice(text.lastIndexOf("startxref")));
  check(tail && Number(tail[1]) < raw.length);
  const { read } = lexer(text, budget, Number(tail[1]));
  const marker = read();
  check(typeof marker !== "number", "unsupported_type");
  check(marker === "xref");
  const offsets = new Map(), cache = new Map();
  for (;;) {
    const start = read();
    if (start === "trailer") break;
    const count = read();
    check(Number.isSafeInteger(start) && start >= 0 && Number.isSafeInteger(count) && count > 0);
    for (let i = 0; i < count; i++) {
      const offset = read(), gen = read(), status = read();
      check(Number.isSafeInteger(offset) && Number.isSafeInteger(gen) && ["f", "n"].includes(status));
      if (status === "n") {
        check(offset > 0 && offset < raw.length && !offsets.has(start + i + " " + gen));
        offsets.set(start + i + " " + gen, offset);
      }
    }
  }
  const trailer = read();
  check(trailer?.Root && read() === "startxref");
  check(!trailer.Encrypt && trailer.Prev == null && trailer.XRefStm == null, "unsupported_type");

  function get(ref, depth = 0) {
    const key = ref?.[reference];
    if (!key) return ref;
    check(depth < 24 && offsets.has(key));
    if (cache.has(key)) return cache.get(key);
    const lex = lexer(text, budget, offsets.get(key));
    check(lex.read() + " " + lex.read() === key && lex.read() === "obj");
    const obj = lex.read();
    let next = lex.read();
    if (next === "stream") {
      check(lex.scan(/[ \t]*\r?\n/y));
      const size = get(obj.Length, depth + 1);
      check(Number.isSafeInteger(size) && size >= 0 && lex.s.pos + size <= raw.length);
      obj[stream] = raw.subarray(lex.s.pos, lex.s.pos + size);
      lex.s.pos += size;
      check(lex.read() === "endstream");
      next = lex.read();
    }
    check(next === "endobj");
    cache.set(key, obj);
    return obj;
  }

  function contents(ref) {
    const obj = get(ref);
    let bytes = obj?.[stream];
    check(bytes);
    // Several pages or font maps can point to one stream, even one that inflates to zero bytes.
    budget.encoded -= bytes.length;
    check(--budget.streams >= 0 && budget.encoded >= 0 && budget.bytes > 0, "too_large");
    check(!obj.F && !obj.DecodeParms, "unsupported_type");
    const filters = [get(obj.Filter)].flat();
    check(filters.length === 1, "unsupported_type");
    if (filters[0] !== undefined) {
      check(["/FlateDecode", "/Fl"].includes(filters[0]), "unsupported_type");
      bytes = inflateSync(bytes, { maxOutputLength: budget.bytes });
    }
    budget.bytes -= bytes.length;
    check(budget.bytes >= 0, "too_large");
    return bytes.toString("latin1");
  }
  const root = get(trailer.Root);
  check(root?.Type === "/Catalog");
  return { get, contents, pages: root.Pages, budget };
}

function unicodeMap(text, budget) {
  const { read } = lexer(text, budget);
  const map = new Map();
  let width;
  function key(raw) {
    check(Buffer.isBuffer(raw));
    width ??= raw.length;
    check(width > 0 && width <= 4 && width === raw.length, "unsupported_type");
    return raw.readUIntBE(0, width);
  }
  function add(code, bytes) {
    check(Buffer.isBuffer(bytes) && bytes.length && !map.has(code));
    check(--budget.tokens >= 0 && map.size < 65536 && bytes.length <= 64, "too_large");
    map.set(code, utf16.decode(bytes));
  }
  let prev;
  for (let op; (op = read()) !== undefined; prev = op) {
    if (op !== "beginbfchar" && op !== "beginbfrange") continue;
    check(Number.isSafeInteger(prev) && prev > 0);
    for (let i = 0; i < prev; i++) {
      const first = key(read());
      if (op === "beginbfchar") { add(first, read()); continue; }
      const last = key(read()), values = read();
      check(last >= first);
      check(last - first < 65536, "too_large");
      for (let n = first; n <= last; n++) {
        if (Array.isArray(values)) add(n, values[n - first]);
        else {
          check(Buffer.isBuffer(values) && values.length <= 64);
          const target = Buffer.from(values);
          const pos = target.length - 1;
          check(target[pos] + n - first < 256, "unsupported_type");
          target[pos] += n - first;
          add(n, target);
        }
      }
    }
    check(read() === op.replace("begin", "end"));
  }
  check(map.size, "unsupported_type");
  return raw => {
    check(raw.length % width === 0);
    let text = "";
    for (let i = 0; i < raw.length; i += width) {
      const char = map.get(raw.readUIntBE(i, width));
      check(char !== undefined, "unsupported_type");
      text += char;
      check(text.length <= limit, "too_large");
    }
    return text;
  };
}

function decoder(pdf, font) {
  check(font?.Type === "/Font");
  if (font.ToUnicode) return unicodeMap(pdf.contents(font.ToUnicode), pdf.budget);
  const encoding = pdf.get(font.Encoding);
  check(["/Type1", "/TrueType"].includes(font.Subtype) &&
    (!encoding || ["/WinAnsiEncoding", "/StandardEncoding"].includes(encoding)), "unsupported_type");
  return bytes => {
    if (encoding === "/WinAnsiEncoding") return winAnsi.decode(bytes);
    check(!bytes.some(c => c > 126 || c < 32 && ![9, 10, 13].includes(c)), "unsupported_type");
    return bytes.toString("ascii");
  };
}

function textRuns(pdf, page, resources) {
  const { get, budget } = pdf;
  const contents = get(page.Contents);
  if (contents == null) return [];
  const parts = Array.isArray(contents) ? contents : [contents];
  const { read } = lexer(parts.map(pdf.contents).join("\n"), budget);
  const fonts = get(resources?.Font);
  const args = [], runs = [], states = [], decoders = new Map();
  let active = false, x = 0, y = 0, leading = 0, pending = null;
  let state = { sx: 1, sy: 1, tx: 0, ty: 0 };
  function move(dx, dy) {
    check(Number.isFinite(dx) && Number.isFinite(dy));
    x += dx;
    y += dy;
    pending = null;
  }
  function show(raw) {
    check(active && Buffer.isBuffer(raw) && state.decode);
    const text = state.decode(raw);
    budget.chars -= text.length;
    check(budget.chars >= 0, "too_large");
    if (!text.length) return;
    if (!pending) {
      check(runs.length < 20000, "too_large");
      pending = { x: x * state.sx + state.tx, y: y * state.sy + state.ty, size: state.size, text: "" };
      runs.push(pending);
    }
    pending.text += text;
  }
  for (let op; (op = read()) !== undefined; ) {
    if (typeof op !== "string" || op.startsWith("/")) {
      check(args.length < 64, "too_large");
      args.push(op);
      continue;
    }
    const [a, b, c, d, e, f] = args;
    switch (op) {
      case "BT": check(!active && !args.length); active = true; x = y = 0; pending = null; break;
      case "ET": check(active && !args.length); active = false; break;
      case "Tf":
        check(typeof a === "string" && a.startsWith("/") && Number.isFinite(b) && args.length === 2);
        if (!decoders.has(a)) decoders.set(a, decoder(pdf, get(fonts?.[a.slice(1)])));
        state.decode = decoders.get(a);
        state.size = Math.abs(b * state.sy);
        break;
      case "Tm":
        check(args.length === 6 && args.every(Number.isFinite));
        check(b === 0 && c === 0 && d !== 0 && a !== 0, "unsupported_type");
        x = y = 0;
        move(e, f);
        break;
      case "TD": leading = -b; move(a, b); break;
      case "Td": move(a, b); break;
      case "TL": check(Number.isFinite(a)); leading = a; break;
      case "Tw": case "Tz": case "Tc": case "Ts": case "Tr":
        check(args.length === 1 && Number.isFinite(a)); break;
      case "T*": move(0, -leading); break;
      case "'": case '"': move(0, -leading); show(args.at(-1)); break;
      case "Tj": check(args.length === 1); show(a); break;
      case "TJ":
        check(active && args.length === 1 && Array.isArray(a));
        for (const part of a) {
          if (typeof part !== "number") show(part);
          else if (part <= -200 && pending && !pending.text.endsWith(" ")) pending.text += " ";
        }
        break;
      case "q": check(states.length < 64, "too_large"); states.push({ ...state }); break;
      case "Q": check(states.length); state = states.pop(); break;
      case "cm":
        check(args.length === 6 && args.every(Number.isFinite));
        check(b === 0 && c === 0, "unsupported_type");
        state.tx += e * state.sx;
        state.ty += f * state.sy;
        state.sx *= a;
        state.sy *= d;
        break;
      case "Do": {
        const obj = get(get(resources?.XObject)?.[a.slice(1)]);
        check(obj?.Subtype === "/Image", "unsupported_type");
        break;
      }
      case "BI": check(false, "unsupported_type"); break;
      default: check(drawing.has(op));
    }
    args.length = 0;
  }
  check(!active && !states.length && !args.length);
  return runs.filter(r => r.text.trim());
}

// Separate text columns from rows of cells before constructing page-relative blocks.
function layout(runs, page) {
  if (!runs.length) return [];
  const sizes = runs.map(r => r.size).sort((a, b) => a - b);
  const normal = sizes[Math.floor((sizes.length - 1) / 2)];
  const rows = [];
  for (const r of runs.sort((a, b) => b.y - a.y || a.x - b.x)) {
    if (!rows.length || Math.abs(rows.at(-1)[0].y - r.y) > 0.5) rows.push([]);
    rows.at(-1).push(r);
  }
  const blocks = [];
  const line = r => blocks.push({ page, text: r.text, kind: r.size > normal * 1.1 ? "heading" : "paragraph" });
  function body(rows) {
    if (!rows.length) return;
    const table = /^(?:table|表)\s*\d/i.test(blocks.at(-1)?.text ?? "");
    const cells = rows.flat();
    const left = Math.min(...cells.map(r => r.x)), right = Math.max(...cells.map(r => r.x));
    if (!table && right - left > normal * 12) {
      const a = cells.filter(r => r.x - left <= 4), b = cells.filter(r => right - r.x <= 4);
      if (a.length >= 2 && b.length >= 2 && a.length + b.length === cells.length) {
        a.forEach(line);
        b.forEach(line);
        return;
      }
    }
    for (const row of rows) {
      if (row.length === 1) line(row[0]);
      else blocks.push({ page, text: row.map(r => r.text).join("\n"), kind: "table" });
    }
  }
  let start = 0;
  for (const [i, row] of rows.entries()) {
    if (row.length !== 1 || row[0].size <= normal * 1.1) continue;
    body(rows.slice(start, i));
    line(row[0]);
    start = i + 1;
  }
  body(rows.slice(start));
  return blocks;
}

export function parsePdf(raw) {
  try {
    check(Buffer.isBuffer(raw));
    check(raw.length <= limit, "too_large");
    const pdf = openPdf(raw, { encoded: limit, bytes: limit, chars: limit, tokens: 300000, streams: 2048 });
    const blocks = [], seen = new Set();
    let page = 0, title;
    function visit(ref, inherited, depth) {
      check(depth < 32 && page < 512, "too_large");
      const node = pdf.get(ref);
      check(node && !seen.has(node));
      seen.add(node);
      const resources = pdf.get(node.Resources) ?? inherited;
      if (node.Type === "/Pages") {
        const kids = pdf.get(node.Kids);
        const start = page;
        check(Array.isArray(kids));
        for (const kid of kids) visit(kid, resources, depth + 1);
        check(page - start === node.Count);
        return;
      }
      check(node.Type === "/Page");
      check(!node.Rotate, "unsupported_type");
      const runs = textRuns(pdf, node, resources);
      if (!page && runs.length) {
        const main = runs.reduce((a, b) => b.size > a.size ? b : a);
        if (main.text.length <= 256 && runs.some(r => r.size < main.size)) title = main.text;
      }
      blocks.push(...layout(runs, ++page));
    }
    visit(pdf.pages, null, 0);
    check(page);
    return blocks.length ? { title, blocks, page_count: page } : { reason: "empty_body", blocks };
  } catch (error) {
    const reason = error.code === "ERR_BUFFER_TOO_LARGE" ? "too_large" :
      ["unsupported_type", "too_large"].includes(error.message) ? error.message : "parse_error";
    return { reason, blocks: [] };
  }
}

// Some small headings are set at the median font size. Only treat a short
// stand-alone line between complete statements as a possible section label.
function sectionLabel(blocks, i) {
  const block = blocks[i];
  if (block.kind === "heading") return true;
  const ends = b => /[.!?:。！？：]$/u.test(b.text.trimEnd());
  const next = blocks[i + 1], prior = blocks[i - 1];
  return block.kind === "paragraph" && block.text.length <= 96 && !/[:：]/u.test(block.text) && !ends(block) &&
    assignment(normalized(block.text))?.via !== "statement" &&
    next?.page === block.page && next.kind === "paragraph" && ends(next) &&
    (prior?.page !== block.page || prior.kind === "heading" || ends(prior));
}

const chapters = [/摘要|\babstract\b/i, /引言|\bintroduction\b/i, /方法|\bmethods\b/i,
  /结论|\bconclusions?\b/i, /讨论|\bdiscussion\b/i, /参考文献|\breferences\b/i];
const current = /现行|当前|最终|正式|已采纳|生效|\b(?:current|final|approved|adopted|effective|active)\b/iu;
const obsolete = /已(?:撤销|撤回|废弃|作废|否决)|废案|\b(?:withdrawn|obsolete|retired|rejected|superseded|discarded)\b/iu;
const negated = /\b(?:not|never|no longer)\b|未|没有|并非|不曾/iu;
const normalized = value => value.normalize("NFKC").trim().toLowerCase().replace(/\s+/gu, " ");
const cleanLabel = value => normalized(value).replace(/[.。:：]$/u, "").trimEnd();

function requestsCurrent(focus) {
  const marker = current.exec(focus);
  if (!marker || obsolete.test(focus)) return false;
  return !/(?:\b(?:not|never|no longer)|未|没有|并非|不曾)\s*$/iu.test(focus.slice(0, marker.index));
}

function retired(text) {
  return obsolete.test(text) && !negated.test(text);
}

// Plain text status lines can delimit alternatives even when their font is ordinary.
// Require a pair on the same page to avoid splitting a note or a qualification.
function statusBoundaries(blocks) {
  const pages = new Map();
  for (const [i, block] of blocks.entries()) {
    if (!["paragraph", "heading"].includes(block.kind) || block.text.length > 72) continue;
    const label = cleanLabel(block.text).replace(/^(?:status|状态)\s*:\s*/u, "");
    if (/[,;，；]|\d|[.!?。！？]|\b(?:see|refer|from|according|under)\b/iu.test(label)) continue;
    const words = label.split(" ");
    if (words.length > 5) continue;
    const token = words.length > 1 && /^(?:is|was)$/u.test(words.at(-2)) ? words.at(-1) : words[0];
    const denial = /^(?:not|never|no longer) (\w+)$/u.exec(label);
    const retained = /^(?:未|没有)(?:撤销|撤回|废弃|作废|否决)$/u.test(label);
    if (!denial && !retained && negated.test(label)) continue;
    const marker = denial ? denial[1] : token;
    if (!retained && !current.test(marker) && !obsolete.test(marker)) continue;
    const inactive = denial ? current.test(marker) : obsolete.test(marker);
    const state = inactive ? "inactive" : "active";
    if (!pages.has(block.page)) pages.set(block.page, []);
    pages.get(block.page).push({ i, state });
  }
  const boundaries = new Map();
  for (const rows of pages.values()) {
    if (new Set(rows.map(r => r.state)).size < 2) continue;
    for (const { i, state } of rows) boundaries.set(i, state);
  }
  return boundaries;
}

// An unfinished sentence can run onto the next page. A new heading ends the continuation.
function outline(blocks, states) {
  const groups = [];
  let group, part;
  for (const [i, block] of blocks.entries()) {
    const prior = blocks[i - 1];
    const first = prior?.page !== block.page;
    const unfinished = prior?.kind === "paragraph" && !/[.!?。！？]$/u.test(prior.text.trimEnd());
    const continued = first && !states.has(i) && unfinished && block.kind === "paragraph";
    const label = states.has(i) || !continued && sectionLabel(blocks, i);
    const qualifier = /^(?:注|说明)|不|未|仅|除|\b(?:note|not|no|never|only|except|unless|excluding)\b/iu;
    const separate = group?.page !== block.page && (label || !unfinished && !qualifier.test(block.text));
    if (!group || (first ? !continued : separate)) {
      const title = label && !states.has(i) ? i : undefined;
      group = { page: block.page, title, name: title === undefined ? "" : cleanLabel(block.text), parts: [] };
      groups.push(group);
      part = undefined;
    }
    if (i === group.title) continue;
    // A batch code set in body type inside a real section does not start another section.
    if (!part || states.has(i) || label && (block.kind === "heading" || blocks[part.heading]?.kind !== "heading")) {
      part = { heading: label ? i : undefined, ids: [] };
      group.parts.push(part);
    }
    part.ids.push(i);
  }
  return groups;
}

// A short declarative field and its key/value form describe the same record.
// An incidental mention such as "see also ..." must not become its owner.
function assignment(text) {
  if (text.length > 160) return;
  const label = text.replace(/[.。]$/u, "").replace(/^the\s+/u, "");
  const pair = /^(\p{L}[\p{L} \d_-]{0,39}?)(?:\s*:\s*| (?:is|was|named|called) |是|为)(.+)$/u.exec(label);
  if (pair) {
    const key = pair[1].trim(), name = pair[2].trim();
    if (!/^[\p{L}\p{N}][\p{L}\p{N} ._-]{0,95}$/u.test(name)) return;
    if (/^(?:see|ref|reference|note|also|related)\b|^(?:另见|参见|备注)/u.test(key) ||
        negated.test(name) || /\.\s/u.test(name)) return;
    return { key, name, via: label.includes(":") ? "field" : "statement" };
  }
  const version = /^(version|revision|release|edition|版本|修订版)\s*[\w.-]+$/u.exec(label);
  if (version) return { key: version[1], name: label, via: "version" };
}

function bodyLabels(blocks, focus, headings) {
  const entries = [];
  const token = /[a-z0-9_]+(?:[.-][a-z0-9_]+)*/g;
  const codes = new Set((normalized(focus).match(token) ?? []).filter(s => /[a-z]/.test(s) && /\d/.test(s)));
  for (const [i, block] of blocks.entries()) {
    if (block.kind !== "paragraph" || headings.has(i)) continue;
    // Long paragraphs cannot be field labels. Scan them only for explicitly requested codes.
    const field = block.text.length <= 160 && assignment(normalized(block.text));
    if (field) entries.push({ i, ...field });
    else if (codes.size) {
      // Retain only IDs present in the question, at most once per block even in a long listing.
      const seen = new Set();
      const text = block.text.normalize("NFKC").toLowerCase();
      for (const [name] of text.matchAll(token)) {
        if (!codes.has(name) || seen.has(name)) continue;
        entries.push({ i, name, via: "code" });
        seen.add(name);
        if (seen.size === codes.size) break;
      }
    }
  }
  return entries;
}

// Only an explicit shared note can outlive the record that precedes it.
function sharedNote(text) {
  return /^(?:注|说明|note\b)/iu.test(text) && /全部|所有|均|每个|\b(?:all|any|every|both|each)\b/iu.test(text);
}

function recordIds(part, blocks, body, fields) {
  const key = fields.get(part.ids.find(i => body.has(i) && fields.has(i)));
  if (!key) return part.ids;
  let include = true;
  return part.ids.filter(i => {
    if (fields.get(i) === key) include = body.has(i);
    return include || sharedNote(blocks[i].text);
  });
}

// Resolve a value against its key before choosing its page. A value may occur in a
// second record as a reference, or legitimately be the leading field of both.
function recordMatches(matches, groups, focus) {
  const values = new Map();
  for (const item of matches) {
    if (!item.key && item.via !== "code") continue;
    if (!values.has(item.name)) values.set(item.name, []);
    values.get(item.name).push(item);
  }
  const leading = new Set(groups.map(g => g.parts[0]?.ids[0]));
  return [...values.values()].flatMap(items => {
    const fields = items.filter(o => o.key);
    if (!fields.length) return items;
    const keys = [...new Set(fields.map(o => o.key))];
    if (keys.length === 1) return fields;
    const explicit = new Set(named(focus, keys).map(i => keys[i]));
    const primary = new Set(fields.filter(o => leading.has(o.i)).map(o => o.key));
    const keep = explicit.size ? explicit : primary;
    return keep.size ? fields.filter(o => keep.has(o.key)) : fields;
  });
}

function matchSections(blocks, groups, focus, compare, states, active) {
  const headings = groups.flatMap(g => [g.title, ...g.parts.map(p => p.heading)]).filter(i => i !== undefined);
  const labels = new Set(headings);
  const entries = bodyLabels(blocks, focus, labels);
  const pageTitles = new Set(groups.map(g => g.title));
  const options = headings.map(i => {
    const name = cleanLabel(blocks[i].text);
    return { i, name, via: "heading", title: pageTitles.has(i) && !current.test(name) && !obsolete.test(name) };
  }).concat(entries);
  const matches = pdfNames(focus, options);
  if (matches.some(m => m.via === "ambiguous")) return { ambiguous: true, matches };
  const hits = new Set(matches.map(o => o.i));
  const titles = groups.filter(g => hits.has(g.title));
  const titleNames = new Set(titles.map(g => g.name));
  // A label can be a subsection on one page and the heading of its continuation on the next.
  let scope = compare || !titles.length ? groups : groups.filter(g => hits.has(g.title) ||
    g.parts.some(p => hits.has(p.heading) && titleNames.has(cleanLabel(blocks[p.heading].text))));

  // Prefer explicit fields to references in prose when both mention the same object.
  const fields = new Map(entries.filter(e => e.key).map(e => [e.i, e.key]));
  const objects = recordMatches(matches, scope, focus);
  const body = new Set(objects.map(e => e.i));
  const specific = p => p.ids.some(i => body.has(i));
  const records = new Set(scope.filter(g => g.parts.some(specific)));
  const headers = new Set([...records].map(g => g.name));
  if (!compare && records.size) scope = [...records];

  const chapter = !compare && chapters.find(re => re.test(focus));
  if (chapter) {
    const candidates = titles.length || records.size ? scope.flatMap(g => g.parts.map(p => p.heading)) : headings;
    const matching = candidates.filter(i => i !== undefined && chapter.test(blocks[i].text));
    if (matching.length === 1) {
      hits.add(matching[0]);
      matches.push({ i: matching[0], via: "chapter" });
    } else if (matching.length && !hits.size) return { ambiguous: true, matches };
  }
  if (!hits.size && active && groups.length === 1 && states.size) {
    const activeLabel = groups[0].parts.find(p => states.get(p.heading) === "active");
    if (activeLabel) {
      const i = groups[0].title ?? activeLabel.heading;
      hits.add(i);
      matches.push({ i, via: "status" });
    }
  }
  if (!hits.size) return;

  const namedSection = p => hits.has(p.heading);
  const subject = g => hits.has(g.title) && !headers.has(g.name);
  const narrowed = new Set(scope.filter(g => g.parts.some(namedSection)).map(g => g.name));
  if (compare && records.size && !titles.some(subject) && !narrowed.size &&
      new Set(objects.map(o => o.name)).size < 2) return { ambiguous: true, matches };
  if (!compare && !titles.length && !records.size) {
    const sections = scope.flatMap(g => g.parts.filter(namedSection));
    if (sections.length > 1 && new Set(sections.map(p => normalized(blocks[p.heading].text))).size === 1) {
      return { ambiguous: true, matches };
    }
  }
  return { scope, matches, fields, body, records, subject, namedSection, specific, narrowed };
}

function focusedSections(blocks, focus, compare, all) {
  if (compare && /\ball\b|所有|全部/iu.test(focus)) return { reason: "all", target: all };
  const active = !compare && requestsCurrent(focus);
  const states = statusBoundaries(blocks);
  const groups = outline(blocks, states);
  const target = matchSections(blocks, groups, focus, compare, states, active);
  if (!target) return compare ? { reason: "open_comparison", target: all } : { reason: "unmatched" };
  const candidates = target.matches.map(({ i, via }) => ({ block: i, via }));
  if (target.ambiguous) return { reason: "ambiguous", target: all, candidates };
  const { scope, matches, fields, body, records, subject, namedSection, specific, narrowed } = target;
  const seen = new Set(), repeated = new Set();
  for (const { name } of groups) {
    if (seen.has(name)) repeated.add(name);
    seen.add(name);
  }
  const selected = [], exclusions = [];
  for (const group of scope) {
    const record = records.has(group);
    const title = subject(group);
    const section = group.parts.some(namedSection);
    if (!section && !record && (!title || !compare && narrowed.has(group.name))) continue;

    // A leading field identifies the entire record, including its following subsections.
    const intro = group.parts[0];
    const whole = !section && (!record || intro.heading === undefined && specific(intro));
    let parts = whole || compare && title ? group.parts : group.parts.filter(p => namedSection(p) || specific(p));
    if (active) {
      if (retired(group.name)) {
        exclusions.push(group.title);
        continue;
      }
      parts = parts.filter(({ heading }) => {
        if (heading === undefined) return true;
        const inactive = states.has(heading) ? states.get(heading) === "inactive" : retired(blocks[heading].text);
        if (inactive) exclusions.push(heading);
        return !inactive;
      });
      if (!parts.length) continue;
    }
    if (group.title !== undefined && (title || record || repeated.has(group.name))) selected.push(group.title);
    for (const part of parts) {
      const ids = record ? recordIds(part, blocks, body, fields) : part.ids;
      for (const i of ids) selected.push(i);
    }
  }
  if (compare) {
    const kept = new Set(selected);
    const names = new Set(matches.filter(m => kept.has(m.i)).map(m => normalized(m.name)));
    if (matches.some(m => !names.has(normalized(m.name)))) {
      return { reason: "open_comparison", target: all, candidates };
    }
  }
  if (!selected.length) return { reason: "ambiguous", target: all, candidates };
  return { reason: compare ? "comparison" : "matched", target: selected, candidates, exclusions };
}

// The offline review uses the same decisions as the reader, without exposing source text or query terms.
export function pdfSelection(blocks, focus) {
  if (!focus) return { reason: "unfocused" };
  const all = [...blocks.keys()];
  const compare = comparison(focus);
  const find = re => blocks.findIndex(b => re.test(b.text.trimStart()));
  const section = start => {
    let end = start + 1;
    while (end < blocks.length && blocks[end].kind !== "heading") end++;
    return all.slice(start, end);
  };
  const figure = /(?:图|fig(?:ure)?\.?)\s*(\d+)/i.exec(focus);
  if (figure && !compare) {
    const at = find(new RegExp("^(?:图|fig(?:ure)?\\.?)\\s*" + figure[1] + "(?!\\d)", "i"));
    if (at >= 0) return { reason: "figure", target: [at] };
  }
  const tab = /(?:表|table)\s*(\d+)/i.exec(focus);
  if (tab && (!compare || [...focus.matchAll(/(?:表|table)\s*\d+/gi)].length === 1)) {
    const at = find(new RegExp("^(?:表|table)\\s*" + tab[1] + "(?!\\d)", "i"));
    if (at >= 0 && blocks[at + 1]?.kind === "table") {
      const rows = [];
      for (let i = at + 2; blocks[i]?.kind === "table"; i++) rows.push(i);
      const selected = named(focus, rows.map(i => blocks[i].text.split("\n", 1)[0])).map(i => rows[i]);
      if (selected.length || !compare) {
        return { reason: "table", target: [at, at + 1, ...(selected.length ? selected : rows)] };
      }
    }
  }
  if (compare) return focusedSections(blocks, focus, compare, all);
  const ref = /\[(\d+)\]/.exec(focus);
  if (ref) {
    const at = find(new RegExp("^\\[" + ref[1] + "\\]"));
    if (at >= 0) return { reason: "reference", target: [at] };
  }
  const appendix = /(?:附录|appendix)\s*([a-z]|\d+)/i.exec(focus);
  if (appendix) {
    const heading = new RegExp("^(?:附录|appendix)\\s*" + appendix[1] + "(?![a-z0-9])", "i");
    const at = blocks.findIndex(b => b.kind === "heading" && heading.test(b.text.trimStart()));
    if (at >= 0) return { reason: "appendix", target: section(at) };
  }
  if (/封面|标题.{0,12}作者|cover page|title and authors/i.test(focus)) {
    const first = all.filter(i => blocks[i].page === 1);
    const boundary = first.find(i => i > 0 && blocks[i].kind === "heading" && blocks[i - 1].kind === "paragraph" &&
      first.slice(0, i).some(j => blocks[j].kind === "heading"));
    if (first.length) return { reason: "cover", target: first.slice(0, boundary) };
  }
  if (/跨页|across pages|page break/i.test(focus)) {
    const at = blocks.findIndex((b, i) => i > 0 && b.page !== blocks[i - 1].page && b.kind === "paragraph" &&
      blocks[i - 1].kind === "paragraph" && !/[.!?。！？]$/.test(blocks[i - 1].text.trimEnd()));
    if (at >= 0) return { reason: "cross_page", target: [at - 1, at] };
  }
  return focusedSections(blocks, focus, compare, all);
}

// A match spanning every block still needs an atomic budget. Only an absent target permits clipping.
export function pdfTarget(blocks, focus) {
  return pdfSelection(blocks, focus).target;
}

export function selectPdfBlocks(blocks, focus) {
  return pdfTarget(blocks, focus) ?? [...blocks.keys()];
}
