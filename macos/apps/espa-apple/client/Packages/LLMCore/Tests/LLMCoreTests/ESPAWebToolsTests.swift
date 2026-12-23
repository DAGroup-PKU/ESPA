// SPDX-License-Identifier: MIT

import XCTest
@testable import LLMCore

/// The phone's web tools must produce what the Mac's OpenCode agent sees from `server/espa/web-tools.mjs`.
/// `Fixtures/espa-web-tools-golden.json` is that module's output for the inputs below
/// (`Fixtures/espa-web-tools-golden.mjs` regenerates it).
final class ESPAWebToolsTests: XCTestCase {
    private struct GoldenRow: Decodable, Equatable { let title: String; let url: String?; let excerpt: String; let date: String? }
    private struct GoldenPage: Decodable { let title: String; let text: String }
    private struct Golden: Decodable {
        let rss, so, sogou, baidu, mw: [GoldenRow]
        let html: GoldenPage
        let search1, search2, empty, page, pageErr: String
    }

    private static let rss = #"<?xml version="1.0"?><rss version="2.0"><channel><item><title>IANA &amp; Root Zone</title><link>https://www.iana.org/</link><description>The Internet Assigned Numbers Authority &lt;b&gt;coordinates&lt;/b&gt;</description><pubDate>Mon, 30 Nov 2026 08:00:00 GMT</pubDate></item><item><title>Swift 6 Migration</title><link>https://www.swift.org/migration/</link><description>Guide</description></item></channel></rss>"#
    private static let so = #"<ul><li class="res-list"><h3 class="res-title"><a href="https://www.so.com/link?m=1" data-mdurl="https://example.com/a?x=1&amp;y=2">Example <em>A</em></a></h3><p class="res-desc">Desc A</p></li><li class="res-list"><h3><a href="https://www.iana.org/">IANA dup</a></h3><div class="res-rich">Rich</div></li></ul>"#
    private static let sogou = #"<div class="vrwrap"><h3><a href="/link?url=abc">Sogou One</a></h3><p class="str_info">S1</p></div><div class="rb"><h3><a href="https://b.example.org/p">Sogou Two</a></h3></div>"#
    private static let baidu = #"{"references":[{"title":"百度 结果","url":"https://baike.baidu.com/item/x","content":"内容","date":"2026-11-29 10:00:00"}]}"#
    private static let mw = #"[{"title":[{"value":"Mw"},{"value":"mbl"}],"url":"https://mw.example/","extract":[{"value":"ex"}]}]"#

    private func golden() throws -> Golden {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/espa-web-tools-golden.json")
        return try JSONDecoder().decode(Golden.self, from: Data(contentsOf: url))
    }

    private func rows(_ rows: [ESPAWebTools.Row]) -> [GoldenRow] {
        rows.map { GoldenRow(title: $0.title, url: $0.url, excerpt: $0.excerpt, date: $0.date) }
    }

    /// A transport that answers by URL substring; nil bodies fail with HTTP 500. Byte counts are fixed.
    private func fake(_ map: [String: String?]) -> ESPAWebTools.Transport {
        { request, _ in
            let url = request.url?.absoluteString ?? ""
            let body = map.first { url.contains($0.key) }?.value ?? nil
            guard let body else {
                return .init(status: 500, contentType: "", body: Data(), location: nil, sent: 1, received: 2, failure: nil)
            }
            return .init(status: 200, contentType: "text/html; charset=utf-8", body: Data(body.utf8), location: nil,
                         sent: 1, received: 2, failure: nil)
        }
    }

    func testParsersMatchServer() throws {
        let g = try golden()
        XCTAssertEqual(rows(ESPAWebTools.parseBingRSS(Self.rss)), g.rss)
        XCTAssertEqual(rows(ESPAWebTools.parse360(Self.so)), g.so)
        XCTAssertEqual(rows(ESPAWebTools.parseSogou(Self.sogou)), g.sogou)
        XCTAssertEqual(rows(ESPAWebTools.parseBaidu(Data(Self.baidu.utf8))), g.baidu)
        XCTAssertEqual(rows(ESPAWebTools.parseMwmbl(Data(Self.mw.utf8))), g.mw)
        let page = ESPAWebTools.htmlToText(#"<html><head><title>T &amp; t</title></head><body><nav>menu</nav><h1>Head</h1><p>Para&nbsp;one<br>line</p><ul><li>a</li><li>b</li></ul><script>x()</script></body></html>"#)
        XCTAssertEqual(page.title, g.html.title)
        XCTAssertEqual(page.text, g.html.text)
    }

    func testSearchMergeAndTextMatchServer() async throws {
        let g = try golden()
        let first = await ESPAWebTools.search("iana", baidu: nil,
            net: fake(["cn.bing.com": Self.rss, "www.so.com": Self.so]), first: ["bing", "so360"])
        XCTAssertEqual(ESPAWebTools.formatSearch("iana", first), g.search1)
        // Both first-tier sources fail: Sogou, then Mwmbl, fill in.
        let second = await ESPAWebTools.search("x", baidu: nil,
            net: fake(["cn.bing.com": nil, "www.so.com": nil, "sogou": Self.sogou, "mwmbl": Self.mw]), first: ["bing", "so360"])
        XCTAssertEqual(ESPAWebTools.formatSearch("x", second), g.search2)
        XCTAssertEqual(ESPAWebTools.formatSearch("无", .init(rows: [], traffic: [])), g.empty)
    }

    func testBaiduIsSkippedWithoutKeyAndUsedWithOne() async {
        let net = fake(["qianfan.baidubce.com": Self.baidu, "cn.bing.com": nil, "www.so.com": nil, "sogou": nil, "mwmbl": nil])
        let without = await ESPAWebTools.search("x", baidu: nil, net: net)
        XCTAssertFalse(without.traffic.contains { $0.site == "qianfan.baidubce.com" })
        let with = await ESPAWebTools.search("x", baidu: .init(apiKey: "k", endpoint: "https://qianfan.baidubce.com/v2/ai_search/web_search"), net: net)
        XCTAssertEqual(with.rows.first?.title, "百度 结果")
        XCTAssertEqual(with.rows.first?.provider, "百度搜索")
    }

    func testPageTextMatchesServer() throws {
        let g = try golden()
        let page = ESPAWebTools.PageResult(url: "https://a.example/", title: "Title", text: String(repeating: "x", count: 12_005),
                                           traffic: [.init(site: "a.example", name: "网页读取", sent: 1, received: 2, ok: true)])
        XCTAssertEqual(ESPAWebTools.formatPage(page), g.page)
        let failed = ESPAWebTools.PageResult(url: nil, error: "网站返回 HTTP 404。",
                                             traffic: [.init(site: "a.example", name: "网页读取", sent: 1, received: 2, ok: false)])
        XCTAssertEqual(ESPAWebTools.formatPage(failed), g.pageErr)
    }

    func testFetchRefusesLocalAndOddPortsAndFollowsRedirects() async {
        let noNet: ESPAWebTools.Transport = { _, _ in XCTFail("must not connect"); return .init(status: 0, contentType: "", body: Data(), location: nil, sent: 0, received: 0, failure: "x") }
        let pass: @Sendable (URL) async throws -> Void = { _ in }
        var r = await ESPAWebTools.fetchPage("http://localhost/x", net: noNet, validate: pass)
        XCTAssertEqual(r.error, "不能读取本机或局域网地址。")
        r = await ESPAWebTools.fetchPage("http://192.168.1.2/", net: noNet, validate: pass)
        XCTAssertEqual(r.error, "不能读取本机或局域网地址。")
        r = await ESPAWebTools.fetchPage("https://a.example:22/", net: noNet, validate: pass)
        XCTAssertEqual(r.error, "不支持该端口。")
        r = await ESPAWebTools.fetchPage("ftp://a.example/", net: noNet, validate: pass)
        XCTAssertEqual(r.error, "只能读取 http/https 公开网址。")
        let privateDNS: @Sendable (URL) async throws -> Void = { _ in throw WebNetworkError.blockedHost }
        r = await ESPAWebTools.fetchPage("https://rebind.example/", net: noNet, validate: privateDNS)
        XCTAssertEqual(r.error, "不能读取本机或局域网地址。")

        let redirecting: ESPAWebTools.Transport = { request, _ in
            if request.url?.host == "a.example" {
                return .init(status: 301, contentType: "", body: Data(), location: "https://b.example/page", sent: 1, received: 2, failure: nil)
            }
            return .init(status: 200, contentType: "text/html", body: Data("<title>B</title><p>Body</p>".utf8), location: nil,
                         sent: 1, received: 2, failure: nil)
        }
        r = await ESPAWebTools.fetchPage("https://a.example/", net: redirecting, validate: pass)
        XCTAssertEqual(r.url, "https://b.example/page")
        XCTAssertEqual(r.title, "B")
        XCTAssertEqual(r.text, "B Body") // same as web-tools.mjs
        XCTAssertEqual(r.traffic.map(\.site), ["a.example", "b.example"])
        let text = ESPAWebTools.formatPage(r)
        XCTAssertTrue(text.hasPrefix("[ESPA网络] a.example · 上传 1 B · 下载 2 B · 网页读取 · 失败\n[ESPA网络] b.example · 上传 1 B · 下载 2 B · 网页读取 · 已读取"))
    }

    func testToolCallArgumentsAndSourcesRoundTrip() async throws {
        let g = try golden()
        let net = fake(["cn.bing.com": Self.rss, "www.so.com": Self.so, "sogou": nil, "mwmbl": nil])
        let missing = await ESPAWebTools.call("web_search", argumentsJSON: "{}", baidu: nil, net: net)
        XCTAssertEqual(missing.text, "请提供搜索关键词。")
        XCTAssertTrue(missing.isError)
        let found = await ESPAWebTools.call("web_search", argumentsJSON: #"{"query":"iana","max_results":2}"#, baidu: nil, net: net)
        XCTAssertFalse(found.isError)
        let sources = ESPAWebTools.sources(inSearchResult: found.text)
        XCTAssertEqual(sources.map(\.url), ["https://www.iana.org/", "https://example.com/a?x=1&y=2"])
        XCTAssertEqual(sources.first?.title, "IANA & Root Zone")
        XCTAssertTrue(ESPAWebTools.sources(inSearchResult: g.empty).isEmpty)
        XCTAssertEqual(ESPAWebTools.traffic(in: found.text).first?.site, "cn.bing.com")
    }

    func testSchemasMatchServerTools() {
        XCTAssertEqual(ESPAWebTools.searchSchema.name, "web_search")
        XCTAssertEqual(ESPAWebTools.fetchSchema.name, "web_fetch")
        XCTAssertEqual(ESPAWebTools.searchSchema.parameters.map(\.name), ["query", "max_results"])
        XCTAssertEqual(ESPAWebTools.searchSchema.parameters.map(\.required), [true, false])
        XCTAssertTrue(ToolRegistry.standard.tools.contains { $0.schema.name == "web_fetch" })
        XCTAssertEqual(ToolRegistry.standard.tools.first { $0.schema.name == "web_search" }?.schema, ESPAWebTools.searchSchema)
    }
}

final class ESPAWebToolsRedirectTests: XCTestCase {
    func testQueryEscapingEncodesHanLikeEncodeURIComponent() {
        XCTAssertEqual(ESPAWebTools.escape("Swift 6 迁移"), "Swift%206%20%E8%BF%81%E7%A7%BB")
    }

    func testSearchOnlyContactsGrantedHostsIncludingRedirects() async {
        let seen = SeenRequests()
        let net = ESPAWebTools.restricted({ request, _ in
            await seen.add(request.url!.host!)
            return .init(status: 301, contentType: "", body: Data(), location: "https://www.bing.com/search?q=x",
                         sent: 10, received: 20, failure: nil)
        }, permits: { $0.host == "cn.bing.com" })
        _ = await ESPAWebTools.search("x", baidu: nil, net: net)
        let requests = await seen.all
        XCTAssertEqual(requests, ["cn.bing.com"])
    }

    func testSearchFollowsRedirectsAndCarriesCookies() async {
        let seen = SeenRequests()
        let net: ESPAWebTools.Transport = { request, _ in
            let url = request.url!.absoluteString
            await seen.add(url + " cookie=" + (request.value(forHTTPHeaderField: "Cookie") ?? "-"))
            func page(_ status: Int, _ location: String? = nil, _ body: String = "", cookies: [String] = []) -> ESPAWebTools.Exchange {
                ESPAWebTools.Exchange(status: status, contentType: "text/xml", body: Data(body.utf8), location: location,
                                      sent: 10, received: 20, failure: nil, setCookies: cookies)
            }
            if url.hasPrefix("https://cn.bing.com/") { return page(301, "https://www.bing.com/search?q=x", cookies: ["source=1"]) }
            if url.hasPrefix("https://www.bing.com/") {
                return page(200, nil, "<rss><channel><item><title>R</title><link>https://example.org/a</link><description>d</description></item></channel></rss>")
            }
            if url.hasPrefix("https://www.so.com/s") && request.value(forHTTPHeaderField: "Cookie") == nil {
                return page(302, "/s?q=x", cookies: ["QiHooGUID=1"])
            }
            return page(404)
        }
        let result = await ESPAWebTools.search("x", limit: 3, baidu: nil, net: net, first: ["bing", "so360"], fallback: [])
        XCTAssertEqual(result.rows.first?.url, "https://example.org/a")
        let bing = result.traffic.first { $0.name == "必应中国" }
        XCTAssertEqual(bing?.ok, true)
        XCTAssertEqual(bing?.sent, 20, "byte counts add up over the redirect chain")
        let requests = await seen.all
        XCTAssertTrue(requests.contains("https://www.so.com/s?q=x cookie=QiHooGUID=1"))
        XCTAssertTrue(requests.contains("https://www.bing.com/search?q=x cookie=-"))
    }
}

private actor SeenRequests {
    var all: [String] = []
    func add(_ s: String) { all.append(s) }
}

/// Real network: `ESPA_LIVE_WEB=1 swift test --filter ESPAWebToolsLiveTests`.
final class ESPAWebToolsLiveTests: XCTestCase {
    func testLiveSearchAndFetch() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ESPA_LIVE_WEB"] == "1")
        let search = await ESPAWebTools.call("web_search", argumentsJSON: #"{"query":"Internet Assigned Numbers Authority"}"#, baidu: nil)
        print(search.text)
        XCTAssertFalse(ESPAWebTools.sources(inSearchResult: search.text).isEmpty)
        let page = await ESPAWebTools.call("web_fetch", argumentsJSON: #"{"url":"https://www.iana.org/about"}"#, baidu: nil, pageTextLimit: 600)
        print(page.text)
        XCTAssertFalse(page.isError)
    }
}
