// SPDX-License-Identifier: MIT
const tracking = new Set(["utm_source", "utm_medium", "utm_campaign", "utm_content", "utm_term", "utm_id",
  "gclid", "dclid", "fbclid", "msclkid", "twclid", "ttclid", "gbraid", "wbraid"]);

// Providers already parsed the URL. Re-encoding its query could change a signature or a literal '+'.
export function canonicalUrl(href) {
  const start = href.indexOf("?");
  if (start === -1 || href.length > 8192) return href;
  const hash = href.indexOf("#");
  if (hash !== -1 && hash < start) return href;
  const query = href.slice(start + 1, hash === -1 ? href.length : hash);
  if (query.includes(";")) return href;
  const fields = query.split("&"), kept = [];
  for (const field of fields) {
    const [name] = field.split("=", 1);
    if (/%|sig|token|auth|hmac|expires|x-amz-|x-goog-|key-pair-id|policy/i.test(name)) return href;
    if (!tracking.has(name)) kept.push(field);
  }
  if (kept.length === fields.length) return href;
  return href.slice(0, start) + (kept.length ? "?" + kept.join("&") : "") + (hash === -1 ? "" : href.slice(hash));
}

const reprint = /转载|转刊|原文来自|\b(?:reprinted|republished|syndicated) (?:from|by)\b/i;
const translation = /译自|翻译自|译本|\b(?:translated from|translation of|edition of)\b/i;
const caution = /未经|转载请|转载须|独立|核查|纠正|否认|否定|辟谣|反驳|更正|相反|并非|不实|\b(?:false|denied|correction|independent|replication)\b/i;
const negation = /禁止|禁用|不(?:支持|允许|兼容|适用|提供)|未(?:启用|开放|提供|支持)|无法|\b(?:no(?!\.\s*\d)|not|never|cannot|without|disabled|unsupported|unavailable|prohibited)\b/i;
const doiPattern = /\b(?:doi:\s*|https?:\/\/(?:dx\.)?doi\.org\/)(10\.\d{4,9}\/[\w./-]+)(?=\s|$|[。，])/gi;
const number = /(?:[+−±∓-]\s*|(?<!\w)(?:v|[a-z]{1,8}-)?)\d+(?:[.:/,-]\d+)*(?:-?(?:rc|beta|alpha)\d+|e[+-]?\d+|[a-z]+)?(?!\w)/i;

function measurements(text) {
  // Keep the clause after the number: a space, slash or exponent can change a unit.
  const values = new Set();
  for (const clause of text.split(/[\n;；，。！？、]/)) {
    const start = clause.search(number);
    if (start !== -1) values.add(clause.slice(start).trimEnd().replace(/\s+/g, " "));
  }
  return JSON.stringify([...values].sort());
}

function describe(source, index) {
  const excerpts = new Set();
  let size = source.title.length;
  for (const o of source.origins) {
    if (o.title && o.title !== source.title) return null;
    if (!o.snippet || excerpts.has(o.snippet)) continue;
    size += o.snippet.length;
    if (size > 2048) return null;
    excerpts.add(o.snippet);
  }
  const raw = [source.title, ...excerpts].join("\n");
  if (raw.length > 2048) return null;
  const text = raw.replace(doiPattern, "");
  if (caution.test(text) || negation.test(text)) return null;
  if (source.canonical_url.length > 8192) return null;
  const url = new URL(source.canonical_url);
  let path;
  try { path = decodeURIComponent(url.pathname); } catch { return null; }
  const versions = path.split("/").filter(segment => /\d/.test(segment)).join("/");
  const doi = new Set(Array.from(raw.matchAll(doiPattern), m => m[1]));
  if (doi.size > 1) return null;
  const date = source.published_at?.includes("T") ? Date.parse(source.published_at) : NaN;
  const measures = measurements(text);
  return { source, index, url, text, date, versions, measures, doi: doi.values().next().value,
    titleUnits: source.title.match(/[\u3400-\u9fff]{2}|[a-zA-Z]{4,}/g),
    translated: translation.test(text), copied: reprint.test(text) };
}

function sharedTitle(copy, original) {
  const units = original.titleUnits;
  const title = copy.source.title;
  if (!units || !title.includes(units[0])) return false;
  // A common prefix alone may be a publication or section header.
  let corroborated = false;
  for (const word of units) {
    if (!title.includes(word)) {
      if (copy.text.includes(word)) corroborated = true;
    } else if (corroborated && word !== units[0]) return true;
  }
  return false;
}

function related(copy, original) {
  const a = copy.url, b = original.url;
  if (a.search !== b.search || a.hash !== b.hash || copy.versions !== original.versions ||
      copy.measures !== original.measures ||
      a.pathname !== b.pathname && a.pathname.toLowerCase() === b.pathname.toLowerCase()) return;
  const locale = /^\/[a-z]{2}(?:-[a-z]{2,4})?\//i;
  const localized = a.origin === b.origin && locale.test(a.pathname) && locale.test(b.pathname) &&
    a.pathname.replace(locale, "/") !== "/" &&
    a.pathname.replace(locale, "/") === b.pathname.replace(locale, "/");
  if (a.origin === b.origin && !localized) return;
  if (copy.doi || original.doi) return copy.doi === original.doi;
  if (copy.translated && localized) return true;
  const delay = copy.date - original.date;
  return copy.copied && delay >= 0 && delay < 86400000 && sharedTitle(copy, original);
}

// Search snippets suggest relationships, not proof of identical documents. Never join through another copy.
export function groupSources(sources) {
  for (const source of sources) {
    source.content_group_id = source.source_id;
    delete source.content_group_basis;
  }
  // Bound the pairwise inference pass even if a provider ignores its result limit.
  if (sources.length < 2 || sources.length > 128) return;
  const rows = sources.map(describe).filter(Boolean);
  const originals = rows.filter(r => !r.copied && !r.translated);
  const groups = new Map();
  for (const copy of rows) {
    if (!copy.copied && !copy.translated) continue;
    const matches = originals.filter(original => related(copy, original));
    if (matches.length !== 1) continue;
    const [original] = matches;
    if (!groups.has(original)) groups.set(original, [original]);
    groups.get(original).push(copy);
  }
  for (const group of groups.values()) {
    const id = group.reduce((first, row) => row.index < first.index ? row : first).source.source_id;
    for (const { source, doi } of group) {
      source.content_group_id = id;
      source.content_group_basis = doi ? "identifier" : "inferred";
    }
  }
}
