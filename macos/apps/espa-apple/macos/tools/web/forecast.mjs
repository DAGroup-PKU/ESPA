// SPDX-License-Identifier: MIT
const stations = new Map(Object.entries({
  北京: "101010100", 上海: "101020100", 广州: "101280101", 深圳: "101280601", 杭州: "101210101",
  南京: "101190101", 成都: "101270101", 重庆: "101040100", 天津: "101030100", 武汉: "101200101",
  西安: "101110101", 苏州: "101190401", 长沙: "101250101", 青岛: "101120201", 厦门: "101230201",
}));
const address = code => "https://www.weather.com.cn/weather/" + code + ".shtml";
const condition = /^(?:晴|多云|阴|阵雨|雷阵雨|小雨|中雨|大雨|暴雨|大暴雨|特大暴雨|雨夹雪|阵雪|小雪|中雪|大雪|暴雪|冻雨|雾|霾|沙尘暴|浮尘|扬沙)$/;
const dates = ["今天", "明天", "后天"];
const day = (time, offset) => new Date(+time + (8 + offset * 24) * 3600000).toISOString().slice(0, 10);
const period = "(今天|明天|后天|(?:这|最近|未来|接下来)[三3]天)?";
const question = new RegExp("^(?:请问|请|麻烦)?(?:帮我)?(?:联网)?(?:查一下|查一查|查询|查查|搜索|查|搜一下|搜)?" +
  period + "([\\p{Script=Han}]{2,3}?)市?" + period +
  "的?(?:天气(?:预报)?|气温)(?:怎么样|如何|怎样|情况|是什么|多少度)?[?？。!！]*$", "u");

export function forecastRequest(text, at) {
  const match = question.exec(text.replace(/\s/g, ""));
  if (!match || !!match[1] === !!match[3] || !stations.has(match[2])) return;
  const city = match[2], when = match[1] ?? match[3];
  const url = address(stations.get(city));
  if (dates.includes(when)) return { city, when, day: day(at, dates.indexOf(when)), url };
  const days = dates.map((when, offset) => ({ when, day: day(at, offset) }));
  return { city, when, days, day: days[0].day + " 至 " + days[2].day, url };
}

// Bind date, conditions and both temperatures inside one daily card before HTML flattening.
export function forecastBlocks(url, html, at) {
  const station = [...stations].find(([, code]) => address(code) === url);
  if (!station || !html.includes("<title>" + station[0] + "天气预报,")) return [];
  const cycle = /id="fc_24h_internal_update_time"\s+value="(\d{8})\d{2}"/.exec(html);
  if (!cycle || cycle[1] !== day(at, 0).replaceAll("-", "")) return [];
  const cards = html.slice(cycle.index, cycle.index + 12000).split("</ul>")[0].split(/<li\b[^>]*>/).slice(1, 8);
  const blocks = [];
  for (const item of cards) {
    const end = item.indexOf("</li>");
    if (end < 0) continue;
    const card = item.slice(0, end);
    const date = /<h1>(\d{1,2})日（(今天|明天|后天)）<\/h1>/.exec(card);
    const sky = /<p [^>]{0,80}class="wea">([\p{Script=Han}]{1,18})<\/p>/u.exec(card);
    // The daytime edition prints the Celsius unit only after the low.
    const temps = /<p class="tem">\s*<span>(-?\d{1,2})℃?<\/span>\s*\/\s*<i>(-?\d{1,2})℃<\/i>\s*<\/p>/.exec(card);
    if (!date || !sky || !temps || +temps[1] < +temps[2] || +temps[1] > 60 || +temps[2] < -70) continue;
    const conditions = sky[1].split(/转|到/);
    if (conditions.length > 3 || !conditions.every(value => condition.test(value))) continue;
    const target = day(at, dates.indexOf(date[2]));
    if (+target.slice(-2) !== +date[1]) continue;
    blocks.push({ kind: "paragraph", text: station[0] + " " + target + "（" + date[2] + "）天气预报，" +
      sky[1] + "，最低 " + temps[2] + "℃，最高 " + temps[1] + "℃。" });
  }
  return blocks;
}

export function verifiedForecast(plan, rows, allowPartial = false, includeSource = true) {
  const cards = rows.filter(r => r.forecast && r.url === plan.url);
  // Never build one forecast from different editions of the page.
  if (plan.days && new Set(cards.map(r => r.snapshot)).size !== 1) return;
  const days = plan.days ?? [plan];
  let verified = 0;
  const lines = days.map(({ day, when }) => {
    const label = plan.city + " " + day + "（" + when + "）";
    const matches = cards.filter(r => r.unit.startsWith(label + "天气预报，"));
    if (!matches.length || matches.some(r => r.disputed || r.unit !== matches[0].unit))
      return label + "预报未核实。";
    verified++;
    return matches[0].unit;
  });
  if (!verified || (!allowPartial && verified !== days.length)) return;
  const source = includeSource ? "\n\n来源：[中国天气网 · " + plan.city + "](" + plan.url + ")" : "";
  return lines.join("\n\n") + source;
}
