// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import test from "node:test";
import { renderMarkdown } from "./portable/js/markdown.js";

test("streamed GFM tables retain column alignment, inline formatting and literal pipes", () => {
  const header = "| 指数 | 点位 | 来源 |\n| :--- | ---: | :---: |";
  assert.doesNotMatch(renderMarkdown(header.slice(0, -6)), /<table>/);
  const html = renderMarkdown(header + "\r\n| **上证** | 3,400 | [行情](https://example.org/) |\n| A\\|B | `x\\|y` |\n\n正文");
  assert.match(html, /<table>/);
  assert.match(html, /<thead>[\s\S]*?<th\b[^>]*>点位<\/th>/);
  assert.match(html, /<tbody>[\s\S]*?<strong>上证<\/strong>/);
  assert.match(html, /<td\b[^>]*right[^>]*>3,400<\/td>/);
  assert.match(html, /<a href="https:\/\/example.org\/"/);
  assert.match(html, /A\|B/);
  assert.match(html, /<code>x\|y<\/code>/);
  assert.match(html, /<\/table>[\s\S]*<p>正文<\/p>/);
});

test("pipe tables without outer pipes render, while ordinary text and fenced examples stay intact", () => {
  assert.match(renderMarkdown("A | B\n--- | ---\n<img> | 3"), /<td\b[^>]*>&lt;img&gt;<\/td>/);
  for (const plain of ["A | B\nordinary text", "A | B\n--- | --- | ---", "```md\n| A | B |\n|---|---|\n```"]) {
    assert.doesNotMatch(renderMarkdown(plain), /<table>/);
  }
});
