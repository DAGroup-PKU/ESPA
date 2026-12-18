// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import assert from "node:assert/strict";
import test from "node:test";
import { marketIndicesForQuery, searchMarketQuotes } from "./market-quotes.mjs";

const mainland = ["sh000001", "sz399001", "sz399006"];
const us = ["usDJI", "usIXIC", "usINX"];
test("market overviews select a venue, respect specific indices and leave other searches alone", () => {
  const now = new Date("2026-11-26T17:01:00Z");
  for (const query of ["今日股市行情", "A股大盘行情", "A股大盘行情 上证指数 深证成指 创业板指 腾讯", "2026年11月27日 沪深三大指数最新股市行情"]) {
    assert.deepEqual(marketIndicesForQuery(query, now), mainland);
  }
  assert.deepEqual(marketIndicesForQuery("港股与美股今日行情"), ["hkHSI", ...us]);
  assert.deepEqual(marketIndicesForQuery("美股 标普500 今日点位"), ["usINX"]);
  assert.deepEqual(marketIndicesForQuery("US stock market today"), us);
  for (const query of ["日本股市今日行情", "今日贵州茅台股价", "上证指数为何下跌", "昨天美股行情", "美国",
    "2026-11-26 沪深股市行情", "Python documentation", "US stock market forecast"]) {
    assert.deepEqual(marketIndicesForQuery(query, now), [], query);
  }
});

function record(id, price, time, delta, percent) {
  const fields = Array(33).fill("");
  Object.assign(fields, { 3: price, 30: time, 31: delta, 32: percent });
  return `v_${id}="${fields.join("~")}";`;
}
test("only fixed codes leave the host, and each cited quote retains the provider's date and sign", async () => {
  const body = [
    record("sh000001", "3000.01", "20261127120500", "0.00", "0.00"),
    record("usDJI", "45000.25", "2026-11-25 16:32:17", "-20.00", "-0.04"),
    record("sz399001", "", "20261127120500", "", ""),
    record("hkHSI", "20000.00", "2026/11/27 11:59:59", "2.00", "0.01"),
  ].join("\n");
  const result = await searchMarketQuotes(["sh000001","sz399001","hkHSI","usDJI","arbitrary query"], {
    fetchImpl: async (url, options) => {
      assert.equal(url.href, "https://qt.gtimg.cn/q=sh000001,sz399001,hkHSI,usDJI");
      assert.equal(options.credentials, "omit");
      return new Response(body, { headers: { "content-type": "text/html; charset=GBK" } });
    },
  });
  assert.equal(result.provider, "腾讯行情");
  assert.equal(result.sources.length, 3);
  assert.match(result.sources[0].excerpt, /3000\.01.*0\.00%.*2026-11-27 12:05:00/);
  assert.match(result.sources[1].excerpt, /11:59:59/);
  assert.match(result.sources[2].excerpt, /-20\.00.*-0\.04%.*2026-11-25 16:32:17.*美国东部时间/);
  assert.equal(result.sources[2].url, "https://gu.qq.com/usDJI/zs");
});

test("a successful HTTP response without valid timestamped quotes cannot become a source", async () => {
  for (const body of ["<html>provider maintenance</html>", record("sh000001", "1", "", "0", "0"),
    record("sh000001", "0.0", "20261127120500", "0", "0")]) {
    await assert.rejects(searchMarketQuotes(mainland, { fetchImpl: async () => new Response(body) }),
      { code: "native_market_quotes_unavailable" });
  }
});
