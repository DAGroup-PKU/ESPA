// SPDX-License-Identifier: MIT
import { forecastRequest as cityPage } from "../tools/web/forecast.mjs";
import { documentEvidence } from "./task-evidence.mjs";

// The public search and destination come from the same local city entry. Never send a meeting date.
const cities = new Map(Object.entries({
  北京: "beijing", 上海: "shanghai", 广州: "guangzhou", 深圳: "shenzhen", 杭州: "hangzhou",
  南京: "nanjing", 成都: "chengdu", 重庆: "chongqing", 天津: "tianjin", 武汉: "wuhan",
  西安: "xian", 苏州: "suzhou", 长沙: "changsha", 青岛: "qingdao", 厦门: "xiamen",
}));
const day = 86400000;
const weekdays = "日一二三四五六";
const chinaDay = now => Math.floor((now + 8 * 3600000) / day);
const check = (ok, code = "weather") => {
  if (!ok) throw Object.assign(Error("invalid_task_evidence"), { code });
};

function instructionOnly(text) {
  return text.replace(/“[^”]*”|「[^」]*」|"[^"]*"|‘[^’]*’|《[^》]*》/g, " ")
    .split(/正文|标题|主题|转述|引用|原文|示例|\b(?:subject|body)\s*:/i)[0];
}

export function requestsForecast(text) {
  return /天气/.test(instructionOnly(text));
}

function forecastRequest(text, parts, now = Date.now()) {
  const [city, when] = parts;
  check(parts.length === 2 && cities.has(city) && typeof when === "string" &&
    /^(?:今天|明天|后天|[本这下]?周[一二三四五六日天])$/.test(when));
  const instruction = instructionOnly(text);
  // Bind the supplied spans to one forecast. An invitation date alone cannot select a day.
  const clauses = instruction.split(/[，,；;。！？!?\n]/);
  const forecasts = clauses.filter(part => /天气|气温/.test(part) &&
    !/^\s*(?:在邮件中)?(?:告诉[他她]|附上)(?:天气|天气预报)\s*$/.test(part) && !/^\s*(?:并|再)?(?:根据|结合|按照)天气(?:情况)?/.test(part));
  check(forecasts.length === 1 && forecasts[0].includes(city) &&
    !/角色|名单|主创|演职人员/.test(instruction) &&
    [...cities.keys()].filter(name => forecasts[0].includes(name)).length === 1);
  const dates = /今天|明天|后天|[上下本这]?(?:周|星期)[一二三四五六日天]|[上下本这]周|\d+月\d+日?/g;
  const days = forecasts[0].match(dates) ?? [];
  const labels = clauses.filter(part => /^(?:天气|预报|查询)?日期/.test(part.trim()));
  for (const part of labels) if (part !== forecasts[0]) days.push(...(part.match(dates) ?? []));
  check(days.length === 1 && days[0] === when);
  const today = chinaDay(now);
  let offset = ["今天", "明天", "后天"].indexOf(when);
  if (offset < 0) {
    const weekday = new Date(today * day).getUTCDay() || 7;
    const target = weekdays.indexOf(when.at(-1).replace("天", "日")) || 7;
    offset = target - weekday + (when.startsWith("下") ? 7 : 0);
  }
  check(offset >= 0 && offset < 7, "horizon");
  const site = "www.tianqi.com/" + cities.get(city) + "/7/";
  const station = offset > 0 && offset < 3 ? cityPage(city + when + "天气", now) : undefined;
  const query = station ? city + " 7天天气预报 中国天气网 site:weather.com.cn" : city + " 7天天气预报 site:" + site;
  return { city, when, today, offset, publicTerms: [city], query, station,
    url: "https://" + site, clothing: /穿衣|穿着|怎么穿|穿搭/.test(text) };
}

const condition = /^(?:晴|多云|阴|阵雨|雷阵雨|小雨|中雨|大雨|暴雨|大暴雨|特大暴雨|雨夹雪|阵雪|小雪|中雪|大雪|暴雪|冻雨|雾|霾|沙尘暴|浮尘|扬沙)$/;
const eligible = (url, request) => (!!request.station && url === request.station.url) || url === request.url || url === request.url.slice(0, -1);

function verifyForecast(request, pages, now = Date.now()) {
  check(pages.length === 1 && chinaDay(now) === request.today, "expired");
  const { title, url, checkedAt, lines } = documentEvidence(pages[0], now, value => eligible(value, request),
    { trailingSlash: true });
  const { today, city, when, offset } = request;
  if (request.station && url === request.station.url) {
    const doc = pages[0].evidence.documents[0];
    check(/^forecast-[1-7]$/.test(doc.parser_version) && title.startsWith(city + "天气预报") &&
      chinaDay(checkedAt) === today && Number(doc.parser_version.slice(-1)) === lines.length);
    const prefix = city + " " + request.station.day + "（" + when + "）天气预报，";
    const rows = lines.filter(line => line.startsWith(prefix));
    check(rows.length === 1);
    const values = /^([\p{Script=Han}]{1,18})，最低 (-?\d{1,2})℃，最高 (-?\d{1,2})℃。$/u.exec(rows[0].slice(prefix.length));
    check(values && values[1].split("转").every(value => condition.test(value)) &&
      +values[2] >= -60 && +values[2] <= +values[3] && +values[3] <= 60);
    const claims = [when + city + "预计" + values[1] + "，气温" + values[2] + "~" + values[3] + "℃"];
    return { claims, sources: [{ title, url, checkedAt, claims }] };
  }
  const date = new Date(today * day).toISOString().slice(0, 10).replace(/(\d+)-(\d+)-(\d+)/, "$1年$2月$3日");
  const rows = lines.flatMap((line, i) => /^\d\d-\d\d\s+周[日一二三四五六]$/.test(line) ? [i] : []);
  check(rows.length === 7);
  const headers = lines.slice(0, rows[0]).filter(line => /^\d{4}年\d{2}月\d{2}日/.test(line));
  check(title.startsWith(city + "一周天气预报") && chinaDay(checkedAt) === today &&
    headers.length === 1 && headers[0].startsWith(date), "expired");
  const values = rows.map((row, i) => {
    const target = new Date((today + i) * day);
    const range = /^(-?\d{1,2})~(-?\d{1,2})℃$/.exec(lines[row + 2]);
    const weather = (lines[row + 1] ?? "").split("转");
    check(lines[row] === target.toISOString().slice(5, 10) + " 周" + weekdays[target.getUTCDay()] &&
      weather.length <= 2 && weather.every(value => condition.test(value)) &&
      range && +range[1] >= -60 && +range[1] <= +range[2] && +range[2] <= 60 &&
      lines[row + 3] === "查看天气详情" && (!i || row === rows[i - 1] + 4));
    return lines[row + 1] + "，气温" + range[0];
  });
  const claims = [when + city + "预计" + values[offset]];
  return { claims, sources: [{ title, url, checkedAt, claims }] };
}

function validateForecast(request, { claims }, draft) {
  const [fact] = claims;
  const pieces = draft.body.split(fact);
  check(draft.claims.length === 1 && draft.claims[0] === fact && pieces.length === 2, "weatherDraft");
  const prose = (draft.subject ?? "") + "\n" + pieces.join(" ");
  const additionalForecast = /晴|阴天|多云|降水|降雨|下雨|[小中大暴阵雷]雨|雪|雾|霾|冰雹|风力|气温|温度|[高低]温|摄氏|华氏|℃|°|[％%]|[0-9零一二三四五六七八九十]度/;
  check(!additionalForecast.test(prose) && !/https?:|已发|送达/.test(prose) &&
    (!request.clothing || /穿|外套|衣物|夹克|保暖/.test(draft.body)), "weatherDraft");
  return draft;
}

export function createWeatherEvidence() {
  return {
    request: forecastRequest,
    eligible,
    // Search can index an HTTP or mobile forecast. Only the local, city-bound HTTPS URL may replace it.
    stationHit(search, request) {
      return search.evidence.sources.some(({ url, title }) => {
        const page = URL.parse(url);
        return page && ["http:", "https:"].includes(page.protocol) && !page.username && !page.password && !page.port &&
          (page.hostname === "weather.com.cn" || page.hostname.endsWith(".weather.com.cn")) &&
          (page.pathname === new URL(request.station.url).pathname || title?.includes(request.city));
      });
    },
    selectLinks: (links, request) => request.station && links.includes(request.station.url) ? [request.station.url] :
      links.includes(request.url) ? [request.url] : links.slice(0, 1),
    verify: verifyForecast,
    validateDraft: validateForecast,
    instructions: () => [
      "系统会在 body 之后插入完整预报。只写称呼、问候和用户安排，不复述任何气象信息或气温。只要天气和穿衣建议时，body 只写“你好！”。",
      "要求询问对方时间时，按原文时间写一个以中文问号结尾的直接问句。advice 若需要，只写一句穿戴建议，不解释天气原因。",
    ],
  };
}
