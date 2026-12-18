// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { escapeHTML } from "../privacy.js";

export function sourceLink(title, value) {
  try {
    const url = new URL(value);
    if (url.protocol === "https:" && !url.username && !url.password) {
      return `<a href="${escapeHTML(url.href)}" target="_blank" rel="noopener noreferrer">${escapeHTML(title || url.hostname)}</a>`;
    }
  } catch { /* A malformed source still has a displayable title. */ }
  return escapeHTML(title || "");
}

export function renderSources(sources, {foldable = false} = {}) {
  const list = `<ol aria-label="搜索来源">${sources.map(source => `<li>
    ${sourceLink(source.title, source.url)}
    ${source.excerpt ? `<div>${escapeHTML(source.excerpt)}</div>` : ""}
  </li>`).join("")}</ol>`;
  if (!foldable) return list;
  const preview = sources.slice(0, 2).map(source => escapeHTML((source.title || source.url).slice(0,90))).join(" · ");
  return `<details class="message-detail source-box" data-detail="sources">
    <summary><span>搜索来源（${sources.length}）</span><span class="detail-preview">${preview}</span></summary>
    ${list}</details>`;
}
