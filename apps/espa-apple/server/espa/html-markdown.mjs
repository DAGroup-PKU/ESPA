// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// HTML -> Markdown for web_fetch, in the spirit of Jina Reader: the page's main content (main / article when there is
// one), without navigation, headers, footers, forms and scripts, as Markdown with headings, absolute links, lists,
// tables, code blocks and quotes. A small tolerant tokenizer, no dependencies; good enough for documentation,
// articles and news pages (JavaScript apps that render nothing server-side go to the cloud reader instead).

const ENTITIES = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: " ", mdash: "—", ndash: "–", hellip: "…", laquo: "«", raquo: "»",
  ldquo: "“", rdquo: "”", lsquo: "‘", rsquo: "’", middot: "·", copy: "©", reg: "®", trade: "™", times: "×", bull: "•", ensp: " ", emsp: " ", thinsp: " " };
export function decode(text) {
  return String(text).replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (m, e) => {
    if (e[0] === "#") { const n = e[1].toLowerCase() === "x" ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10); return n > 0 && n < 0x110000 ? String.fromCodePoint(n) : m; }
    return ENTITIES[e.toLowerCase()] ?? m;
  });
}

// Whole tags, quoted attributes included (an attribute may hold ">").
const TOKEN = /<!--[\s\S]*?-->|<!\[CDATA\[[\s\S]*?\]\]>|<!doctype[^>]*>|<(\/?)([a-zA-Z][\w:-]*)((?:[^>"']|"[^"]*"|'[^']*')*)>/gi;
const DROP = new Set(["script", "style", "noscript", "svg", "template", "iframe", "head", "nav", "footer", "form", "select", "button",
  "textarea", "canvas", "video", "audio", "picture", "object", "embed", "dialog", "aside", "menu"]);
const BLOCK = new Set(["p", "div", "section", "article", "main", "header", "figure", "figcaption", "dl", "dt", "dd", "address", "details", "summary",
  "center", "hgroup"]);
const VOID = new Set(["br", "hr", "img", "input", "meta", "link", "source", "wbr", "col", "area", "base", "track"]);

const attr = (attrs, name) => {
  const m = new RegExp(`(?:^|\\s)${name}\\s*=\\s*(?:"([^"]*)"|'([^']*)'|([^\\s>]+))`, "i").exec(attrs);
  return m ? decode(m[1] ?? m[2] ?? m[3] ?? "") : null;
};
const hidden = (attrs) => /\shidden(\s|=|$)|aria-hidden\s*=\s*["']?true|display\s*:\s*none/i.test(attrs);

/** The main content's HTML: <main>, a sizeable <article>, [role=main], else <body>. */
export function mainHTML(html) {
  const pick = (re) => { const m = re.exec(html); return m ? m[1] : null; };
  const main = pick(/<main\b[^>]*>([\s\S]*?)<\/main>/i) ?? pick(/<[a-z]+\b[^>]*role\s*=\s*["']main["'][^>]*>([\s\S]*)/i);
  const articles = [...html.matchAll(/<article\b[^>]*>([\s\S]*?)<\/article>/gi)].map((m) => m[1]);
  const textLen = (h) => (h ?? "").replace(TOKEN, "").replace(/\s+/g, "").length;
  const article = articles.sort((a, b) => textLen(b) - textLen(a))[0];
  if (main && textLen(main) > 400) return main;
  if (article && textLen(article) > 400) return article;
  // The whole body: without site headers (logo, menus), but keeping a <header> that holds the page's title.
  return (pick(/<body\b[^>]*>([\s\S]*)<\/body>/i) ?? html).replace(/<header\b[^>]*>([\s\S]*?)<\/header>/gi, (whole, inner) => /<h1\b/i.test(inner) ? whole : " ");
}

export function htmlToMarkdown(html, baseURL = "") {
  const title = decode((/<title[^>]*>([\s\S]*?)<\/title>/i.exec(html)?.[1] ?? "").replace(/\s+/g, " ").trim());
  const source = mainHTML(html);
  const abs = (href) => {
    if (!href || /^(javascript|mailto|tel|data):/i.test(href) || href.startsWith("#")) return null;
    try { return new URL(href, baseURL || undefined).href; } catch { return /^https?:/i.test(href) ? href : null; }
  };
  const out = [];
  let line = "";
  const lists = [];       // { ordered, n }
  const links = [];       // { href, start }
  let pre = 0, quote = 0, drop = 0, dropTag = null, dropDepth = 0;
  let table = null;       // { rows: [[cell]], cell: string|null, head: boolean }
  const prefix = () => "> ".repeat(quote);
  const flush = () => {
    const lead = /^( +)(?=- |\d+\. )/.exec(line)?.[1] ?? ""; // nested list items keep their indent
    const t = line.replace(/[ \t]+/g, " ").trim();
    if (t) out.push(prefix() + lead + t);
    line = "";
  };
  const block = () => { flush(); if (out.length && out.at(-1) !== "") out.push(""); };
  const text = (raw) => {
    if (table && table.cell !== null) { table.cell += decode(raw).replace(/\s+/g, " "); return; }
    if (pre) { line += decode(raw); return; }
    line += decode(raw).replace(/\s+/g, " ");
  };
  let last = 0;
  for (const m of source.matchAll(TOKEN)) {
    const chunk = source.slice(last, m.index);
    last = m.index + m[0].length;
    if (!drop && chunk) text(chunk);
    if (!m[2]) continue; // comment, doctype, CDATA
    const closing = m[1] === "/", tag = m[2].toLowerCase(), attrs = m[3] ?? "";
    // Dropped subtrees (navigation, scripts, forms, hidden elements): skip to their closing tag.
    if (drop) {
      if (tag === dropTag && !VOID.has(tag)) { if (closing) { if (--dropDepth === 0) drop = 0; } else if (!/\/\s*$/.test(attrs)) dropDepth++; }
      continue;
    }
    if (!closing && (DROP.has(tag) || hidden(attrs)) && !VOID.has(tag) && !/\/\s*$/.test(attrs)) { drop = 1; dropTag = tag; dropDepth = 1; continue; }
    if (table && !["tr", "td", "th", "table", "thead", "tbody", "tfoot", "caption"].includes(tag) && table.cell !== null) {
      if (tag === "br") table.cell += " ";
      continue; // inline formatting inside a cell: keep the text only
    }
    // Inside <pre> only the text counts; line wrappers (div, p, br) are newlines.
    if (pre && tag !== "pre") { if (tag === "br" || (closing && (BLOCK.has(tag) || tag === "p" || tag === "li"))) line += "\n"; continue; }
    switch (tag) {
      case "h1": case "h2": case "h3": case "h4": case "h5": case "h6":
        if (closing) { const t = line.trim(); line = ""; block(); if (t) out.push("#".repeat(Number(tag[1])) + " " + t.replace(/\s+/g, " ")); block(); }
        else block();
        break;
      case "br": if (pre) line += "\n"; else { flush(); } break;
      case "hr": block(); out.push("---"); block(); break;
      case "pre":
        if (closing) {
          pre--;
          let code = line.replace(/^\n+|\s+$/g, "");
          // Line wrappers plus the source's own newlines double every break: undo when most breaks are doubled.
          const breaks = (code.match(/\n/g) ?? []).length, doubled = (code.match(/\n\n/g) ?? []).length;
          if (breaks > 2 && doubled * 2 >= breaks * 0.8) code = code.replace(/\n\n/g, "\n");
          line = ""; out.push("```", ...code.split("\n"), "```"); block();
        }
        else { block(); pre++; }
        break;
      case "code": if (!pre) line += "`"; break;
      case "strong": case "b": if (!pre) line += "**"; break;
      case "em": case "i": if (!pre) line += "_"; break;
      case "blockquote": block(); quote += closing ? -1 : 1; quote = Math.max(0, quote); break;
      case "ul": case "ol":
        if (closing) { lists.pop(); if (!lists.length) block(); else flush(); }
        else { flush(); lists.push({ ordered: tag === "ol", n: 0 }); }
        break;
      case "li":
        flush();
        if (!closing) { const l = lists.at(-1) ?? { ordered: false, n: 0 }; l.n++; line = "  ".repeat(Math.max(0, lists.length - 1)) + (l.ordered ? `${l.n}. ` : "- "); }
        break;
      case "a":
        if (closing) {
          const link = links.pop();
          if (link?.href) {
            const label = line.slice(link.start).trim();
            line = label ? line.slice(0, link.start) + `[${label}](${link.href})` : line.slice(0, link.start);
          }
        } else links.push({ href: abs(attr(attrs, "href")), start: line.length });
        break;
      case "img": {
        const alt = attr(attrs, "alt")?.trim();
        if (alt && alt.length > 2 && !pre) line += ` ${alt} `; // the text of an image, not the image
        break;
      }
      case "table":
        if (closing && table) {
          const rows = table.rows.filter((r) => r.some((c) => c.trim()));
          if (rows.length) {
            const width = Math.max(...rows.map((r) => r.length));
            const row = (r) => "| " + Array.from({ length: width }, (_, i) => (r[i] ?? "").trim().replace(/\|/g, "\\|")).join(" | ") + " |";
            block(); out.push(row(rows[0]), "|" + " --- |".repeat(width), ...rows.slice(1).map(row)); block();
          }
          table = null;
        } else if (!closing) { block(); table = { rows: [], cell: null }; }
        break;
      case "tr": if (table && !closing) table.rows.push([]); break;
      case "td": case "th":
        if (!table) break;
        if (closing) { table.rows.at(-1)?.push(table.cell ?? ""); table.cell = null; }
        else { if (!table.rows.length) table.rows.push([]); table.cell = ""; }
        break;
      default:
        if (BLOCK.has(tag) || tag === "p") { if (lists.length && tag !== "p") flush(); else block(); }
    }
  }
  if (!drop) text(source.slice(last));
  flush();
  const markdown = out.join("\n").replace(/\n{3,}/g, "\n\n").replace(/\*\*\s*\*\*/g, "").trim();
  return { title, text: markdown };
}
