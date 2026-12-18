// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { fetchSearchBytes, searchError } from "./public-web-search.mjs";

const indices = [
  ["sh000001", "上证指数", "A股", /上证(?:综合)?指数|上证综指|沪指/i],
  ["sz399001", "深证成指", "A股", /深证成(?:份指(?:数)?|指)|深成指/i],
  ["sz399006", "创业板指", "A股", /创业板指数?/i],
  ["hkHSI", "恒生指数", "港股", /恒生指数|恒指|hang seng/i],
  ["usDJI", "道琼斯工业平均指数", "美股", /道琼斯(?:工业平均指数|指数)?|道指|dow jones/i],
  ["usIXIC", "纳斯达克综合指数", "美股", /纳斯达克(?:综合指数|指数)?|纳指|nasdaq(?: composite)?/i],
  ["usINX", "标普500", "美股", /标普\s*500(?:指数)?|s&p\s*500/i],
];
const markets = [
  ["A股", /a\s*股|沪深|中国(?:大陆|内地)?|内地|mainland china/i],
  ["港股", /港股|香港|hong kong/i],
  ["美股", /美股|美国|u\.?s\.?\b|united states/i],
];
const cnDate = new Intl.DateTimeFormat("sv-SE", { timeZone: "Asia/Shanghai" });

export function marketIndicesForQuery(query, now = new Date()) {
  const picks = new Set();
  const namedMarkets = new Set();
  let rest = query.normalize("NFKC").toLowerCase().replace(/\s+腾讯(?:财经|行情)?\s*$/, "");
  const [year, month, day] = cnDate.format(now).split("-");
  rest = rest.replace(new RegExp(year + "(?:-|/|年)0?" + Number(month) + "(?:-|/|月)0?" + Number(day) + "(?:日|号)?(?!\\d)", "g"), "");
  for (const [code, , market, pattern] of indices) {
    if (!pattern.test(rest)) continue;
    picks.add(code);
    namedMarkets.add(market);
    rest = rest.replace(new RegExp(pattern, "gi"), "");
  }
  const regions = [];
  for (const [market, pattern] of markets) {
    if (pattern.test(rest)) regions.push(market);
    rest = rest.replace(new RegExp(pattern, "gi"), "");
  }
  const broad = /股市|股票市场|大盘|stock market/i.test(rest);
  if (!picks.size && !broad && !(regions.length && /股|指数|indices|quotes?/i.test(query))) return [];
  // Leave historical, company-specific, or explanatory questions with the general search provider.
  rest = rest.replace(/股市|股票市场|大盘|主要|三大|指数|今天|今日|现在|目前|最新|实时|盘中|收盘|市场|股票|行情|走势|表现|概况|点位|涨跌幅?|报价|是多少|多少|怎么样|如何|查询|请问|的|和|与|stock markets?|today['’]?s?|today|current|latest|indices|quotes?|overview|performance|and|[\s、，,。.!?？：:()，-]/gi, "");
  if (rest) return [];
  if (!picks.size && !regions.length) regions.push(/stock market/i.test(query) ? "美股" : "A股");
  return indices.filter(([id, , market]) => picks.has(id) || (regions.includes(market) && !namedMarkets.has(market))).map(([id]) => id);
}

export async function searchMarketQuotes(codes, options) {
  const selected = indices.filter(([id]) => codes.includes(id));
  if (!selected.length) throw searchError("native_web_search_no_results");
  const url = new URL("https://qt.gtimg.cn/q=" + selected.map(([id]) => id).join(","));
  const bytes = await fetchSearchBytes(url, "text/html, text/plain", options);
  const rows = new Map();
  for (const match of new TextDecoder("gb18030").decode(bytes).matchAll(/^v_(\w+)="([^"\r\n]+)";?\s*$/gm)) {
    rows.set(match[1], match[2].split("~"));
  }
  const sources = [];
  for (const [code, name, market] of selected) {
    const row = rows.get(code);
    if (!row || ![3, 31, 32].every(i => /^[+-]?\d+(?:\.\d+)?$/.test(row[i])) || Number(row[3]) <= 0) continue;
    const stamp = /^(\d{4})[-/]?(\d{2})[-/]?(\d{2}) ?(\d{2}):?(\d{2}):?(\d{2})$/.exec(row[30]);
    if (!stamp) continue;
    const [, y, m, d, h, min, s] = stamp;
    sources.push({ title: `腾讯行情 · ${market} · ${name}`, url: "https://gu.qq.com/" + code + "/zs",
      excerpt: `点位 ${row[3]}，涨跌 ${row[31]} 点（${row[32]}%）。最新报价时间 ${y}-${m}-${d} ${h}:${min}:${s}（${market === "美股" ? "美国东部时间" : "UTC+8"}）。` });
  }
  if (!sources.length) throw searchError("native_market_quotes_unavailable");
  return { provider: "腾讯行情", sources };
}
