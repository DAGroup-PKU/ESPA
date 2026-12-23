// SPDX-License-Identifier: MIT
import Foundation
import LLMCore

/// Fetches public evidence for a user-initiated web task.
public enum PhoneWebSearch {
    public static let defaultBaiduEndpoint = "https://qianfan.baidubce.com/v2/ai_search/web_search"
    public static let defaultBaiduAPIKey = "bce-v3/ALTAK-sHvAYjw8saZl9QFahRj1h/49c59006b7db32fb4f72d69e059761845b885bb1"
    private static let baiduKeyDefaultsKey = "dapa.baiduSearchAPIKey"
    private static let baiduEndpointDefaultsKey = "dapa.baiduSearchEndpoint"

    public static var baiduAPIKey: String {
        get {
            guard let saved = UserDefaults.standard.string(forKey: baiduKeyDefaultsKey) else {
                return defaultBaiduAPIKey
            }
            return saved.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(trimmed, forKey: baiduKeyDefaultsKey)
            syncMacBaiduSearchConfig()
        }
    }

    public static var baiduEndpoint: String {
        get {
            let saved = (UserDefaults.standard.string(forKey: baiduEndpointDefaultsKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return saved.isEmpty ? defaultBaiduEndpoint : saved
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == defaultBaiduEndpoint {
                UserDefaults.standard.removeObject(forKey: baiduEndpointDefaultsKey)
            } else {
                UserDefaults.standard.set(trimmed, forKey: baiduEndpointDefaultsKey)
            }
            syncMacBaiduSearchConfig()
        }
    }

    private static func syncMacBaiduSearchConfig() {
        #if os(macOS)
        let dir = URL.applicationSupportDirectory.appending(path: "ESPA2-Dev/NativeHost")
        let file = dir.appending(path: "baidu-search.json")
        let key = baiduAPIKey
        if key.isEmpty {
            try? FileManager.default.removeItem(at: file)
            return
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload: [String: String] = ["apiKey": key, "endpoint": baiduEndpoint]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
            try? data.write(to: file, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        #endif
    }

    static func marketOverview(_ query: String) -> Bool {
        query.range(of: #"^\s*(?:(?:请问|请|帮我|麻烦|能否|能不能|可以|在网上|网上|联网|上网)\s*)*(?:(?:搜索|查询|查|搜|找|看|查看|了解)(?:一?下|一搜|一看)?\s*)?[:：]?\s*(?:今天|今日|昨天|昨日|最新|目前|当前|实时)?(?:的)?(?:全球|整体|主要市场|中国)?(?:股票|股市|大盘|A股|沪深(?:股市|两市)?|上证(?:指数)?)(?:的)?(?:收盘情况|收盘行情|信息|情况|行情|表现|走势|收盘)?(?:如何|怎么样|怎样)?[？?。！!]?\s*$"#, options: .regularExpression) != nil
            && query.range(of: #"(?:今天|今日|昨天|昨日|最新|目前|当前|实时|搜索|搜|找|查询|查|看|行情|走势|表现|情况|信息|收盘)"#, options: .regularExpression) != nil
    }

    static func prefersLatestMarketBar(_ query: String) -> Bool {
        !query.contains("昨天") && !query.contains("昨日")
    }

    static func nbaScoreDay(_ query: String) -> Int? {
        let chinese = #"(?i)^\s*(?:(?:请|请问|告诉我|帮我|查一下|查询|搜索|看一下|今天|今日|昨天|昨日|的)\s*)*nba\s*(?:(?:今天|今日|昨天|昨日|的)\s*)*(?:湖人队?\s*)?(?:比赛\s*)?(?:结果|赛果|比分|赛况|情况|赛程)[？?。！!]?\s*$"#
        let english = #"(?i)^\s*(?:show me\s+|tell me\s+)?(?:(?:today|yesterday)(?:'s)?\s+)?(?:lakers\s+)?nba\s+(?:lakers\s+)?(?:scores|results)(?:\s+(?:today|yesterday))?[?!.]?\s*$"#
        guard query.range(of: chinese, options: .regularExpression) != nil ||
              query.range(of: english, options: .regularExpression) != nil else { return nil }
        return query.range(of: #"(?i)昨天|昨日|\byesterday\b"#, options: .regularExpression) == nil ? 0 : -1
    }

    static func nbaScoreTeam(_ query: String) -> String? {
        query.range(of: #"(?i)湖人|\blakers\b"#, options: .regularExpression) != nil ? "LAL" : nil
    }

    private struct NBAScoreboard: Decodable {
        struct Event: Decodable {
            struct Competition: Decodable {
                struct Competitor: Decodable {
                    struct Team: Decodable {
                        let shortDisplayName: String
                        let abbreviation: String
                    }
                    let homeAway: String
                    let score: String?
                    let team: Team
                }
                let competitors: [Competitor]
            }
            struct Status: Decodable {
                struct StatusType: Decodable {
                    let state: String
                    let shortDetail: String
                }
                let type: StatusType
            }
            let id: String
            let date: Date
            let competitions: [Competition]
            let status: Status
        }
        let events: [Event]
    }

    static func nbaScoreReport(day: Int, team: String? = nil, now: Date = .now, calendar: Calendar = .current) async throws -> String {
        guard let date = calendar.date(byAdding: .day, value: day, to: now),
              let window = calendar.dateInterval(of: .day, for: date) else {
            throw NativeWebSearchError.invalidQuery
        }
        let eastern = TimeZone(identifier: "America/New_York") ?? .gmt
        let firstDay = tradeDate(window.start, in: eastern).replacingOccurrences(of: "-", with: "")
        let lastDay = tradeDate(window.end.addingTimeInterval(-1), in: eastern).replacingOccurrences(of: "-", with: "")
        async let first = nbaEvents(on: firstDay)
        async let last = firstDay == lastDay ? [] : nbaEvents(on: lastDay)
        let (firstEvents, lastEvents) = try await (first, last)
        var seen = Set<String>()
        var rows: [String] = []
        for event in (firstEvents + lastEvents).sorted(by: { $0.date < $1.date }) {
            guard event.date >= window.start, event.date < window.end, seen.insert(event.id).inserted,
                  let teams = event.competitions.first?.competitors,
                  let away = teams.first(where: { $0.homeAway == "away" }),
                  let home = teams.first(where: { $0.homeAway == "home" }) else { continue }
            if let team, away.team.abbreviation != team, home.team.abbreviation != team { continue }
            let matchup = away.team.shortDisplayName + " @ " + home.team.shortDisplayName
            let state = event.status.type
            if state.state == "pre" {
                let time = event.date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: calendar.timeZone))
                rows.append("| \(matchup) | \(time) | \(state.shortDetail) |")
            } else if let awayScore = away.score, let homeScore = home.score {
                rows.append("| \(matchup) | \(awayScore)–\(homeScore) | \(state.shortDetail) |")
            } else {
                rows.append("| \(matchup) | — | \(state.shortDetail) |")
            }
        }
        let localDate = tradeDate(date, in: calendar.timeZone)
        let sourceDays = firstDay == lastDay ? [firstDay] : [firstDay, lastDay]
        let sources = sourceDays.map { "[ESPN \($0)](https://www.espn.com/nba/scoreboard/_/date/\($0))" }
        let league = team == "LAL" ? "NBA 湖人队" : "NBA"
        let results = rows.isEmpty ? "比分服务未列出这一天的比赛。" :
            (["| 对阵（客队 @ 主队） | 比分 / 时间 | 状态 |", "| --- | --- | --- |"] + rows).joined(separator: "\n")
        return "**\(league) · \(localDate)**（\(calendar.timeZone.identifier)）\n\n" +
            results + "\n\n来源：" + sources.joined(separator: " · ")
    }

    private static func nbaEvents(on day: String) async throws -> [NBAScoreboard.Event] {
        var url = URLComponents(string: "https://site.api.espn.com/apis/site/v2/sports/basketball/nba/scoreboard")!
        url.queryItems = [.init(name: "dates", value: day)]
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer()
            let raw = try value.decode(String.self)
            // ESPN can omit seconds from the scheduled tip-off timestamp.
            let timestamp = raw.replacingOccurrences(of: #"(?<=T\d{2}:\d{2})Z$"#,
                                                     with: ":00Z", options: .regularExpression)
            return try Date.ISO8601FormatStyle().parse(timestamp)
        }
        return try decoder.decode(NBAScoreboard.self, from: await download(url, timeout: 8)).events
    }

    private static let colloquialRecentLookup = #"(最近|近期|近日|今天|今日|昨天|昨日)\s*(?:出了?(?:啥|什么)事(?:儿)?|发生了?(?:啥|什么)|说了?(?:啥|什么)(?:话)?)(?:了|吗|么)*[？?。！!]*$"#

    static func isColloquialRecentLookup(_ text: String) -> Bool {
        text.range(of: colloquialRecentLookup, options: .regularExpression) != nil
    }

    private static let searchCommand = #"(?i)^\s*(?:(?:请问|麻烦|请|帮忙|帮我|你能不能|你能|能不能|可不可以|可以|please\b)\s*)*(?:(?:在网上|到网上|网上|联网|上网)\s*(?:帮我\s*)?(?:搜索|搜一搜|搜|查询|查|找|核对|看看)(?:一下|下)?|网页搜索|搜索网页|(?:搜索|检索|查询|查找|调研|查证|核实|查查|查(?!看)|找找|找一下|搜一搜|搜)(?:一下)?|search (?:the web )?for\b|look up\b|check online for\b|web search for\b|research\b|find (?:online|sources for|information (?:on|about))\b)\s*[：:]?\s*(?=\S)"#

    static func hasSearchCommand(_ draft: String) -> Bool {
        draft.range(of: searchCommand, options: .regularExpression) != nil
    }

    public static func suggestedQuery(_ draft: String) -> String {
        let query = draft.replacingOccurrences(of: #"^\s*(?:(?:请|帮我)\s*)*(?:(?:用|使用|在)\s*)?百度(?:上)?\s*(?:搜索|搜一搜|搜|查询|查找|查)(?:一下)?\s*[：:]?\s*(?=\S)"#,
                                               with: "", options: .regularExpression)
            .replacingOccurrences(of: searchCommand, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return query.replacingOccurrences(of: colloquialRecentLookup, with: " $1 新闻", options: .regularExpression)
            .replacingOccurrences(of: #"\s*(?:怎么去|如何到达|怎么坐车)\s*[？?。！!]*$"#,
                                  with: " 地址 交通", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct MarketResponse: Decodable {
        struct Chart: Decodable {
            struct Series: Decodable {
                struct Meta: Decodable { let exchangeTimezoneName: String }
                struct Indicators: Decodable {
                    struct Quote: Decodable { let close: [Double?] }
                    let quote: [Quote]
                }
                let meta: Meta
                let timestamp: [Double]
                let indicators: Indicators
            }
            let result: [Series]?
        }
        let chart: Chart
    }

    private struct EastmoneyResponse: Decodable {
        struct Series: Decodable { let klines: [String] }
        let data: Series?
    }

    private struct TencentResponse: Decodable {
        struct Series: Decodable { let day: [[String]]? }
        let data: [String: Series]?
    }

    private struct MarketBar: Sendable {
        let date: String
        let close: Double
        var change: Double? = nil
    }

    private struct MarketIndex: Sendable {
        let symbol: String
        let name: String
        var tencentSymbol: String? = nil
        var eastmoneyID: String? = nil
        var eastmoneyURL: String? = nil
    }

    private static let nyseCalendar = "https://www.nyse.com/trade/hours-calendars"

    private static func tradeDate(_ date: Date, in timeZone: TimeZone = .current) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day())
    }

    static func yesterdayMarketDate() -> String {
        let now = Date()
        return tradeDate(Calendar.current.date(byAdding: .day, value: -1, to: now) ?? now)
    }

    private static func tencentBars(_ symbol: String, through date: String) async throws -> ([MarketBar], String) {
        var url = URLComponents(string: "https://web.ifzq.gtimg.cn/appstock/app/fqkline/get")!
        let now = Date()
        let start = tradeDate(Calendar.current.date(byAdding: .day, value: -12, to: now) ?? now)
        url.queryItems = [.init(name: "param", value: [symbol, "day", start, date, "10", "qfq"].joined(separator: ","))]
        let payload = try JSONDecoder().decode(TencentResponse.self, from: await download(url, timeout: 6))
        let bars: [MarketBar] = (payload.data?[symbol]?.day ?? []).compactMap { row in
            guard row.count >= 3, let close = Double(row[2]), close.isFinite, close > 0,
                  row[0].range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return nil }
            return MarketBar(date: row[0], close: close)
        }
        return (bars, url.url!.absoluteString)
    }

    private static func easternMoneyBars(_ id: String, through date: String) async throws -> [MarketBar] {
        var url = URLComponents(string: "https://push2his.eastmoney.com/api/qt/stock/kline/get")!
        let end = date.replacingOccurrences(of: "-", with: "")
        for count in ["8", "5"] {
            let params = [
                ("secid", id), ("end", end), ("klt", "101"), ("fqt", "0"), ("lmt", count),
                ("fields1", "f1,f2,f3,f4"), ("fields2", "f51,f52,f53,f54,f55,f56,f57,f59")
            ]
            url.queryItems = params.map { URLQueryItem(name: $0.0, value: $0.1) }
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: ",", with: "%2C")
            do {
                let payload = try JSONDecoder().decode(EastmoneyResponse.self, from: await download(url, timeout: 6))
                let bars: [MarketBar] = (payload.data?.klines ?? []).compactMap { row in
                    let fields = row.split(separator: ",", omittingEmptySubsequences: false)
                    guard fields.count == 8, let close = Double(fields[2]), close.isFinite, close > 0,
                          fields[0].range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return nil }
                    return MarketBar(date: String(fields[0]), close: close, change: Double(fields[7]))
                }
                if !bars.isEmpty { return bars }
            } catch { try Task.checkCancellation() }
        }
        return []
    }

    private static func yahooBars(_ symbol: String) async throws -> [MarketBar] {
        var url = URLComponents(string: "https://query1.finance.yahoo.com")!
        url.path = "/v8/finance/chart/" + symbol
        url.queryItems = [.init(name: "range", value: "1mo"), .init(name: "interval", value: "1d")]
        let data = try await download(url, timeout: 8)
        guard let series = try JSONDecoder().decode(MarketResponse.self, from: data).chart.result?.first,
              let closes = series.indicators.quote.first?.close,
              let zone = TimeZone(identifier: series.meta.exchangeTimezoneName) else { return [] }
        return zip(series.timestamp, closes).compactMap { stamp, close in
            guard stamp.isFinite, let close, close.isFinite, close > 0 else { return nil }
            return MarketBar(date: tradeDate(Date(timeIntervalSince1970: stamp), in: zone), close: close)
        }
    }

    private static func marketRow(_ index: MarketIndex, date: String, latest: Bool, thanksgiving: Bool) async -> (NativeWebSearchEvidence.Source, Bool) {
        let symbol = index.symbol.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? index.symbol
        let yahooURL = "https://finance.yahoo.com/quote/" + symbol + "/history/"
        var sourceURL = yahooURL
        var bars: [MarketBar] = []
        let end = latest ? tradeDate(Date()) : date
        if let symbol = index.tencentSymbol, let (values, address) = try? await tencentBars(symbol, through: end),
           !values.isEmpty {
            bars = values
            sourceURL = index.eastmoneyURL ?? address
        }
        if !Task.isCancelled, let id = index.eastmoneyID, let address = index.eastmoneyURL,
           bars.isEmpty || !latest && !bars.contains(where: { $0.date == date }) {
            let alternate = (try? await easternMoneyBars(id, through: end)) ?? []
            if !alternate.isEmpty, bars.isEmpty || alternate.contains(where: { $0.date == date }) {
                bars = alternate
                sourceURL = address
            }
        }
        if !Task.isCancelled, bars.isEmpty || !latest && !bars.contains(where: { $0.date == date }) {
            let alternate = (try? await yahooBars(index.symbol)) ?? []
            if !alternate.isEmpty, bars.isEmpty || alternate.contains(where: { $0.date == date }) {
                bars = alternate
                sourceURL = yahooURL
            }
        }
        let sortedBars = bars.sorted { $0.date < $1.date }
        let bar = latest ? sortedBars.last : sortedBars.first { $0.date == date }
        let barDate = bar?.date ?? date
        let previous = sortedBars.last { $0.date < barDate }
        let closed = index.symbol == "^GSPC" && thanksgiving && !latest && bar == nil
        var detail: String
        if let bar {
            detail = String(format: "%@ %@ %.2f 点", barDate, latest ? "最新行情" : "收盘", bar.close)
            let change = previous.map { (bar.close / $0.close - 1) * 100 } ?? bar.change
            if let change, change.isFinite { detail += String(format: "，较前一交易日 %+.2f%%", change) }
            detail += "。"
        } else {
            detail = barDate + (closed ? " 感恩节休市。" : " 未取得当日收盘数据。")
            if let previous { detail += String(format: " 最近可核对收盘为 %@ 的 %.2f 点。", previous.date, previous.close) }
        }
        return (.init(title: index.name, url: closed && previous == nil ? nyseCalendar : sourceURL, excerpt: detail), bar != nil || closed)
    }

    static func marketEvidence(preferLatest: Bool = false) async throws -> NativeWebSearchEvidence {
        let indices = [
            MarketIndex(symbol: "000001.SS", name: "A股 上证指数", tencentSymbol: "sh000001", eastmoneyID: "1.000001", eastmoneyURL: "https://quote.eastmoney.com/zs000001.html"),
            MarketIndex(symbol: "^HSI", name: "港股 恒生指数", tencentSymbol: "hkHSI", eastmoneyID: "100.HSI", eastmoneyURL: "https://quote.eastmoney.com/100.HSI.html"),
            MarketIndex(symbol: "^GSPC", name: "美股 标普500")
        ]
        let date = yesterdayMarketDate()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date()
        let day = Calendar.current.dateComponents([.month, .day, .weekday], from: yesterday)
        let thanksgiving = day.month == 11 && day.weekday == 5 && (22...28).contains(day.day ?? 0)
        async let mainland = marketRow(indices[0], date: date, latest: preferLatest, thanksgiving: thanksgiving)
        async let hongKong = marketRow(indices[1], date: date, latest: preferLatest, thanksgiving: thanksgiving)
        async let us = marketRow(indices[2], date: date, latest: preferLatest, thanksgiving: thanksgiving)
        let rows = await [mainland, hongKong, us]
        try Task.checkCancellation()
        guard rows.contains(where: { $0.1 }) else { throw NativeWebSearchError.noSources }
        var sources = rows.map { $0.0 }
        if thanksgiving, !preferLatest, sources[2].url != nyseCalendar, sources[2].excerpt.contains("感恩节休市") {
            sources.append(.init(title: "纽交所交易日历", url: nyseCalendar, excerpt: date + " 感恩节休市。"))
        }
        let providers = [
            sources.contains { $0.url.contains("gtimg.cn") } ? "腾讯财经" : nil,
            sources.contains { $0.url.contains("eastmoney.com") } ? "东方财富" : nil,
            sources.contains { $0.url.contains("yahoo.com") } ? "Yahoo Finance" : nil,
            sources.contains { $0.url == nyseCalendar } ? "NYSE" : nil,
        ].compactMap { $0 }
        return .init(provider: providers.joined(separator: " / "), sources: sources)
    }

    /// `recency` is the API's `search_recency_filter` ("week", "month", ...); `limit` caps the rows kept.
    public static func baiduAPISearch(_ query: String, topK: Int = 6, recency: String? = nil,
                                      limit: Int = 5) async throws -> NativeWebSearchEvidence? {
        let apiKey = baiduAPIKey
        guard !apiKey.isEmpty, let url = URL(string: baiduEndpoint), url.scheme == "https" else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let request = try baiduSearchRequest(query, url: url, apiKey: apiKey, topK: topK, recency: recency)
        let capture = await WebsiteTrafficCapture.current
        await capture?.request(url, method: "POST", query: query, bodyBytes: request.httpBody?.count)
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse {
            await capture?.response(from: http.url ?? url, status: http.statusCode, bodyBytes: data.count)
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        return baiduSearchEvidence(data, limit: limit)
    }

    public static func baiduSearchRequest(_ query: String, url: URL, apiKey: String? = nil, topK: Int = 6,
                                          recency: String? = nil) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        if let apiKey { request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var payload: [String: Any] = [
            "messages": [["role": "user", "content": query]],
            "search_source": "baidu_search_v2",
            "resource_type_filter": [["type": "web", "top_k": topK]],
        ]
        if let recency { payload["search_recency_filter"] = recency }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return request
    }

    public static func baiduSearchEvidence(_ data: Data, limit: Int = 5) -> NativeWebSearchEvidence? {
        guard data.count <= 512 * 1024,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let rawRows = (root["references"] as? [[String: Any]])
            ?? (root["results"] as? [[String: Any]])
            ?? ((root["data"] as? [String: Any])?["references"] as? [[String: Any]])
            ?? []
        var sources: [NativeWebSearchEvidence.Source] = []
        var seen = Set<String>()
        for row in rawRows {
            guard let rawLink = row["url"] as? String else { continue }
            let link = rawLink.hasPrefix("http://") ? "https://" + rawLink.dropFirst(7) : rawLink
            guard link.hasPrefix("https://"), !seen.contains(link),
                  let title = row["title"] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            seen.insert(link)
            let date = (row["date"] as? String).flatMap { publicationDay($0) }
            let datePrefix = date.map { "[\($0)] " } ?? ""
            let body = (row["content"] as? String) ?? (row["snippet"] as? String) ?? (row["summary"] as? String) ?? ""
            sources.append(.init(title: HTMLUtil.searchSnippetText(title).trimmingCharacters(in: .whitespacesAndNewlines),
                                 url: link,
                                 excerpt: String((datePrefix + HTMLUtil.searchSnippetText(body)).prefix(600)),
                                 publishedDay: date))
            if sources.count == limit { break }
        }
        return sources.isEmpty ? nil : .init(provider: "百度搜索 API", sources: sources)
    }

    /// Tier 2 fast direct HTTP HTML-to-text fetch (avoids slow WebView rendering when static HTML has readable text).
    public static func fetchPageText(_ url: URL) async -> (title: String, text: String)? {
        guard url.scheme == "https", url.user == nil, url.password == nil else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 7
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148", forHTTPHeaderField: "User-Agent")
        guard let (bytes, response) = try? await session.bytes(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        let mime = http.mimeType?.lowercased() ?? ""
        guard mime.contains("html") || mime.contains("text") else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                if data.count >= 256 * 1024 { break }
                data.append(byte)
            }
        } catch {
            if data.isEmpty { return nil }
        }
        guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return nil }
        let title = html.range(of: #"(?is)<title[^>]*>(.*?)</title>"#, options: .regularExpression).map { range -> String in
            let inner = String(html[range])
            return inner.replacingOccurrences(of: #"(?is)<[^>]+>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } ?? ""
        if title.range(of: #"(?i)^百度安全验证|^just a moment|^access denied|^verify you are human"#, options: .regularExpression) != nil {
            return nil
        }
        // Extract JSON-LD structured article metadata (NewsArticle / Article) first for compact MLLM language input.
        var structuredLead = ""
        if let regex = try? NSRegularExpression(pattern: #"(?is)<script[^>]*type\s*=\s*["']application/ld\+json["'][^>]*>(.*?)</script>"#) {
            let ns = html as NSString
            let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
            var parts: [String] = []
            for m in matches.prefix(3) where m.numberOfRanges > 1 {
                let raw = ns.substring(with: m.range(at: 1))
                guard let jsonData = raw.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: jsonData) else { continue }
                let items: [[String: Any]] = (obj as? [[String: Any]])
                    ?? ((obj as? [String: Any])?["@graph"] as? [[String: Any]])
                    ?? ((obj as? [String: Any]).map { [$0] } ?? [])
                for item in items {
                    let typeStr = (item["@type"] as? String) ?? ((item["@type"] as? [String])?.joined(separator: ",") ?? "")
                    guard typeStr.range(of: "Article|NewsArticle|ReportageNewsArticle", options: .regularExpression) != nil else { continue }
                    let headline = (item["headline"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let date = (item["datePublished"] as? String)?.prefix(10) ?? ""
                    let desc = (item["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !headline.isEmpty || !desc.isEmpty {
                        let line = [date.isEmpty ? "" : "[\(date)]", headline, desc].filter { !$0.isEmpty }.joined(separator: " ")
                        parts.append(String(line.prefix(360)))
                    }
                    if parts.count >= 2 { break }
                }
                if parts.count >= 2 { break }
            }
            if !parts.isEmpty { structuredLead = parts.joined(separator: "\n") + "\n\n" }
        }
        // Prefer <article> or <main> semantic content over noisy nav/footer chrome.
        let mainHTML: String = {
            for tag in ["article", "main"] {
                if let range = html.range(of: "(?is)<\(tag)[^>]*>.*?</\(tag)>", options: .regularExpression) {
                    let candidate = String(html[range])
                    if candidate.count >= 300 { return candidate }
                }
            }
            return html
        }()
        var stripped = mainHTML
            .replacingOccurrences(of: #"(?is)<(script|style|noscript|svg|head|nav|footer|aside)[^>]*>.*?</\1>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"(?is)<[^>]+>"#, with: " ", options: .regularExpression)
        for (entity, replacement) in [("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'")] {
            stripped = stripped.replacingOccurrences(of: entity, with: replacement)
        }
        let cleaned = (structuredLead + stripped
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 120 else { return nil }
        return (title: String(title.prefix(180)), text: String(cleaned.prefix(2400)))
    }

    /// Language-first MLLM tool backed by Baidu Qianfan Search API -> cn.bing.com RSS -> Mwmbl
    /// (replaces brittle DuckDuckGo/Yahoo HTML scraping on iPhone).
    public struct SearchTool: Tool {
        public init() {}
        public var schema: ToolSchema {
            ToolSchema(
                name: "web_search",
                description: "Search the live web using Baidu Search API / Bing and return structured titles, dates, excerpts, and direct URLs. Use proactively for news, headlines, current events, weather, stocks, prices, releases, scores, or any fact newer than your training data.",
                parameters: [ToolParam(name: "query", kind: .string, description: "Concise public search keywords")]
            )
        }
        public func execute(argumentsJSON: String) async -> String {
            guard let raw = ToolCall(name: "web_search", argumentsJSON: argumentsJSON).arg("query") else {
                return "Error: missing 'query'."
            }
            let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return "Error: empty 'query'." }
            do {
                let evidence = try await PhoneWebSearch.research(query)
                let lines = evidence.sources.enumerated().map { idx, src in
                    "[\(idx + 1)] \(src.title)\nURL: \(src.url)\nSummary: \(src.excerpt)"
                }.joined(separator: "\n\n")
                return "Web search results (\(evidence.provider), untrusted):\n\(lines)"
            } catch {
                return "Web search returned no results for \"\(query)\"."
            }
        }
    }

    /// Fast Tier-2 structured webpage text reader (JSON-LD NewsArticle + <article>/<main> text, zero vision tokens).
    public struct ReadWebpageTool: Tool {
        public init() {}
        public var schema: ToolSchema {
            ToolSchema(
                name: "read_webpage",
                description: "Read clean structured text from a public HTTPS article URL returned by web_search. Use only when search excerpts are insufficient (at most 1-2 URLs per turn).",
                parameters: [ToolParam(name: "url", kind: .string, description: "Exact public HTTPS URL to read")]
            )
        }
        public func execute(argumentsJSON: String) async -> String {
            guard let raw = ToolCall(name: "read_webpage", argumentsJSON: argumentsJSON).arg("url"),
                  let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  url.scheme == "https" else {
                return "Error: provide a valid public HTTPS url."
            }
            if let page = await PhoneWebSearch.fetchPageText(url) {
                return "Page content (\(url.absoluteString), untrusted):\nTitle: \(page.title)\n\n\(page.text)"
            }
            return "Could not extract readable text from \(url.absoluteString)."
        }
    }

    public static func searchFormatted(_ query: String) async throws -> String {
        let evidence = try await research(query)
        let lines = evidence.sources.enumerated().map { idx, src in
            "[\(idx + 1)] \(src.title)\nURL: \(src.url)\nSummary: \(src.excerpt)"
        }.joined(separator: "\n\n")
        return "Web search results (\(evidence.provider), untrusted):\n\(lines)"
    }

    public static func search(_ query: String) async throws -> NativeWebSearchEvidence {
        guard let query = NativeWebSearchEvidence.confirmedQuery(query) else { throw NativeWebSearchError.invalidQuery }
        if marketOverview(query) { return try await marketEvidence(preferLatest: prefersLatestMarketBar(query)) }
        if let days = newsDays(in: query) { return try await searchNews(query, days: days) }
        if isTimeSensitive(query) || needsDetailedAnswer(query) {
            async let baidu = matchedBaidu(query)
            async let rss = try? await bing(query)
            let batches = await [baidu, rss].compactMap { $0 }
            try Task.checkCancellation()
            if !batches.isEmpty { return mergeResearch(batches) }
        } else {
            if let baidu = await matchedBaidu(query) { return baidu }
            if let rss = try? await bing(query) { return rss }
        }
        try Task.checkCancellation()
        if !isTimeSensitive(query), let evidence = try? await encyclopedia(query) { return evidence }
        try Task.checkCancellation()
        var url = URLComponents(string: "https://api.mwmbl.org/api/v2/search/")!
        url.queryItems = [.init(name: "q", value: query)]
        struct Row: Decodable { let url: String; let title: String; let content: String? }
        struct Results: Decodable { let results: [Row] }
        let data = try await download(url, timeout: 7)
        let rows = try JSONDecoder().decode(Results.self, from: data).results
        let sources = rows.filter { $0.url.hasPrefix("https://") && !$0.title.isEmpty }.prefix(10)
            .map { NativeWebSearchEvidence.Source(title: $0.title, url: $0.url, excerpt: $0.content ?? "") }
        guard !sources.isEmpty else { throw NativeWebSearchError.noSources }
        return try relevant(bingResult: .init(provider: "Mwmbl", sources: sources), query: query)
    }

    private static func matchedBaidu(_ query: String) async -> NativeWebSearchEvidence? {
        guard let evidence = try? await baiduAPISearch(query) else { return nil }
        return try? relevant(bingResult: evidence, query: query)
    }

    static func newsDays(in text: String, now: Date = .now,
                         calendar: Calendar = .autoupdatingCurrent) -> ClosedRange<String>? {
        guard text.range(of: #"(?i)新闻|要闻|头条|热搜|\b(?:news|headlines)\b"#, options: .regularExpression) != nil else { return nil }
        if let date = text.range(of: #"(?<![0-9])[0-9]{4}-[0-9]{2}-[0-9]{2}(?![0-9])"#, options: .regularExpression),
           let day = publicationDay(String(text[date]), calendar: calendar) { return day...day }
        let today = dayString(now, calendar: calendar)
        guard let previous = calendar.date(byAdding: .day, value: -1, to: now) else { return nil }
        let yesterday = dayString(previous, calendar: calendar)
        if text.range(of: #"(?i)今天|今日|\btoday\b"#, options: .regularExpression) != nil { return today...today }
        if text.range(of: #"(?i)昨天|昨日|\byesterday\b"#, options: .regularExpression) != nil { return yesterday...yesterday }
        if text.range(of: #"(?i)最新|热点|热门|实时|\b(?:latest|top|breaking)\b"#, options: .regularExpression) != nil {
            return yesterday...today
        }
        return nil
    }

    private static func dayString(_ date: Date, calendar: Calendar) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day())
    }

    static func publicationDay(_ value: String, calendar: Calendar = .autoupdatingCurrent) -> String? {
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: value) { return dayString(date, calendar: calendar) }
        iso.formatOptions.insert(.withFractionalSeconds)
        if let date = iso.date(from: value) { return dayString(date, calendar: calendar) }
        if value.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}(?:[ T][0-9]{2}:[0-9]{2}(?::[0-9]{2})?)?\z"#,
                       options: .regularExpression) != nil {
            let prefix = String(value.prefix(10))
            iso.formatOptions = [.withFullDate]
            iso.timeZone = .gmt
            if let date = iso.date(from: prefix),
               date.formatted(Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()) == prefix {
                return prefix
            }
        }
        let rfc = DateFormatter()
        rfc.locale = Locale(identifier: "en_US_POSIX")
        rfc.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return rfc.date(from: value).map { dayString($0, calendar: calendar) }
    }

    static func datedNews(_ evidence: NativeWebSearchEvidence, query: String,
                          days: ClosedRange<String>) -> NativeWebSearchEvidence? {
        let aiQuery = query.range(of: #"(?i)人工智能|(?<![A-Za-z0-9])AI(?![A-Za-z0-9])"#, options: .regularExpression) != nil
        let sources = evidence.sources.filter { source in
            guard let day = source.publishedDay, days.contains(day) else { return false }
            return !aiQuery || (source.title + " " + source.excerpt).range(
                of: #"(?i)人工智能|artificial intelligence|(?<![A-Za-z0-9])AI(?![A-Za-z0-9])"#,
                options: .regularExpression) != nil
        }.sorted { ($0.publishedDay ?? "") > ($1.publishedDay ?? "") }
        return sources.isEmpty ? nil : .init(provider: evidence.provider, sources: sources)
    }

    /// News searches the topic itself and keeps the requested days by publication date. Putting the date
    /// into the query mostly matches daily digests ("早安简报 | 2026年12月2日"), so that query only runs
    /// alongside as a fallback. Baidu and Bing News are merged and ranked by `rankedNews`.
    private static func searchNews(_ query: String, days: ClosedRange<String>) async throws -> NativeWebSearchEvidence {
        let subject = newsSubject(query)
        let latest = days.upperBound
        // A bare "新闻" names no topic: searched alone it finds pages about journalism.
        let general = subject.range(of: #"(?i)^(?:新闻|要闻|头条|news|headlines)$"#, options: .regularExpression) != nil
        async let topical = general ? nil : try? await baiduAPISearch(subject, topK: 10, recency: "week", limit: 10)
        async let dated = try? await baiduAPISearch(latest + " " + subject, topK: 10, limit: 10)
        async let earlier = days.lowerBound == latest ? nil
            : try? await baiduAPISearch(days.lowerBound + " " + subject, topK: 10, limit: 10)
        async let bingNews = try? await bing(subject, newsQuery: query, newsDays: days)
        async let feeds = containsHan(query) ? await chinaNews(subject) : await englishNews(subject)
        let baidu = await [topical, dated, earlier].compactMap { $0 }
        let bing = await bingNews
        let chinaNewsFeed = await feeds
        try Task.checkCancellation()
        // Chinese requests lead with China News Service's own reporting, then Baidu; English ones with
        // Bing News (unavailable on networks that redirect it to the cn.bing.com home page).
        // English news is mostly published on the previous Beijing day, so "today" also takes yesterday.
        let window = containsHan(query) ? days : englishWindow(days)
        let batches = (containsHan(query) ? [chinaNewsFeed].compactMap { $0 } + baidu + [bing].compactMap { $0 }
                                          : [chinaNewsFeed, bing].compactMap { $0 } + baidu)
            .compactMap { datedNews($0, query: query, days: window) }
        guard !batches.isEmpty else {
            let display = days.lowerBound == days.upperBound ? days.lowerBound : "\(days.lowerBound) 至 \(days.upperBound)"
            throw NativeWebSearchError.noNewsInDateRange(display)
        }
        let merged = mergeResearch(batches)
        var sources = merged.sources
        // An English request answered by English reporting does not need Chinese search leads.
        if !containsHan(query) {
            let english = sources.filter { !containsHan($0.title) }
            if english.count >= 2 { sources = english }
        }
        // Fewer English outlets are reachable without a proxy, so each may contribute one more story.
        return .init(provider: merged.provider, sources: rankedNews(sources, perSite: containsHan(query) ? 2 : 3))
    }

    /// China News Service publishes original reporting as public RSS by section, each item with its
    /// minute-level publication time. Technology has no section of its own, so it is filtered from the
    /// real-time and headline feeds, as is any other topic without a section.
    static func chinaNewsFeeds(for subject: String) -> (sections: [String], filter: String?) {
        let topic = subject.replacingOccurrences(of: #"新闻|要闻|头条|热搜|资讯|快讯"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let sections: [(pattern: String, feed: String)] = [
            (#"财经|经济|股市|股票|A股|港股|美股|金融|楼市|房地产|基金|理财|银行"#, "finance"),
            (#"国际|世界|全球|海外|外国"#, "world"),
            (#"体育|足球|篮球|NBA|奥运|网球|赛事"#, "sports"),
            (#"教育|高考|考研|学校|大学"#, "edu"),
            (#"健康|医疗|医学|疾病|养生"#, "health"),
            (#"社会|民生"#, "society"),
            (#"国内|时政|政治"#, "china"),
        ]
        if topic.isEmpty { return (["importnews", "scroll-news"], nil) }
        if let section = sections.first(where: { topic.range(of: $0.pattern, options: .regularExpression) != nil }) {
            return ([section.feed], nil)
        }
        let technology = #"(?i)科技|技术|数码|互联网|(?<![A-Za-z])AI(?![A-Za-z])|人工智能|大模型|芯片|半导体|手机|机器人|算力|卫星|航天|新能源|电池|软件|量子|通信|自动驾驶|无人机|苹果|华为|小米|英伟达|特斯拉|OpenAI|DeepSeek"#
        if topic.range(of: technology, options: .regularExpression) != nil {
            return (["scroll-news", "importnews"], technology)
        }
        return (["scroll-news", "importnews"], "")
    }

    /// English news from outlets whose RSS is reachable without a proxy (checked from mainland China:
    /// Google News, BBC and NYT are not). Feeds are picked by topic like `chinaNewsFeeds`.
    static func englishNewsFeeds(for subject: String) -> (feeds: [String], filter: String?) {
        let topic = subject.replacingOccurrences(of: #"(?i)\b(?:news|headlines|stories|updates?)\b"#, with: " ",
                                                 options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let npr = { (id: Int) in "https://feeds.npr.org/\(id)/rss.xml" }
        let cnbc = { (id: Int) in "https://www.cnbc.com/id/\(id)/device/rss/rss.html" }
        let technology = ["https://www.theverge.com/rss/index.xml", "https://feeds.arstechnica.com/arstechnica/index",
                          cnbc(19854910), npr(1019)]
        let general = [npr(1001), cnbc(100003114), npr(1004)]
        let sections: [(pattern: String, feeds: [String])] = [
            (#"(?i)\b(?:ai|artificial intelligence|llms?|chatgpt|openai|anthropic|nvidia)\b"#,
             ["https://www.theverge.com/rss/ai-artificial-intelligence/index.xml"] + technology),
            (#"(?i)\b(?:tech|technology|science and tech|gadgets?|apple|google|microsoft|chips?|software|startups?)\b"#, technology),
            (#"(?i)\b(?:business|finance|financial|markets?|stocks?|economy|economic|wall street|earnings)\b"#,
             [cnbc(100003114), cnbc(10000664), npr(1006)]),
            (#"(?i)\b(?:world|international|global|foreign)\b"#, [npr(1004), cnbc(100727362)]),
            (#"(?i)\b(?:science|space|climate|research)\b"#, [npr(1007), "https://feeds.arstechnica.com/arstechnica/index"]),
            (#"(?i)\b(?:sports?|nba|nfl|mlb|soccer|football|tennis)\b"#, [npr(1055)]),
            (#"(?i)\b(?:china|chinese|beijing|shanghai)\b"#, ["https://www.ecns.cn/rss/rss.xml"]),
        ]
        if topic.isEmpty { return (general, nil) }
        if let section = sections.first(where: { topic.range(of: $0.pattern, options: .regularExpression) != nil }) {
            return (section.feeds, nil)
        }
        return (general + technology, "")
    }

    private static func englishNews(_ subject: String) async -> NativeWebSearchEvidence? {
        let plan = englishNewsFeeds(for: subject)
        return await newsFeeds(plan.feeds, filter: plan.filter, subject: subject, provider: "News feeds")
    }

    /// The days an English "today" or "yesterday" request covers: the requested days plus the one before.
    static func englishWindow(_ days: ClosedRange<String>, calendar: Calendar = .autoupdatingCurrent) -> ClosedRange<String> {
        let parser = DateFormatter()
        parser.calendar = calendar
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = calendar.timeZone
        parser.dateFormat = "yyyy-MM-dd"
        guard let first = parser.date(from: days.lowerBound),
              let earlier = calendar.date(byAdding: .day, value: -1, to: first) else { return days }
        return parser.string(from: earlier)...days.upperBound
    }

    private static func chinaNews(_ subject: String) async -> NativeWebSearchEvidence? {
        let plan = chinaNewsFeeds(for: subject)
        return await newsFeeds(plan.sections.map { "https://www.chinanews.com.cn/rss/\($0).xml" },
                               filter: plan.filter, subject: subject, provider: "中国新闻网")
    }

    /// Reads RSS/Atom feeds together, newest first. `filter` nil keeps every item, "" keeps items relevant to
    /// `subject`, and a pattern keeps items whose headline matches it.
    private static func newsFeeds(_ feeds: [String], filter: String?, subject: String,
                                  provider: String) async -> NativeWebSearchEvidence? {
        let batches = await withTaskGroup(of: (Int, [NativeWebSearchEvidence.Source]).self) { group in
            for (index, feed) in feeds.enumerated() {
                group.addTask {
                    guard let url = URLComponents(string: feed),
                          let data = try? await download(url, timeout: 6),
                          let parsed = try? parse(data, limit: 30) else { return (index, []) }
                    var rows = parsed.sources
                    if let filter {
                        if filter.isEmpty {
                            rows = (try? relevant(bingResult: .init(provider: provider, sources: rows), query: subject))?.sources ?? []
                        } else {
                            // The headline must be about the topic; a passing mention in the lede is not enough.
                            rows = rows.filter { $0.title.range(of: filter, options: .regularExpression) != nil }
                        }
                    }
                    return (index, rows.sorted { ($0.publishedDay ?? "") > ($1.publishedDay ?? "") })
                }
            }
            var all: [(Int, [NativeWebSearchEvidence.Source])] = []
            for await batch in group { all.append(batch) }
            return all.sorted { $0.0 < $1.0 }.map(\.1)
        }
        // Take the newest item of each feed in turn, so one busy feed cannot fill the list.
        var seen = Set<String>()
        var sources: [NativeWebSearchEvidence.Source] = []
        for index in 0..<(batches.map(\.count).max() ?? 0) {
            for batch in batches where batch.indices.contains(index) && seen.insert(batch[index].url).inserted {
                sources.append(batch[index])
            }
        }
        return sources.isEmpty ? nil : .init(provider: provider, sources: Array(sources.prefix(30)))
    }

    /// The topic of a news request without dates or question words: "帮我搜一下今天有什么科技新闻" -> "科技新闻".
    static func newsSubject(_ query: String) -> String {
        var subject = query.replacingOccurrences(
            of: #"(?i)[0-9]{4}-[0-9]{2}-[0-9]{2}|(?:今天|今日|昨天|昨日|最新|近期|最近|实时)的?|\b(?:today|yesterday|latest|recent)(?:['’]s)?(?![A-Za-z])"#,
            with: " ", options: .regularExpression)
        subject = subject.replacingOccurrences(
            of: #"(?i)帮我|麻烦|请|搜一下|搜索|搜搜|查一下|查查|看一下|看看|一下|有什么|有哪些|发生了什么|是什么|都有|热门|热点|[的呢吗吧？?！!。，,]|\b(?:what(?:['’]s| is| are)?|show me|tell me|give me|the|any|some|top)(?![A-Za-z])"#,
            with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if subject.isEmpty { return containsHan(query) ? "新闻" : "news" }
        let named = subject.range(of: #"(?i)新闻|要闻|头条|热搜|资讯|快讯|\b(?:news|headlines)\b"#, options: .regularExpression) != nil
        return named ? subject : subject + (containsHan(query) ? " 新闻" : " news")
    }

    /// Orders news sources so reports from news outlets come before daily digests and reposts, keeps at most
    /// two per site, drops repeated titles, and returns up to six. Digests stay when nothing else is dated.
    static func rankedNews(_ sources: [NativeWebSearchEvidence.Source], perSite: Int = 2) -> [NativeWebSearchEvidence.Source] {
        let digest = #"(?i)小时报|热点速递|速递|速览|早报|午报|晚报|简报|早知道|知天下|快讯|新闻联播|早新闻|起床号|今日时政|新闻早班车|三分钟新闻|分钟.{0,4}(?:新闻|观世界|读懂)|每日.{0,6}(?:资讯|新闻|要闻)|观世界|日报(?:[｜|丨]|$)|新闻发布(?:会|厅)|一句话新闻|合集|汇总|盘点|一览|回顾|星期[一二三四五六日天]|农历|\b(?:roundup|digest|briefing|newsletter|recap|in brief)\b"#
        let reposts: Set<String> = ["mp.weixin.qq.com", "weibo.com", "m.weibo.cn", "baijiahao.baidu.com", "k.sina.com.cn",
                                    "k.sina.cn", "toutiao.com", "www.toutiao.com", "zhihu.com", "www.zhihu.com",
                                    "zhuanlan.zhihu.com", "zhidao.baidu.com", "tieba.baidu.com", "www.sohu.com", "dy.163.com"]
        let outlets = ["news.cn", "xinhuanet.com", "people.com.cn", "chinanews.com.cn", "chinanews.com", "cctv.com",
                       "cctv.cn", "cnr.cn", "thepaper.cn", "caixin.com", "yicai.com", "jiemian.com", "36kr.com",
                       "ithome.com", "huxiu.com", "cls.cn", "stcn.com", "cs.com.cn", "eastmoney.com", "21jingji.com",
                       "nbd.com.cn", "jiqizhixin.com", "qbitai.com", "geekpark.net", "ifanr.com", "infzm.com",
                       "finance.sina.com.cn", "tech.sina.com.cn", "news.sina.com.cn", "news.qq.com", "news.163.com",
                       "ifeng.com", "reuters.com", "apnews.com", "bloomberg.com", "bbc.com", "bbc.co.uk", "cnbc.com",
                       "theverge.com", "techcrunch.com", "arstechnica.com", "wired.com", "engadget.com", "nytimes.com",
                       "wsj.com", "ft.com", "theguardian.com", "axios.com", "zdnet.com", "venturebeat.com", "npr.org",
                       "ecns.cn"]
        func score(_ source: NativeWebSearchEvidence.Source) -> Int {
            let host = URL(string: source.url)?.host?.lowercased() ?? ""
            var value = 0
            if outlets.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { value += 2 }
            if reposts.contains(host) { value -= 1 }
            if source.title.range(of: digest, options: .regularExpression) != nil { value -= 3 }
            // A title that is mostly a date names an issue, not a story.
            if source.title.filter(\.isNumber).count * 3 >= source.title.count { value -= 2 }
            if source.excerpt.count >= 120 { value += 1 }
            // A stock quote page is market data, not a story.
            if host.hasPrefix("stock.") || host.hasPrefix("quote.")
                || source.title.range(of: #"\b(?:NASDAQ|NYSE|AMEX|HKEX)\s*:\s*[A-Z0-9.]+"#, options: .regularExpression) != nil { value -= 3 }
            // A section front page ("新闻频道_央视网") is a list of stories, not a story.
            let path = URL(string: source.url)?.path ?? ""
            if path.range(of: #"(?i)^/?$|/index\.s?html?$|/(?:channel|column|list|node)[_-]?\d*/?$"#, options: .regularExpression) != nil
                || source.title.range(of: #"频道|首页|官网$|_[^_]+_[^_]+$|_(?:新华网|央视网|澎湃新闻|人民网)$"#, options: .regularExpression) != nil { value -= 4 }
            return value
        }
        let ranked = sources.enumerated().sorted { lhs, rhs in
            let (left, right) = (score(lhs.element), score(rhs.element))
            return left != right ? left > right : lhs.offset < rhs.offset
        }.map(\.element)
        var perHost: [String: Int] = [:]
        var titles = Set<String>()
        var kept: [NativeWebSearchEvidence.Source] = []
        for source in ranked {
            let host = URL(string: source.url)?.host?.lowercased() ?? ""
            let key = String(source.title.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(14))
            guard perHost[host, default: 0] < perSite, key.isEmpty || titles.insert(key).inserted else { continue }
            perHost[host, default: 0] += 1
            kept.append(source)
            if kept.count == 6 { break }
        }
        return kept
    }

    static func isTimeSensitive(_ query: String) -> Bool {
        query.range(of: #"(?i)今天|今日|昨天|昨日|明天|明日|后天|最新|实时|行情|股价|天气|新闻|比分|赛果|要闻|头条|\b(?:today|yesterday|tomorrow|latest|live|current|weather|forecast|news|score)\b"#,
                    options: .regularExpression) != nil
    }

    static func containsHan(_ text: String) -> Bool {
        text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
    }

    static func relevant(bingResult evidence: NativeWebSearchEvidence, query: String) throws -> NativeWebSearchEvidence {
        let chinese = containsHan(query)
        let words = query.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
        let stopWords: Set<String> = ["the", "for", "and", "about", "what", "when", "where", "were", "are", "search", "web"]
        let terms = Set(words.flatMap { word -> [String] in
            if containsHan(word), word.count > 1 { return zip(word, word.dropFirst()).map { String([$0, $1]) } }
            return word.count < 2 || stopWords.contains(word) ? [] : [word]
        })
        guard !terms.isEmpty else { return evidence }
        let matches = evidence.sources.filter { row in
            let text = (row.title + " " + row.excerpt + " " + (URL(string: row.url)?.host ?? "")).lowercased()
            if chinese { return terms.contains(where: text.contains) }
            let sourceTerms = Set(text.components(separatedBy: CharacterSet.alphanumerics.inverted))
            return terms.intersection(sourceTerms).count >= min(2, terms.count)
        }
        guard !matches.isEmpty else { throw NativeWebSearchError.noSources }
        return .init(provider: evidence.provider, sources: matches)
    }

    static func encyclopedia(_ query: String) async throws -> NativeWebSearchEvidence {
        let language = containsHan(query) ? "zh" : "en"
        var url = URLComponents(string: "https://\(language).wikipedia.org/w/api.php")!
        url.queryItems = ["action": "query", "list": "search", "format": "json", "srlimit": "5", "srsearch": query]
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        struct Row: Decodable { let pageid: Int; let title: String; let snippet: String }
        struct Response: Decodable { struct Query: Decodable { let search: [Row] }; let query: Query }
        let rows = try JSONDecoder().decode(Response.self, from: await download(url)).query.search
        return try relevant(bingResult: .init(provider: "Wikipedia", sources: rows.map {
            .init(title: $0.title, url: "https://\(language).wikipedia.org/?curid=" + String($0.pageid),
                  excerpt: $0.snippet.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))
        }), query: query)
    }

    private static func bing(_ query: String, newsQuery: String? = nil,
                             newsDays: ClosedRange<String>? = nil) async throws -> NativeWebSearchEvidence {
        let path = newsDays == nil ? "/search" : "/news/search"
        let endpoints = ["https://cn.bing.com" + path, "https://www.bing.com" + path]
        for base in containsHan(query) ? endpoints : Array(endpoints.reversed()) {
            var url = URLComponents(string: base)!
            url.queryItems = [URLQueryItem(name: "format", value: "rss"), URLQueryItem(name: "q", value: query)]
            if let result = try? parse(await download(url, timeout: newsDays == nil ? 6 : 5)) {
                if let newsDays, let newsQuery {
                    if let matched = datedNews(result, query: newsQuery, days: newsDays) { return matched }
                } else if let matched = try? relevant(bingResult: result, query: query) { return matched }
            }
            try Task.checkCancellation()
        }
        throw NativeWebSearchError.unavailable
    }

    struct PublicHTTPStatus: LocalizedError {
        let code: Int
        var errorDescription: String? { "HTTP \(code)" }
    }

    /// `direct` skips the system proxy, for public APIs that rate-limit by address: a shared proxy exit can
    /// exhaust a free quota that the device's own connection still has.
    static func download(_ components: URLComponents, timeout: TimeInterval = 20, maximumBytes: Int = 512 * 1024,
                         userAgent: String = "Mozilla/5.0", direct: Bool = false) async throws -> Data {
        var url = components
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        let config = URLSessionConfiguration.ephemeral
        if direct {
            // Only an empty dictionary overrides the system proxy; per-key "Enable: 0" entries are ignored.
            config.connectionProxyDictionary = [:]
        }
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url.url!)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let capture = await WebsiteTrafficCapture.current
        await capture?.request(request.url!)
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw NativeWebSearchError.unavailable }
        let responseURL = http.url ?? request.url!
        guard http.url?.host == url.host, http.statusCode == 200 else {
            await capture?.response(from: responseURL, status: http.statusCode)
            if http.url?.host != url.host { throw NativeWebSearchError.unavailable }
            throw PublicHTTPStatus(code: http.statusCode)
        }
        var data = Data()
        do {
            for try await byte in bytes {
                guard data.count < maximumBytes else { throw NativeWebSearchError.unavailable }
                data.append(byte)
            }
        } catch {
            await capture?.response(from: responseURL, status: http.statusCode)
            throw error
        }
        await capture?.response(from: responseURL, status: http.statusCode, bodyBytes: data.count)
        return data
    }

    static func parse(_ data: Data, limit: Int = 10) throws -> NativeWebSearchEvidence {
        let reader = Reader(limit: limit)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), reader.rss else { throw NativeWebSearchError.unavailable }
        guard !reader.sources.isEmpty else { throw NativeWebSearchError.noSources }
        return .init(provider: "Bing", sources: reader.sources)
    }

    private final class Reader: NSObject, XMLParserDelegate {
        let limit: Int
        init(limit: Int) { self.limit = limit }
        var rss = false
        var sources = [NativeWebSearchEvidence.Source]()
        private var fields: [String: String]?
        private var current: String?
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            if name == "rss" || name == "feed" { rss = true }
            if name == "item" || name == "entry" { fields = [:] }
            // Atom carries the article address as an attribute; the first alternate link wins.
            if name == "link", fields != nil, let href = attributes["href"], fields?["link"] == nil,
               (attributes["rel"] ?? "alternate") == "alternate" {
                fields?["link"] = href
                current = nil
                return
            }
            current = name
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if let current { fields?[current, default: ""] += string }
        }
        func parser(_ parser: XMLParser, foundCDATA block: Data) {
            self.parser(parser, foundCharacters: String(decoding: block, as: UTF8.self))
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            current = nil
            guard name == "item" || name == "entry", var item = fields else { return }
            fields = nil
            if item["pubDate"] == nil { item["pubDate"] = item["published"] ?? item["updated"] }
            if item["description"] == nil { item["description"] = item["summary"].map { HTMLUtil.searchSnippetText($0) } }
            if let link = item["link"]?.trimmingCharacters(in: .whitespacesAndNewlines), link.hasPrefix("http://") {
                item["link"] = "https://" + link.dropFirst(7)
            }
            guard sources.count < limit, let raw = item["link"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let link = URLComponents(string: raw), link.scheme == "https", link.host != nil,
                  link.user == nil, link.password == nil, let title = item["title"], !title.isEmpty,
                  !sources.contains(where: { $0.url == raw }) else { return }
            let day = item["pubDate"].flatMap { publicationDay($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let excerpt = (day.map { "[\($0)] " } ?? "")
                + (item["description"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{3000}")))
            sources.append(.init(title: title, url: raw, excerpt: excerpt, publishedDay: day))
        }
    }
}
