// SPDX-License-Identifier: MIT
// The caller must obtain consent for this provider set. Parallelism is a separate opt-in.
export const multiSourceSearch = Object.freeze({
  first: Object.freeze(["bing", "so360"]),
  fallback: Object.freeze(["sogou", "exa", "parallel", "mwmbl", "tavily", "firecrawl"]),
  stopOnHit: false,
  multiSearch: true,
  qualityFallback: true,
});

// Keep the legacy preview bound. Multi-source answers can use a complete snippet
// up to the citation checker's limit, subject to the host's total output budget.
export const previewChars = 300;
export const citationChars = 1024;
const unsafe = /(?:https?:|www\.|:\/\/|<[^>]*>|\]\(|〔(?:证据|局部证据|上下文) |snapshot_id:|\p{Bidi_Control})/iu;
const generic = new Set("a an and are at for how in is of on or the to what with official docs search".split(" "));

// Match Latin words and overlapping Han pairs, so a shared punctuation mark or one
// common character cannot suppress fallback. Keep all leads for later ranking.
function terms(value) {
  const words = new Set();
  for (const [word] of value.normalize("NFKC").toLowerCase().matchAll(/[\p{Script=Han}]+|[[\p{L}\p{N}]--\p{Script=Han}]+/gv)) {
    if (/^\p{Script=Han}/u.test(word)) {
      let prior;
      for (const char of word) {
        if (prior) words.add(prior + char);
        prior = char;
      }
    } else words.add(word);
  }
  return words;
}

export function usefulResult(query, titleOnly, bodyMatch = false) {
  const topic = query.replace(/(?:^|\s)-?site:\S+/gi, " ").replace(/官方|文档|搜索|查询|资料|最新/gu, " ");
  const keywords = terms(topic);
  for (const word of generic) keywords.delete(word);
  return (origin, title) => {
    const value = titleOnly ? title : origin.snippet;
    if (!value?.trim() || value.length > (titleOnly ? 280 : 2 * citationChars) ||
        [...value].length > (titleOnly ? 140 : citationChars) || unsafe.test(value) ||
        /[\s<>`\\\p{Bidi_Control}\[\]]/u.test(origin.url)) return false;
    if (bodyMatch) {
      if (value.length < 40) return false;
      const body = terms(value);
      return keywords.intersection(body).size >= 2;
    }
    if (!keywords.size) return true;
    const visible = terms(title.slice(0, 140) + (titleOnly ? "" : " " + value));
    return !keywords.isDisjointFrom(visible);
  };
}
