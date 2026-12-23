// SPDX-License-Identifier: MIT
import { decodeEntities } from "./providers.mjs";

const limit = 3 * 1024 * 1024;
const maxBlocks = 32768;
class StructureLimit extends Error {}
const failed = reason => ({ blocks: [], reason });
const compact = text => text.replace(/[ \t\r\n\f]+/g, " ").trim();
const words = names => new Set(names.split(" "));
const voids = words("area base br col embed hr img input link meta param source track wbr");
const skipped = words("nav footer form button template svg canvas select dialog object");
const boundaries = words("address article aside blockquote dd div dl dt fieldset figcaption figure h1 h2 h3 h4 h5 h6 header hr li main ol p section ul");
const headOnly = words("base basefont bgsound link meta");
const rawText = words("script style title noscript iframe textarea noframes");
const entities = { minus: "−", times: "×", divide: "÷", le: "≤", ge: "≥", ne: "≠",
  micro: "µ", deg: "°", plusmn: "±", sup2: "²", sup3: "³", bull: "•", copy: "©", reg: "®" };
function decode(text) {
  if (!text.includes("&")) return text;
  // V8 retains the matches of a callback replacement. Split only after an entity terminator.
  let output = "";
  for (let start = 0; start < text.length;) {
    const boundary = text.indexOf(";", start + 16384);
    const end = boundary < 0 ? text.length : boundary + 1;
    const chunk = text.slice(start, end).replace(/&([a-z0-9]+);/g,
      (all, key) => Object.hasOwn(entities, key) ? entities[key] : all);
    output += decodeEntities(chunk);
    start = end;
  }
  return output.toWellFormed();
}

const charset = type => type?.match(/;\s*charset\s*=\s*["']?([\w-]+)/i)?.[1];
const strictText = (input, encoding) => new TextDecoder(encoding, { fatal: true }).decode(input);

function htmlHints(input) {
  const head = Buffer.from(input.subarray(0, 4096)).toString("latin1");
  let language, encoding;
  try {
    for (const { name, attrs, closing, text } of tokens(head)) {
      if (text?.trim() || closing && name === "head") break;
      if (name && name !== "html" && name !== "head" && !headOnly.has(name) && !rawText.has(name)) break;
      if (name === "html") language ??= attrs.lang;
      if (name === "meta") {
        encoding = attrs.charset || (/^content-type$/i.test(attrs["http-equiv"]) && charset(attrs.content));
        if (encoding) break;
      }
    }
  } catch { /* The bounded prefix can end in the middle of a tag. */ }
  return { language, encoding };
}

const unprintable = /[\x00-\x08\x0b\x0e-\x1f\x7f-\x9f\ud800-\udfff\ufffd]/u;

// Numeric references with no valid scalar value could silently merge adjacent digits.
function checkDecoded(text, html) {
  if (!unprintable.test(text) && !(html && text.includes("&#"))) return;
  if (!html || /[\x01-\x08\x0b\x0e-\x1f\x7f-\x9f]/.test(text)) throw new SyntaxError();
  const faults = [];
  // Some server-rendered pages use literal NUL delimiters in their embedded state.
  for (const match of text.matchAll(/[\x00\ufffd]|&#(?:x([\da-f]+)|(\d+));/gi)) {
    const value = match[1] ? parseInt(match[1], 16) : Number(match[2]);
    if (value <= 0x10ffff && !unprintable.test(String.fromCodePoint(value))) continue;
    if (faults.push(match.index) > 8) throw new SyntaxError();
  }
  if (!faults.length) return;
  // Only comments and script/style contents are excluded unconditionally by the HTML tokenizer.
  function skip(start, end) {
    while (faults[0] >= start && faults[0] < end) faults.shift();
  }
  for (const token of tokens(text, skip)) if (!faults.length) return;
  if (faults.length) throw new SyntaxError();
}

function decodeHtml(input, header) {
  const wide = input.includes(0);
  if (!wide) {
    try { return strictText(input, "utf-8"); }
    catch { /* A legacy declaration can still account for the full byte stream. */ }
  }
  // Preserve words containing multiple valid UTF-8 letters despite a permissive legacy label.
  const utf8 = new TextDecoder().decode(input);
  if (!wide && /(?=[^\x00-\x7f])\p{L}\p{L}{0,32}(?=[^\x00-\x7f])\p{L}/u.test(utf8)) return utf8;
  const { language, encoding } = htmlHints(input);
  let candidate;
  for (const label of new Set([header, encoding])) {
    if (!label) continue;
    let text;
    try {
      const decoder = new TextDecoder(label, { fatal: true });
      if (decoder.encoding === "utf-8" || decoder.encoding.startsWith("utf-16") !== wide) continue;
      // Windows-1252 accepts damaged bytes and can turn a single UTF-8 unit symbol into mojibake.
      if (decoder.encoding === "windows-1252" && /[^\x00-\x7f\ufffd]/u.test(utf8)) continue;
      text = decoder.decode(input);
    } catch { continue; }
    if (candidate !== undefined && candidate !== text) throw new SyntaxError();
    candidate = text;
  }
  if (candidate !== undefined) return candidate;

  // A script match alone cannot distinguish GB18030, Big5 and Shift_JIS.
  if (!header && !encoding && !wide) {
    const label = /^zh-(?:cn|hans)(?:-|$)/i.test(language) ? "gb18030" :
      /^zh-(?:tw|hant)(?:-|$)/i.test(language) ? "big5" : /^ja(?:-|$)/i.test(language) ? "shift_jis" : null;
    if (label) {
      let text;
      try { text = strictText(input, label); }
      catch { return utf8; }
      const pattern = label === "shift_jis" ? /[\p{Script=Hiragana}\p{Script=Katakana}]{2}/u : /\p{Script=Han}{4}/u;
      for (const token of tokens(text)) if (token.text && pattern.test(token.text)) return text;
    }
  }
  return utf8;
}

function decodeText(input, contentType, html, article) {
  if (typeof input === "string") return input;
  if (input[0] === 0xff && input[1] === 0xfe) return strictText(input, "utf-16le");
  if (input[0] === 0xfe && input[1] === 0xff) return strictText(input, "utf-16be");
  if (input[0] === 0xef && input[1] === 0xbb && input[2] === 0xbf)
    return new TextDecoder("utf-8", { fatal: !article }).decode(input);
  const header = charset(contentType);
  if (html && article) return decodeHtml(input, header);
  const head = !header && html ? Buffer.from(input.subarray(0, 4096)).toString("latin1") : "";
  return strictText(input, header || head.match(/<meta\b[^>]*\bcharset\s*=\s*["']?([\w-]+)/i)?.[1] || "utf-8");
}

function result(title, blocks, hash, anchor) {
  if (!blocks.length) return { title, blocks, reason: "empty_body" };
  if (!hash) return { title, blocks };
  if (anchor === undefined || anchor >= blocks.length) return { title, blocks, reason: "anchor_missing" };
  return { title, blocks, anchor };
}

// Scan each quoted value before looking for '>'. Text resembling markup inside attributes is inert.
function* tokens(html, skip) {
  const startTag = /<(\/?)([a-z][\w:.-]*)(?=[\s/>])/iy;
  const attribute = /([^\s"'<>/=]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>]+)))?/gy;
  let i = 0, count = 0;
  while (i < html.length) {
    const start = html.indexOf("<", i);
    if (start === -1) { yield { text: html.slice(i) }; break; }
    if (start !== i) yield { text: html.slice(i, start) };
    if (++count > 100000) throw new StructureLimit();
    if (html.startsWith("<!--", start)) {
      const end = html.indexOf("-->", start + 4);
      if (end === -1) throw new SyntaxError();
      skip?.(start + 4, end);
      i = end + 3;
      continue;
    }
    if (html[start + 1] === "!" || html[start + 1] === "?") {
      const end = html.indexOf(">", start + 2);
      if (end === -1) throw new SyntaxError();
      i = end + 1;
      continue;
    }
    startTag.lastIndex = start;
    const tag = startTag.exec(html);
    if (!tag) { yield { text: "<" }; i = start + 1; continue; }
    const name = tag[2].toLowerCase(), closing = Boolean(tag[1]), attrs = Object.create(null);
    i = startTag.lastIndex;
    let attributeCount = 0;
    while (i < html.length && html[i] !== ">") {
      if (/\s|\//.test(html[i])) { i++; continue; }
      if (++attributeCount > 512) throw new StructureLimit();
      attribute.lastIndex = i;
      const attr = attribute.exec(html);
      if (!attr) throw new SyntaxError();
      const key = attr[1].toLowerCase();
      attrs[key] ??= decode(attr[2] ?? attr[3] ?? attr[4] ?? "");
      i = attribute.lastIndex;
    }
    if (i++ >= html.length) throw new SyntaxError();
    if (!closing && rawText.has(name)) {
      // Raw-text elements may contain tags and quoted HTML; never tokenize their contents.
      const end = new RegExp("</" + name + "\\s*>", "ig");
      end.lastIndex = i;
      const close = end.exec(html);
      if (!close) throw new SyntaxError();
      if (name === "script" || name === "style") skip?.(i, close.index);
      yield { name, attrs, raw: name === "title" ? html.slice(i, close.index) : "" };
      i = end.lastIndex;
    } else yield { name, closing, attrs, selfClosing: voids.has(name) || html[i - 2] === "/" };
  }
}

function hidden(name, attrs, allowButton = false, chat = false) {
  const aria = attrs["aria-hidden"];
  return (skipped.has(name) && !(allowButton && name === "button")) ||
    "hidden" in attrs || (chat ? aria?.trim() : aria)?.toLowerCase() === "true" ||
    /^(?:navigation|contentinfo)$/i.test(attrs.role) ||
    chat && (name === "details" && !("open" in attrs) || hiddenClass.test(attrs.class) ||
      transparent.test(attrs.style) || hiddenContent.test(attrs.style)) ||
    /(?:^|;)\s*(?:display\s*:\s*none|visibility\s*:\s*hidden)\b/i.test(attrs.style);
}

const hiddenClass = /(?:^|\s)(?:hidden|invisible|sr-only|visually-hidden|d-none|opacity-0)(?:\s|$)/;
const hiddenContent = /(?:^|;)\s*(?:content-visibility\s*:\s*hidden|visibility\s*:\s*collapse)\s*(?:!\s*important\s*)?(?:;|$)/i;
const transparent = /(?:^|;)\s*opacity\s*:\s*[+-]?(?:0+(?:\.0*)?|\.0+)%?\s*(?:!\s*important\s*)?(?:;|$)/i;

// Some static metadata is rendered as a button. Never use attributes or icon text as its value.
function buttonLabel(stream, modelHeader, chat) {
  let label = "", depth = 1, icon = 0, valid = true, wrapped = false;
  while (true) {
    const next = stream.next();
    if (next.done) return;
    const { name, attrs, text, closing, selfClosing } = next.value;
    if (name === "button") {
      if (closing && --depth === 0) break;
      if (!closing && !selfClosing) depth++;
      valid = false;
    } else if (name === "svg") {
      if (!selfClosing) icon += closing ? -1 : 1;
      if (icon < 0) valid = false;
    } else if (!icon && text !== undefined) {
      if (label.length + text.length > 256) valid = false;
      if (valid) label += decode(text);
    } else if (!icon) {
      if (modelHeader && name === "div") wrapped = true;
      else if (!/^(span|b|strong|em|i)$/.test(name)) valid = false;
      if (!closing && hidden(name, attrs, false, chat)) valid = false;
    }
  }
  label = label.replace(/[\p{Zs}\t\r\n\f]+/gu, " ").trim();
  if (!valid || icon) return;
  if (modelHeader && /^License: [a-z0-9][a-z0-9.+_-]{0,63}$/i.test(label)) return label;
  if (!wrapped && /^(?:sort(?: by)?|排序(?:方式)?)[:：] *[\p{L}\p{N}][\p{L}\p{N} .&()_-]{0,63}$/iu.test(label)) return label;
}

// A hidden column must occupy the same position in the header and every data row.
function labelRepositoryTable(rows) {
  const [rank, name, metric] = rows[0].map(c => c.text);
  if (rows[0].length !== 3 || !/^(?:#|rank|排名|名次)$/i.test(rank) ||
      !/^(?:repository|project|项目|仓库)$/i.test(name) || !metricLabel.test(metric)) return;
  for (const [index, cells] of rows.entries()) {
    if (cells.length !== 3 || cells.some(c => c.header !== !index || c.rowspan !== 1 || c.colspan !== 1)) return;
    if (!index) continue;
    const [position, project, value] = cells;
    if (position.text !== String(index) || !metricValue.test(value.text) ||
        !/^[\w.-]+\/[\w.-]+(?: |$)/.test(project.text) || /[|\r\n]|\p{L}+=\d/u.test(project.text)) return;
  }
  if (rank === "#") rows[0][0].text = "Rank";
  for (const [, project, value] of rows.slice(1)) {
    project.text = project.text.replace(" ", " | ");
    value.text = "| " + metric + "=" + value.text;
  }
}

function tableBlock(annotate) {
  const rows = [];
  let row, cell, count = 0, layout, mask, seen;
  const span = value => /^\d{1,4}$/.test(value) && Number(value) > 0 ? Number(value) : 1;
  return {
    append(text) {
      if (!cell) return;
      if (annotate && row.length === 2 && /[\w.-]$/.test(cell.text) && /^[\w.-]/.test(text)) annotate = false;
      if (annotate && row.length !== 2 && text.trim()) {
        if (seen) annotate = false;
        seen = true;
      }
      cell.text += text;
    },
    skip(name, attrs) {
      if (name === "tr" || name === "table" || name === "col" || name === "colgroup") annotate = false;
      if (name !== "td" && name !== "th") return;
      if (!row || cell || attrs.rowspan || attrs.colspan) annotate = false;
      else mask += "0";
    },
    tag(name, closing, attrs) {
      if (name === "tr") {
        if (cell || !!row !== closing) annotate = false;
        if (closing) {
          layout ??= mask;
          if (layout !== mask) annotate = false;
        }
        mask = "";
        cell = null;
        row = closing ? null : [];
        if (row) rows.push(row);
      } else if (name === "td" || name === "th" || name === "caption") {
        if (closing) { cell = null; return; }
        if (++count > maxBlocks) throw new StructureLimit();
        if (!row || name === "caption" || cell) annotate = false;
        if (!row || name === "caption") { row = []; rows.push(row); }
        mask += "1";
        seen = false;
        cell = { header: name === "th", text: "", colspan: span(attrs.colspan), rowspan: span(attrs.rowspan) };
        row.push(cell);
      } else if (cell && (name === "br" || name === "sup" || boundaries.has(name))) cell.text += " ";
      if (name === "col" || name === "colgroup" || name === "details" || name === "sup" ||
          cell && row.length !== 2 && !closing && (attrs.title || attrs["data-label"] || attrs["aria-label"])) annotate = false;
    },
    finish() {
      for (const cells of rows) for (const value of cells) value.text = compact(value.text);
      const render = () => rows.map(cells => cells.map(c => c.text).join(" ")).join("\n");
      let text = render();
      if (annotate && !row && rows.length >= 3 && text.length >= 2048) {
        labelRepositoryTable(rows);
        text = render();
      }
      return { kind: "table", rows, text };
    },
  };
}

const challenge = /^(?:安全验证|验证码|请输入验证码继续访问|人机验证|访问验证|请完成(?:人机|安全)?验证|请验证您是人类|just a moment|enable javascript and cookies to continue|checking your browser(?: before accessing .+)?|verify (?:that )?you(?:'re| are) (?:a )?human|attention required|security check|captcha)[\s.!…！。]*(?:[|·-].*)?$/i;

const loading = /^(?:loading(?: (?:data|content|results|page))?|please wait|正在加载(?:数据|内容|页面)?|加载中|请稍候|请启用(?:脚本|javascript)|(?:please |you need to )?enable javascript(?: to (?:continue|run this app))?)[\s.!…！。]*$/i;

// Only independently meaningful rows can be paged. A blank or spanning cell can refer to another row.
function splitTable({ rows, text }, blocks) {
  if (text.length < 2048 || rows.length < 3) return false;
  const h = rows[0].length === 1 && !rows[0][0].header ? 1 : 0;
  const width = rows[h].length;
  if (width < 2 || !rows[h].every(c => c.header) || rows.some((row, i) =>
    i >= h && (row.length !== width || row.some((c, j) =>
      !c.text || c.rowspan !== 1 || c.colspan !== 1 || (i > h && j > 0 && c.header))))) return false;
  const lines = text.split("\n");
  if (lines.length !== rows.length) return false;
  const tableHeader = blocks.length, tableEnd = tableHeader + rows.length - h;
  if (tableEnd > maxBlocks) throw new StructureLimit();
  blocks.push({ kind: "table", tableHeader, tableEnd, rows: rows.slice(0, h + 1), text: lines.slice(0, h + 1).join("\n") });
  for (let i = h + 1; i < rows.length; i++) {
    blocks.push({ kind: "table", tableHeader, tableEnd, rows: [rows[i]], text: lines[i] });
  }
  return true;
}

const containers = words("div section aside fieldset ul ol article li");
const filterPanel = /^(?:(?:edit|show|hide) (?:[\p{L} ]{1,32} )?)?filters?$|^(?:筛选(?:条件|选项)?|过滤器)$/iu;
const restriction = /^(?:仅|只|不|除|但|注意|适用|条件|说明|only\b|except\b|unless\b|not\b|excludes?\b|applies\b|note\b|conditions?\b)/i;

const compactCount = new Intl.NumberFormat("en-US", { notation: "compact", maximumSignificantDigits: 3 });
function visibleCounters(row, detail) {
  const keys = ["downloads", "likes"];
  if (!keys.every(key => Number.isSafeInteger(row[key]) && row[key] >= 0)) return;
  const parts = detail.split("•").map(s => s.trim()).filter(Boolean);
  const updated = parts.findIndex(s => /^Updated\s/i.test(s));
  if (updated < 0 || /\b(?:likes?|downloads?)\b/i.test(detail)) return;
  const counts = parts.slice(updated + 1);
  const active = keys.filter(key => row[key] > 0);
  if (!active.length || counts.length < active.length || !counts.every(s => /^\d+(?:\.\d+)?[kMB]?$/.test(s))) return;
  const metrics = {};
  for (const [i, key] of active.entries()) {
    const displayed = counts.at(i - active.length);
    if (displayed !== compactCount.format(row[key]).replace("K", "k") ||
        parts.indexOf(displayed) !== parts.lastIndexOf(displayed)) return;
    metrics[key] = displayed;
  }
  return metrics;
}

// Page state can label visible icon counters. Never copy its raw values into the snapshot.
function labelCounters(blocks, start, data) {
  let state;
  try {
    state = JSON.parse(data);
    if (!state?.initialValues || JSON.stringify(state) !== data) return;
  } catch { return; }
  const lists = Object.values(state.initialValues).filter(a => Array.isArray(a) && a[0]?.id);
  if (lists.length !== 1) return;
  const [rows] = lists;
  if (rows.length < 2 || rows.length > 100 || new Set(rows.map(r => r?.id)).size !== rows.length) return;
  const items = blocks.slice(start).filter(b => b.item && b.kind === "heading");
  if (items.length !== rows.length || !items.every((b, i) => b.item.length === 2 &&
      b.text === rows[i]?.id && b.item[0] === items[0].item[0] + 2 * i)) return;
  for (const [i, item] of items.entries()) {
    item.catalogSize = items.length;
    const metrics = visibleCounters(rows[i], blocks[item.item[1]].text);
    if (metrics) item.metrics = metrics;
  }
}

// Keep the complete snapshot in source order. Only tag closed, unambiguous regions for the chat view.
function articleLayout(blocks) {
  const stack = [];
  let checked = 0, item, catalog, markdown;
  return ({ name, attrs, closing, selfClosing }) => {
    if (selfClosing || !containers.has(name)) return;
    if (!closing) {
      const region = { name, start: blocks.length };
      stack.push(region);
      if (!markdown && /(?:^|\s)markdown-body(?:\s|$)/.test(attrs.class)) markdown = region;
      if (name === "article" || name === "li") {
        if (item) item.nested = true;
        else item = region;
      } else {
        const data = attrs["data-props"];
        if (!catalog && !item && data && data.length <= 128 * 1024 && data.includes('"initialValues"')) {
          catalog = region;
          region.data = data;
        }
        region.controls = filterPanel.test(attrs["aria-label"]) ||
          /(?:^|\s)(?:filters|filter-panel|facets)(?:\s|$)/i.test(attrs.class) ||
          /^(?:filters|filter-panel|facets)$/i.test(attrs.id);
      }
      return;
    }
    const region = stack.pop();
    if (region?.name !== name) {
      stack.length = 0;
      item = markdown = undefined;
      return;
    }
    const { start } = region;
    const count = blocks.length - start;
    if (region === catalog) labelCounters(blocks, start, region.data);
    if (region === markdown) {
      for (let i = start; i < blocks.length; i++) blocks[i].markdown = true;
      markdown = undefined;
    }
    if (region === item) {
      item = undefined;
      if (region.nested || count < 2 || count > 4) return;
      const [title, ...details] = blocks.slice(start);
      if ((title.kind !== "heading" && title.kind !== "list" && !(name === "li" && title.kind === "paragraph")) || title.text.length > 160 ||
          !details.every(b => b.kind === "paragraph" && b.text.length <= 240) ||
          !details.some(b => /\d/.test(b.text))) return;
      const group = Array.from({ length: count }, (_, i) => start + i);
      for (const index of group) blocks[index].item = group;
      return;
    }
    // Test each block at most once, even in deeply nested wrappers.
    if (start < checked || count < 8 || region.controls === undefined) return;
    const heading = blocks[start].text;
    if (!region.controls && !(filterPanel.test(heading) &&
        (name === "aside" || name === "fieldset" || /^edit /i.test(heading)))) return;
    checked = blocks.length;
    const rows = blocks.slice(start);
    if (rows.every(b => !b.item && !b.rows && b.kind !== "code" && b.text.length <= 80 &&
        !restriction.test(b.text) && !/[。！？!?;；:：/\n]/.test(b.text))) {
      for (const b of rows) b.control = true;
    }
  };
}

// Keep unbound counts in the snapshot, with the same attribution rule for fetch and local lookup.
function repositoryCounter(text, link) {
  if (text.length > 96) return;
  const match = /^(?:([a-z]+)\s*[:：]?\s*\d[\d,.]*[kmb]?|\d[\d,.]*[kmb]?\s*([a-z]+))$/iu.exec(text);
  const label = match?.[1] ?? match?.[2];
  if (/^stars?$/i.test(label)) return link === "stargazers";
  if (/^watch(?:ing|ers?)$/i.test(label)) return link === "watchers";
  if (/^forks?$/i.test(label)) return link === "forks" || link === "network/members";
}

// ARIA tables can use inline tags for every column. Preserve field gaps, not arbitrary inline tag boundaries.
function cellSpacing() {
  const stack = [];
  const gap = /(?:^|\s)gap(?:-[xy])?-(?:[1-9]\d*(?:\.\d+)?|0\.\d+|px)(?:\s|$)/;
  const inset = /(?:^|\s)[mp][ls]-(?:[1-9]\d*(?:\.\d+)?|0\.\d+|px)(?:\s|$)/;
  return ({ name, closing, attrs, selfClosing }) => {
    if (boundaries.has(name)) stack.length = 0;
    if (selfClosing) return false;
    if (closing) {
      if (stack.at(-1)?.name === name) stack.pop();
      else stack.length = 0;
      return false;
    }
    const cell = /^(?:cell|gridcell|rowheader|columnheader)$/i.test(attrs.role);
    if (!cell && !stack.length) return false;
    const spaced = gap.test(attrs.class) && /(?:^|\s)(?:inline-)?(?:flex|grid)(?:\s|$)/.test(attrs.class);
    const separate = cell || spaced || stack.at(-1)?.spaced || inset.test(attrs.class);
    stack.push({ name, spaced });
    return separate;
  };
}

const metricLabel = /^(?:stars?|forks?|watchers?|followers?|likes?|views?|visits?|downloads?|contributors?|issues?|下载量|访问量|浏览量|收藏数|点赞数|关注数|贡献者数)$/i;
const metricValue = /^(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?(?:[kmb]|万|亿)?$/i;

// An ordered grid is a table only when the adjacent header and every closed item
// agree on the direct columns. Never infer a rank from the position of a search hit.
function orderedGrid(blocks) {
  const stack = [];
  let previous;
  function columns(region) {
    const cells = region.cells ?? [];
    const visible = cells.filter(Boolean);
    if (visible.length !== 3 || visible[0].start !== region.start || visible.at(-1).end !== blocks.length ||
        visible.some(({ start, end }, i) => start === end || (i && start !== visible[i - 1].end))) return;
    const [rank, subject, count] = visible;
    if (rank.end - rank.start !== 1 || count.end - count.start !== 1 || subject.end - subject.start > 3 ||
        rank.nodes !== 1 || count.nodes !== 1 || count.ambiguous || rank.ambiguous) return;
    const group = blocks.slice(region.start);
    if (group.some(b => b.kind !== "paragraph" || b.text.length > 512 || b.control || b.rows)) return;
    return { mask: cells.map(c => +!!c).join(""),
      rank: group[0].text, subject: group.slice(1, -1).map(b => b.text), count: group.at(-1).text };
  }
  return ({ name, attrs, closing, selfClosing, text }, skipped = false) => {
    const current = stack.at(-1);
    if (text !== undefined) {
      if (current && text.trim()) current.nodes++;
      return;
    }
    if (current && !closing && !skipped && (name === "details" || name === "sup" ||
        attrs.title || attrs["data-label"] || attrs["aria-label"])) current.ambiguous = true;
    if (!containers.has(name) && !/^(?:dl|dt|dd)$/.test(name)) return;
    if (skipped || selfClosing) {
      if (name === "div" && stack.length) (stack.at(-1).cells ??= []).push(null);
      if (name === "li" && stack.at(-1)?.grid) stack.at(-1).grid = undefined;
      previous = undefined;
      return;
    }
    if (!closing) {
      const region = { name, start: blocks.length, nodes: 0,
        ambiguous: !!(attrs.title || attrs["data-label"] || attrs["aria-label"]) };
      if (previous?.end === blocks.length && previous.parent === stack.at(-1)) {
        if (name === "ol" && previous.head && !("reversed" in attrs) && (attrs.start ?? "1") === "1")
          region.grid = { ...previous.head, start: previous.start, data: [], next: blocks.length };
        if (name === "dd" && previous.term) region.term = previous.start;
      }
      previous = undefined;
      if (name === "li" && "value" in attrs && stack.at(-1)?.grid) stack.at(-1).grid = undefined;
      stack.push(region);
      return;
    }
    const region = stack.pop();
    previous = undefined;
    if (region?.name !== name) { stack.length = 0; return; }
    const parent = stack.at(-1), { start } = region, end = blocks.length;
    if (name === "dt" && parent?.name === "dl" && end === start + 1 && blocks[start].kind === "paragraph")
      previous = { parent, start, end, term: true };
    if (name === "dd" && region.term !== undefined && end === start + 1 &&
        blocks[start].kind === "paragraph" && !blocks[start].item && !blocks[region.term].item) {
      blocks[region.term].item = blocks[start].item = [region.term, start];
    }
    if (name === "div") {
      if (parent && (parent.name === "div" || parent.name === "li")) (parent.cells ??= []).push({ start, end, nodes: region.nodes, ambiguous: region.ambiguous });
      const head = end - start === 3 && columns(region);
      if (head && /^(?:rank|排名|名次)$/i.test(head.rank) && head.subject.length === 1 &&
          /^(?:repository|project|item|name|model|项目|仓库|名称|模型)$/i.test(head.subject[0]) && metricLabel.test(head.count))
        previous = { parent, start, end, head };
    }
    if (name === "li" && parent?.grid) {
      const grid = parent.grid, item = columns(region), number = grid.data.length + 1;
      const medal = ["🥇", "🥈", "🥉"][number - 1];
      if (!item || grid.mask !== item.mask || grid.next !== start ||
          (item.rank !== String(number) && item.rank !== medal) || !metricValue.test(item.count) ||
          !/\p{L}/u.test(item.subject[0]) || item.subject.some(s => /[\r\n|]|[\p{L}]+=\d/u.test(s))) {
        parent.grid = undefined;
        return;
      }
      grid.data.push([String(number), item.subject.join(" | ") + " |", grid.count + "=" + item.count]);
      grid.next = end;
    }
    if (name !== "ol" || !region.grid || region.grid.next !== end || region.grid.data.length < 2) return;
    const { start: tableHeader, rank, subject, count, data } = region.grid;
    const tableEnd = tableHeader + 1 + data.length;
    blocks.length = tableHeader;
    for (const values of [[rank, subject[0], count], ...data]) {
      const header = blocks.length === tableHeader;
      const cells = values.map(text => ({ text, header, colspan: 1, rowspan: 1 }));
      blocks.push({ kind: "table", tableHeader, tableEnd, rows: [cells], text: values.join(" ") });
    }
  };
}

function htmlPage(html, hash, fragment, sortLabels, readCards, preferArticleContent, modelCard, repository,
  allowMetrics = preferArticleContent && !repository) {
  const blocks = [];
  const layout = preferArticleContent && articleLayout(blocks);
  const grid = preferArticleContent && !fragment && !readCards && !repository && orderedGrid(blocks);
  const spacing = preferArticleContent && cellSpacing();
  const spanRows = [];
  let gap = false, metric, afterMetric = false, annotated = false, hiddenHead = false;
  const labels = new Set();
  const cards = [];
  let card, modelHeader = false, widgetDepth = 0;
  let title = "", anchor, inHead = false, skippedTag, depth = 0, scripts = false, verification = false;
  let kind = "paragraph", text = "", table, nested = 0, counter, program = false;
  function emit(block) {
    if (!block.text.trim()) return;
    if (blocks.length >= maxBlocks) throw new StructureLimit();
    if (preferArticleContent && block.rows && splitTable(block, blocks)) return;
    // Only paginate ordinary reports. Keeping a wrapped paragraph atomic prevents
    // a line break or a footer from separating a condition from the statement.
    if (preferArticleContent && !fragment && !program && block.kind === "code" && block.text.length > 1024 &&
        /\[Page \d{1,5}\][ \t]*$/m.test(block.text)) {
      const parts = block.text.split(/\r?\n[ \t]*\r?\n(?:[ \t]*\r?\n)*/).map(p => p.trim()).filter(Boolean);
      const note = /^(?:only\b|except\b|unless\b|not\b|but\b|excludes?\b|conditions?:|仅|除|但|不得|不含|注意)/i;
      const page = /\[Page \d{1,5}\]$/;
      const paragraphs = [];
      for (const part of parts) {
        if (note.test(part) && paragraphs.length) {
          const previous = paragraphs.at(-1);
          if (page.test(previous) || paragraphs.slice(-3).some(p => page.test(p)) && !/[.!?。！？]$/.test(previous)) {
            blocks.push(block);
            return;
          }
          paragraphs[paragraphs.length - 1] += "\n\n" + part;
        } else paragraphs.push(part);
      }
      if (parts.length >= 3 && parts.some(p => /[a-z]{3,} [a-z]{3,} [a-z]{3,}[^{};]{0,400}[.!?]$/i.test(p))) {
        if (blocks.length + paragraphs.length > maxBlocks) throw new StructureLimit();
        for (const text of paragraphs) blocks.push({ kind: "code", text });
        return;
      }
    }
    blocks.push(block);
  }
  function flush() {
    const value = kind === "code" ? text : text.replace(/[ \t\f]+/g, " ").trim();
    const bound = repository && kind !== "code" ? repositoryCounter(value, counter) : undefined;
    emit({ kind, text: value, ...(bound !== undefined && { counter: bound }) });
    gap = afterMetric = false;
    counter = undefined;
    text = "";
  }
  const stream = tokens(html);
  for (const token of stream) {
    const { name, attrs, closing } = token;
    // Any intervening tag, including hidden markup, invalidates the label before visibility filtering.
    if (metric && token.text === undefined) {
      if (closing && name === metric.name && text.length - metric.start <= 40) {
        const value = text.slice(metric.start).trim();
        if (metricValue.test(value)) {
          text = text.slice(0, metric.start) + (metric.start ? " " : "") + metric.label + "=" + value;
          annotated = afterMetric = true;
        }
      }
      metric = undefined;
    }
    // Reserve a position before visibility filtering so a hidden card cannot promote its successor.
    const reserve = readCards && labels.size && name === "article" && !closing && cards.length < 10;
    if (reserve) cards.push(null);
    if (skippedTag) {
      if (name === skippedTag && (closing || !token.selfClosing)) {
        depth += closing ? -1 : 1;
        if (!depth) skippedTag = undefined;
      }
      continue;
    }
    if (name === "head") {
      inHead = !closing;
      hiddenHead = inHead && preferArticleContent && hidden(name, attrs, false, true);
      continue;
    }
    if (name === "body") inHead = false;
    if (token.raw !== undefined) {
      if (name === "title" && !title && !(inHead && hiddenHead) && !(preferArticleContent && hidden(name, attrs, false, true)))
        title = compact(decode(token.raw));
      if (name === "script" && (!attrs.type || /javascript|ecmascript|^module$/i.test(attrs.type))) scripts = true;
      continue;
    }
    if (inHead) {
      if (headOnly.has(name) || token.text !== undefined && !token.text.trim()) continue;
      inHead = false;
    }
    if (grid && (token.text !== undefined || !boundaries.has(name))) grid(token);
    if (token.text !== undefined) {
      const value = decode(token.text);
      if ((gap || afterMetric) && value) {
        const continuation = afterMetric && /^(?:[.,](?:\d|$)|%)/.test(value);
        const punctuation = /^[\s.,!?:;%）。，、：！？；】)\]]/u.test(value);
        if (text && !/[\s([（【]$/u.test(text) && (continuation || !punctuation)) text += " ";
        gap = afterMetric = false;
      }
      if (table) table.append(value);
      else text += kind === "code" ? value : value.replace(/[\n\r]/g, " ");
      continue;
    }
    if (!closing) {
      if (/captcha|challenge-form|cf-challenge|cf-turnstile/i.test([attrs.id, attrs.class, attrs.action].join(" "))) {
        verification = true;
      }
      if (hidden(name, attrs, sortLabels, preferArticleContent)) {
        if (grid) grid(token, true);
        if (table && !nested) table.skip(name, attrs);
        if (!token.selfClosing) { skippedTag = name; depth = 1; }
        continue;
      }
      if (allowMetrics && /(?:^|\s)columnheader(?:\s|$)/i.test(attrs.role)) {
        // Column order is unknown. A late header also invalidates earlier annotations.
        if (annotated) return htmlPage(html, hash, fragment, sortLabels, readCards, preferArticleContent, modelCard, repository, false);
        allowMetrics = false;
      }
      if (card && name === "a" && attrs.href && card.href === null)
        card.href = attrs.href.length <= 256 ? attrs.href : "";
      if (sortLabels && name === "button") {
        const label = !token.selfClosing && buttonLabel(stream, modelHeader, preferArticleContent);
        if (label && !table && kind !== "code") {
          flush();
          labels.add(blocks.length);
          emit({ kind: "paragraph", text: label });
        }
        continue;
      }
      if (fragment && anchor === undefined && (attrs.id === fragment || name === "a" && attrs.name === fragment)) {
        if (!table && kind !== "code") flush();
        anchor = blocks.length;
      }
    }
    if (kind === "code") {
      if (name === "pre" && closing) { flush(); kind = "paragraph"; program = false; }
      else if (name === "code" && !closing) program = true;
      else if (name === "br") text += "\n";
      continue;
    }
    if (table) {
      if (name === "table") {
        if (!closing) table.skip(name, attrs);
        nested += closing ? -1 : 1;
        if (nested < 0) { emit(table.finish()); table = undefined; }
      } else if (!nested) table.tag(name, closing, attrs);
      else if (name === "td" || name === "tr") table.append(" ");
      continue;
    }
    if (preferArticleContent && name === "span" && !token.selfClosing) {
      const row = closing ? spanRows.pop() : /^row$/i.test(attrs.role);
      if (!closing) spanRows.push(row);
      if (row) flush();
    }
    if (spacing && spacing(token)) gap = true;
    if (repository && name === "a") {
      // Bind a visible count to the final repository URL. Never expose attributes or related projects as its value.
      if (closing && counter) flush();
      if (!closing) {
        const link = /^(?:https:\/\/github\.com)?(\/[\w.-]+\/[\w.-]+)\/(stargazers|forks|watchers|network\/members)\/?$/i.exec(attrs.href);
        counter = !text.trim() && link?.[1].toLowerCase() === repository && link[2].toLowerCase();
      }
    }
    if (name === "br") text += "\n";
    else if (name === "table" && !closing) { flush(); table = tableBlock(!!grid); nested = 0; }
    else if (name === "pre" && !closing) { flush(); kind = "code"; }
    else if (boundaries.has(name)) {
      flush();
      // Other headers on the same page can describe unrelated repositories.
      if (modelCard && name === "div" && !token.selfClosing) {
        if (widgetDepth) widgetDepth += closing ? -1 : 1;
        else if (!closing && attrs["data-target"] === "ModelHeader") widgetDepth = 1;
        if (!widgetDepth) modelHeader = false;
      }
      if (widgetDepth && name === "header") modelHeader = !closing && !token.selfClosing;
      if (layout) layout(token);
      if (grid) grid(token);
      if (readCards && name === "article") {
        card = undefined;
        if (reserve) {
          card = { block: blocks.length, href: null };
          cards[cards.length - 1] = card;
        }
      }
      kind = closing ? "paragraph" : name === "li" ? "list" : /^h[1-6]$/.test(name) ? "heading" : "paragraph";
    }
    if (allowMetrics && !closing && !token.selfClosing && name === "span" &&
        /^(?:cell|gridcell)$/i.test(attrs.role) && !("aria-labelledby" in attrs || "aria-label" in attrs || "title" in attrs) &&
        metricLabel.test(attrs["data-label"])) {
      metric = { name, start: text.length, label: attrs["data-label"] };
    }
  }
  if (table) emit(table.finish());
  flush();
  const content = labels.size ? blocks.filter((_, index) => !labels.has(index)) : blocks;
  const first = content[0]?.text ?? "";
  if ((verification && (challenge.test(title) || content.slice(0, 3).some(block => challenge.test(block.text)))) ||
      (!content.length && (verification || challenge.test(title))) ||
      (challenge.test(first) && (challenge.test(title) || content.length === 1))) {
    return failed("challenge");
  }
  if (scripts && (preferArticleContent && content.every(b => loading.test(b.text)) || !content.length || content.length === 1 &&
      /^(?:loading|正在加载|请启用(?:脚本|javascript)|please enable javascript(?: to (?:continue|run this app))?)[\s.!…！。]*$/i.test(first))) {
    return { title, ...failed("requires_rendering") };
  }
  const page = result(title, content.length ? blocks : [], hash, anchor);
  if (readCards) page.cards = cards;
  return page;
}

function plainPage(text, markdown, hash, fragment) {
  const blocks = [];
  let title = "", anchor, fence, start;
  for (const match of text.matchAll(/[^\r\n]+/g)) {
    const [line] = match;
    if (blocks.length >= maxBlocks) throw new StructureLimit();
    if (markdown) {
      if (fence) {
        if (/^ {0,3}(?:\x60{3,}|~{3,})[ \t]*$/.test(line) && line.trimStart().startsWith(fence)) {
          blocks.push({ kind: "code", text: text.slice(start, match.index + line.length) });
          fence = null;
        }
        continue;
      }
      fence = line.match(/^ {0,3}(\x60{3,}|~{3,})/)?.[1];
      if (fence) { start = match.index; continue; }
      const heading = line.match(/^#{1,6}\s+(.+)/)?.[1];
      if (heading) {
        if (!title) title = heading;
        if (fragment && anchor === undefined && heading.toLowerCase().replace(/[^\p{L}\p{N}_ -]/gu, "")
          .trim().replace(/ +/g, "-") === fragment) anchor = blocks.length;
        blocks.push({ kind: "heading", text: line });
        continue;
      }
    }
    if (line.trim()) blocks.push({ kind: markdown ? "markdown" : "text", text: line });
  }
  if (fence) blocks.push({ kind: "code", text: text.slice(start) });
  return result(title, blocks, hash, anchor);
}

export function parseDocument(input, contentType = "", hash = "", sortLabels = false, readCards = false,
  preferArticleContent = false, modelCard = false, repository = false) {
  if (typeof input !== "string" && !(input instanceof Uint8Array)) return failed("parse_error");
  if (Buffer.byteLength(input) > limit) return failed("too_large");
  const type = contentType.split(";", 1)[0].trim().toLowerCase();
  const html = type === "text/html" || type === "application/xhtml+xml";
  const json = type === "application/json" || type.endsWith("+json") || type === "text/json";
  if (type && !html && !json && !type.startsWith("text/") && type !== "application/xml") return failed("unsupported_type");
  let fragment;
  try { fragment = decodeURIComponent(hash.replace(/^#/, "")); } catch { fragment = ""; }
  let text;
  try {
    text = decodeText(input, contentType, html || !type, preferArticleContent);
    if (!text.isWellFormed() || !preferArticleContent && text.includes("\0")) throw new SyntaxError();
    if (preferArticleContent) checkDecoded(text, html || !type && /^\s*<(?:!doctype|[a-z])/i.test(text));
  } catch {
    return { ...failed("parse_error"), ...(preferArticleContent && { stage: "decode" }) };
  }
  try {
    if (json) {
      // Validation must not round large identifiers or rewrite decimal and escape spelling.
      JSON.parse(text);
      return result("", [{ kind: "json", text }], hash, undefined);
    }
    if (html) return htmlPage(text, hash, fragment, sortLabels, readCards, preferArticleContent, modelCard, repository);
    if (!type && /^\s*<(?:!doctype|[a-z])/i.test(text)) {
      return { ...htmlPage(text, hash, fragment, sortLabels, false, preferArticleContent, modelCard, repository), inferredType: "text/html" };
    }
    return plainPage(text, type === "text/markdown" || type === "text/x-markdown", hash, fragment);
  } catch (error) {
    return failed(error instanceof StructureLimit ? "too_large" : "parse_error");
  }
}

// Old direct consumers fall back to the page start. Structured fetch checks 'reason' instead.
export function htmlToText(html, fragment = "") {
  const { title = "", blocks, anchor } = parseDocument(html, "text/html", fragment ? "#" + fragment : "");
  const text = blocks.slice(anchor ?? 0).map(b => (b.kind === "list" ? "• " : "") + b.text).join("\n");
  return { title, text };
}
