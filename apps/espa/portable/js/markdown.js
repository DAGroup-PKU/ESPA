// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Lightweight safe Markdown + <think> parser with integrated local privacy highlighting.

import { escapeHTML, renderSensitiveHTML } from "./privacy.js";

export function splitThinking(raw) {
  if (!raw) return { thinking: "", answer: "" };
  const thoughts = [];
  let unfinished = false;
  const answer = raw.replace(/<think>([\s\S]*?)(<\/think>|$)/gi, (_, text, closed) => {
    if (text.trim()) thoughts.push(text.trim());
    if (!closed) unfinished = true;
    return "";
  });
  return {thinking:thoughts.join("\n\n"), answer:thoughts.length || unfinished ? answer.trim() : answer,
    ...(unfinished && {thinkingStreaming:true})};
}

function renderInline(text, opts) {
  const formatted = part => renderSensitiveHTML(part, { findQuery: opts.findQuery || "" })
    .replace(/\*\*([^*\n]+)\*\*/g, "<strong>$1</strong>")
    .replace(/(?<!\*)\*([^*\n]+)\*(?!\*)/g, "<em>$1</em>");
  const pieces = [];
  let start = 0;
  for (const match of text.matchAll(/`([^`\n]+)`|\[([^\]\n]+)\]\((https?:\/\/[^\s)]+)\)/g)) {
    pieces.push(formatted(text.slice(start, match.index)));
    if (match[1] !== undefined) pieces.push(`<code>${escapeHTML(match[1])}</code>`);
    else pieces.push(`<a href="${escapeHTML(match[3])}" target="_blank" rel="noopener noreferrer">${formatted(match[2])}</a>`);
    start = match.index + match[0].length;
  }
  pieces.push(formatted(text.slice(start)));
  return pieces.join("");
}

function tableCells(line) {
  const text = line.trim();
  if (!text.includes("|")) return null;
  const cells = [];
  let cell = "";
  let lastDivider = -1;
  for (let i = 0; i < text.length; i++) {
    if (text[i] === "\\" && i + 1 < text.length) {
      const next = text[++i];
      cell += next === "|" ? next : "\\" + next;
    } else if (text[i] === "|") {
      if (i !== 0) cells.push(cell.trim());
      cell = "";
      lastDivider = i;
    } else {
      cell += text[i];
    }
  }
  if (lastDivider === -1) return null;
  if (lastDivider !== text.length - 1) cells.push(cell.trim());
  return cells;
}

export function renderMarkdown(source, opts = {}) {
  if (!source) return "";
  const lines = String(source).replace(/\r\n/g, "\n").split("\n");
  const blocks = [];
  let inCode = false;
  let codeLang = "";
  let codeLines = [];
  let listItems = [];
  let listType = null;

  const flushList = () => {
    if (!listItems.length) return;
    const tag = listType === "ol" ? "ol" : "ul";
    blocks.push(`<${tag}>${listItems.map((it) => `<li>${renderInline(it, opts)}</li>`).join("")}</${tag}>`);
    listItems = [];
    listType = null;
  };

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (line.trim().startsWith("```")) {
      flushList();
      if (!inCode) {
        inCode = true;
        codeLang = line.trim().slice(3).trim();
        codeLines = [];
      } else {
        const codeText = codeLines.join("\n");
        blocks.push(
          `<div class="md-code-block"><div class="md-code-header"><span>${escapeHTML(codeLang || "text")}</span><button type="button" class="studio-btn secondary sm" data-copy-code="${escapeHTML(codeText)}">复制</button></div><pre><code>${escapeHTML(codeText)}</code></pre></div>`
        );
        inCode = false;
        codeLang = "";
        codeLines = [];
      }
      continue;
    }

    if (inCode) {
      codeLines.push(line);
      continue;
    }

    const header = tableCells(line);
    const delimiters = header?.length && tableCells(lines[i + 1] || "");
    if (header?.length && delimiters?.length === header.length && delimiters.every(cell => /^:?-+:?$/.test(cell))) {
      flushList();
      const align = delimiters.map(cell => cell.endsWith(":") ? (cell.startsWith(":") ? "center" : "right") : "left");
      const row = (cells, tag) => "<tr>" + align.map((alignment, col) =>
        `<${tag} class="align-${alignment}"${tag === "th" ? ' scope="col"' : ""}>${renderInline(cells[col] || "", opts)}</${tag}>`).join("") + "</tr>";
      const rows = [];
      i++;
      while (i + 1 < lines.length && !/^\s*(?:```|#{1,6}\s|>|[-*+]\s|\d+[.)]\s)/.test(lines[i + 1])) {
        const cells = tableCells(lines[i + 1]);
        if (!cells?.length) break;
        rows.push(row(cells, "td"));
        i++;
      }
      blocks.push(`<div class="md-table-scroll"><table><thead>${row(header, "th")}</thead><tbody>${rows.join("")}</tbody></table></div>`);
      continue;
    }

    const heading = line.match(/^(#{1,3})\s+(.+)$/);
    if (heading) {
      flushList();
      const lvl = heading[1].length;
      blocks.push(`<h${lvl}>${renderInline(heading[2], opts)}</h${lvl}>`);
      continue;
    }

    const ul = line.match(/^\s*[-*]\s+(.+)$/);
    if (ul) {
      if (listType && listType !== "ul") flushList();
      listType = "ul";
      listItems.push(ul[1]);
      continue;
    }

    const ol = line.match(/^\s*\d+\.\s+(.+)$/);
    if (ol) {
      if (listType && listType !== "ol") flushList();
      listType = "ol";
      listItems.push(ol[1]);
      continue;
    }

    flushList();

    if (line.trim().startsWith(">")) {
      blocks.push(`<blockquote>${renderInline(line.replace(/^\s*>\s?/, ""), opts)}</blockquote>`);
      continue;
    }

    if (line.trim() === "") continue;
    blocks.push(`<p>${renderInline(line, opts)}</p>`);
  }

  flushList();
  if (inCode) {
    const codeText = codeLines.join("\n");
    blocks.push(
      `<div class="md-code-block"><div class="md-code-header"><span>${escapeHTML(codeLang || "text")}</span></div><pre><code>${escapeHTML(codeText)}</code></pre></div>`
    );
  }

  return `<div class="md-content">${blocks.join("")}</div>`;
}
