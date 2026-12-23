// SPDX-License-Identifier: MIT
import { counterKey, escape, qualifier } from "../tools/web/excerpts.mjs";
import { strictInstant } from "../tools/web/time-window.mjs";
import { catalogueIntent, requestedItems, requestedRepositories, resultRequest } from "./chat-plan.mjs";
import { deploymentReply } from "./chat-deployment.mjs";
import { commandQuestion, repositorySource } from "./chat-summary.mjs";

const codeQuestion = /校验码|核验码|验证码|校验和|\b(?:checksum|verification code)\b/i;
const bodyQuestion = /正文|原文|原句|页内|指定页|原始报告|全文|find_in_page|web_fetch|\b(?:quote|verbatim|page body)\b/i;
const rejected = /作废|废弃|撤销|撤回|停用|无效|不再|不适用|不得|否决|未(?:采[用纳]|通过|获批|启用|生效|确认)|过期|仅供示例|不正确|错误示例|不是|\b(?:not|invalid|rejected|expired|obsolete|revoked|deprecated|withdrawn)\b/iu;
const unsafe = /(?:https?:|www\.|:\/\/|<[^>]*>|\]\(|〔(?:证据|局部证据|上下文) |snapshot_id:|\p{Bidi_Control})/iu;
const missing = "本轮没有取得足以核实所问内容的完整证据，无法确认。";
const space = value => value.replace(/\s+/gu, " ").trim();
const visible = text => text.replace(/[\p{Cc}\p{Bidi_Control}\u2028\u2029]+/gu, " ").trim();
const plain = text => visible(text).replace(/[\[\]<>*_\x60\\]/gu, "\\$&");
const linkable = url => !/[\s<>"\x60\\\p{Bidi_Control}\[\]]/u.test(url);

function titleRequest(question) {
  return /标题|\btitles?\b/i.test(question) && /链接|网址|\b(?:links?|urls?)\b/i.test(question) &&
    !/摘要|摘录|\b(?:summar\w*|excerpts?|snippets?)\b/i.test(question) && !codeQuestion.test(question) && !bodyQuestion.test(question);
}

export function wantsExcerpts(question) {
  return codeQuestion.test(question) || titleRequest(question) ||
    /逐字|原样|原句|摘录|只(?:要|列出|给出)(?:网址|链接)|\b(?:quote|verbatim|links? only)\b/i.test(question);
}

// Model-visible source IDs refer to search results, not to the body of a linked page.
function leads({ sources }, shown, question) {
  const scope = titleRequest(question) && requestScope(question);
  const listing = resultRequest(question);
  return sources.flatMap((s, index) => {
    if (!linkable(s.url) || !shown.includes("=" + s.source_id)) return [];
    // A clipped snippet cannot substantiate a quote. The displayed title and URL can still be verified together.
    if (scope || listing) {
      if (!s.title || s.title !== visible(s.title) || unsafe.test(s.title) || [...s.title].length > 140 ||
          (scope && (!requestedSource(s, scope) || !matchesObject(s.title, scope)))) return [];
      const prefix = "\n" + (index + 1) + ". " + s.title;
      const start = shown.indexOf(prefix);
      const rendered = shown.slice(start + prefix.length);
      const date = rendered.split("\n", 1)[0];
      if (start < 0 || date && !/^（[\d :\-A-Za-z+/北京时间]+）$/.test(date) ||
          !rendered.startsWith(date + "\n   " + s.url + "\n")) return [];
      return [{ id: s.source_id, url: s.url, text: s.title, title: s.title, search: true, titleOnly: true,
        line: "（搜索标题）" + plain(s.title) + "\n" + s.url }];
    }
    const text = visible(s.origins[0].snippet);
    if (!text || [...text].length > 1024 || !shown.includes("\n   " + s.url + "\n   " + text + "\n") || unsafe.test(text)) return [];
    return [{ id: s.source_id, tag: "〔来源 " + s.source_id + "〕", url: s.url, text, search: true,
      ...(s.date_precision === "instant" && { publishedAt: s.published_at }),
      title: s.title, line: "（搜索摘要）" + plain(text) + "\n" + s.url }];
  });
}

// Use the displayed heading only when the adjacent site and same-day update
// account for the entire title suffix. Keep the full title for the checker.
function tableHeading(doc, header, rows, shown) {
  const prefix = rows.slice(-3);
  if (prefix.length !== 3 || prefix.some((r, i) => r.locator.block !== header.locator.block - 3 + i ||
      r.locator.page !== header.locator.page || r.disputed || r.unit !== r.text)) return;
  const [site, label, update] = prefix.map(r => r.text);
  if (!shown.includes("\n" + [site, label, update, header.text].join("\n") + "\n") ||
      !/^[a-z0-9-]+$/i.test(site) || new URL(doc.final_url).hostname.split(".")[0] !== site.toLowerCase()) return;
  const time = strictInstant(doc.retrieved_at);
  if (!Number.isFinite(time)) return;
  const date = new Date(time).toLocaleDateString("en-US", { timeZone: "UTC", dateStyle: "long" });
  const month = date.replace(/ \d+,/, "");
  if (doc.title !== label + " (" + month + ") | " + site || !update.endsWith(" Updated " + date + ".")) return;
  const scope = update.slice(0, -(" Updated " + date + ".").length);
  const match = /^(?:the )?top (?:\d{1,5} )?(?:projects|repositories)(?: on ([a-z0-9-]+))? by stars(?:, refreshed daily)?\.$/i.exec(scope);
  if (!match || !/ stars?$/i.test(header.text)) return;
  if (match[1] && !label.toLowerCase().split(" ").includes(match[1].toLowerCase())) return;
  return label;
}

// Build this view only from the original, reauthorized receipt, intersected with the delivered text.
export function citationRows(receipt, shown, retrieval, question = "") {
  const { operation, evidence } = receipt.web;
  if (operation === "web_search") return leads(evidence, shown, question);
  const { documents: [doc], passages, truncated } = evidence;
  const url = doc.final_url;
  if (!linkable(url) || !shown.includes(url) || !doc.capture_complete) return [];
  const finding = operation === "find_in_page";
  const pageLabel = doc.title?.normalize("NFKC");
  const heading = !finding && pageLabel && doc.title.length <= 72 && visible(doc.title) === doc.title &&
    !unsafe.test(pageLabel) && !/[?#/\\@]|\S\.\S|\p{Cf}/u.test(pageLabel) &&
    shown.includes("网页：" + doc.title + "\n" + url + "\n");
  // A displayed technical title can contain a version number. It is UI metadata only.
  const displayTitle = !finding && pageLabel && doc.title.length <= 100 && !unsafe.test(pageLabel) &&
    visible(doc.title) === doc.title && shown.includes("网页：" + doc.title + "\n" + url + "\n") ? doc.title : null;
  const blocks = new Map(passages.map(p => [p.locator.block, p]));
  const key = !finding && !truncated && counterKey(passages);
  const headings = new Map();
  const rows = [];
  for (const p of passages) {
    if (p.kind !== "document_excerpt" || p.partial_context || p.role === "context" ||
        (!finding && truncated && p === passages.at(-1) && p.table_header === undefined) || unsafe.test(p.text)) continue;
    const { block, page } = p.locator;
    const location = (page ? "第 " + page + " 页 · " : "") + "块 " + block;
    const tag = "〔证据 " + p.evidence_id + " · " + location + "〕";
    if (!shown.includes(escape(p.text)) || finding && !shown.includes(tag + "\n" + escape(p.text))) continue;
    const table = p.table_header !== undefined;
    const card = !finding && !table && p.context_blocks.length > 0;
    const context = p.context_blocks.map(index => blocks.get(index));
    if (table) {
      // Only complete rows with their own displayed header and notes are quotable.
      const header = p.table_header;
      if (!Number.isSafeInteger(header) || header < 0 || header >= block || !p.context_blocks.includes(header) ||
          blocks.get(header)?.table_header !== header || context.length > 9 || p.context_blocks.some((index, i) =>
            !Number.isSafeInteger(index) || index === block || i && index <= p.context_blocks[i - 1])) continue;
      if (!finding) {
        const notes = blocks.get(header).context_blocks;
        const attached = p.context_blocks.filter(index => index !== header);
        if (notes.length !== attached.length || notes.some((index, i) => index !== attached[i])) continue;
      }
    }
    if (card) {
      // Only a complete reciprocal group can bind an item's name to its values.
      if (context.length > 3 || !context.every((c, i) => c && c.locator.block === block + i + 1 &&
          c.context_blocks.includes(block))) continue;
    }
    if (!finding && !table) {
      const after = block + context.length + 1;
      context.push(...[blocks.get(block - 1), blocks.get(after)].filter(c => c && !c.context_blocks.length && qualifier.test(c.text)));
    }
    if (context.some(c => !c || c.partial_context || c.locator.page !== page ||
        (!finding && !table && truncated && c === passages.at(-1)) || unsafe.test(c.text) || !shown.includes(escape(c.text)))) continue;
    const unit = [...context, p].sort((a, b) => a.locator.block - b.locator.block).map(c => c.text).join("\n");
    const disputed = !!retrieval?.disputed(p.evidence_id) || context.some(c => retrieval?.disputed(c.evidence_id));
    const label = disputed ? "有冲突的原文" : finding ? "页内匹配" : "原文摘录";
    const columns = table && blocks.get(p.table_header).text.match(
      /^(?:rank|排名|名次) (?:repository|project|item|name|model|项目|仓库|名称|模型) (\p{L}{1,20})$/iu);
    const ranked = columns && p.text.match(/^([1-9]\d{0,4}) ([^|\n]{1,160}) \| (?:[^|\n]+ \| ){0,2}(\p{L}{1,20})=([\d,.]+[kmb万亿]?)$/iu);
    if (ranked && heading && !headings.has(p.table_header))
      headings.set(p.table_header, tableHeading(doc, blocks.get(p.table_header), rows, shown));
    const counters = {};
    if (card && key && shown.includes(key) && p.item_metrics) {
      const values = blocks.get(block + 1).text.split("•").map(value => value.trim());
      for (const field of ["downloads", "likes"]) {
        const value = p.item_metrics[field];
        if (/^\d+(?:[.]\d+)?[kMB]?$/.test(value) && values.filter(v => v === value).length === 1)
          counters[field] = value;
      }
    }
    rows.push({ id: p.evidence_id, tag: finding ? tag : null, url, requested: doc.requested_url, retrievedAt: doc.retrieved_at,
      ...(!finding && doc.parser_version === "public-record-1" && block === 0 && p.text === unit && { publicRecord: true }),
      ...(!finding && /^forecast-[1-7]$/.test(doc.parser_version) &&
        block < Number(doc.parser_version.slice(-1)) && p.text === unit && { forecast: true }),
      text: p.text, unit, disputed, card, title: doc.title, locator: p.locator, snapshot: doc.snapshot_id,
      ...(displayTitle && !heading && { displayTitle }),
      ...(heading && { heading: (ranked && headings.get(p.table_header)) || doc.title }),
      ...(ranked && ranked[3] === columns[1] && { rank: Number(ranked[1]), subject: ranked[2], metric: ranked[3], value: ranked[4] }),
      ...(card && { itemBlocks: [block, ...p.context_blocks], counters }),
      line: "（" + label + "）" + (page ? location + " " : "") + plain(unit) + "\n" + url });
  }
  // Only attach an explicit, visible sort to the contiguous cards that follow it.
  let list, next;
  for (const [index, row] of rows.entries()) {
    if (row.disputed || row.locator.block !== next) list = undefined;
    if (row.card && list && blocks.get(row.locator.block).catalog_size) {
      list.size ??= blocks.get(row.locator.block).catalog_size;
      row.list = list;
      next = row.itemBlocks.at(-1) + 1;
    } else {
      list = undefined;
      if (!row.disputed && !row.tag && row.unit === row.text && /^Sort:\s*(Trending|Most downloads|Most likes)$/i.test(row.text)) {
        const headings = rows.slice(Math.max(0, index - 4), index).filter(r =>
          !r.disputed && !r.card && !r.tag && /^(Models|Datasets)$/i.test(r.unit) && row.locator.block - r.locator.block <= 4);
        if (headings.length === 1) list = { category: headings[0].unit.toLowerCase(), sort: row.text, truncated };
        next = row.locator.block + 1;
      }
    }
  }
  return rows;
}

// A default and an explicitly sorted directory can be equivalent, but a filter or page number changes scope.
function hubDirectory(url, list) {
  const page = URL.parse(url);
  if (page?.origin !== "https://huggingface.co" || page.pathname.replace(/\/$/, "") !== "/" + list.category ||
      page.searchParams.size > 1 || (page.searchParams.size && !page.searchParams.has("sort"))) return;
  const order = list.sort.replace(/^Sort:\s*(?:Most )?/i, "").toLowerCase();
  if (page.searchParams.has("sort") && page.searchParams.get("sort") !== order) return;
  return page.origin + "/" + list.category;
}

// A result must be one complete ordered view. Never merge positions across snapshots.
export function catalogueRows(question, rows) {
  if (!question) return;
  const { hub, sort, last, category, count, conflict, historical, natural } = catalogueIntent(question);
  if (!category || !count || !natural && !rows.some(row => row.list)) return;
  if (conflict || historical) return [];
  const groups = new Map();
  for (const row of rows) {
    const list = row.list;
    if (list?.category !== category || (sort && list.sort.replace(/^Sort:\s*/i, "").toLowerCase() !== sort.toLowerCase())) continue;
    if (hub && !hubDirectory(row.url, list)) continue;
    if (!groups.has(list)) groups.set(list, []);
    groups.get(list).push(row);
  }
  let selected, signature;
  for (const [list, items] of groups) {
    if (list.truncated || items.length !== list.size) continue;
    const group = items.toSorted((a, b) => a.locator.block - b.locator.block);
    if (rows.some(r => r.snapshot === group[0].snapshot && (r.disputed || rejected.test(r.unit)))) return [];
    const identity = hub ? hubDirectory(group[0].url, list) : group[0].url;
    const key = JSON.stringify([identity, list.sort, group.map(r => [r.unit, r.counters])]);
    if (signature && key !== signature) return [];
    signature = key;
    selected = last ? group.slice(-1) : group;
  }
  return selected ?? [];
}

// Unrecognized fields or additional instructions keep discovery open, even if a directory already matched.
function catalogueOnly(question, { url, requested }, { last, natural }) {
  const scope = requestScope(question);
  if (scope.code || scope.versions.length || scope.days.length || scope.urls.length > 1) return false;
  let text = question.normalize("NFKC").toLowerCase().replace(/\s+/g, "");
  if (scope.urls.length) {
    if (![url, requested].includes(scope.urls[0])) return false;
    text = question.replace(/https?:\/\/[^\s，。；）]+/gi, "").toLowerCase().replace(/\s+/g, "");
  } else if (natural) {
    text = text.replace(/huggingface|hf/, "");
  } else {
    const [host, suffix, extra] = new URL(url).hostname.replace(/^www\./, "").split(".");
    if (!suffix || extra || host.length < 4 || !text.includes(host) || !/搜索|检索|查找/.test(text)) return false;
    text = text.replace(host, "");
  }
  const position = last ? /最后一个|末项/ : /(?:前|top|first)[一二三四五六七八九十两0-9]+名?|[一二三四五六七八九十两0-9]+个/u;
  if (!position.test(text)) return false;
  if (natural) text = text.replace(/最热门?|最火|热门|最受欢迎|最多|最高|排行|排名|看看|帮我|一下|目前|现在|mostpopular|popular|hottest|show|list|search|find|the|on|查找?|搜索?|点赞(?!数)/gu, "");
  const rest = text.replace(position, "")
    .replace(/mostdownloads|mostlikes|trending|datasets?|models?|ids?|搜索|检索|查找|联网|官网|原文|打开|读取|当前页面?|页面|当前|顺序|榜单|趋势|数据集|模型|下载量|点赞数|完整|对应|各自|列出|给出|告诉我|来源|原网址|网址|链接|[请只并的个上附和及与按在中，,。.!！]/gu, "");
  return !rest;
}

// An unfiltered directory is a lead only. Its heading, visible order and complete rows still need verification.
export function chartHint(question, visited) {
  const intent = catalogueIntent(question);
  if (!intent.natural || !catalogueOnly(question, {}, intent)) return "";
  const root = "https://huggingface.co/" + intent.category;
  const order = intent.sort.toLowerCase().replace(/^most /, "");
  const candidates = [root + "?sort=" + order];
  if (order === "trending") candidates.push(root);
  const url = candidates.find(value => !visited.has(value));
  return url ? "ESPA 榜单提示：下一步请调用 espa-web_web_fetch " + JSON.stringify({ url }) +
    "。这是待核实的官网目录，不能据网址判断排序。核对页面类别、Sort: " + intent.sort +
    " 和完整列表，勿改用筛选页、详情页或接口。" : "";
}

export function sufficientCatalogue(question, receipt, shown) {
  const intent = catalogueIntent(question);
  const { count, natural } = intent;
  if (!count || count > maxItems || (!natural && !/\bIDs?\b/i.test(question)) || receipt.web.evidence.truncated ||
      !receipt.web.evidence.passages.some(p => p.catalog_size)) return false;
  const rows = catalogueRows(question, feedbackRows(question, citationRows(receipt, shown), true));
  if (!rows || rows.length < count || !catalogueOnly(question, rows[0], intent)) return false;
  const text = question.toLowerCase();
  return rows.slice(0, count).every(row => row.unit.split("\n").length === 2 &&
    (!/下载|downloads/.test(text) || row.counters.downloads) && (!/点赞|likes/.test(text) || row.counters.likes));
}

// An empty literal lookup only rules out that spelling. Require separate, visible item evidence.
export function matchingCards(question, rows) {
  const catalogue = catalogueRows(question, rows);
  if (catalogue) return catalogue;
  if (!question || !requestedItems(question) && !/列表|榜单|排行|清单|\b(?:list|ranking)\b/i.test(question)) return [];
  const labels = [/下载|\bdownloads?\b/i, /点赞|\blikes?\b/i, /趋势分|trending[ _-]?score/i]
    .filter(label => label.test(question));
  const terms = labels.length ? [] : queryTerms(question);
  return rows.filter(row => {
    if (!row.card) return false;
    return labels.length ? labels.every(label => label.test(row.unit)) :
      terms.some(term => row.unit.toLowerCase().includes(term));
  });
}

const segmenter = new Intl.Segmenter("zh", { granularity: "word" });
const common = /^(?:原文|摘录|引用|说明|网页|页面|查询|联网|搜索|阅读|读取|来源|链接|网址|列出|请问|给出|内容|回答|请查|the|from|what|and|give|read|quote|please|page|source|with|show|this)$/i;
function queryTerms(question) {
  const terms = new Set();
  const words = question.replace(/https?:\/\/[^\s，。；）]+/gi, "").toLowerCase();
  for (const { segment, isWordLike } of segmenter.segment(words)) {
    if (isWordLike && segment.length >= 2 && !common.test(segment)) terms.add(segment);
    if (terms.size >= 24) break;
  }
  return [...terms];
}

function relevant(question, rows) {
  if (!question || rows.length < 2 || codeQuestion.test(question) || rows.every(row => row.search)) return rows;
  const protectedRows = rows.filter(row => row.disputed || rejected.test(row.unit ?? row.text));
  const cards = matchingCards(question, rows);
  if (cards.length) return [...new Set([...protectedRows, ...cards])];
  if (rows.length <= 12) return rows;
  const terms = queryTerms(question);
  const scored = rows.map(row => {
    const text = (row.unit ?? row.text).toLowerCase();
    let score = 0;
    for (const term of terms) if (text.includes(term)) score++;
    return { row, score };
  });
  const hits = scored.filter(candidate => candidate.score > 0);
  if (!hits.length) return rows;
  hits.sort((a, b) => b.score - a.score || Number(!!a.row.search) - Number(!!b.row.search));
  return [...new Set([...protectedRows, ...hits.map(hit => hit.row)])];
}

// Prefer verified passages over sending a whole page back to a failed generation.
export function selectionCandidates(question, rows, allowShort = false) {
  if ((!allowShort && rows.length <= 12) || codeQuestion.test(question) || requestedItems(question) ||
      rows.some(r => r.card || r.disputed || rejected.test(r.unit ?? r.text))) return [];
  const ranked = relevant(question, rows.filter(row => !row.search));
  if (!allowShort && ranked.length <= 12) return [];
  const candidates = ranked.filter(r => r.unit.length <= 2048);
  // Sample across a long document when no explicit keyword singled out the target.
  const available = 12288 - question.length;
  for (let count = Math.min(24, candidates.length); count >= (allowShort ? 1 : 2); count--) {
    const sample = Array.from({ length: count }, (_, i) => candidates[Math.round(i * (candidates.length - 1) / Math.max(1, count - 1))]);
    if (sample.reduce((sum, row) => sum + row.unit.length, 0) <= available) return sample;
  }
  return [];
}

const maxItems = 48;
const maxDisplay = 24000;

// Never splice an excerpt at a byte boundary. Keep its qualifications and destination together.
export function excerpts(rows, question, { interrupted = false, introduction, citations } = {}) {
  const selected = catalogueRows(question, rows) ?? relevant(question, rows);
  if (!selected.length && rows.length) return ["未能核实符合所问分类和排序的完整列表，或多次读取的材料不一致。"];
  if (interrupted && question && selected === rows && rows.length > 12 && !codeQuestion.test(question) &&
      rows.some(r => !r.search) && !rows.some(r => r.disputed || r.card || r.tag || rejected.test(r.unit ?? r.text))) {
    const pages = new Set(rows.filter(row => !row.search).map(row => row.url));
    return ["已读到网页，但未能定位足以回答问题的段落。", ...[...pages].slice(0, 3)];
  }
  const requested = question && requestedItems(question);
  const grouped = question && selected.length && selected.every(r => r.card && !r.disputed &&
    !rejected.test(r.unit) && r.url === selected[0].url && r.snapshot === selected[0].snapshot);
  const list = grouped && selected[0].list && selected.every(row => row.list === selected[0].list) && selected[0].list;
  const limit = Math.min(maxItems, grouped && requested ? requested : Math.max(12, requested || 0));
  const lines = new Set();
  let remaining = (question ? maxDisplay : 6000) - (grouped ? selected[0].url.length : 0);
  let skipped = false;
  const order = grouped ? (a, b) => a.locator.block - b.locator.block :
    (a, b) => Number(!!b.disputed) - Number(!!a.disputed);
  for (const row of selected.toSorted(order)) {
    const fields = [];
    if (list && /下载|\bdownloads?\b/i.test(question)) fields.push("下载量 " + (row.counters?.downloads ?? "未核实"));
    if (list && /点赞|\blikes?\b/i.test(question)) fields.push("点赞数 " + (row.counters?.likes ?? "未核实"));
    const compact = list && Object.keys(row.counters).length && row.unit.split("\n").length === 2 && row.itemBlocks.length === 2 &&
      !/原句|逐字|原样|摘录|\b(?:quote|verbatim)\b/i.test(question);
    const line = grouped ? "- " + plain(compact ? row.text : row.unit) + (fields.length ? " · " + fields.join(" · ") : "") : row.line;
    if (lines.has(line)) continue;
    if (lines.size >= limit) { skipped = !grouped || limit !== requested; break; }
    if (line.length > remaining) { skipped = true; if (grouped) break; continue; }
    remaining -= line.length;
    lines.add(line);
  }
  if (grouped && lines.size) {
    const intent = list && catalogueIntent(question);
    const gap = skipped || requested > lines.size ? "只列出能够完整核对的部分条目。" :
      intent?.natural && !catalogueOnly(question, selected[0], intent) ? "仅核对了榜单，其他要求未能核实。" : "";
    const heading = list ? "按当前页面顺序列出，页面标注为「" + list.sort + "」。" :
      "按页面顺序摘录已核对的条目，未核实名次或排序口径。";
    if (citations) citations.set(selected[0].url, "page");
    return [heading + gap, [...lines].join("\n"), ...(citations ? [] : [selected[0].url])];
  }
  if (skipped) lines.add("部分材料超过展示范围，未据此作出结论。");
  return introduction ? [introduction, ...lines] : [...lines];
}

function requestScope(question) {
  const terms = question.replace(/https?:\/\/[^\s，。；）]+/gi, "");
  const versions = [...terms.matchAll(/(?:[A-Za-z][\w-]*\s+){0,3}v?\d+(?:\.\d+)+\b/gi)].map(m => m[0]);
  const marker = /(?:标记|query\s*(?:为|=)|marker)\s*[“‘「"']([^”’」"']+)/i.exec(terms)?.[1];
  const urls = [...question.matchAll(/https?:\/\/[^\s，。；）<>“”]+/gi)].map(m => URL.parse(m[0])?.href).filter(Boolean);
  const name = /([A-Za-z][\w-]*(?:\s+[A-Za-z][\w-]*)?)\s*的(?:正式版)?(?:校验码|核验码|验证码|校验和)/i.exec(terms)?.[1];
  const days = terms.match(/\b\d{4}-\d\d-\d\d\b/g) ?? [];
  return { urls, marker, versions, name, days, code: codeQuestion.test(terms),
    stable: /正式版|\bstable\b/i.test(terms), body: bodyQuestion.test(terms),
    cite: /来源|网址|引用|链接|出处|\b(?:cite|sources?|url|links?)\b/i.test(terms) };
}

function matchesObject(text, scope) {
  if (scope.days.length === 1 && !text.includes(scope.days[0])) return false;
  const target = space(text).toLowerCase();
  const names = scope.versions.length ? scope.versions : scope.name ? [scope.name] : [];
  return !names.length || names.some(value => {
    const name = space(value).toLowerCase();
    const at = target.indexOf(name);
    return at >= 0 && !/[\w.-]/.test(target[at - 1] ?? "") && !/^(?:[\w-]|\.\d)/.test(target.slice(at + name.length));
  });
}

const identifier = /(?:校验码|校验和|核验码|验证码|\b(?:code|checksum))\s*(?:是|为|[:：=])?\s*(?:Code\s+)?([a-z0-9][a-z0-9_-]{2,})(?=$|[\s。，,；;！!）)]|\.(?!\w))/giu;
function values(row, scope) {
  const unit = row.unit ?? row.text;
  if (rejected.test(unit) || scope.stable && /测试版|预览版|候选版|内测|\b(?:beta|alpha|preview|rc)\b/i.test(unit)) return [];
  const codes = [];
  for (const clause of row.text.split(/[。！？；;，,\n]|\.(?=\s)/u)) {
    if (!matchesObject(clause, scope)) continue;
    for (const match of clause.matchAll(identifier)) {
      if (scope.marker && !clause.slice(0, match.index).includes(scope.marker)) continue;
      if (/\d/.test(match[1])) codes.push(match[1]);
    }
  }
  return codes;
}

function stripSource(draft, row) {
  // Accept only exact destinations. A bare address inside a link label is not the link target.
  let content = draft;
  if (row.tag && content.includes(row.tag)) content = content.replace(row.tag, "");
  const linked = content.includes(row.url);
  if (linked) {
    const labels = ["来源", "公告", "来源网址", "链接", row.url, row.search ? "搜索摘要" : "原文"];
    const link = labels.map(s => "[" + s + "](" + row.url + ")")
      .find(s => content.includes(s));
    if (link && content.includes("!" + link)) return null;
    if (!link) {
      const index = content.indexOf(row.url);
      if (index && !/[\s：:(（\x60]/.test(content[index - 1])) return null;
      if (!/^(?:$|[\s。；，\x60])/.test(content.slice(index + row.url.length))) return null;
    }
    content = content.replace(link ?? row.url, "");
  }
  if (/[\[\]<>〔〕\\]|\p{Bidi_Control}|https?:/iu.test(content)) return null;
  if (/[\w-][*\x60]+[\w-]/.test(content)) return null;
  return { body: space(content.replace(/[*\x60]/g, "")), linked, tagged: !!row.tag && draft.includes(row.tag) };
}

function supported(draft, row, scope, codes) {
  const parsed = stripSource(draft, row);
  if (!parsed || (!parsed.linked && !parsed.tagged && scope.cite)) return;
  const { body } = parsed;
  const complete = space(row.unit ?? row.text);
  let ok = body === complete || body === "复核结论 " + complete;
  if (!ok && !scope.code && !scope.cite && !parsed.linked && /^[\w-]+$/.test(body))
    ok = complete.split(/\s+/).includes(body) && !rejected.test(complete);
  if (!ok && !row.unit?.includes("\n")) {
    // Allow simple verbatim code replies. Anything more complex is rendered from the source.
    for (const code of codes) {
      const at = body.indexOf(code);
      if (at < 0 || /[\w.-]/.test(body[at - 1] ?? "") || /[\w.-]/.test(body[at + code.length] ?? "")) continue;
      let rest = body.replace(code, "");
      for (const label of [...scope.versions, "正式版", "公告"]) {
        if (row.text.includes(label)) rest = rest.replace(label, "");
      }
      rest = rest.replace(/查证完成|找到了|来源网址|校验码|网址|来源|链接|如下|[的是为：:！!。，,\s-]/gu, "");
      if (!rest) ok = true;
    }
  }
  if (ok) return parsed.tagged && !parsed.linked ? draft.trimEnd() + "\n" + row.url : draft;
}

// Only explicit, unambiguous timestamps in the same verified passage can be projected to a local day.
function datedRows(rows, zone) {
  const calendar = new Intl.DateTimeFormat("sv-SE", { timeZone: zone });
  return rows.map(row => {
    if (row.search || rejected.test(row.unit)) return row;
    const stamps = new Map();
    for (const [, key, value] of row.text.matchAll(/(发布时间|事件时间)\s*[:：]\s*([0-9T:.Z+-]+)(?=[。，,；;\s]|$)/g)) {
      const at = strictInstant(value);
      if (stamps.has(key) || !Number.isFinite(at) || at > strictInstant(row.retrievedAt)) return row;
      stamps.set(key, calendar.format(at));
    }
    if (!stamps.size) return row;
    const publication = stamps.has("发布时间") ? "发布于 " + stamps.get("发布时间") : "发布时间未能核实";
    const event = stamps.has("事件时间") ? "事件发生于 " + stamps.get("事件时间") : "事件时间未能核实";
    const dates = "按原文标注，" + publication + "，" + event + "。";
    return { ...row, dated: true, dates, publicationDay: stamps.get("发布时间"), eventDay: stamps.get("事件时间"),
      line: dates + "\n" + row.line };
  });
}

function datedReply(rows, { day, zone }) {
  const annotated = datedRows(rows, zone);
  const heading = "查询日期为 " + day + "（" + zone + "）。";
  const gap = annotated.every(row => row.dated) ? "" : "部分材料未能核实发布时间与事件时间。";
  return [heading + gap, ...excerpts(annotated)].join("\n\n");
}

// A publication timestamp on a search result establishes neither when an
// event took place nor the date of a different passage from the target page.
function datedEvidence(rows, { date: { day, zone }, publication }) {
  return datedRows(rows, zone).flatMap(row => {
    if (row.search) {
      if (!publication || !row.publishedAt) return [];
      const time = strictInstant(row.publishedAt);
      if (!(time >= strictInstant(publication.published_from) && time < strictInstant(publication.published_before))) return [];
      return [{ ...row, unit: "搜索结果发布于 " + day + "（" + zone + "），事件时间未能核实。\n" + row.text }];
    }
    if ((publication ? row.publicationDay : row.eventDay) !== day) return [];
    return [{ ...row, unit: zone + " " + row.dates + "\n" + row.unit }];
  });
}

function requestedSource(row, scope) {
  return (!scope.body || !row.search) &&
    (!scope.urls.length || scope.urls.includes(row.requested) || scope.urls.includes(row.url));
}

export function citedReply(question, draft, records, date, adaptive = false) {
  const scope = requestScope(question);
  if (date && (/榜单|排行|排名|热榜|榜首|前十|\b(?:top|rankings?)\b/i.test(question) ||
      adaptive && catalogueIntent(question).category && requestedItems(question)))
    return "未能核实 " + date.day + "（" + date.zone + "）的榜单，无法用当前名次代替。";
  const rows = records.filter(row => requestedSource(row, scope) && matchesObject(row.text, scope));
  const candidates = rows.map(row => ({ row, codes: values(row, scope) }))
    .filter(item => !scope.code || item.codes.length || scope.versions.length > 1 && item.row.topic);
  if (!candidates.length) return missing;
  if (date) return datedReply(candidates.map(c => c.row), date);
  const deployment = adaptive && deploymentReply(question, rows);
  if (deployment) return deployment;
  if (adaptive && !scope.code && catalogueRows(question, rows)) return excerpts(rows, question).join("\n\n");
  if (!scope.code && rows.length > 1 && rows.some(row => rejected.test(row.unit ?? row.text)))
    return ["材料中还有限制或相反说明，未能核实完整结论。", ...excerpts(rows, adaptive ? question : undefined)].join("\n\n");
  if (!scope.code && !scope.cite && draft.trim().length === 0) return missing;
  if (!scope.code && candidates.length > 1) {
    const lines = draft.split("\n").filter(line => line.trim());
    if (lines.length > 1 && lines.length <= (adaptive ? maxItems : 12) && (!adaptive || draft.length <= maxDisplay) &&
        lines.every(line => candidates.some(({ row }) =>
          supported(line, row, { ...scope, cite: true }, []) === line))) return draft;
  }
  if (!scope.code || new Set(candidates.flatMap(c => c.codes)).size <= 1) {
    for (const { row, codes } of candidates) {
      const reply = supported(draft, row, scope, codes);
      if (reply) return reply;
    }
  }
  if (scope.code && candidates.length === 1 && candidates[0].codes.length === 1) {
    const [{ row, codes }] = candidates;
    if (space(row.unit ?? row.text) === space(row.text)) {
      const label = row.search ? "搜索摘要中的校验码" : "校验码";
      return label + "：" + codes[0] + "\n\n来源：" + row.url;
    }
  }
  return excerpts(candidates.map(c => c.row), adaptive ? question : undefined,
    { introduction: "以下是本轮能核对的材料，其余结论未能核实。" }).join("\n\n");
}

const abstractEnd = /^(?:introduction|status of this document|keywords|background|methods?|methodology|results?(?: and discussion)?|discussion|conclusions?|引言|简介|关键词|(?:研究)?(?:背景|方法|结果|结论)|讨论)[:：.]?$/i;
function namedAbstract(rows) {
  const blocks = rows.filter(row => !row.tag && !row.search && row.locator);
  const starts = blocks.filter(row => /^(?:abstract|摘要)[:：]?$/i.test(row.text));
  if (starts.length !== 1) return [];
  const [start] = starts;
  const section = [];
  for (const row of blocks.slice(blocks.indexOf(start) + 1)) {
    if (row.url !== start.url || row.snapshot !== start.snapshot ||
        row.locator.block !== start.locator.block + section.length + 1) break;
    const label = row.text.replace(/^(?:\d+(?:\.\d+)*|[一二三四五六七八九十]+)[.、)]?\s*/u, "");
    if (abstractEnd.test(label)) return section;
    // Receipts preserve block order but not heading levels. Never skip an ambiguous boundary to find a later one.
    if (!/[.!?。！？]["'”’）)]?$/u.test(row.text) && !qualifier.test(row.text)) return [];
    section.push(row);
  }
  return [];
}

// Narrow only an unnumbered overview of one explicitly ranked page. Never promote a search hit to first place.
function overviewRows(question, candidates) {
  if (requestedItems(question) || !/排名|排行|榜单|\brankings?\b/i.test(question) ||
      !/概括|简述|概要|概览|总结|\b(?:overview|summari[sz]e)\b/i.test(question) ||
      /全部|完整|最后|末尾|指定|第[一二三四五六七八九十\d]|\b(?:all|last)\b/i.test(question)) return candidates;
  const scope = question.replace(/https?:\/\/[^\s，。；）]+/gi, "").replace(
    /请|读取?|网页|页面|上|能|看[到见]|的|并|和|及|与|概括|简述|概要|概览|总结|排名|排行榜?|榜单|指标|数据|情况|\b(?:please|read|page|the|and|on|overview|of|summari[sz]e|rankings?|metrics?)\b/gi, "");
  if (/[\p{L}\p{N}]/u.test(scope)) return candidates;
  const tagged = candidates.filter(row => !row.tag && !row.search && /榜|排名|排行|\brankings?\b/i.test(row.heading) &&
    /^\d+\s.+\s\p{L}+=\d/u.test(row.text));
  if (tagged.length <= 3 || new Set(candidates.map(r => r.url)).size !== 1 ||
      new Set(tagged.map(r => r.snapshot)).size !== 1 || !tagged.every((r, i) => r.text.startsWith((i + 1) + " "))) return candidates;
  return tagged.slice(0, 3);
}

// A date line may identify no event. Carry the heading and its introduction
// only when the same phase and calendar date are explicit in both passages.
function eventDate(row, index, rows) {
  if (row.search || row.tag || !row.snapshot || index < 2 || row.unit !== row.text) return row;
  const field = row.text.replace(/(?: \d\d?:\d\d(?: *[-–] *\d\d?:\d\d)?)?(?: \(scheduled\))?\.?$/i, "");
  const date = /^Date(?: and Time)?: (?:[a-z]+day,? )?(\d\d? [a-z]{3,9}),? (\d{4})$/i.exec(field);
  if (!date || !Number.isFinite(Date.parse(date[1] + " " + date[2] + " UTC"))) return row;
  const heading = /^(Opening Ceremony|Closing Ceremony|Award Ceremony|Conference|Exhibition|Festival)(?: Overview| Details| Schedule)?$/i
    .exec(rows[index - 1].text);
  if (!heading) return row;
  const subject = heading[1].toLowerCase();
  for (const length of [3, 4]) {
    if (index + 1 < length) continue;
    const group = rows.slice(index + 1 - length, index + 1);
    if (group.some((r, i) => r.snapshot !== row.snapshot || r.url !== row.url || r.tag || r.card || r.disputed ||
        r.unit !== r.text || r.locator?.page !== row.locator?.page || r.locator?.block !== row.locator?.block + i + 1 - length ||
        rejected.test(r.text) || qualifier.test(r.text))) return row;
    const lead = group[0].text.toLowerCase();
    const terms = /\b(?:(?:opening|closing|award) ceremony|conference|exhibition|festival)\b/gi;
    const at = lead.match(terms);
    if (at?.length !== 1 || at[0] !== subject || !lead.includes(date[2]) || !lead.includes(date[1].toLowerCase())) continue;
    if (length === 4 && !group[1].text.toLowerCase().startsWith("the " + subject + " ")) return row;
    const unit = group.map(r => r.text).join("\n");
    const description = group.slice(0, -2).map(r => r.text.toLowerCase()).join(" ");
    const rest = description.replace(date[1].toLowerCase(), "").replaceAll(date[2], "");
    if (unit.length <= 1024 && !/\d|\b(?:registration|deadline|except|rescheduled|postponed|cancelled|moved)\b/.test(rest) &&
        description.match(terms).every(label => label === subject)) return { ...row, unit };
  }
  return row;
}

// The hyphenated NAME of a manual entry may differ from the executable
// and subcommand. Only the adjacent SYNOPSIS can establish that distinction.
function manualEntry(row, index, rows) {
  const label = /^([a-z][\w+]*-[a-z][\w+]*) [-–—] \S/i.exec(row.text)?.[1];
  if (!label || !row.snapshot || index < 1 || index + 1 >= rows.length) return row;
  const section = rows.slice(index - 1, index + 3);
  const adjacent = (r, i) => r.snapshot === row.snapshot && r.url === row.url && !r.tag && !r.card && !r.disputed &&
    r.unit === r.text && r.locator?.page === row.locator?.page && r.locator?.block === row.locator?.block + i - 1;
  if (section[0].text !== "NAME" || section[2].text !== "SYNOPSIS" || !section.slice(0, 3).every(adjacent)) return row;
  const entry = { ...row, manualName: label };
  if (!section[3] || !adjacent(section[3], 3)) return entry;
  const invocation = label.replace("-", " ");
  const usage = section[3].text.trim();
  if (usage === label || usage.startsWith(label + " ")) return row;
  if (!usage.startsWith(invocation) || !/^(?:$| [\w[<])/.test(usage.slice(invocation.length)) ||
      /[\r\n;&|$\x60]/.test(usage)) return entry;
  const unit = section.map(r => r.text).join("\n");
  return unit.length <= 1024 && !unsafe.test(unit) ? { ...entry, invocation, unit } : entry;
}

// Sample whole passages across origins. A long first README must not displace every other project.
export function summaryRows(question, rows, plan) {
  if (!question || question.length > 2048 || wantsExcerpts(question) || rows.some(r => r.disputed || r.titleOnly)) return [];
  const urls = requestScope(question).urls;
  const bodyOnly = urls.length && /读取?|访问|打开|网页|概括|总结|\b(?:read|visit|fetch|summari[sz]e)\b/i.test(question);
  const repos = requestedRepositories(question);
  let candidates = feedbackRows(question, rows, true).filter(row =>
    (!bodyOnly || !row.search) && (!repos || repositorySource(row.url)));
  if (plan?.date) {
    if (/榜单|排行|排名|热榜|榜首|前十|\b(?:top|rankings?)\b/i.test(question) ||
        catalogueIntent(question).category && requestedItems(question)) return null;
    candidates = datedEvidence(candidates, plan);
    if (!candidates.length) return null;
  }
  if (catalogueRows(question, candidates)) return [];
  if (urls.length === 1 && /(?:根据|依据|按照|只看)(?:该文|文档|页面|网页|论文|文章)?的?摘要|\b(?:from|based on) the abstract\b/i.test(question)) {
    rows = namedAbstract(candidates);
    if (!rows.length) return candidates.length ? null : [];
    candidates = rows;
  } else candidates = overviewRows(question, candidates);
  if (/日期|哪天|何时|哪一天|什么时候|\b(?:date|when)\b/i.test(question)) candidates = candidates.map(eventDate);
  if (commandQuestion.test(question)) candidates = candidates.map(manualEntry);
  const first = !requestedItems(question) && /最高|最多|榜首|第一名|most |highest/i.test(question) &&
    !/倒数|最低|最少|第[二三四五六七八九十\d]|对比|比较|\b(?:lowest|compare)\b/i.test(question);
  const language = /语言|编写|written in|implemented in/i.test(question);
  const published = /发布时间|发布日期|出版|发表|published/i.test(question);
  const groups = new Map(), terms = queryTerms(question);
  const restrictions = new Map();
  // A separate qualification need not repeat the requested date or version.
  for (const row of rows) {
    if (bodyOnly && row.search) continue;
    const text = row.unit ?? row.text;
    if (!rejected.test(text) && !qualifier.test(text) &&
        !/除外|例外|须持|需预约|^限|^凭|不含|仅限|\b(?:except|excluding|unless)\b/i.test(text)) continue;
    if (!restrictions.has(row.url)) restrictions.set(row.url, new Set());
    restrictions.get(row.url).add(text);
  }
  const blocked = new Set([...restrictions].filter(([, limits]) => [...limits].some(text => unsafe.test(text)))
    .map(([url]) => url));
  for (const row of candidates) {
    const text = row.unit ?? row.text;
    if (blocked.has(row.url)) continue;
    if (!text || text.length > 1024 || !/\p{L}/u.test(text) || unsafe.test(text) ||
        /^(?:Repository (?:files )?navigation|Sign up for free|Report repository|Already have an account)/i.test(text)) continue;
    if (repos && (text.length < 8 || /^[\w.-]+$/.test(text))) continue;
    if (!groups.has(row.url)) groups.set(row.url, []);
    const group = groups.get(row.url);
    const prior = group.find(r => r.text === text);
    if (prior?.row.search && !row.search) prior.row = row;
    if (!prior) {
      // On long guides the first dozens of labels can be navigation links in different languages.
      const prose = /[。！？]|[.!?](?:\s|$)/u.test(text) && text.length >= 16;
      const command = text.match(/^([a-z][\w+.-]*[- ][a-z][\w+.-]*) - \p{L}/iu)?.[1].replaceAll("-", " ").toLowerCase();
      const score = (first && row.rank === 1 ? 32 : 0) +
        (row.invocation || command && question.toLowerCase().includes(command) ? 6 : 0) +
        (language && /(?:written in|implemented in|developed in|built with) (?!English\b)|用.{1,20}(?:编写|实现)/i.test(text) ? 4 : 0) +
        (published && /published|发行|发布|\b(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]* \d{4}\b|\d{4}[-年]\d{1,2}/i.test(text) ? 1 : 0) +
        terms.filter(term => text.toLowerCase().includes(term)).length +
        Number(!!row.tag) + Number(prose || row.card || text.includes("\n"));
      group.push({ row, text, score });
    }
  }
  const pages = [...groups.values()].map(group => group.sort((a, b) =>
    Number(!!a.row.search) - Number(!!b.row.search) || b.score - a.score));
  pages.sort((a, b) => Number(!!a[0].row.search) - Number(!!b[0].row.search) || b[0].score - a[0].score);
  // Prefer complete primary texts to unrelated or outdated search snippets when comparing official sources.
  if (plan?.research && /官网|官方网站|官方文档|官方原文|\bofficial\b/i.test(question) &&
      pages.filter(page => !page[0].row.search).length >= 2) {
    for (let i = pages.length - 1; i >= 0; i--) if (pages[i][0].row.search) pages.splice(i, 1);
  }
  const selected = [], included = new Set(), readProjects = new Set();
  const limit = plan?.research === 2 ? 40 : 24;
  let space = (plan?.research ? 16000 : 7900) - question.length;
  for (let index = 0; index < limit && pages.some(page => page[index]); index++) {
    for (const page of pages) {
      const entry = page[index];
      if (!entry || entry.text.length > space || (entry.row.search && !page[0].row.search)) continue;
      const { row } = entry;
      const limits = !included.has(row.url) && restrictions.get(row.url);
      const cost = entry.text.length + (limits ? [...limits].join("\n").length : 0);
      if (cost > space) continue;
      // Only readable passages that fit this answer's budget can displace search leads.
      if (repos && row.search && readProjects.size >= repos) continue;
      if (repos && !row.search) readProjects.add(repositorySource(row.url).toLowerCase());
      space -= cost;
      included.add(row.url);
      selected.push(limits ? { ...row, cautions: [...limits] } : row);
      if (selected.length === limit) return selected;
    }
  }
  // Distinguish a protected request ([]) from evidence that cannot fit intact (null).
  return candidates.length && !selected.length ? null : selected;
}

export function feedbackRows(question, rows, adaptive = false) {
  const scope = requestScope(question);
  // A comparison may also request unversioned subtopics. Don't impose one object's version on all of them.
  const single = adaptive && scope.versions.length <= 1 && scope.days.length <= 1;
  return rows.filter(row => requestedSource(row, scope) && (!single || row.disputed || matchesObject(row.text, scope)) &&
    (row.disputed || !scope.code || scope.versions.length > 1 || values(row, scope).length));
}
