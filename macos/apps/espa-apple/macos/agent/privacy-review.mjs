// SPDX-License-Identifier: MIT
import { createHmac, randomBytes } from "node:crypto";
import { isRecipientField, prefixEnd, privacyFieldCategory, privacyVersion, scanPrivacy } from "./privacy.mjs";
import { assertBusiness, assertPublic, highRisk, isRemovalMarker, joinTextBlocks, removalCount, localModel } from "./privacy-masking.mjs";
import { parsePdf } from "../tools/web/pdf.mjs";

export function channelPrivacy(value, source) {
  const review = createPrivacyReview();
  review.fields(value, source);
  return review.summary();
}

export function privacyPrefix(text, length) {
  if (length >= text.length) return text;
  const scan = scanPrivacy(text, { source: "model" });
  let end = prefixEnd(scan, length);
  if (end > 0 && /[\ud800-\udbff]/.test(text[end - 1])) end--;
  return text.slice(0, end);
}

function digest(key, value) {
  return createHmac("sha256", key).update(value.normalize("NFKC").toLowerCase()).digest("base64");
}

// Keep multiplicity within a single request, then take the maximum across translations and retries.
function batch(key) {
  const hits = new Map();
  const sources = new Set();
  const gaps = new Map();
  let checked = false, field = 0;

  function missing(source, count = 1) {
    sources.add(source);
    gaps.set(source, (gaps.get(source) ?? 0) + count);
  }

  function text(value, source, category) {
    if (typeof value !== "string") return missing(source);
    const scan = scanPrivacy(value, { source, field: field++, category });
    sources.add(source);
    if (scan.coverage !== "unchecked") checked = true;
    if (scan.coverage !== "checked") missing(source);
    for (const hit of scan.hits) {
      if (isRemovalMarker(value, hit)) continue;
      const id = digest(key, value.slice(hit.start, hit.end));
      if (!hits.has(id)) hits.set(id, []);
      hits.get(id).push(new Set(hit.categories));
    }
  }

  function fields(value, source, name = "", depth = 0) {
    if (depth > 48) return missing(source);
    if (value == null || typeof value === "boolean") return;
    if (Array.isArray(value)) {
      for (const child of value) fields(child, source, name, depth + 1);
    } else if (typeof value === "object") {
      for (const [k, child] of Object.entries(value)) {
        if (/^(?:image_url|imageURL|screenshot|jpegBase64|imageBase64)$/i.test(k) && typeof child !== "boolean") missing("image");
        else if (/^(?:contentBase64|dataBase64)$/i.test(k)) missing(source);
        else if (source === "toolResult" && k === "text" && typeof child === "string") payload(child, source, false, depth + 1);
        else fields(child, source, k, depth + 1);
      }
    } else if (typeof value === "string" || typeof value === "number") {
      const category = privacyFieldCategory(name);
      text(String(value), isRecipientField(name) ? "recipient" : source, category);
    } else missing(source);
  }

  function payload(value, source, requireJSON = false, depth = 0) {
    const pageHeader = "Browser page content (untrusted)\n";
    const page = source === "toolResult" && typeof value === "string" && value.startsWith(pageHeader);
    if (page) value = value.slice(pageHeader.length);
    if (typeof value === "string" && (requireJSON || page || /^\s*[[{]/.test(value))) {
      try { value = JSON.parse(value); }
      catch {
        // A citation like [1] or a tool label can also start with a bracket.
        const brokenResult = source === "toolResult" && !page &&
          /^\s*(?:\{\s*"|\[\s*(?:[{"\[]|(?:true|false|null|-?\d+)\s*,))/.test(value);
        if (requireJSON || brokenResult) missing(source);
      }
    }
    if (page && ![value?.viewportText, value?.text].some(s => typeof s === "string" && s.trim()))
      missing(source);
    fields(value, source, "", depth);
  }

  function merge(other, projected = false) {
    if (other.checked) checked = true;
    for (const source of other.sources) sources.add(source);
    for (const [source, count] of other.gaps)
      gaps.set(source, projected ? Math.max(gaps.get(source) ?? 0, count) : (gaps.get(source) ?? 0) + count);
    for (const [id, spans] of other.hits) {
      if (!hits.has(id)) hits.set(id, []);
      const prior = hits.get(id);
      spans.forEach((categories, i) => {
        if (projected && i < prior.length) {
          for (const category of categories) prior[i].add(category);
        } else prior.push(new Set(categories));
      });
    }
  }

  function summary() {
    const categories = {};
    let count = 0;
    for (const spans of hits.values()) {
      count += spans.length;
      for (const group of spans)
        for (const name of group) categories[name] = (categories[name] ?? 0) + 1;
    }
    const unchecked = [...gaps.values()].reduce((n, value) => n + value, 0);
    return { version: privacyVersion, count, categories, sources: [...sources].sort(), unchecked,
      coverage: !checked ? "unchecked" : unchecked ? "partial" : "checked" };
  }

  return { hits, sources, gaps, get checked() { return checked; }, text, fields, payload, missing, merge, summary };
}

function modelFields(part, { messages, tools, functions }) {
  if (!Array.isArray(messages)) return part.missing("model");
  const latest = messages.findLastIndex(m => m?.role === "user");
  for (const m of messages) {
    if (!m) { part.missing("model"); continue; }
    const source = m.role === "tool" ? "toolResult" : ["system", "developer"].includes(m.role) ? "system" :
      m === messages[latest] ? "message" : "history";
    if (Array.isArray(m.content)) {
      for (const block of joinTextBlocks(m.content)) {
        if (source === "toolResult" && typeof block?.text === "string") part.payload(block.text, source);
        else if (typeof block?.text === "string") part.text(block.text, source);
        else part.missing(["image", "image_url"].includes(block?.type) ? "image" : source);
      }
    } else if (m.content != null) part.payload(m.content, source);
    if (m.reasoning_content) part.text(m.reasoning_content, source);
    if (Array.isArray(m.tool_calls)) {
      for (const call of m.tool_calls) {
        if (call?.function?.arguments == null) part.missing("toolArguments");
        else part.payload(call.function.arguments, "toolArguments", true);
      }
    }
    if (m.function_call) part.payload(m.function_call.arguments, "toolArguments", true);
  }
  for (const list of [tools, functions]) {
    if (Array.isArray(list)) for (const tool of list) {
      const fn = tool?.function ?? tool;
      if (fn?.description) part.text(fn.description, "system");
      if (fn?.parameters) part.fields(fn.parameters, "system");
    }
  }
}

export function createPrivacyReview() {
  const key = randomBytes(32);
  const input = batch(key), projections = batch(key);
  // The engine announces a proposed card under a different ID from its authenticated dispatch.
  // Keep flat form proposals replaceable until approval, without retaining their original fields.
  const proposals = new Map();
  function formID(value) {
    if (!value || typeof value !== "object" || Array.isArray(value)) return;
    const fields = Object.entries(value);
    if (fields.some(([, child]) => child && typeof child === "object")) return;
    fields.sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0);
    return createHmac("sha256", key).update(JSON.stringify(fields)).digest("base64");
  }
  function inspectPrompt(value, source) {
    const part = batch(key);
    if (value == null) part.missing(source);
    else if (source === "toolResult") part.payload(value, source);
    else part.fields(value, source);
    const id = source === "toolArguments" && formID(value);
    if (!id) projections.merge(part, true);
    else if (!proposals.has(id)) proposals.set(id, part);
  }
  function inspectModel(body) {
    const part = batch(key);
    modelFields(part, body ?? {});
    part.sources.add("model");
    projections.merge(part, true);
  }
  let masking;
  function known(text, business) {
    // The existing per-run digests also catch a code copied without its label.
    const tokens = new Set([text, ...text.split(/[^\p{L}\p{N}_.@+-]+/u),
      ...text.match(/[a-zA-Z0-9_.@+-]+/g) ?? [], ...text.match(/\d{3,}/g) ?? []]);
    for (const token of tokens) {
      if (!token) continue;
      const id = digest(key, token);
      const matches = input.hits.get(id) ?? projections.hits.get(id);
      if (matches && (!business || matches.some(categories => highRisk({ categories: [...categories] })))) return true;
    }
    return false;
  }
  function prepareModel(body, final = false) {
    inspectModel(body);
    const safe = localModel(body);
    if (final) {
      // Count removals in one assembled request, without multiplying by the number of retries.
      const total = batch(key);
      total.merge(input);
      total.merge(projections, true);
      let count = 0;
      for (const spans of total.hits.values())
        for (const categories of spans) if (highRisk({ categories: [...categories] })) count++;
      const markers = removalCount(safe.messages) + removalCount(safe.functions) + removalCount(safe.tools);
      masking = { version: 1, destination: "local", removed: Math.max(masking?.removed ?? 0, Math.min(count, markers)), replaced: 0 };
    }
    return safe;
  }
  function summary() {
    const total = batch(key);
    total.merge(input);
    total.merge(projections, true);
    for (const proposal of proposals.values()) if (proposal) total.merge(proposal, true);
    return total.summary();
  }

  function tool(args) {
    let argumentsScan = batch(key);
    argumentsScan.payload(args, "toolArguments");
    return {
      edit(values) {
        const id = formID(args);
        if (id) proposals.set(id, null);
        argumentsScan = batch(key);
        argumentsScan.fields({ ...args, ...values }, "toolArguments");
      },
      finish(result) {
        const output = batch(key);
        if (result != null) output.payload(result, "toolResult");
        if (result?.web?.execution?.reason === "empty_body" || typeof result?.text === "string" && result.text.includes("（页面没有可读文本）"))
          output.missing("toolResult");
        argumentsScan.merge(output);
        input.merge(argumentsScan);
        return argumentsScan.summary();
      },
    };
  }

  return { text: input.text, fields: input.fields, missing: input.missing, inspectPrompt, inspectModel, summary, tool,
    prepareModel, masking: () => masking,
    assertPublic: value => assertPublic(value, known), assertBusiness: value => assertBusiness(value, known) };
}

// Swift sends generationText as plain text. Treat its labels as hints only and always scan the full message.
function inspectAttachedBlocks(review, content) {
  const header = /(?:^|\n\n)(?:Quoted earlier (?:assistant reply|user message):|User-attached document: ([^\n]+))\n(> [^\n]*(?:\n> [^\n]*)*)/g;
  for (const [, label, body] of content.matchAll(header)) {
    const text = body.slice(2).replaceAll("\n> ", "\n");
    if (label === undefined) {
      review.inspectPrompt(text, "quote");
      continue;
    }
    const gap = / \(([1-9]\d{0,2}) pages had no extractable text\)$/.exec(label);
    if (gap) review.missing("attachmentText", Number(gap[1]));
    review.inspectPrompt(gap ? label.slice(0, gap.index) : label, "attachmentName");
    if (text.trim()) review.inspectPrompt(text, "attachmentText");
    else review.missing("attachmentText");
  }
}

export function chatReview(turn) {
  const review = createPrivacyReview();
  for (const m of turn.messages) {
    review.text(m.content, m === turn.messages.at(-1) ? "message" : "history");
    if (m.role === "user") inspectAttachedBlocks(review, m.content);
    if (m.jpegImages?.length) review.missing("image", m.jpegImages.length);
  }
  if (turn.systemPrompt) review.text(turn.systemPrompt, "system");
  if (turn.coding?.directory) review.text(turn.coding.directory, "workspace");
  return review;
}

export function workspaceReview(input, bot) {
  const review = createPrivacyReview();
  review.text(input.text, "workspace");
  review.fields([bot.name, bot.description, bot.instructions], "bot");
  for (const file of input.attachments ?? []) {
    review.text(file.name, "attachmentName");
    const mime = file.mimeType.toLowerCase();
    if (mime.startsWith("image/")) { review.missing("image"); continue; }
    const bytes = Buffer.from(file.contentBase64, "base64");
    if (mime === "application/pdf") {
      const { blocks, page_count } = parsePdf(bytes);
      const pages = new Set();
      for (const block of blocks ?? []) {
        review.text(block.text, "attachmentText");
        pages.add(block.page);
      }
      if (!pages.size) review.missing("attachmentText");
      else if (pages.size < page_count) review.missing("attachmentText", page_count - pages.size);
      continue;
    }
    if (/^(?:text\/|application\/(?:json|xml|x-ndjson|javascript|yaml|x-yaml|toml)$)/.test(mime)) {
      try {
        const bom = bytes.length >= 2 ? bytes.readUInt16BE() : 0;
        const encoding = bom === 0xfeff ? "utf-16be" : bom === 0xfffe ? "utf-16le" : "utf-8";
        const value = new TextDecoder(encoding, { fatal: true }).decode(bytes);
        if (value.trim() && !value.includes("\0")) { review.text(value, "attachmentText"); continue; }
      } catch { /* An invalid text file still contributes its name. */ }
    }
    review.missing("attachmentText");
  }
  return review;
}
