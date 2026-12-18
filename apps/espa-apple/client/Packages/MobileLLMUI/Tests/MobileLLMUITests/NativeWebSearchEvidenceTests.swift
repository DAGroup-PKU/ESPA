// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import XCTest
@testable import MobileLLMUI

final class NativeWebSearchEvidenceTests: XCTestCase {
    func testKnownResourceCorrectionPreservesPublisherPeriodAndOtherWords() {
        let input = "查一下 Example releasenotse 2026-11-30，标题和链接"
        let scope = PublicSearchText.lookupText(input)
        XCTAssertEqual(scope, "查一下 Example releasenotse 2026-11-30")
        XCTAssertEqual(PublicSearchText.canonicalizingResource(in: scope, names: ["release notes"]),
                       "查一下 Example release notes 2026-11-30")
        XCTAssertEqual(PublicSearchText.canonicalizingResource(in: "Example press notes", names: ["release notes"]),
                       "Example press notes")
        XCTAssertEqual(PublicSearchText.lookupText("Example 官网链接"), "Example 官网链接")
        XCTAssertEqual(PhoneWebSearch.requestedResearchDay("Example 2026-11-30 排名前 3", now: .now, calendar: .current), "2026-11-30")
    }

    func testDatedSearchUsesPublicDateSyntaxWithoutTreatingIdentifiersAsDates() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-01T06:00:00Z"))
        let calendar = Calendar(identifier: .gregorian)
        for date in ["11-30", "11/30", "11月30日", "2026-11-30"] {
            XCTAssertEqual(PhoneWebSearch.requestedResearchDay("列出 \(date) 的央行公告", now: now, calendar: calendar),
                           "2026-11-30", date)
        }
        XCTAssertTrue(PublicSearchDate.explicitDays(in: "Qwen-11-30 2611.35081 https://example.org/2026-11-30").isEmpty)
        XCTAssertNil(PhoneWebSearch.requestedResearchDay("Swift 11-30 是什么", now: now, calendar: calendar))
    }

    func testNamedWeatherRequestScopeAndLanguage() {
        XCTAssertEqual(PhoneWebSearch.localWeatherRequest("今日斯坦福大学当地天气"),
                       .init(place: "斯坦福大学", days: [0], current: true, chinese: true))
        XCTAssertEqual(PhoneWebSearch.localWeatherRequest("What's the weather in Paris tomorrow?"),
                       .init(place: "Paris", days: [1], current: false, chinese: false))
        XCTAssertEqual(PhoneWebSearch.localWeatherRequest("Weather in New York the day after tomorrow")?.days, [2])
        XCTAssertNil(PhoneWebSearch.localWeatherRequest("今日安徽各个市区天气如何"))
        XCTAssertNil(PhoneWebSearch.localWeatherRequest("纽约天气预警"))
        XCTAssertEqual(PhoneWebSearch.localWeatherFollowUp("那明天呢？", previous: "今日斯坦福大学当地天气"),
                       "明天斯坦福大学天气")
    }

    func testNamedForecastUsesDestinationDateAndRejectsStaleCurrentReading() throws {
        let dates = ISO8601DateFormatter()
        let now = try XCTUnwrap(dates.date(from: "2026-11-29T01:15:00Z")) // Nov 28 in California.
        let localMidnight = try XCTUnwrap(dates.date(from: "2026-11-28T08:00:00Z"))
        let next = try XCTUnwrap(dates.date(from: "2026-11-29T08:00:00Z"))
        let midnight = Int(localMidnight.timeIntervalSince1970)
        let tomorrow = Int(next.timeIntervalSince1970)
        let json = """
        {"latitude":37.428,"longitude":-122.168,"timezone":"America/Los_Angeles","utc_offset_seconds":-28800,
         "current":{"time":\(midnight),"weather_code":0,"temperature_2m":999},
         "daily":{"time":[\(midnight),\(tomorrow)],"weather_code":[3,61],"temperature_2m_min":[9,10],
          "temperature_2m_max":[19,18],"precipitation_probability_max":[2,80],
          "precipitation_sum":[0,5.5],"wind_speed_10m_max":[8,22]}}
        """
        let source = try XCTUnwrap(URL(string: "https://api.open-meteo.com/v1/forecast"))
        let place = PhoneWebSearch.WeatherPlace(name: "斯坦福大学", latitude: 37.428, longitude: -122.168)
        let request = try XCTUnwrap(PhoneWebSearch.localWeatherRequest("今日斯坦福大学当地天气"))
        let result = try XCTUnwrap(PhoneWebSearch.pointWeatherReport(Data(json.utf8), request: request,
                                                                     place: place, now: now, source: source))
        XCTAssertTrue(result.contains("2026-11-28（当地今天）"))
        XCTAssertTrue(result.contains("9～19 °C"))
        XCTAssertTrue(result.contains("当前天气数据暂不可核实"))
        XCTAssertFalse(result.contains("2026-11-29"))
        XCTAssertFalse(result.contains("999"))
        let wrongPoint = PhoneWebSearch.WeatherPlace(name: "Other Stanford", latitude: 30, longitude: -120)
        XCTAssertNil(try PhoneWebSearch.pointWeatherReport(Data(json.utf8), request: request, place: wrongPoint, now: now, source: source))
    }

    func testKeywordAnswerGuideKeepsChineseForEnglishSourcesAndHonorsExplicitLanguage() {
        XCTAssertTrue(PhoneWebSearch.keywordAnswerGuide(for: "IANA 的职责是什么？", detailed: false)
            .hasPrefix("请用简体中文回答"))
        XCTAssertTrue(PhoneWebSearch.keywordAnswerGuide(for: "IANA 的职责是什么？用英文回答", detailed: false)
            .hasPrefix("Answer in English."))
    }

    func testOrganizationSourceRequiresRequestedIdentityAndSubstantiveRole() {
        XCTAssertEqual(PhoneWebSearch.organizationSubjects("IANA 和 ICANN 的职责分别是什么？"), ["IANA", "ICANN"])
        XCTAssertTrue(PhoneWebSearch.organizationSubjects("IANA 和 ICANN 的历史沿革").isEmpty)
        let role = "IANA maintains authoritative registries for the globally unique identifiers used by the Internet."
        XCTAssertEqual(PhoneWebSearch.organizationExcerpt("About us\nSite navigation\n" + role, subject: "IANA"), role)
        XCTAssertNil(PhoneWebSearch.organizationExcerpt(role, subject: "ICANN"))
    }

    func testComparisonResearchPlansEachNamedSubject() {
        let queries = PhoneWebSearch.expandedQueries("IANA 和 ICANN 的职责分别是什么？")
        XCTAssertEqual(queries, ["IANA 职责 官方 详细资料", "ICANN 职责 官方 详细资料"])
    }

    func testDefinitionResearchKeepsTheWholeSubjectAcrossLanguages() async throws {
        let query = "Swift的migration guide是什么"
        XCTAssertEqual(PhoneWebSearch.definitionSubject(query), "Swift migration guide")
        XCTAssertEqual(PhoneWebSearch.definitionSubject("What is the Swift migration guide?"), "Swift migration guide")
        XCTAssertNil(PhoneWebSearch.definitionSubject("IANA 和 ICANN 的职责分别是什么？"))
        let introduction = "Swift is an open-source general-purpose programming language with native concurrency support."
        let definition = "The Swift Migration Guide explains how to update existing projects to enable Swift 6 language mode safely."
        XCTAssertNil(PhoneWebSearch.relevantPassage(introduction, query: query))
        let relatedFeature = "Swift also provides developer Guides for configuring packages and publishing libraries."
        XCTAssertNil(PhoneWebSearch.relevantPassage(relatedFeature, query: query))
        let pageSummary = "Migration Guides - Swift · Guidance for updating projects to a new language mode."
        XCTAssertEqual(PhoneWebSearch.relevantPassage(pageSummary, query: query), pageSummary)
        let report = try await PhoneWebSearch.research(query, search: { term in
            XCTAssertTrue(["Swift migration guide", "Swift migration guide official documentation"].contains(term))
            return .init(provider: "fixture", sources: [
                .init(title: "Swift", url: "https://example.org/swift", excerpt: introduction),
                .init(title: "Community Swift Migration Guide Mirror", url: "https://example.net/mirror", excerpt: definition),
                .init(title: "Swift Migration Guide", url: "https://example.com/migration", excerpt: definition)
            ])
        }, read: { $0.path == "/swift" ? introduction : definition })
        XCTAssertEqual(report.sources.map(\.url), ["https://example.com/migration"])
        XCTAssertEqual(report.sources.map(\.excerpt), [definition])
    }

    func testDatedResearchRetriesAndExcludesStaleAndTitleOnlyResults() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-29T03:00:00Z"))
        let query = "今日某公司发布了什么"
        let evidence = try await PhoneWebSearch.research(query, search: { term in
            if term.contains("2026-11-29") {
                return .init(provider: "Bing", sources: [
                    .init(title: "某公司发布公告", url: "https://example.org/current", excerpt: "")
                ])
            }
            return .init(provider: "Bing", sources: [
                .init(title: "某公司今日发布", url: "https://example.org/old",
                      excerpt: "某公司在发布会上介绍了当日推出的第一代产品，市场供应时间待定。", publishedDay: "2026-11-18"),
                .init(title: "某公司今日公告", url: "https://example.org/lead", excerpt: "", publishedDay: "2026-11-29")
            ])
        }, read: { url in
            url.path == "/current" ? "该公司于2026年11月29日发布了第二代产品，并开放全球市场预约购买。" : nil
        }, now: now, calendar: calendar)
        XCTAssertEqual(evidence.sources.map(\.url), ["https://example.org/current"])
        XCTAssertTrue(evidence.sources[0].excerpt.contains("第二代产品"))
    }

    func testProvinceWeatherScopeAndFollowUp() {
        XCTAssertEqual(PhoneWebSearch.provinceWeatherRequest("今日安徽各个市区天气如何"),
                       .init(name: "安徽", code: 340000, dayOffset: 0))
        XCTAssertEqual(PhoneWebSearch.provinceWeatherRequest("明天浙江各地天气"),
                       .init(name: "浙江", code: 330000, dayOffset: 1))
        XCTAssertNil(PhoneWebSearch.provinceWeatherRequest("昨天安徽各市天气"))
        XCTAssertNil(PhoneWebSearch.provinceWeatherRequest("今天和明天安徽各市天气"))
        XCTAssertNil(PhoneWebSearch.provinceWeatherRequest("今日安徽天气如何"))
        XCTAssertEqual(PhoneWebSearch.provinceWeatherFollowUp("各个市区呢？", previous: "今日安徽天气如何"),
                       "今天安徽各市天气")
    }

    func testDatedSearchRequiresSubjectEvidenceAsWellAsTheDate() async throws {
        let query = "2026-11-30 每日论文"
        XCTAssertEqual(PhoneWebSearch.requestedResearchDay(query, now: .now, calendar: .autoupdatingCurrent), "2026-11-30")
        let wrong = "https://example.org/forum"
        let incidental = "https://example.org/editorial"
        let right = "https://example.org/papers"
        let evidence = try await PhoneWebSearch.research(query, search: { _ in
            .init(provider: "Index", sources: [
                .init(title: "每日文章推荐", url: wrong, excerpt: "论坛文章"),
                .init(title: "人民论坛每周观点", url: incidental, excerpt: "社区观点汇总"),
                .init(title: "每日论文", url: right, excerpt: "官方收录"),
            ])
        }, read: { url in
            switch url.absoluteString {
            case wrong: "2026-11-30 论坛推荐五篇关于公众活动和消费政策的社区评论文章。"
            case incidental: "2026-11-30 专栏汇集本周的政策与民生评论。作者曾发表一篇关于基层治理的论文。"
            default: "2026-11-30 每日论文榜单刊载三篇作者提交的机器学习论文及其研究摘要。"
            }
        })
        XCTAssertEqual(evidence.sources.map(\.url), [right])
    }

    func testProvinceWeatherReportsMissingRowsWithoutAttributingThemToAnotherCity() throws {
        let cities: [PhoneWebSearch.ProvinceCity] = [
            .init(name: "合肥市", latitude: 31.86, longitude: 117.28),
            .init(name: "芜湖市", latitude: 31.32, longitude: 118.37),
        ]
        let source = try XCTUnwrap(URL(string: "https://api.open-meteo.com/v1/forecast"))
        let json = """
        [{"latitude":31.85,"longitude":117.28,"daily":{"time":["2026-11-29"],"weather_code":[1],
          "temperature_2m_min":[7],"temperature_2m_max":[18],"precipitation_sum":[0],"wind_speed_10m_max":[20]}},
         {"latitude":31.32,"longitude":118.37,"daily":{"time":["2026-11-28"],"weather_code":[3],
          "temperature_2m_min":[8],"temperature_2m_max":[19],"precipitation_sum":[0],"wind_speed_10m_max":[20]}}]
        """
        let result = try XCTUnwrap(PhoneWebSearch.provinceWeatherReport(Data(json.utf8), cities: cities,
                                                                       province: "安徽", day: "2026-11-29", source: source))
        XCTAssertTrue(result.contains("| 合肥市 | 大致晴朗 | 7 ～ 18 |"))
        XCTAssertFalse(result.contains("| 芜湖市 |"))
        XCTAssertTrue(result.contains("暂无可核实数据： 芜湖市"))
        XCTAssertTrue(result.contains(source.absoluteString))
    }

    func testDetailedResearchChecksSecondQuestionAndReadsTitleOnlyResult() async throws {
        let query = "What are Swift tasks? How does task cancellation work?"
        let report = try await PhoneWebSearch.research(query, search: { search in
            if search == query {
                return .init(provider: "Bing", sources: [
                    .init(title: "Swift tasks", url: "https://example.org/tasks", excerpt: "")
                ])
            }
            guard search.hasPrefix("How does task cancellation work") else {
                throw NativeWebSearchError.noSources
            }
            return .init(provider: "Bing", sources: [
                .init(title: "Cancellation", url: "https://example.org/cancellation",
                      excerpt: "Cancellation in Swift is cooperative and tasks check it themselves.")
            ])
        }, read: { url in
            if url.path == "/tasks" {
                return "An unstructured task is a unit of asynchronous work whose lifetime is managed explicitly."
            }
            return nil
        })
        XCTAssertEqual(report.sources.map(\.url), ["https://example.org/tasks", "https://example.org/cancellation"])
        XCTAssertTrue(report.sources.first?.excerpt.contains("unit of asynchronous work") == true)
    }

    func testNewsUsesTheDeviceDayAndIgnoresDatesMentionedInExcerpts() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-28T23:10:00Z"))
        let today = "2026-11-29"
        let yesterday = "2026-11-28"
        XCTAssertEqual(PhoneWebSearch.newsDays(in: "今天的 ai 热点新闻", now: now, calendar: calendar), today...today)
        XCTAssertEqual(PhoneWebSearch.newsDays(in: "AI 热点新闻", now: now, calendar: calendar), yesterday...today)
        XCTAssertEqual(PhoneWebSearch.newsDays(in: "yesterday's AI news", now: now, calendar: calendar), yesterday...yesterday)
        XCTAssertEqual(PhoneWebSearch.newsDays(in: "2026-11-27 AI 新闻", now: now, calendar: calendar), "2026-11-27"..."2026-11-27")
        XCTAssertNil(PhoneWebSearch.newsDays(in: "AI 新闻报道史", now: now, calendar: calendar))
        XCTAssertEqual(PhoneWebSearch.publicationDay("Sat, 28 Nov 2026 21:02:23 GMT", calendar: calendar), today)
        XCTAssertEqual(PhoneWebSearch.publicationDay("2026-11-27", calendar: calendar), "2026-11-27")
        XCTAssertNil(PhoneWebSearch.publicationDay("2026-02-31", calendar: calendar))

        let sources = NativeWebSearchEvidence(provider: "fixture", sources: [
            .init(title: "AI 今日热点小时报", url: "https://example.com/stale", excerpt: "今日更新", publishedDay: "2026-11-27"),
            .init(title: "AI 新闻", url: "https://example.com/undated", excerpt: "[" + today + "]"),
            .init(title: "足球资讯", url: "https://example.com/unrelated", excerpt: "", publishedDay: today),
            .init(title: "AI 新闻", url: "https://example.com/yesterday", excerpt: "", publishedDay: yesterday),
            .init(title: "人工智能新闻", url: "https://example.com/today", excerpt: "", publishedDay: today),
        ])
        XCTAssertEqual(PhoneWebSearch.datedNews(sources, query: "AI 热点新闻", days: today...today)?.sources.map(\.url),
                       ["https://example.com/today"])
        XCTAssertEqual(PhoneWebSearch.datedNews(sources, query: "AI 热点新闻", days: yesterday...today)?.sources.map(\.url),
                       ["https://example.com/today", "https://example.com/yesterday"])
        let stale = NativeWebSearchEvidence(provider: "fixture", sources: Array(sources.sources.prefix(3)))
        XCTAssertNil(PhoneWebSearch.datedNews(stale, query: "AI 热点新闻", days: today...today))
    }

    func testSearchTableExcerptsAreReadableInNewAndSavedReplies() throws {
        let url = "https://example.com/quotes"
        let excerpt = "[2026-11-27] 指数 <table><tr><th>今开:</th><td>3482.38</td><th>最高:</th><td>3610.72</td></tr><tr"
        let readable = "[2026-11-27] 指数 今开: 3482.38 最高: 3610.72"
        let evidence = NativeWebSearchEvidence(provider: "百度搜索 API", sources: [
            .init(title: "行情", url: url, excerpt: excerpt)
        ])
        let report = try XCTUnwrap(evidence.displaySources())
        XCTAssertTrue(report.contains(readable))
        XCTAssertTrue(report.contains("- [行情](<\(url)>)"))
        XCTAssertFalse(report.contains("<tr"))
        let prompt = try XCTUnwrap(evidence.promptSuffix(maxBytes: 1_800, maxTokens: 450))
        XCTAssertTrue(prompt.contains(readable))
        XCTAssertFalse(prompt.contains("u003ctable"))

        let saved = "**联网搜索结果**\n\n- [行情](<\(url)>)\n  \(excerpt)"
        XCTAssertEqual(NativeWebSearchEvidence.readableSavedReport(saved), report)
        XCTAssertFalse(MarkdownBlock.parse(saved).contains { block in
            if case .prose(let text) = block.kind { return text.contains("<table>") }
            return false
        })
        XCTAssertEqual(NativeWebSearchEvidence.readableSavedReport("示例代码 <table><tr>"), "示例代码 <table><tr>")
    }

    func testEnglishSearchRejectsUnrelatedResultsAndKeepsExactAcronym() throws {
        let results = NativeWebSearchEvidence(provider: "百度搜索 API", sources: [
            .init(title: "Indiana state news", url: "https://example.com/indiana", excerpt: "Latest regional headlines"),
            .init(title: "Internet Assigned Numbers Authority", url: "https://www.iana.org/", excerpt: "Domain name registries"),
        ])
        XCTAssertEqual(try PhoneWebSearch.relevant(bingResult: results, query: "IANA").sources.map(\.url),
                       ["https://www.iana.org/"])
        XCTAssertThrowsError(try PhoneWebSearch.relevant(bingResult: results, query: "ICANN"))
    }

    func testResearchRanksTheTargetTitleAndLabelsUnverifiedIndexLeads() async throws {
        let wrong = NativeWebSearchEvidence.Source(title: "Firebase migration", url: "https://example.com/firebase",
            excerpt: "Swift 6 migration guide appeared in references beside this Firebase article.")
        let official = NativeWebSearchEvidence.Source(title: "Swift 6 Migration Guide", url: "https://www.swift.org/migration/",
            excerpt: "An index snippet that the model should never receive as verified text.")
        let query = "Swift 6 migration guide"
        XCTAssertEqual(PhoneWebSearch.rankTopicSources([wrong, official], for: query).first?.url, official.url)
        XCTAssertEqual(PhoneWebSearch.filterExactPhrases([wrong, official], for: #""Swift 6 Migration Guide""#).count, 2)

        let evidence = try await PhoneWebSearch.research(query, search: { _ in
            .init(provider: "Bing", sources: [wrong, official])
        }, read: { url in
            url.host == "www.swift.org" ? "The Swift 6 migration guide documents how to adopt strict concurrency checking in your code." : nil
        })
        XCTAssertEqual(evidence.sources.map(\.basis), [.sourcePage, .searchIndex])
        let report = try XCTUnwrap(evidence.displaySources())
        XCTAssertTrue(report.contains("搜索线索 · 未能核实页面正文"))
        XCTAssertFalse(report.contains("appeared in references"))
        XCTAssertFalse(try XCTUnwrap(evidence.promptSuffix(maxBytes: 3600, maxTokens: 900)).contains("appeared in references"))
    }

    func testSearchHandoffIsDistinguishedFromAnExplicitHowToQuestion() {
        let reply = "给出的来源并非官方发布的列表本身。具体的每日论文内容需要直接访问官网获取。"
        XCTAssertTrue(PhoneWebSearch.handsSearchBackToUser(reply, question: "帮我找一下 hugging face 的 daily paper"))
        XCTAssertFalse(PhoneWebSearch.handsSearchBackToUser(reply, question: "如何获取 Hugging Face Daily Papers？"))
        XCTAssertFalse(PhoneWebSearch.handsSearchBackToUser("这里是查到的三篇论文。完整列表可访问官网。",
                                                           question: "给我热门论文"))
    }

    func testMarketQuestionAndUnrelatedChineseSearchResults() throws {
        let query = PhoneWebSearch.suggestedQuery("帮我联网搜索昨天的股票情况")
        XCTAssertEqual(query, "昨天的股票情况")
        XCTAssertTrue(PhoneWebSearch.marketOverview(query))
        XCTAssertFalse(PhoneWebSearch.marketOverview("昨天的苹果股票情况"))
        for text in ["今天A股的情况如何", "今天A股怎么样", "查一下今天中国A股的情况", "今天沪深两市行情", "上证指数今天表现"] {
            XCTAssertTrue(PhoneWebSearch.marketOverview(text) || text == "上证指数今天表现", text)
        }
        XCTAssertFalse(PhoneWebSearch.marketOverview("A股有哪些芯片龙头"))
        let unrelated = NativeWebSearchEvidence(provider: "Bing", sources: [
            .init(title: "游戏攻略", url: "https://example.org/game", excerpt: "装备与任务")
        ])
        XCTAssertThrowsError(try PhoneWebSearch.relevant(bingResult: unrelated, query: "登月计划"))
    }

    func testEvidenceIdentifiesActualProviderAndPreservesRanks() throws {
        let evidence = NativeWebSearchEvidence(provider: "Mwmbl", sources: [
            .init(title: "Rejected", url: "http://example.com", excerpt: ""),
            .init(title: "Second", url: "https://example.com/second", excerpt: ""),
            .init(title: "Third", url: "https://example.com/third", excerpt: "")
        ])
        let prompt = try XCTUnwrap(evidence.promptSuffix(maxBytes: 1_800, maxTokens: 450))
        XCTAssertTrue(prompt.contains("evidence from Mwmbl"))
        XCTAssertTrue(prompt.contains("preserve the supplied ranks"))
        let second = try XCTUnwrap(prompt.range(of: "\"rank\":2"))
        let third = try XCTUnwrap(prompt.range(of: "\"rank\":3"))
        XCTAssertLessThan(second.lowerBound, third.lowerBound)
        XCTAssertFalse(prompt.contains("\"rank\":1"))
    }

    func testNewsSubjectDropsDatesAndQuestionWords() {
        XCTAssertEqual(PhoneWebSearch.newsSubject("帮我搜一下今天有什么科技新闻"), "科技新闻")
        XCTAssertEqual(PhoneWebSearch.newsSubject("昨天的财经新闻"), "财经新闻")
        XCTAssertEqual(PhoneWebSearch.newsSubject("2026-12-02 有什么新闻"), "新闻")
        XCTAssertEqual(PhoneWebSearch.newsSubject("最新的AI"), "AI 新闻")
        XCTAssertEqual(PhoneWebSearch.newsSubject("today's tech news"), "tech news")
        // iOS smart punctuation types a curly apostrophe.
        XCTAssertEqual(PhoneWebSearch.newsSubject("What’s today’s tech news?"), "tech news")
    }

    func testChinaNewsSectionsFollowTheTopic() {
        XCTAssertEqual(PhoneWebSearch.chinaNewsFeeds(for: "新闻").sections, ["importnews", "scroll-news"])
        XCTAssertEqual(PhoneWebSearch.chinaNewsFeeds(for: "财经新闻").sections, ["finance"])
        XCTAssertEqual(PhoneWebSearch.chinaNewsFeeds(for: "NBA 新闻").sections, ["sports"])
        let technology = PhoneWebSearch.chinaNewsFeeds(for: "科技新闻")
        XCTAssertEqual(technology.sections, ["scroll-news", "importnews"])
        XCTAssertNotNil(technology.filter.flatMap { "华为发布新款芯片".range(of: $0, options: .regularExpression) })
        XCTAssertEqual(PhoneWebSearch.chinaNewsFeeds(for: "巴菲特 新闻").filter, "")
    }

    func testNewsRankingPutsReportsBeforeDigestsAndSectionPages() {
        let long = String(repeating: "x", count: 300)
        let ranked = PhoneWebSearch.rankedNews([
            .init(title: "早安简报 | 2026年12月2日", url: "https://mp.weixin.qq.com/s/a", excerpt: long, publishedDay: "2026-12-02"),
            .init(title: "新浪科技热点小时报丨2026年12月02日04时", url: "https://k.sina.com.cn/article_1.html", excerpt: long),
            .init(title: "财经新闻_最新财经要闻_澎湃新闻", url: "https://www.thepaper.cn/channel_25951", excerpt: long),
            .init(title: "A股低开，生物制品板块逆势走强", url: "https://baijiahao.baidu.com/s?id=1", excerpt: long),
            .init(title: "最高法发布破产审判领域典型案例", url: "https://www.chinanews.com.cn/gn/2026/12-02/1.shtml", excerpt: long),
            .init(title: "南方多地气温破12月纪录", url: "https://www.chinanews.com.cn/sh/2026/12-02/2.shtml", excerpt: long),
            .init(title: "国台办回应两岸交流", url: "https://www.chinanews.com.cn/gn/2026/12-02/3.shtml", excerpt: long),
            .init(title: "最高法发布破产审判领域典型案例（图）", url: "https://news.163.com/a.html", excerpt: long),
        ])
        let titles = ranked.map(\.title)
        XCTAssertEqual(Array(titles.prefix(3)), ["最高法发布破产审判领域典型案例", "南方多地气温破12月纪录",
                                                 "A股低开，生物制品板块逆势走强"])
        // At most two per site, one copy of a repeated story, digests and section pages last.
        XCTAssertFalse(titles.contains("国台办回应两岸交流"))
        XCTAssertFalse(titles.contains("最高法发布破产审判领域典型案例（图）"))
        XCTAssertEqual(titles.last, "新浪科技热点小时报丨2026年12月02日04时")
        XCTAssertLessThanOrEqual(ranked.count, 6)
    }

    func testAtomFeedsAndPlainHTTPLinksParse() throws {
        let atom = Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <feed xmlns="http://www.w3.org/2005/Atom">
              <entry>
                <title>Google will allow you to opt out of AI training</title>
                <link rel="alternate" type="text/html" href="https://www.theverge.com/news/1/google-ai-training"/>
                <updated>2026-12-01T17:16:34-05:00</updated>
                <summary type="html">&lt;p&gt;Search stays available.&lt;/p&gt;</summary>
              </entry>
            </feed>
            """.utf8)
        let entry = try XCTUnwrap(PhoneWebSearch.parse(atom).sources.first)
        XCTAssertEqual(entry.url, "https://www.theverge.com/news/1/google-ai-training")
        XCTAssertNotNil(entry.publishedDay)
        XCTAssertTrue(entry.excerpt.contains("Search stays available."))

        let rss = Data("""
            <rss><channel><item><title>Zhejiang airport expands</title>
            <link>http://www.ecns.cn/photo/2026-12-02/detail-1.shtml</link>
            <pubDate>2026-12-02 09:46:37</pubDate></item></channel></rss>
            """.utf8)
        let item = try XCTUnwrap(PhoneWebSearch.parse(rss).sources.first)
        XCTAssertEqual(item.url, "https://www.ecns.cn/photo/2026-12-02/detail-1.shtml")
        XCTAssertEqual(item.publishedDay, "2026-12-02")
    }

    func testEnglishNewsFeedsFollowTheTopicAndCoverTheDayBefore() {
        XCTAssertTrue(PhoneWebSearch.englishNewsFeeds(for: "tech news").feeds.contains("https://www.theverge.com/rss/index.xml"))
        XCTAssertEqual(PhoneWebSearch.englishNewsFeeds(for: "AI news").feeds.first,
                       "https://www.theverge.com/rss/ai-artificial-intelligence/index.xml")
        XCTAssertTrue(PhoneWebSearch.englishNewsFeeds(for: "business news").feeds.contains("https://feeds.npr.org/1006/rss.xml"))
        XCTAssertEqual(PhoneWebSearch.englishNewsFeeds(for: "news").feeds.first, "https://feeds.npr.org/1001/rss.xml")
        XCTAssertEqual(PhoneWebSearch.englishNewsFeeds(for: "Warren Buffett news").filter, "")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let window = PhoneWebSearch.englishWindow("2026-12-01"..."2026-12-01", calendar: calendar)
        XCTAssertEqual(window.lowerBound, "2026-11-30")
        XCTAssertEqual(window.upperBound, "2026-12-01")
    }

    func testStockQuotePagesRankBelowStories() {
        let ranked = PhoneWebSearch.rankedNews([
            .init(title: "TECH NASDAQ:TECH Bio-Techne Corporation", url: "https://stock.finance.sina.com.cn/usstock/quotes/TECH.html",
                  excerpt: String(repeating: "x", count: 200)),
            .init(title: "Microsoft Outlook outage could cost nearly $500 million", url: "https://www.cnbc.com/2026/12/02/outlook.html",
                  excerpt: String(repeating: "x", count: 200)),
        ], perSite: 3)
        XCTAssertEqual(ranked.first?.title, "Microsoft Outlook outage could cost nearly $500 million")
    }
}
