// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { test } from "node:test";
import assert from "node:assert/strict";
import { readerFor, runReader } from "./site-readers.mjs";
import { htmlToText } from "./web-tools.mjs";

test("readerFor: Hugging Face papers, papers by date, a paper, models and datasets; other pages use plain reading", () => {
  assert.deepEqual(readerFor("https://huggingface.co/papers"), { kind: "hf-daily", date: null });
  assert.deepEqual(readerFor("https://hf-mirror.com/papers/date/2026-12-07"), { kind: "hf-daily", date: "2026-12-07" });
  assert.deepEqual(readerFor("https://huggingface.co/papers/2612.04464"), { kind: "hf-paper", id: "2612.04464" });
  assert.deepEqual(readerFor("https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct"), { kind: "hf-repo", type: "models", id: "Qwen/Qwen2.5-0.5B-Instruct" });
  assert.deepEqual(readerFor("https://huggingface.co/datasets/openai/gsm8k"), { kind: "hf-repo", type: "datasets", id: "openai/gsm8k" });
  for (const url of ["https://huggingface.co/docs/transformers", "https://huggingface.co/spaces/a/b", "https://example.com/papers", "not a url"]) {
    assert.equal(readerFor(url), null, url);
  }
});

const paper = (id, upvotes, day) => ({ title: "P" + id, numComments: 1, paper: { id, title: "P" + id, upvotes, summary: "S" + id, submittedOnDailyAt: day } });

test("daily papers: today's edition when it is full, else the latest full one, sorted by upvotes", async () => {
  const editions = { "2026-12-08": [paper("2612.00001", 3, "2026-12-08")],
    "2026-12-07": [1, 2, 3, 4, 5, 6].map((n) => paper("2612.0010" + n, n * 10, "2026-12-07")) };
  const calls = [];
  const getJSON = async (url) => { calls.push(url); return { ok: true, json: editions[new URL(url).searchParams.get("date")] ?? [] }; };
  const r = await runReader({ kind: "hf-daily", date: null }, getJSON, { now: new Date("2026-12-08T03:00:00Z") });
  assert.match(r.text, /Daily Papers · 2026-12-07 · 共 6 篇/);
  assert.match(r.text, /今天（UTC 2026-12-08）的 Daily Papers 目前只有 1 篇/);
  assert.ok(r.text.indexOf("P2612.00106") < r.text.indexOf("P2612.00101"), "sorted by upvotes");
  assert.equal(calls.length, 2, "today and yesterday fetched together, nothing more");
  const exact = await runReader({ kind: "hf-daily", date: "2026-12-08" }, getJSON);
  assert.match(exact.text, /2026-12-08 · 共 1 篇/);
});

test("model pages fall back to hf-mirror.com only when huggingface.co is unreachable", async () => {
  const seen = [];
  const getJSON = async (url) => {
    seen.push(new URL(url).host);
    return url.startsWith("https://huggingface.co") ? { ok: false, network: true, error: "超时" }
      : { ok: true, json: { id: "Qwen/X", downloads: 12345, likes: 3, siblings: [{ rfilename: "config.json" }] } };
  };
  const r = await runReader({ kind: "hf-repo", type: "models", id: "Qwen/X" }, getJSON);
  assert.deepEqual(seen, ["huggingface.co", "hf-mirror.com"]);
  assert.match(r.text, /hf-mirror\.com/);
  const notFound = await runReader({ kind: "hf-repo", type: "models", id: "a/b" }, async () => ({ ok: false, network: false, error: "网站返回 HTTP 404。" }));
  assert.match(notFound.error, /404/);
});

test("htmlToText drops whole tags even when an attribute holds '>' (page data in data-props)", () => {
  const { text } = htmlToText(`<body><div data-props="{&quot;q&quot;:&quot;a > b&quot;,&quot;n&quot;:1}">Hello</div><p class='x>y'>World</p></body>`);
  assert.equal(text, "Hello\nWorld");
});
