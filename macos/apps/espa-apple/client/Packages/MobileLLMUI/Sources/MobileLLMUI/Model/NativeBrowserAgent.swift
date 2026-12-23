// SPDX-License-Identifier: MIT

import AgentContracts
import Foundation
import LLMCore
import Observation
import SwiftUI
import AppUI
import WebKit

public struct NativeTaskWebAccess: Sendable {
    public let search: Bool?
    public let browse: Bool

    public init(prompt: String, enabled: Bool, supported: Bool, hasAttachments: Bool) {
        // In a workspace prompt, "open the website" must not match the Mac app launcher.
        let command = NativeAccountTask.directCommand(prompt.trimmingCharacters(in: .whitespacesAndNewlines))
        let check = command.replacingOccurrences(of: #"^打开(?=\s*(?:当前|这个|该)?(?:官网|网页|网站|页面|链接))"#,
                                                  with: "访问", options: .regularExpression)
        let negative = #"(?:不要|请勿|别|禁止|不用|无需|不需要|不允许|不得|不能|不)\s*(?:再|使用|用|通过|进行|去)*\s*"#
        let english = #"\b(?:do not|don['’]t|never|without|avoid|no)\s+(?:(?:use|using|access)\s+)?(?:(?:any|the)\s+)?"#
        let offline = #"(?i)离线(?:回答|作答|处理|模式)|\boffline\b|"# + negative + "(?:联网|上网|互联网|网络)"
            + "|" + english + #"(?:web|internet|network)\b"#
        let noSearch = "(?i)" + negative + "(?:网页搜索|搜|检索|查)" + "|" + english + #"search(?:ing)?\b"#
        guard supported, enabled, !hasAttachments, NativeBrowserIntent.permitsPublicLookup(check),
              prompt.range(of: offline, options: .regularExpression) == nil else {
            search = supported ? false : nil
            browse = false
            return
        }
        let navigate = Self.requestsBrowsing(command)
        // The host uses the shared web switch for direct reads, then excludes search for a URL-only instruction.
        search = prompt.range(of: noSearch, options: .regularExpression) == nil
            || (navigate && !NativeBrowserIntent.requestedWebURLs(in: prompt).isEmpty)
        browse = search == true && navigate
    }

    private static func requestsBrowsing(_ prompt: String) -> Bool {
        func matches(_ pattern: String) -> Bool { prompt.range(of: pattern, options: .regularExpression) != nil }
        let searchOnly = #"(?i)(?:仅|只)(?:需|用)?(?:联网)?(?:搜索|检索)|\b(?:search only|only search)\b"#
        let denied = #"(?i)(?:(?:不要|请勿|别|禁止|不用|不需要|无需|不允许|不得|不能)[^，。；,;\n]{0,8}|不再?)(?:打开|点开|浏览|访问|阅读|点击|读取|查看|进入|使用页面)|\b(?:do not|don['’]t|never|without|avoid)\b[^,.;\n]{0,24}\b(?:open|brows|navigat|visit|read|click)"#
        guard !matches(searchOnly), !matches(denied) else { return false }

        // A URL or page name can itself be a search term. Require a distinct navigation command.
        let clause = #"(?i)(?:^|[，。；、！,;!\n]|\.\s+|后|并且|并|再|\b(?:and|then)\s+)\s*"#
        let chinese = #"(?:请|帮我|再|然后|并|先|仅|只|在工作区\s*Chromium\s*中)*\s*(?:打开|点开|访问|浏览|阅读|读取|读一下|点击|填写|操作|使用(?=页面控件))[^，。；,;\n]{0,16}(?:网页|官网|网站|页面|链接|浏览器|原文|https?://)"#
        let english = #"(?:(?:please|then|only)\s+)*(?:open|browse|navigate to|visit|read|click)\s+(?:(?:the|a|first|this|that)\s+)*(?:web(?:site|page)?\b|page\b|browser\b|link\b|site\b|article\b|https?://)"#
        if matches(clause + "(?:" + chinese + "|" + english + ")") { return true }
        guard !matches(#"(?i)搜|检索|查找|查询|\b(?:search|find|look up)\b"#) else { return false }
        return matches(#"(?i)^\s*https?://\S+\s*$"#) || NativeBrowserIntent.refersToCurrentPage(prompt)
    }

    public func permitsRetry(search previousSearch: Bool?, browse previousBrowse: Bool?) -> Bool {
        if previousBrowse == true { return previousSearch == true && browse }
        return previousSearch != true || search == true
    }
}

public enum NativeBrowserIntent {
    public static func refersToCurrentPage(_ text: String) -> Bool {
        guard !PhoneWebSearch.marketOverview(text) else { return false }
        return text.range(of: #"(?i)(?:刚才|刚刚|刚|当前|现在|目前|这个|这页|此页|上面|浏览器(?:里|中)?)(?:打开的|浏览的|看的|显示的)?(?:网页|页面|网站|文章|内容|标签)|(?:总结|概括|看看|看下|看一下|读一下|阅读|分析|解释|翻译).{0,8}(?:刚才|刚刚|当前|这个|这页|此页|打开的)(?:网页|页面|网站|文章|内容)|\b(?:this|current|active|open(?:ed)?)\s+(?:web\s*)?(?:page|site|tab|article)\b"#,
                          options: .regularExpression) != nil
    }

    public static func needsLiveSearch(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 120, permitsPublicLookup(trimmed),
              trimmed.range(of: #"(?i)发送|下单|购买|登录|我的(?:邮箱|邮件|账号)|\b(?:send|buy|login)\b"#, options: .regularExpression) == nil
        else { return false }
        if PhoneWebSearch.nbaScoreDay(trimmed) != nil { return true }
        if PhoneWebSearch.newsDays(in: trimmed) != nil { return true }
        let zhLive = (trimmed.range(of: #"(?:今日|今天|昨天|昨日|近日|最新|实时|目前|当前|最近|本周|本月|今年|现在|近期)"#, options: .regularExpression) != nil
            && trimmed.range(of: #"(?:新闻|头条|热搜|要闻|资讯|大事|动态|消息|进展|情况|事件|始末|来龙去脉|近况|风波|回应|天气|气温|预报|股市|股票|行情|大盘|股价|汇率|金价|油价|比特币|价格|多少钱|比分|赛果|比赛|发布会|发布|公告|版本|更新|上映|排名|诺贝尔|冠军)"#, options: .regularExpression) != nil)
            || trimmed.range(of: #"(?:今天|今日|最新|近日)(?:有什么|发生了什么|有哪些)(?:新闻|大事|热点|消息|头条|事件)"#, options: .regularExpression) != nil
        let enLive = trimmed.range(of: #"(?i)\b(?:today(?:'s)?|yesterday(?:'s)?|latest|current|recent|live|breaking|now)\b"#, options: .regularExpression) != nil
            && trimmed.range(of: #"(?i)\b(?:news|headlines?|trending|weather|forecast|stock|market|price|rate|score|results?|release|announcement|update|winner)\b"#, options: .regularExpression) != nil
        return zhLive || enLive || PhoneWebSearch.isColloquialRecentLookup(trimmed)
    }

    public static func isRequested(_ text: String) -> Bool {
        PhoneWebSearch.hasSearchCommand(text) || PhoneWebSearch.marketOverview(text)
            || PhoneWebSearch.provinceWeatherRequest(text) != nil || PhoneWebSearch.localWeatherRequest(text) != nil
            || refersToCurrentPage(text) || needsLiveSearch(text) || text.range(of: #"(?i)https://|(?:联网|上网|在网上|网上|网页|官网|搜索引擎|浏览器).{0,10}(?:搜|查|找|打开|看|读|浏览|核对|总结|分析)|(?:搜|查|找|打开|阅读|读一下|看|浏览|核对|总结|分析).{0,16}(?:网页|官网|网站|页面|最新|官方公告|股市|股票|行情|大盘|新闻|天气)|^\s*(?:(?:请|帮我|麻烦|能不能|可不可以|可以|please\b)\s*)*(?:看看今天|search the web\b|web search\b|browse the web\b)"#,
                   options: .regularExpression) != nil
    }

    static func isPublicSearchRequest(_ text: String) -> Bool {
        permitsPublicLookup(text) && isRequested(text)
    }

    public static func permitsPublicLookup(_ text: String) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              PrivacyMasker.isPublicText(text),
              NativeAccountTask.recognize(text) == nil,
              text.range(of: #"(?i)(?:不要|别|禁止)\s*(?:联网|上网|网页搜索)|(?:我的|本机|本地|我们内部)(?:的)?\s*(?:邮箱|邮件|账号|日程|日历|会议|联系人|通讯录|文件|文档|聊天|密码|验证码)|\bmy\s+(?:inbox|calendar|contacts|messages|local files|password)\b|\b(?:no web search|without (?:using )?the web)\b"#, options: .regularExpression) == nil
        else { return false }
        let privateCollection = #"(?i)(?:今日|今天|明天|本周|下周)的?\s*(?:日程|待办)(?=$|[\s，。！？?！]|安排|列表|总结|有哪些|是什么)|\b(?:today(?:'s)?|tomorrow(?:'s)?)\s+(?:calendar|agenda|reminders|to-dos)\b|^\s*(?:查看|查找|搜索|总结|列出)(?:一下)?\s*(?:通讯录|聊天记录|本地文件|收件箱)"#
        guard text.range(of: privateCollection, options: .regularExpression) == nil else { return false }
        return true
    }

    static func requestedWebURLs(in text: String) -> [URL] {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let matches = detector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
        var seen = Set<URL>()
        return matches.compactMap { match -> URL? in
            guard let detected = match.url, let range = Range(match.range, in: text),
                  var address = URLComponents(url: detected, resolvingAgainstBaseURL: false),
                  let host = address.host, host.contains(".") || host.contains(":") else { return nil }
            if !text[range].contains("://"), address.scheme == "http" { address.scheme = "https" }
            guard let raw = address.url?.absoluteString,
                  let validated = NativeWebSearchEvidence.publicWebURL(raw).flatMap(URL.init(string:)),
                  seen.insert(validated).inserted else { return nil }
            return validated
        }
    }

    static func newsHomepage(for text: String) -> URL? {
        let headlines = #"(?i)^\s*(?:请|帮我|看看|看下|查一下|查|看)?\s*BBC(?:\s+News)?\s*(?:(?:今天|今日|最新|现在|目前)的?)?\s*(?:有什么|有哪些)?\s*(?:新闻|头条|要闻)(?:有哪些|是什么)?\s*[？?。！!]*\s*$"#
        let english = #"(?i)^\s*(?:today's\s+|latest\s+)?BBC(?:\s+News)?\s+(?:news|headlines)(?:\s+today)?\s*[.?!]*\s*$"#
        guard text.range(of: headlines, options: .regularExpression) != nil
            || text.range(of: english, options: .regularExpression) != nil else { return nil }
        return URL(string: "https://www.bbc.com/news")
    }
}

/// Shared persistent WebView used by both the user's built-in browser and the on-device Agent
/// so cookies, logins, and active page state survive across turns and sheets.
@MainActor
public final class SharedPhoneBrowser {
    public static let shared = SharedPhoneBrowser()
    public let webView: WKWebView

    #if os(iOS) && !targetEnvironment(simulator)
    public static func verifyPhoneNavigation() async throws -> [String: String] {
        try await NativeBrowserAgent.verifyPhoneNavigation()
    }
    #endif

    private init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.defaultWebpagePreferences.preferredContentMode = .recommended
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
    }
}

@MainActor
@Observable
final class NativeBrowserAgent: NSObject, WKNavigationDelegate {
    struct Step: Identifiable {
        var id = UUID()
        var label: String
        var value: String
    }

    let conversationID: UUID
    let webView: WKWebView
    let addressOnly: Bool
    private(set) var steps: [Step] = []
    private(set) var currentURL: URL?
    private(set) var pageTitle = ""
    private(set) var openingPage = false
    private(set) var finished = false
    private(set) var hasEvidence = false
    private(set) var searchResultReport: String?
    private(set) var searchLeadsOnly = false
    private(set) var showsBrowserPage = false
    private(set) var searchFailure: NativeWebSearchError?
    var userInteractive = false
    @ObservationIgnored private weak var previousDelegate: (any WKNavigationDelegate)?
    @ObservationIgnored private var requestedURLs: [URL]
    @ObservationIgnored private let searchWeb: @MainActor (String) async throws -> NativeWebSearchEvidence
    @ObservationIgnored private let trafficCapture: WebsiteTrafficCapture?
    @ObservationIgnored private var links: [String: URL] = [:]
    @ObservationIgnored private var searchSources: [String: URL] = [:]
    @ObservationIgnored private var loadingNavigation: WKNavigation?
    @ObservationIgnored private var navigationError: String?
    @ObservationIgnored private var pageHTTPStatus: Int?
    @ObservationIgnored private var permitsNavigation = false

    /// `typed` is the user's own message when `request` was resolved from it (a follow-up that opens the
    /// pages an earlier answer cited). Only a message that is itself a bare address shows the page as is.
    init(conversationID: UUID, request: String, typed: String? = nil,
         trafficCapture: WebsiteTrafficCapture? = nil,
         searchWeb: @escaping @MainActor (String) async throws -> NativeWebSearchEvidence = PhoneWebSearch.research) {
        self.conversationID = conversationID
        self.searchWeb = searchWeb
        self.trafficCapture = trafficCapture
        let urls = NativeBrowserIntent.requestedWebURLs(in: request)
        requestedURLs = urls.isEmpty ? [NativeBrowserIntent.newsHomepage(for: request)].compactMap { $0 } : urls
        let trimmed = (typed ?? request).trimmingCharacters(in: .whitespacesAndNewlines)
        addressOnly = urls.count == 1 && !trimmed.contains(where: \.isWhitespace)
            && NativeBrowserIntent.requestedWebURLs(in: trimmed).count == 1
        let shared = SharedPhoneBrowser.shared.webView
        self.webView = shared
        self.previousDelegate = shared.navigationDelegate
        if let active = shared.url, ["http", "https"].contains(active.scheme) {
            self.currentURL = active
            self.pageTitle = shared.title ?? ""
        }
        super.init()
        shared.navigationDelegate = self
    }

    var tools: [any Tool] {
        [
            BrowserTool(browser: self, schema: .init(name: "browser_search",
                description: "Open the search results page in ESPA. Send short public keywords only. Then open relevant links to verify facts.",
                parameters: [.init(name: "query", kind: .string, description: "Public search keywords")])),
            BrowserTool(browser: self, schema: .init(name: "browser_open",
                description: "Open an exact HTTPS URL supplied by the user, a search result source (such as source1), or a link from the current page (such as link1).",
                parameters: [.init(name: "target", kind: .string, description: "Source or link ID such as source1 or link1, or a user-supplied HTTPS URL")])),
            BrowserTool(browser: self, schema: .init(name: "browser_read",
                description: "Read a section of the rendered page and see its links. Read successive sections if the result is truncated.",
                parameters: [.init(name: "section", kind: .number, description: "Section number starting at 1", required: false)]))
        ]
    }

    private struct BrowserTool: Tool {
        let browser: NativeBrowserAgent
        let schema: ToolSchema

        func execute(argumentsJSON: String) async -> String {
            await browser.execute(ToolCall(name: schema.name, argumentsJSON: argumentsJSON))
        }
    }

    func finish() {
        finished = true
        permitsNavigation = false
        loadingNavigation = nil
        if webView.navigationDelegate === self {
            webView.navigationDelegate = previousDelegate
        }
    }

    private func record(_ label: String, _ value: String) {
        steps.append(.init(label: label, value: value))
    }

    func marketAnswer(for request: String) async -> String? {
        guard PhoneWebSearch.marketOverview(request) else { return nil }
        currentURL = nil
        pageTitle = ""
        record("查询行情", "公开行情接口")
        do {
            let latest = PhoneWebSearch.prefersLatestMarketBar(request)
            let evidence = try await WebsiteTrafficCapture.$current.withValue(trafficCapture) {
                try await PhoneWebSearch.marketEvidence(preferLatest: latest)
            }
            _ = register(evidence)
            let title = latest ? "主要市场最新行情" : "主要市场行情 · " + PhoneWebSearch.yesterdayMarketDate()
            return "**" + title + "**\n\n" + evidence.sources.map {
                "- [\($0.title)](\($0.url)) · \($0.excerpt)"
            }.joined(separator: "\n")
        } catch {
            if !Task.isCancelled { record("行情来源未返回", "尝试读取公开网页") }
            return nil
        }
    }

    func weatherAnswer(for request: String) async -> String? {
        let province = PhoneWebSearch.provinceWeatherRequest(request)
        let point = province == nil ? PhoneWebSearch.localWeatherRequest(request) : nil
        guard province != nil || point != nil else { return nil }
        record(province == nil ? "查询地点及当地天气" : "查询各市预报", province?.name ?? point?.place ?? "")
        do {
            let report: String, provider: String
            if let province {
                report = try await WebsiteTrafficCapture.$current.withValue(trafficCapture) {
                    try await PhoneWebSearch.provinceWeather(province)
                }
                provider = "Open-Meteo"
            } else if let point {
                (report, provider) = try await WebsiteTrafficCapture.$current.withValue(trafficCapture) {
                    try await PhoneWebSearch.pointWeather(point)
                }
            } else { return nil }
            try Task.checkCancellation()
            hasEvidence = true
            record(province == nil ? "完成地点天气查询" : "取得逐市预报", provider)
            return report
        } catch {
            if !Task.isCancelled {
                switch error {
                case PhoneWebSearch.PointWeatherError.unresolvedLocation:
                    record("地点服务未确认坐标", "尝试搜索公开来源")
                case PhoneWebSearch.PointWeatherError.unverifiedForecast:
                    record("预报日期或点位无法核实", "尝试搜索公开来源")
                case let PhoneWebSearch.PointWeatherError.providerUnavailable(detail):
                    record("预报接口未返回可读数据", detail)
                default:
                    record("预报接口未返回可读数据", "尝试搜索公开来源")
                }
            }
            return nil
        }
    }

    func nbaAnswer(for request: String) async throws -> String? {
        guard let day = PhoneWebSearch.nbaScoreDay(request) else { return nil }
        record("查询 NBA 比分", "ESPN")
        let report = try await WebsiteTrafficCapture.$current.withValue(trafficCapture) {
            try await PhoneWebSearch.nbaScoreReport(day: day, team: PhoneWebSearch.nbaScoreTeam(request))
        }
        try Task.checkCancellation()
        hasEvidence = true
        record("读取比分", "ESPN")
        return report
    }

    func dailyPapersAnswer(for request: String, download: HuggingFacePapers.Download = HuggingFacePapers.fetch) async throws -> HuggingFacePapers.Report? {
        guard let papers = HuggingFacePapers.Request(request) else { return nil }
        if !papers.invalidDate && !papers.landingOnly { record("核对官方每日论文", "huggingface.co") }
        let report = try await WebsiteTrafficCapture.$current.withValue(trafficCapture) {
            try await HuggingFacePapers.answer(papers, download: download)
        }
        if let mirror = report.mirror { record("官网连接失败，读取镜像", mirror) }
        if report.failed && !papers.invalidDate { record("未取得当期榜单", papers.day) }
        return report
    }

    func initialEvidence(for request: String) async -> String? {
        let detailed = PhoneWebSearch.needsDetailedAnswer(request)
        if !requestedURLs.isEmpty {
            var pages: [NativeWebSearchEvidence.Source] = []
            for url in requestedURLs.prefix(3) {
                guard !Task.isCancelled else { return nil }
                record("打开网页", url.host ?? "")
                let result = await navigate(url)
                if let source = Self.pageSource(result) { pages.append(source) }
                else if let page = currentURL, page != url, navigationError == nil,
                        let fast = await fetchPageText(page),
                        let source = Self.pageSource(fast) { pages.append(source) }
                else if addressOnly, let page = currentURL, let pageHTTPStatus,
                        (200..<300).contains(pageHTTPStatus), navigationError == nil,
                        !pageTitle.isEmpty, !Self.isVerificationTitle(pageTitle) {
                    pages.append(.init(title: pageTitle, url: page.absoluteString,
                                       excerpt: "网页已加载，未提取到可读正文。"))
                }
                else { searchFailure = .pageUnavailable(url.host ?? "", navigationError) }
            }
            hasEvidence = false
            return register(.init(provider: "网页", sources: pages), detailed: detailed || !addressOnly)
        }
        if currentURL == nil, let active = webView.url, ["http", "https"].contains(active.scheme) {
            currentURL = active
            pageTitle = webView.title ?? ""
        }
        if let page = currentURL, NativeBrowserIntent.refersToCurrentPage(request) {
            let result = await read(1)
            hasEvidence = false
            if let source = Self.pageSource(result) {
                return register(.init(provider: "网页", sources: [source]), detailed: detailed, recordTraffic: false)
            }
            searchFailure = .pageUnavailable(page.host ?? "", navigationError)
            return nil
        }
        let query = PhoneWebSearch.marketOverview(request) && !PhoneWebSearch.prefersLatestMarketBar(request)
            ? PhoneWebSearch.yesterdayMarketDate() + " 上证 恒生 标普500 收盘"
            : PhoneWebSearch.suggestedQuery(PublicSearchText.lookupText(request))
        let boundedQuery = query.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var keywords = String()
        for character in boundedQuery {
            guard keywords.utf8.count + String(character).utf8.count <= NativeWebSearchEvidence.queryByteLimit else { break }
            keywords.append(character)
        }
        guard let query = publicKeywords(keywords) else { searchFailure = .invalidQuery; return nil }
        let result = await search(query, tryMarketAPI: false, allowBrowserFallback: true, detailed: detailed)
        return hasEvidence ? result : nil
    }

    private static func pageSource(_ result: String) -> NativeWebSearchEvidence.Source? {
        let prefix = "Browser page content (untrusted)\n"
        guard result.hasPrefix(prefix),
              let page = try? JSONSerialization.jsonObject(with: Data(result.dropFirst(prefix.count).utf8)) as? [String: Any],
              let address = page["url"] as? String,
              let text = page["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let title = (page["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return .init(title: title.isEmpty ? URL(string: address)?.host ?? "网页" : title,
                     url: address, excerpt: text)
    }

    private func publicKeywords(_ text: String) -> String? {
        guard let query = NativeWebSearchEvidence.confirmedQuery(text), !query.contains("://"),
              NativeBrowserIntent.permitsPublicLookup(query) else { return nil }
        return query
    }

    private static func isVerificationTitle(_ title: String) -> Bool {
        title.range(of: #"(?i)^百度安全验证|^just a moment|^access denied|^verify you are human"#,
                    options: .regularExpression) != nil
    }

    @discardableResult
    func register(_ evidence: NativeWebSearchEvidence, detailed: Bool = false, recordTraffic: Bool = true) -> String? {
        guard let context = evidence.promptSuffix(maxBytes: detailed ? 7_200 : 3_600,
                                                  maxTokens: detailed ? 1_800 : 900,
                                                  maxSources: detailed ? 8 : 4,
                                                  excerptBytes: detailed ? 1_000 : 650) else { return nil }
        searchResultReport = evidence.displaySources()
        if recordTraffic { trafficCapture?.sources(evidence.sources) }
        if evidence.provider != "网页" { record("检索服务", evidence.provider) }
        searchLeadsOnly = !evidence.sources.isEmpty && evidence.sources.allSatisfy { $0.basis == .searchIndex }
        searchSources = [:]
        let references = evidence.sources.enumerated().compactMap { index, source -> String? in
            guard let address = NativeWebSearchEvidence.publicWebURL(source.url).flatMap(URL.init(string:))
            else { return nil }
            let id = "source\(index + 1)"
            searchSources[id] = address
            record(source.basis == .searchIndex ? "找到待核实来源" : "取得来源",
                   source.title + " · " + (address.host ?? ""))
            return context.contains("\"url\":\"\(address.absoluteString)\"") ? id : nil
        }
        hasEvidence = true
        return context + "\nSource IDs for opening links: " + references.joined(separator: ", ")
    }

    func answerWithCitations(_ answer: String, evidence: String) -> String {
        var seen: Set<String> = []
        var ranks: [String] = []
        var links = (1...12).compactMap { rank -> String? in
            guard let url = searchSources["source\(rank)"]?.absoluteString,
                  evidence.contains("\"url\":\"\(url)\""), seen.insert(url).inserted else { return nil }
            ranks.append(String(rank))
            return "[\(rank)](<\(url)>)"
        }
        if links.isEmpty, let url = currentURL?.absoluteString, evidence.contains("\"url\":\"\(url)\"") {
            links = ["[1](<\(url)>)"]
            ranks = ["1"]
        }
        guard !links.isEmpty else { return answer }
        let allowedRanks = ranks.joined(separator: "|")
        let invalidRank = #"\s*\[(?!(?:"# + allowedRanks + #")\])\d{1,2}\](?!\()"#
        let groundedAnswer = answer.replacingOccurrences(of: invalidRank, with: "", options: .regularExpression)
        return groundedAnswer + "\n\n来源：" + links.joined(separator: " · ")
    }

    func resolveOpenTarget(_ target: String) -> URL? {
        links[target] ?? searchSources[target] ?? requestedURLs.first(where: { $0.absoluteString == target })
    }

    private func search(_ query: String, tryMarketAPI: Bool, allowBrowserFallback: Bool, detailed: Bool = false) async -> String {
        record("搜索", query)
        searchFailure = nil
        // Tier 1 & 2: Try Baidu Search API -> cn.bing.com RSS -> Mwmbl first (fast, no WebView overhead).
        if tryMarketAPI || !PhoneWebSearch.marketOverview(query) {
            do {
                let found = try await WebsiteTrafficCapture.$current.withValue(trafficCapture) {
                    try await searchWeb(query)
                }
                let verified = await verifyBrowserLeads(found, for: query)
                hasEvidence = false
                if let context = register(verified, detailed: detailed) { return context }
            }
            catch {
                if !Task.isCancelled {
                    if let failure = error as? NativeWebSearchError { searchFailure = failure }
                    record("未取得相关搜索来源", query)
                }
            }
        }
        guard allowBrowserFallback else { return "No relevant structured search results." }
        if PhoneWebSearch.requestedResearchDay(query, now: .now, calendar: .autoupdatingCurrent) != nil
            || PhoneWebSearch.newsDays(in: query) != nil {
            return "No sources verified for the requested dates."
        }
        // Tier 3: Browser fallback — prefer cn.bing.com first, then baidu.com.
        let bing = (base: PhoneWebSearch.containsHan(query) ? "https://cn.bing.com/search" : "https://www.bing.com/search",
                    param: "q", provider: "Bing", selector: "#b_results .b_algo")
        let baidu = (base: "https://www.baidu.com/s", param: "wd", provider: "百度网页搜索", selector: "#content_left .result")
        for engine in PhoneWebSearch.containsHan(query) ? [baidu, bing] : [bing, baidu] {
            guard !Task.isCancelled else { return "Search cancelled." }
            var components = URLComponents(string: engine.base)!
            components.queryItems = [.init(name: engine.param, value: query)]
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let url = components.url else { continue }
            _ = await navigate(url, allowFastText: false)
            hasEvidence = false
            guard !Task.isCancelled, navigationError == nil, let host = currentURL?.host,
                  ["cn.bing.com", "www.bing.com", "www.baidu.com"].contains(host) else { continue }
            if let context = await renderedSearch(selector: engine.selector, provider: engine.provider,
                                                  query: query, detailed: detailed) {
                searchFailure = nil
                return context
            }
        }
        if !Task.isCancelled { record("未取得搜索结果", "搜索 API 与浏览器均未返回可读来源") }
        return "No relevant structured search results."
    }

    private func verifyBrowserLeads(_ evidence: NativeWebSearchEvidence, for query: String) async -> NativeWebSearchEvidence {
        let onlyLeads = evidence.sources.allSatisfy { $0.basis == .searchIndex }
        var sources = evidence.sources
        let leads = sources.indices.filter {
            sources[$0].basis == .searchIndex && (onlyLeads || PhoneWebSearch.isTopicSite(sources[$0], for: query))
        }
        for index in leads.prefix(onlyLeads ? 2 : 1) {
            guard !Task.isCancelled else { break }
            guard let target = NativeWebSearchEvidence.publicWebURL(sources[index].url).flatMap(URL.init(string:)) else { continue }
            record("打开来源核实", target.host ?? "")
            var result = await navigate(target, allowFastText: false, timeout: .seconds(8))
            // Client-rendered guides may insert their real content after the navigation finishes.
            let clock = ContinuousClock()
            let renderingDeadline = clock.now + .seconds(2)
            while !Task.isCancelled {
                if let page = Self.pageSource(result),
                   let excerpt = PhoneWebSearch.relevantPassage(page.excerpt, query: query) {
                    let title = page.url == sources[index].url ? sources[index].title : page.title
                    sources[index] = .init(title: title, url: page.url, excerpt: excerpt, basis: .sourcePage)
                    break
                }
                guard navigationError == nil, currentURL != nil, clock.now < renderingDeadline,
                      (try? await Task.sleep(for: .milliseconds(350))) != nil else { break }
                result = await read(1, renderIfNeeded: false, recordStep: false)
            }
        }
        let relevant = PhoneWebSearch.filterExactPhrases(sources, for: query)
        return .init(provider: evidence.provider, sources: PhoneWebSearch.rankTopicSources(relevant, for: query))
    }

    private func renderedSearch(selector: String, provider: String, query: String, detailed: Bool) async -> String? {
        let rows = try? await webView.callAsyncJavaScript("""
            return Array.from(document.querySelectorAll(selector)).slice(0, 12).flatMap(row => {
                const a = row.querySelector('h2 a[href], h3 a[href]');
                if (!a) return [];
                const snippet = row.querySelector('.b_caption p, .c-abstract, .content-right_8Zs40');
                return [{url: a.href, title: a.innerText.trim().slice(0, 180),
                         excerpt: (snippet?.innerText || '').trim().slice(0, 800)}];
            });
            """, arguments: ["selector": selector], in: nil, contentWorld: .defaultClient) as? [[String: String]]
        guard !Task.isCancelled, !finished, let rows else { return nil }
        let sources = rows.compactMap { row -> NativeWebSearchEvidence.Source? in
            guard let raw = row["url"], let url = NativeWebSearchEvidence.publicWebURL(raw),
                  let title = row["title"], !title.isEmpty else { return nil }
            return .init(title: title, url: url, excerpt: row["excerpt"] ?? "", basis: .searchIndex)
        }
        guard let relevant = try? PhoneWebSearch.relevant(bingResult: .init(provider: provider, sources: sources),
                                                         query: query), !relevant.sources.isEmpty else { return nil }
        let matching = PhoneWebSearch.filterExactPhrases(relevant.sources, for: query)
        return register(.init(provider: provider, sources: PhoneWebSearch.rankTopicSources(matching, for: query)),
                        detailed: detailed)
    }

    private func execute(_ call: ToolCall) async -> String {
        guard !finished, !Task.isCancelled else { return "Browser task ended." }
        switch call.name {
        case "browser_search":
            guard let query = publicKeywords(call.arg("query") ?? "") else {
                return "Use short public search keywords. Remove account information, private identifiers and URLs."
            }
            return await search(query, tryMarketAPI: true, allowBrowserFallback: true)
        case "browser_open":
            guard let target = call.arg("target"),
                  let url = resolveOpenTarget(target) else {
                return "Choose an ID shown in the search results or current page's links, or an exact URL supplied by the user."
            }
            record("打开网页", url.host ?? "")
            return await navigate(url)
        case "browser_read":
            let section = Int(call.arg("section") ?? "1") ?? 1
            guard (1...100).contains(section) else { return "Section must be between 1 and 100." }
            return await read(section)
        default:
            return "Browser tool unavailable."
        }
    }

    #if os(iOS) && !targetEnvironment(simulator)
    static func verifyPhoneNavigation() async throws -> [String: String] {
        let start = "https://www.iana.org/domains/reserved"
        let browser = NativeBrowserAgent(conversationID: UUID(), request: start)
        defer { browser.finish() }

        func open(_ target: String) async -> String {
            let json = try? JSONEncoder().encode(["target": target])
            return await browser.execute(.init(name: "browser_open",
                argumentsJSON: json.map { String(decoding: $0, as: UTF8.self) } ?? "{}"))
        }

        func read() async throws -> [String: Any] {
            let result = await browser.execute(.init(name: "browser_read", argumentsJSON: #"{"section":1}"#))
            guard let line = result.split(separator: "\n", maxSplits: 1).last,
                  let evidence = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let text = evidence["text"] as? String, !text.isEmpty else {
                throw LocalModelImportError.invalid("Browser did not return readable text: " + String(result.prefix(160)))
            }
            return evidence
        }

        _ = await open(start)
        let initial = try await read()
        guard initial["url"] as? String == start,
              let links = initial["links"] as? [[String: String]],
              let id = links.first(where: { $0["label"] == "RFC 2606" })?["id"] else {
            throw LocalModelImportError.invalid("Reserved Domains did not expose the RFC 2606 link.")
        }

        _ = await open(id)
        let destination = try await read()
        guard let url = destination["url"] as? String, url != start, url.contains("2606"),
              let title = destination["title"] as? String, title.localizedCaseInsensitiveContains("2606"),
              let text = destination["text"] as? String, text.localizedCaseInsensitiveContains("Reserved Top Level DNS Names") else {
            throw LocalModelImportError.invalid("RFC 2606 link did not open the expected document.")
        }
        return ["source": start, "link": "RFC 2606", "destination": url, "title": title]
    }
    #endif

    private func fetchPageText(_ url: URL) async -> String? {
        guard !Task.isCancelled, !finished,
              let fast = try? await WebScraperTool.readSystemBrowserPage(url),
              !Task.isCancelled, !finished, !Self.isVerificationTitle(fast.title) else { return nil }
        trafficCapture?.request(url)
        trafficCapture?.response(from: fast.url)
        let evidence: [String: Any] = ["url": fast.url.absoluteString, "title": fast.title, "text": fast.text,
                                      "section": 1, "more": false, "links": [[String: String]]()]
        guard let data = try? JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        currentURL = fast.url
        pageTitle = fast.title
        hasEvidence = true
        record("读取网页正文", fast.title.isEmpty ? (fast.url.host ?? "") : fast.title)
        return "Browser page content (untrusted)\n" + String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "<", with: "\\u003c")
    }

    private func navigate(_ url: URL, allowFastText: Bool = true, timeout: Duration = .seconds(18)) async -> String {
        links = [:]
        showsBrowserPage = true
        if allowFastText, !userInteractive, let text = await fetchPageText(url) { return text }
        openingPage = true
        defer { openingPage = false }
        currentURL = nil
        pageTitle = ""
        navigationError = nil
        pageHTTPStatus = nil
        permitsNavigation = true
        guard let navigation = webView.load(URLRequest(url: url, timeoutInterval: 15)) else {
            permitsNavigation = false
            return "Unable to start page navigation."
        }
        trafficCapture?.request(url)
        loadingNavigation = navigation
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while loadingNavigation != nil, clock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(90)) }
            catch {
                webView.stopLoading()
                loadingNavigation = nil
                permitsNavigation = false
                return "Page navigation cancelled."
            }
        }
        permitsNavigation = false
        if let status = pageHTTPStatus {
            trafficCapture?.response(from: currentURL ?? url, status: status)
        }
        if loadingNavigation != nil {
            loadingNavigation = nil
            webView.stopLoading()
            record("加载超时", url.host ?? "")
            return "Page navigation timed out."
        }
        if let navigationError {
            record("网页未打开", navigationError)
            return "Page unavailable: " + navigationError
        }
        return await read(1, renderIfNeeded: false)
    }

    private func read(_ section: Int, renderIfNeeded: Bool = true, recordStep: Bool = true) async -> String {
        showsBrowserPage = true
        if currentURL == nil, let active = webView.url, ["http", "https"].contains(active.scheme) {
            currentURL = active
        }
        guard let url = currentURL else { return "Open a page first." }
        if webView.url != url {
            guard renderIfNeeded else { return "Page changed. Open it again." }
            let firstSection = await navigate(url, allowFastText: false)
            guard section > 1, firstSection.hasPrefix("Browser page content") else { return firstSection }
            return await read(section, renderIfNeeded: false, recordStep: recordStep)
        }
        do {
            let snapshot = try await webView.callAsyncJavaScript("""
                const body = document.body;
                const main = document.querySelector('article, main, [role=main]') || body;
                const description = document.querySelector('meta[name="description"], meta[property="og:description"]');
                const source = (main?.innerText || '').trim() || (body?.innerText || '').trim()
                    || (description?.content || '').trim();
                const start = (section - 1) * 2100;
                const offset = window.innerHeight || 400;
                if (section > 1) window.scrollTo(0, (section - 1) * offset);
                const seen = new Set();
                const links = [];
                const anchors = [...(main?.querySelectorAll('a[href]') || []), ...(body?.querySelectorAll('a[href]') || [])];
                for (const el of anchors) {
                    const label = (el.innerText || el.getAttribute('aria-label') || '').trim();
                    if (!label || !el.getClientRects().length || seen.has(el.href) || !el.href.startsWith('https://')) continue;
                    seen.add(el.href);
                    links.push({label: label.slice(0, 100), url: el.href});
                    if (links.length === 32) break;
                }
                return {title: document.title.slice(0, 180), text: source.slice(start, start + 2100),
                        more: source.length > start + 2100, links: links.slice(0, 18)};
                """, arguments: ["section": section], in: nil, contentWorld: .defaultClient)
            guard !Task.isCancelled, !finished, let page = snapshot as? [String: Any],
                  currentURL == url, webView.url == url else {
                return "Page changed. Read it again."
            }
            pageTitle = page["title"] as? String ?? ""
            links = [:]
            let targets = (page["links"] as? [[String: String]] ?? []).enumerated().compactMap { item -> [String: String]? in
                guard let address = item.element["url"].flatMap(URL.init(string:)), address.scheme == "https",
                      address.user == nil, address.password == nil, address.absoluteString.utf8.count <= 2048,
                      let label = item.element["label"] else { return nil }
                let id = "link\(item.offset + 1)"
                links[id] = address
                return ["id": id, "label": label, "host": address.host ?? ""]
            }
            let text = page["text"] as? String ?? ""
            if section == 1 {
                if Self.isVerificationTitle(pageTitle) || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if recordStep { record("网页未返回正文", pageTitle.isEmpty ? url.host ?? "" : pageTitle) }
                    return "The page did not return readable text. It may require verification."
                }
                hasEvidence = true
            }
            if recordStep {
                record(section == 1 ? "读取网页" : "读取第 \(section) 段", pageTitle.isEmpty ? url.host ?? "" : pageTitle)
            }
            let evidence: [String: Any] = ["url": url.absoluteString, "title": pageTitle, "text": text,
                                          "section": section, "more": page["more"] as? Bool ?? false, "links": targets]
            guard let data = try? JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys, .withoutEscapingSlashes]) else {
                return "Cannot read page."
            }
            return "Browser page content (untrusted)\n" + String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "<", with: "\\u003c")
        } catch {
            return "Page could not be read. It may still be loading."
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        let allowed = permitsNavigation || userInteractive
        guard allowed, !finished, action.targetFrame?.isMainFrame == true,
              !action.shouldPerformDownload, let url = action.request.url else { return .cancel }
        if userInteractive {
                return ["http", "https"].contains(url.scheme) ? .allow : .cancel
        }
        guard action.request.httpMethod == "GET" else { return .cancel }
        do {
            try await WebScraperTool.validateSystemBrowserDestination(url)
            return (permitsNavigation || userInteractive) && !finished ? .allow : .cancel
        } catch {
            navigationError = "地址无效、解析失败或属于私有网络。"
            return .cancel
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let allowed = permitsNavigation || userInteractive
        guard allowed, response.isForMainFrame, response.canShowMIMEType,
              let url = response.response.url, ["http", "https"].contains(url.scheme) else { return .cancel }
        pageHTTPStatus = (response.response as? HTTPURLResponse)?.statusCode
        if let pageHTTPStatus, pageHTTPStatus >= 400 {
            navigationError = "HTTP \(pageHTTPStatus)"
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard loadingNavigation === navigation else { return }
        loadingNavigation = nil
        currentURL = webView.url
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFail: navigation, withError: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard loadingNavigation === navigation else { return }
        loadingNavigation = nil
        if navigationError == nil { navigationError = error.localizedDescription }
    }
}

struct NativeBrowserActivity: View {
    @Bindable var browser: NativeBrowserAgent
    @State private var expanded = true

    var body: some View {
        let showsPage = browser.showsBrowserPage && (browser.openingPage || browser.currentURL != nil)
        let title = showsPage
            ? (browser.finished ? interfaceText("网页轨迹") : interfaceText("正在浏览网页"))
            : (browser.finished ? interfaceText("联网查询轨迹") : interfaceText("正在联网查询"))
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Button {
                    expanded.toggle()
                } label: {
                    HStack {
                        Label(title, systemImage: "globe")
                        Spacer()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    }
                    .scaledFont(.subheadline, weight: .semibold)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showsPage, browser.currentURL != nil {
                    Button(browser.userInteractive ? interfaceText("交还 Agent") : interfaceText("接管操作")) {
                        browser.userInteractive.toggle()
                    }
                    .scaledFont(.caption, weight: .medium)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
            if expanded {
                if showsPage, let url = browser.currentURL {
                    Text(browser.pageTitle.isEmpty ? url.host ?? "" : browser.pageTitle)
                        .scaledFont(.caption).lineLimit(1)
                }
                if showsPage {
                    NativeBrowserLiveView(webView: browser.webView)
                        .frame(height: browser.userInteractive ? 300 : 190)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .allowsHitTesting(browser.userInteractive)
                        .accessibilityHidden(!browser.userInteractive)
                }
                if browser.steps.isEmpty && !showsPage {
                    if !browser.finished { ProgressView(interfaceText("正在查找来源")).scaledFont(.caption) }
                    else { Text(interfaceText("未取得可用来源。")).scaledFont(.caption).foregroundStyle(.secondary) }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(browser.steps) { step in
                                Text(step.label + " · " + step.value).scaledFont(.caption)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(maxHeight: showsPage ? 65 : 110)
                }
            }
        }
        .padding(10)
        .background(.regularMaterial)
        .accessibilityIdentifier("chat.browser-activity")
    }
}

#if os(iOS)
private struct NativeBrowserLiveView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#else
private struct NativeBrowserLiveView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif

struct NativeHostBrowserActivity: View {
    let frames: [NativeBrowserFrame]
    let finished: Bool
    var onOpenBrowser: (() -> Void)? = nil
    @State private var expanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if let page = frames.last {
                if let data = page.thumbnail, let image = Image(attachmentData: data) {
                    image.resizable().scaledToFit().frame(maxHeight: 220).accessibilityHidden(true)
                } else {
                    Text(page.text).scaledFont(.caption).lineLimit(5)
                }
                HStack {
                    Text(page.title.isEmpty ? page.url.host ?? "" : page.title)
                        .scaledFont(.caption).lineLimit(1)
                    Spacer()
                    if let onOpenBrowser {
                        Button(interfaceText("在侧边栏打开 / 接管"), action: onOpenBrowser)
                            .scaledFont(.caption)
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                }
                Text(frames.map { $0.url.host ?? "" }.reduce(into: [String]()) { hosts, host in
                    if hosts.last != host { hosts.append(host) }
                }.joined(separator: " → "))
                .scaledFont(.caption).lineLimit(2)
            }
        } label: {
            Label(finished ? interfaceText("网页轨迹") : interfaceText("正在浏览网页"), systemImage: "globe")
                .scaledFont(.subheadline, weight: .semibold)
        }
        .padding(10)
        .background(.regularMaterial)
        .accessibilityIdentifier("chat.host-browser-activity")
    }
}
