// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { test } from "node:test";
import assert from "node:assert/strict";
import { htmlToMarkdown } from "./html-markdown.mjs";
import { poorRead, shareableURL, parseJina, readPage } from "./web-tools.mjs";

test("htmlToMarkdown: main content as Markdown, like Jina Reader", () => {
  const { title, text } = htmlToMarkdown(`<html><title>T &amp; U</title><body><nav>menu</nav><header>logo</header><main>
    <h2>A&amp;B</h2><p>See <a href="/x">docs</a> and <code>__init__</code>, <b>bold</b>.</p>
    <table><tr><th>k</th><th>v</th></tr><tr><td>a|b</td><td>1</td></tr></table>
    <ol><li>one</li><li>two<ul><li>sub</li></ul></li></ol>
    <pre><code><div>x = 1</div>\n<div>y = 2</div>\n<div>z = 3</div>\n</code></pre>
    <blockquote><p>q</p></blockquote><div hidden>secret</div><script>alert(1)</script><form>login</form></main><footer>f</footer></body></html>`, "https://ex.com/a/b");
  assert.equal(title, "T & U");
  assert.equal(text, "## A&B\n\nSee [docs](https://ex.com/x) and `__init__`, **bold**.\n\n| k | v |\n| --- | --- |\n| a\\|b | 1 |\n\n1. one\n2. two\n  - sub\n\n```\nx = 1\ny = 2\nz = 3\n```\n\n> q");
});

test("htmlToMarkdown: prefers a sizeable <article>, drops javascript: links and attribute JSON", () => {
  const body = "word ".repeat(120);
  const { text } = htmlToMarkdown(`<body><div data-props="{&quot;x&quot;:&quot;a > b&quot;}">nav junk</div><article><h1>Title</h1><p>${body}</p><a href="javascript:void(0)">x</a></article></body>`);
  assert.ok(text.startsWith("# Title\n\n" + "word"));
  assert.ok(!text.includes("nav junk") && !text.includes("javascript"));
});

test("poorRead / shareableURL: when to ask a cloud reader, and what may be sent", () => {
  assert.equal(poorRead({ error: "网站返回 HTTP 403。" }), "blocked");
  assert.equal(poorRead({ error: "网站返回 HTTP 404。" }), null);
  assert.equal(poorRead({ title: "", text: "火山引擎\n正在进行安全检测..." }), "challenge");
  assert.equal(poorRead({ title: "App", text: "Loading" }), "empty");
  assert.equal(poorRead({ title: "Doc", text: "x".repeat(400) }), null);
  assert.equal(shareableURL("https://www.36kr.com/p/123?from=home"), true);
  for (const url of ["http://localhost:3000/", "http://192.168.1.2/", "https://intranet/x", "https://a.com/x?token=abc", "https://a.com/x?X-Amz-Signature=1", "https://u:p@a.com/"]) {
    assert.equal(shareableURL(url), false, url);
  }
});

test("parseJina: title, final URL and Markdown body without images", () => {
  const page = parseJina("Title: Hi\n\nURL Source: https://a.com/\n\nMarkdown Content:\n![img](https://a.com/i.png)\n# Head\n\ntext");
  assert.deepEqual(page, { title: "Hi", url: "https://a.com/", text: "# Head\n\ntext", challenge: false });
});

test("readPage: local first; a bot check goes to the cloud reader; private URLs never do", async () => {
  const calls = [];
  const net = async (url, opts) => {
    calls.push(url);
    if (url.startsWith("https://r.jina.ai/")) return { ok: true, status: 200, contentType: "text/plain", body: Buffer.from("Title: News\n\nMarkdown Content:\n" + "正文 ".repeat(200)), sent: 300, received: 3000 };
    return { ok: true, status: 200, contentType: "text/html", body: Buffer.from("<html><title>检测</title><body>正在进行安全检测...</body></html>"), sent: 300, received: 900, url };
  };
  const options = { net, resolveHost: async () => [{ address: "93.184.216.34" }], upstreamProxy: async () => null, reader: { mode: "auto", provider: "jina", key: null } };
  const r = await readPage("https://news.example.com/a", options);
  assert.equal(r.via, "Jina Reader");
  assert.match(r.note, /已改用 Jina Reader/);
  assert.deepEqual(calls, ["https://news.example.com/a", "https://r.jina.ai/https://news.example.com/a"]);
  calls.length = 0;
  const off = await readPage("https://news.example.com/a", { ...options, reader: { mode: "off" } });
  assert.equal(off.via, undefined);
  assert.equal(calls.length, 1);
  calls.length = 0;
  await readPage("https://news.example.com/a?token=secret", options);
  assert.equal(calls.length, 1, "a URL with credentials is never sent to a cloud reader");
});
