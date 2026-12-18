// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Structured reading for sites whose pages are a poor fit for HTML-to-text, used by web_fetch (web-tools.mjs).
// A reader maps a page URL to the site's own public JSON endpoint and returns a short, ready-to-use text, so the model
// gets the answer in one call instead of scraping a JavaScript app's markup (or falling back to curl in the shell).
//
// Hugging Face: Daily Papers (/papers, /papers/date/YYYY-MM-DD), a paper (/papers/<arXiv id>), a model or a dataset.
// hf-mirror.com serves model and dataset files only (its /papers and /api/daily_papers redirect to huggingface.co),
// so papers always come from huggingface.co (through the Mac's proxy when there is one) and model / dataset pages
// fall back to hf-mirror.com when huggingface.co cannot be reached.

const HF_HOSTS = new Set(["huggingface.co", "www.huggingface.co", "hf.co", "hf-mirror.com"]);
const HF = "https://huggingface.co";
const MIRROR = "https://hf-mirror.com";
const PAPER_ID = /^\d{4}\.\d{4,6}(v\d+)?$/;
const REPO = /^[A-Za-z0-9][\w.-]{0,95}\/[\w.-]{1,96}$/;

const day = (d) => d.toISOString().slice(0, 10);
const shorten = (text, n) => { const s = String(text ?? "").replace(/\s+/g, " ").trim(); return s.length > n ? s.slice(0, n - 1) + "…" : s; };
const count = (n) => n >= 10_000 ? (n / 1000).toFixed(0) + "k" : String(n ?? 0);

/** Which reader handles this URL, or null. */
export function readerFor(raw) {
  let url;
  try { url = new URL(raw); } catch { return null; }
  if (!HF_HOSTS.has(url.hostname.toLowerCase())) return null;
  const path = url.pathname.replace(/\/+$/, "") || "/";
  let m;
  if (path === "/papers" || path === "/papers/trending") return { kind: "hf-daily", date: url.searchParams.get("date") };
  if ((m = /^\/papers\/date\/(\d{4}-\d{2}-\d{2})$/.exec(path))) return { kind: "hf-daily", date: m[1] };
  if ((m = /^\/papers\/([^/]+)$/.exec(path)) && PAPER_ID.test(m[1])) return { kind: "hf-paper", id: m[1] };
  if ((m = /^\/datasets\/([^/]+\/[^/]+)$/.exec(path)) && REPO.test(m[1])) return { kind: "hf-repo", type: "datasets", id: m[1] };
  const parts = path.split("/").filter(Boolean);
  if (parts.length === 2 && REPO.test(parts.join("/")) && !["papers", "spaces", "docs", "blog", "learn", "api", "settings", "organizations", "collections", "models", "datasets", "tasks", "pricing", "join", "login"].includes(parts[0])) {
    return { kind: "hf-repo", type: "models", id: parts.join("/") };
  }
  return null;
}

/**
 * Runs a reader. `getJSON(url)` -> { ok, json, error } goes through ESPA's checked fetch (traffic is recorded there).
 * Resolves { url, title, text } or { error }.
 */
export async function runReader(reader, getJSON, { now = new Date(), limit = 30 } = {}) {
  if (reader.kind === "hf-daily") return dailyPapers(reader.date, getJSON, now, limit);
  if (reader.kind === "hf-paper") return paper(reader.id, getJSON);
  if (reader.kind === "hf-repo") return repo(reader.type, reader.id, getJSON);
  return { error: "unknown reader" };
}

async function dailyPapers(date, getJSON, now, limit) {
  const list = async (d) => {
    const r = await getJSON(`${HF}/api/daily_papers?date=${d}&limit=100`);
    // An edition that does not exist yet (today in UTC, early in the day) answers HTTP 400: it is empty, not an error.
    return r.ok && Array.isArray(r.json) ? r.json : r.ok || /HTTP (?:400|404)/.test(r.error ?? "") ? [] : Promise.reject(new Error(r.error ?? "unavailable"));
  };
  let chosen = date, papers, note = "";
  try {
    if (date) papers = await list(date);
    else {
      // Editions are dated in UTC and fill up through the day: today (UTC) may hold only a few papers so far.
      const days = [0, 1, 2, 3, 4].map((i) => day(new Date(now.getTime() - i * 86_400_000)));
      const [today, yesterday] = await Promise.all([list(days[0]), list(days[1])]);
      const editions = [[days[0], today], [days[1], yesterday]];
      for (const d of days.slice(2)) { if (editions.some(([, p]) => p.length >= 5)) break; editions.push([d, await list(d)]); }
      [chosen, papers] = editions.find(([, p]) => p.length >= 5) ?? editions.find(([, p]) => p.length) ?? editions[0];
      if (chosen !== days[0]) note = `今天（UTC ${days[0]}）的 Daily Papers 目前只有 ${today.length} 篇，下面是最近完整的一期 ${chosen}。`;
    }
  } catch (error) {
    return { error: `读取 Hugging Face Daily Papers 失败：${error.message}。` };
  }
  const rows = papers.map((p) => ({ ...p.paper, title: p.title ?? p.paper?.title, summary: p.paper?.ai_summary || p.summary || p.paper?.summary, comments: p.numComments }))
    .sort((a, b) => (b.upvotes ?? 0) - (a.upvotes ?? 0));
  const lines = [
    `Hugging Face Daily Papers · ${chosen} · 共 ${rows.length} 篇（按点赞从高到低${rows.length > limit ? `，列出前 ${limit} 篇` : ""}）`,
    note,
    "数据来源：huggingface.co/api/daily_papers（结构化接口，已是完整列表，无需再读网页或用终端抓取）。",
    "",
    ...rows.slice(0, limit).flatMap((p, i) => [
      `${i + 1}. ${shorten(p.title, 160)} — 👍 ${p.upvotes ?? 0}${p.comments ? ` · 💬 ${p.comments}` : ""} · arXiv ${p.id}`,
      `   ${HF}/papers/${p.id}${p.githubRepo ? ` · 代码 ${p.githubRepo}` : ""}${p.organization?.fullname ? ` · ${p.organization.fullname}` : ""}`,
      `   ${shorten(p.summary, 260)}`,
    ]),
  ].filter((l, i) => l !== "" || i > 2);
  return { url: `${HF}/papers/date/${chosen}`, title: `Hugging Face Daily Papers ${chosen}`, text: lines.join("\n") };
}

async function paper(id, getJSON) {
  const r = await getJSON(`${HF}/api/papers/${id}`);
  if (!r.ok || !r.json?.title) return { error: `读取论文 ${id} 失败：${r.error ?? "没有这篇论文"}。` };
  const p = r.json;
  const authors = (p.authors ?? []).map((a) => a.name).filter(Boolean);
  const text = [
    `${p.title}`,
    `arXiv ${p.id} · 👍 ${p.upvotes ?? 0} · 发表 ${String(p.publishedAt ?? "").slice(0, 10)}${p.submittedOnDailyAt ? ` · 上 Daily Papers ${String(p.submittedOnDailyAt).slice(0, 10)}` : ""}`,
    `作者：${authors.slice(0, 12).join(", ")}${authors.length > 12 ? ` 等 ${authors.length} 人` : ""}`,
    `链接：${HF}/papers/${p.id} · https://arxiv.org/abs/${p.id}${p.githubRepo ? ` · 代码 ${p.githubRepo}` : ""}`,
    p.ai_summary ? `一句话：${p.ai_summary}` : null,
    "",
    "摘要：",
    String(p.summary ?? "").trim(),
    p.numTotalModels || p.numTotalDatasets ? `\n相关：${p.numTotalModels ?? 0} 个模型、${p.numTotalDatasets ?? 0} 个数据集、${p.numTotalSpaces ?? 0} 个 Space` : null,
  ].filter((l) => l !== null).join("\n");
  return { url: `${HF}/papers/${p.id}`, title: p.title, text };
}

async function repo(type, id, getJSON) {
  // Model and dataset metadata: huggingface.co first, hf-mirror.com when it cannot be reached (mainland China).
  let r = await getJSON(`${HF}/api/${type}/${id}`);
  let host = HF;
  if (!r.ok && r.network) { r = await getJSON(`${MIRROR}/api/${type}/${id}`); host = MIRROR; }
  if (!r.ok || !r.json) return { error: `读取 ${id} 失败：${r.error ?? "不存在或无权访问"}。` };
  const m = r.json;
  const files = (m.siblings ?? []).map((s) => s.rfilename).filter(Boolean);
  const params = m.safetensors?.total;
  const page = `${host}/${type === "datasets" ? "datasets/" : ""}${id}`;
  const text = [
    `${type === "datasets" ? "数据集" : "模型"} ${m.id ?? id}${m.gated ? "（需申请访问）" : ""}`,
    [m.pipeline_tag && `任务 ${m.pipeline_tag}`, m.library_name && `库 ${m.library_name}`, params && `参数 ${(params / 1e9).toFixed(params >= 1e10 ? 0 : 1)}B`,
      `下载 ${count(m.downloads)}`, `喜欢 ${count(m.likes)}`, m.lastModified && `更新 ${String(m.lastModified).slice(0, 10)}`].filter(Boolean).join(" · "),
    `链接：${page}${host === MIRROR ? "（huggingface.co 连不上，已改用国内镜像 hf-mirror.com）" : ""}`,
    `下载（国内可用镜像）：HF_ENDPOINT=${MIRROR} huggingface-cli download ${type === "datasets" ? "--repo-type dataset " : ""}${m.id ?? id}`,
    m.cardData?.license ? `许可：${m.cardData.license}` : null,
    (m.tags ?? []).length ? `标签：${m.tags.slice(0, 20).join(", ")}` : null,
    files.length ? `文件（${files.length}）：${files.slice(0, 25).join(", ")}${files.length > 25 ? " …" : ""}` : null,
  ].filter(Boolean).join("\n");
  return { url: page, title: m.id ?? id, text };
}
