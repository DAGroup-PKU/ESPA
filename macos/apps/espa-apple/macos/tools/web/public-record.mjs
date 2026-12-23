// SPDX-License-Identifier: MIT
const number = n => Number.isSafeInteger(n) && n >= 0;
const label = s => typeof s === "string" && /^[a-zA-Z0-9][\w.+-]{0,59}$/.test(s);
const title = s => typeof s === "string" && /^[\p{L}\p{N} ,.:!?()+-]{1,200}$/u.test(s);

export function recordBlock(record, json) {
  if (!record || typeof json !== "string" || json.length > 1024 * 1024) return;
  let data;
  try { data = JSON.parse(json); } catch { return; }
  const { id, kind } = record;
  if (kind === "每日论文") {
    if (!Array.isArray(data) || data.length > 100) return;
    const entries = data.map(row => row?.paper).filter(p => p && /^\d{4}\.\d{4,6}(?:v\d+)?$/.test(p.id) &&
      title(p.title) && number(p.upvotes) && p.private !== true && !p.title.includes("://"));
    const ranked = entries.sort((a, b) => b.upvotes - a.upvotes).slice(0, 3);
    if (!ranked.length) return;
    const lines = ranked.map(p => "《" + p.title + "》（arXiv " + p.id + "，点赞 " + p.upvotes + "）");
    return { kind: "paragraph", text: kind + " " + id + "，按返回的可核对条目列出：" + lines.join("；") + "。" };
  }
  if (!data || data.private === true || (kind === "仓库" ? data.full_name : data.id) !== id) return;
  const fields = [];
  if (kind === "仓库") {
    if (number(data.stargazers_count)) fields.push("Stars " + data.stargazers_count);
    if (number(data.forks_count)) fields.push("Forks " + data.forks_count);
    if (label(data.language)) fields.push("主要语言 " + data.language);
    if (label(data.license?.spdx_id)) fields.push("许可 " + data.license.spdx_id);
  } else if (kind === "论文") {
    if (title(data.title)) fields.push("《" + data.title + "》");
    if (Array.isArray(data.authors)) fields.push("作者数 " + data.authors.length);
    if (number(data.upvotes)) fields.push("点赞 " + data.upvotes);
  } else {
    if (number(data.downloads)) fields.push("下载量 " + data.downloads);
    if (number(data.likes)) fields.push("点赞 " + data.likes);
    if (label(data.pipeline_tag)) fields.push("任务 " + data.pipeline_tag);
    if (label(data.cardData?.license)) fields.push("许可 " + data.cardData.license);
  }
  if (fields.length) return { kind: "paragraph", text: kind + " " + id + "，" + fields.join("，") + "。" };
}
