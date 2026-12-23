// Regenerate: node espa-web-tools-golden.mjs > espa-web-tools-golden.json (from this folder)
import * as w from "../../../../../../server/espa/web-tools.mjs";
const rss = `<?xml version="1.0"?><rss version="2.0"><channel><item><title>IANA &amp; Root Zone</title><link>https://www.iana.org/</link><description>The Internet Assigned Numbers Authority &lt;b&gt;coordinates&lt;/b&gt;</description><pubDate>Mon, 30 Nov 2026 08:00:00 GMT</pubDate></item><item><title>Swift 6 Migration</title><link>https://www.swift.org/migration/</link><description>Guide</description></item></channel></rss>`;
const so = `<ul><li class="res-list"><h3 class="res-title"><a href="https://www.so.com/link?m=1" data-mdurl="https://example.com/a?x=1&amp;y=2">Example <em>A</em></a></h3><p class="res-desc">Desc A</p></li><li class="res-list"><h3><a href="https://www.iana.org/">IANA dup</a></h3><div class="res-rich">Rich</div></li></ul>`;
const sogou = `<div class="vrwrap"><h3><a href="/link?url=abc">Sogou One</a></h3><p class="str_info">S1</p></div><div class="rb"><h3><a href="https://b.example.org/p">Sogou Two</a></h3></div>`;
const baidu = JSON.stringify({ references: [{ title: "百度 结果", url: "https://baike.baidu.com/item/x", content: "内容", date: "2026-11-29 10:00:00" }] });
const mw = JSON.stringify([{ title: [{ value: "Mw" }, { value: "mbl" }], url: "https://mw.example/", extract: [{ value: "ex" }] }]);
const out = {
  rss: w.parseBingRSS(rss), so: w.parse360(so), sogou: w.parseSogou(sogou), baidu: w.parseBaidu(baidu), mw: w.parseMwmbl(mw),
  html: w.htmlToText(`<html><head><title>T &amp; t</title></head><body><nav>menu</nav><h1>Head</h1><p>Para&nbsp;one<br>line</p><ul><li>a</li><li>b</li></ul><script>x()</script></body></html>`),
};
// search with fake transport
const fake = (map) => async (url) => { const k = Object.keys(map).find((p) => url.includes(p)); const b = k ? map[k] : null;
  return b === null ? { ok: false, status: 500, body: Buffer.alloc(0), sent: 10, received: 0 } : { ok: true, status: 200, body: Buffer.from(b), contentType: "text/html; charset=utf-8", sent: 100, received: b.length + 50 }; };
const r1 = await w.search("iana", { net: fake({ "cn.bing.com": rss, "www.so.com": so }), first: ["bing", "so360"] });
out.search1 = w.formatSearch("iana", { rows: r1.rows, traffic: r1.traffic.map((t) => ({ ...t, sent: 1, received: 2 })) });
const r2 = await w.search("x", { net: fake({ "cn.bing.com": null, "www.so.com": null, "sogou": sogou, "mwmbl": mw }), first: ["bing", "so360"] });
out.search2 = w.formatSearch("x", { rows: r2.rows, traffic: r2.traffic.map((t) => ({ ...t, sent: 1, received: 2 })) });
out.empty = w.formatSearch("无", { rows: [], traffic: [] });
out.page = w.formatPage({ url: "https://a.example/", title: "Title", text: "x".repeat(12005), traffic: [{ site: "a.example", sent: 1, received: 2, ok: true }] });
out.pageErr = w.formatPage({ error: "网站返回 HTTP 404。", traffic: [{ site: "a.example", sent: 1, received: 2, ok: false }] });
console.log(JSON.stringify(out));
