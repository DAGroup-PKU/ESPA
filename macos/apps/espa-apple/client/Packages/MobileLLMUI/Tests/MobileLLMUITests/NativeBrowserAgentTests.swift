// SPDX-License-Identifier: MIT

import DAPACore
import XCTest
@testable import MobileLLMUI

@MainActor
final class NativeBrowserAgentTests: XCTestCase {
    func testA9TaskSearchAndBrowsingStaySeparateAcrossRetries() {
        func access(_ prompt: String, enabled: Bool = true, supported: Bool = true,
                    files: Bool = false) -> NativeTaskWebAccess {
            NativeTaskWebAccess(prompt: prompt, enabled: enabled, supported: supported, hasAttachments: files)
        }
        for prompt in ["联网搜索公开资料", "搜索官网的发行说明", "最新的科技新闻", "Search the web for astronomy",
                       "仅搜索 https://report.invalid ，不要打开网页", "Search only for https://report.invalid"] {
            let scope = access(prompt)
            XCTAssertEqual(scope.search, true, prompt)
            XCTAssertFalse(scope.browse, prompt)
            XCTAssertTrue(scope.permitsRetry(search: true, browse: nil))
            XCTAssertFalse(scope.permitsRetry(search: true, browse: true))
        }
        let url = "打开 https://report.invalid/page"
        for prompt in [url, "打开官网并核对版本", "请阅读网页", "Browse the web for release notes"] {
            let scope = access(prompt)
            XCTAssertTrue(scope.browse, prompt)
            XCTAssertTrue(scope.permitsRetry(search: true, browse: true))
            XCTAssertFalse(scope.permitsRetry(search: nil, browse: true))
        }
        for scope in [access(url, enabled: false), access(url, supported: false), access(url, files: true),
                      access("打开官网，查看我的邮箱"), access("打开网页，我的密码是 Expo-ABC-123"),
                      access("不要联网，打开官网"), access("查我的邮箱"), access("不要搜索，请勿打开网页"),
                      access("Do not search the web. https://report.invalid")] {
            XCTAssertFalse(scope.search == true || scope.browse)
            XCTAssertFalse(scope.permitsRetry(search: true, browse: true))
            XCTAssertFalse(scope.permitsRetry(search: true, browse: nil))
            XCTAssertTrue(scope.permitsRetry(search: false, browse: nil))
        }
        XCTAssertEqual(NativeAccountTask.recognize("打开 Mac 上的腾讯会议"), .openApp)
    }

    func testA9SearchTermsAndNegativeInstructionsCannotAuthorizeNavigation() {
        func access(_ prompt: String) -> NativeTaskWebAccess {
            NativeTaskWebAccess(prompt: prompt, enabled: true, supported: true, hasAttachments: false)
        }
        for text in [
            "联网搜索发布说明，不要点开网页 https://report.invalid",
            "Search for astronomy. Don't open the website.",
            "Search for https://report.invalid but don't visit the site.",
            "搜索 https://report.invalid",
            "Search for https://report.invalid and return the title.",
            "Search for astronomy. Do not navigate to the site.",
            "Search for astronomy without opening the webpage.",
            "Search for astronomy. Don’t read the page.",
            "请搜索 https://report.invalid，不需要打开网页。",
            "在 https://report.invalid 检索结果，别去访问网站。",
            "搜索“打开网页”",
            "搜索当前网页的站点名称",
            "搜索 https://report.invalid/open/the/site",
        ] {
            let result = access(text)
            XCTAssertEqual(result.search, true, text)
            XCTAssertFalse(result.browse, text)
            XCTAssertFalse(result.permitsRetry(search: true, browse: true), text)
        }
        for text in ["搜索新闻，并打开官网核实", "搜索并点开网页 https://report.invalid",
                     "Search for astronomy, then open the website.", "Search for and visit https://report.invalid",
                     "Read https://report.invalid and summarize the page."] {
            XCTAssertTrue(access(text).browse, text)
        }
    }

    func testA9OfflineAndExplicitBrowserActionsPreserveWorkspaceBoundaries() throws {
        func access(_ prompt: String) -> NativeTaskWebAccess {
            NativeTaskWebAccess(prompt: prompt, enabled: true, supported: true, hasAttachments: false)
        }
        for prompt in ["不用搜索", "请不要使用联网工具", "离线回答，查一查天气", "请不要使用互联网",
                       "不要网页搜索", "不允许上网。查一查天气。", "请不要查，仅读下文", "无需联网",
                       "do not use the internet", "Please answer offline.", "Please don't use any web tools",
                       "帮我打开官网，查看我的邮箱", "请打开 Mac 上的腾讯会议", "请打开收件箱"] {
            let result = access(prompt)
            XCTAssertEqual(result.search, false, prompt)
            XCTAssertFalse(result.browse, prompt)
        }
        for prompt in ["请打开官网", "请打开网页", "帮我打开官网", "打开链接", "打开当前页面",
                       "请帮我打开 https://report.invalid", "请阅读网页", "检索案例后打开网页",
                       "仅打开 https://report.invalid，不用搜索", "打开 https://report.invalid，不要搜索或重试",
                       "不用搜索，请打开 https://report.invalid", "Only open https://report.invalid. Do not search."] {
            XCTAssertTrue(access(prompt).browse, prompt)
        }
        for prompt in ["仅打开 https://report.invalid，不用联网", "打开 https://report.invalid，离线回答",
                       "只打开 https://report.invalid，不联网", "不上网，打开 https://report.invalid",
                       "不要搜索 https://report.invalid", "Do not search for https://report.invalid"] {
            XCTAssertEqual(access(prompt).search, false, prompt)
        }
        XCTAssertEqual(NativeAccountTask.recognize("请打开 Mac 上的腾讯会议"), .openApp)
        XCTAssertEqual(NativeAccountTask.recognize("查明日机票"), .flightSearch)

        let flight = try XCTUnwrap(FlightWorkspaceSearch(departureCity: "上海", arrivalCity: "北京",
            departureDate: Date(timeIntervalSinceNow: 86_400), adults: 1, children: 0, infants: 0))
        let selection = try XCTUnwrap(FlightWorkspaceSelection(search: flight, flightNumber: "FM1234",
                                                               cabin: .economy, reviewedTotalCNY: ""))
        let prompt = "从 \(FlightWorkspaceSearch.operatorPage.absoluteString) 查询携程国内机票。使用页面控件核对航线、日期和人数。"
        for text in [flight.taskDraft, selection.taskDraft, prompt + "用户的指令：查明日上海北京机票",
                     prompt + "用户的指令：预订明日上海北京机票"] {
            XCTAssertTrue(access(text).browse, text)
            XCTAssertFalse(access(text + "。不要联网").browse)
        }
    }

    func testSearchModeAcceptsBareKeywordsAndExplicitPublicAddresses() {
        XCTAssertTrue(NativeBrowserIntent.permitsPublicLookup("Hugging Face"))
        XCTAssertFalse(NativeBrowserIntent.isRequested("Hugging Face"))
        XCTAssertEqual(NativeBrowserIntent.requestedWebURLs(in: "打开 huggingface.co").first?.host, "huggingface.co")
        XCTAssertEqual(NativeBrowserIntent.requestedWebURLs(in: "查看 http://example.com/").first?.scheme, "http")
        XCTAssertTrue(NativeBrowserIntent.requestedWebURLs(in: "http://127.0.0.1").isEmpty)
        XCTAssertTrue(NativeBrowserIntent.requestedWebURLs(in: "https://user:secret@example.com").isEmpty)
        XCTAssertFalse(NativeBrowserIntent.permitsPublicLookup("不要联网，告诉我 Hugging Face 是什么"))
        XCTAssertFalse(NativeBrowserIntent.permitsPublicLookup("查我的邮箱"))
    }

    func testAccountRequestsKeepTheirSourceWhenSearchIsEnabled() {
        for input in ["今日邮箱总结", "把昨天收到的邮件汇总一下", "未读邮件有几封？",
                      "Inbox summary for today", "Show the latest mail in my Gmail inbox"] {
            XCTAssertEqual(NativeAccountTask.recognize(input), .mailRead, input)
            XCTAssertFalse(NativeBrowserIntent.permitsPublicLookup(input), input)
        }
        for input in ["查看今天的待办列表", "Show today's calendar", "查找聊天记录"] {
            XCTAssertFalse(NativeBrowserIntent.permitsPublicLookup(input), input)
        }
        for input in ["查 Gmail 服务状态", "搜索邮件营销案例", "搜索北京大学最新公告", "打开 https://example.org/inbox"] {
            XCTAssertNil(NativeAccountTask.recognize(input), input)
            XCTAssertTrue(NativeBrowserIntent.permitsPublicLookup(input), input)
        }
    }

    func testMailReadDateRetainsTheRequestedLocalDay() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-30T16:15:00Z"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        XCTAssertEqual(NativeAccountTask.mailReadDay(in: "今日邮箱总结", now: now, calendar: calendar), "2026-12-01")
        XCTAssertEqual(NativeAccountTask.mailReadDay(in: "昨天收到的邮件", now: now, calendar: calendar), "2026-11-30")
        XCTAssertEqual(NativeAccountTask.mailReadDay(in: "2026-11-28 的邮件", now: now, calendar: calendar), "2026-11-28")
        XCTAssertNil(NativeAccountTask.mailReadDay(in: "最近的邮件", now: now, calendar: calendar))
    }

    func testNamedHeadlinesUseThePublishersHomepageAndBaiduKeepsTheSearchTopic() {
        XCTAssertEqual(NativeBrowserIntent.newsHomepage(for: "BBC 今天的头条")?.absoluteString, "https://www.bbc.com/news")
        XCTAssertEqual(NativeBrowserIntent.newsHomepage(for: "BBC 今天有什么新闻")?.absoluteString, "https://www.bbc.com/news")
        XCTAssertNil(NativeBrowserIntent.newsHomepage(for: "BBC 对英国预算的最新报道"))
        XCTAssertEqual(PhoneWebSearch.suggestedQuery("百度搜国家图书馆怎么去"), "国家图书馆 地址 交通")
        XCTAssertEqual(PhoneWebSearch.gitHubRepositoryName("GitHub 上 Transformers 是做什么的？"), "Transformers")
        XCTAssertEqual(PhoneWebSearch.gitHubRepositoryName("GitHub huggingface/transformers"), "huggingface/transformers")
        XCTAssertNil(PhoneWebSearch.gitHubRepositoryName("GitHub 上有什么新闻？"))
        let body = "中国国家图书馆馆藏目录和在线服务\n地址：北京市海淀区中关村南大街33号\n地铁4号线、9号线、16号线到国家图书馆站"
        let directions = PhoneWebSearch.relevantPassage(body, query: "国家图书馆 地址 交通")
        XCTAssertTrue(directions?.contains("中关村南大街33号") == true)
        XCTAssertTrue(directions?.contains("地铁4号线") == true)
        XCTAssertFalse(directions?.contains("馆藏目录") == true)
    }

    func testNBAScoreRequestsAreRoutedToLiveSportsData() {
        XCTAssertTrue(NativeBrowserIntent.isRequested("告诉我今天的nba结果"))
        XCTAssertEqual(PhoneWebSearch.nbaScoreDay("告诉我今天的nba结果"), 0)
        XCTAssertEqual(PhoneWebSearch.nbaScoreDay("昨天NBA比分"), -1)
        XCTAssertEqual(PhoneWebSearch.nbaScoreDay("告诉我今天nba湖人队比赛情况"), 0)
        XCTAssertEqual(PhoneWebSearch.nbaScoreTeam("告诉我今天nba湖人队比赛情况"), "LAL")
        XCTAssertEqual(PhoneWebSearch.nbaScoreDay("Lakers NBA scores today"), 0)
        XCTAssertEqual(PhoneWebSearch.nbaScoreTeam("Lakers NBA scores today"), "LAL")
        XCTAssertNil(PhoneWebSearch.nbaScoreTeam("NBA scores today"))
        XCTAssertEqual(PhoneWebSearch.nbaScoreDay("Tell me today's NBA results"), 0)
        XCTAssertNil(PhoneWebSearch.nbaScoreDay("介绍一下 NBA 季后赛赛制"))
        XCTAssertNil(PhoneWebSearch.nbaScoreDay("告诉我今天的 NBA 结果，再分析球队表现"))
    }

    func testCurrentPageSummaryIntentIsDetected() {
        XCTAssertTrue(NativeBrowserIntent.refersToCurrentPage("帮我看看刚才打开的网页讲了什么"))
        XCTAssertTrue(NativeBrowserIntent.refersToCurrentPage("总结当前页面"))
        XCTAssertTrue(NativeBrowserIntent.refersToCurrentPage("这个网页写了什么"))
        XCTAssertTrue(NativeBrowserIntent.refersToCurrentPage("Summarize this page"))
        XCTAssertTrue(NativeBrowserIntent.isRequested("这个网页写了什么"))

        // Explicit market overview or search should not hijack to current page
        XCTAssertTrue(PhoneWebSearch.marketOverview("帮我找一下今天的股市行情"))
        XCTAssertTrue(PhoneWebSearch.marketOverview("帮我查询今天的股市行情"))
        XCTAssertTrue(NativeBrowserIntent.needsLiveSearch("今日新闻头条是什么？"))
        XCTAssertTrue(NativeBrowserIntent.isRequested("今日新闻头条是什么？"))
        XCTAssertTrue(NativeBrowserIntent.isRequested("今天上海天气怎么样"))
        XCTAssertTrue(NativeBrowserIntent.isRequested("What are today's top news headlines?"))
        XCTAssertTrue(NativeBrowserIntent.isRequested("帮我搜黄仁勋"))
        XCTAssertTrue(NativeBrowserIntent.isRequested("Search for IANA"))
        XCTAssertTrue(NativeBrowserIntent.isRequested("Look up IANA"))
        XCTAssertTrue(NativeBrowserIntent.isRequested("请到网上核对 Swift 的迁移文档"))
        XCTAssertTrue(NativeBrowserIntent.isRequested("Please check online for IANA"))
        XCTAssertEqual(PhoneWebSearch.suggestedQuery("请到网上核对 Swift 的迁移文档"), "Swift 的迁移文档")
        XCTAssertEqual(PhoneWebSearch.suggestedQuery("Please check online for IANA"), "IANA")
        XCTAssertEqual(PhoneWebSearch.suggestedQuery("Search for IANA"), "IANA")
        XCTAssertEqual(PhoneWebSearch.suggestedQuery("Look up IANA"), "IANA")
        XCTAssertTrue(NativeBrowserIntent.needsLiveSearch("黄仁勋最近出啥事儿了"))
        XCTAssertEqual(PhoneWebSearch.suggestedQuery("帮我搜黄仁勋"), "黄仁勋")
        XCTAssertFalse(NativeBrowserIntent.needsLiveSearch("写一首关于秋天的诗"))
        XCTAssertFalse(NativeBrowserIntent.isRequested("写一首关于秋天的诗"))
        XCTAssertFalse(NativeBrowserIntent.refersToCurrentPage("帮我找一下今天的股市行情"))
        XCTAssertFalse(NativeBrowserIntent.refersToCurrentPage("帮我搜索苹果最新财报"))
    }

    func testAddressOnlyFollowsWhatTheUserTyped() {
        let page = "https://k.sina.com.cn/article_3.html"
        XCTAssertTrue(NativeBrowserAgent(conversationID: UUID(), request: page).addressOnly)
        XCTAssertTrue(NativeBrowserAgent(conversationID: UUID(), request: page, typed: page).addressOnly)
        // A follow-up resolved to the page an earlier answer cited still gets a written answer.
        XCTAssertFalse(NativeBrowserAgent(conversationID: UUID(), request: page,
                                          typed: "第三条详细说说，原文是哪里的？").addressOnly)
    }

    func testSearchSourcesRemainResolvableAcrossNavigations() {
        let agent = NativeBrowserAgent(conversationID: UUID(), request: "帮我找一下今天的股市行情")
        let evidence = NativeWebSearchEvidence(
            provider: "test",
            sources: [
                .init(title: "Source One", url: "https://example.com/one", excerpt: "One"),
                .init(title: "Source Two", url: "https://example.org/two", excerpt: "Two"),
            ]
        )
        _ = agent.register(evidence)
        XCTAssertEqual(agent.resolveOpenTarget("source1")?.absoluteString, "https://example.com/one")
        XCTAssertEqual(agent.resolveOpenTarget("source2")?.absoluteString, "https://example.org/two")
        XCTAssertTrue(agent.searchResultReport?.contains("https://example.com/one") == true)
        XCTAssertTrue(agent.searchResultReport?.contains("Source Two") == true)
    }

    func testAnswerLinksOnlyToSourcesIncludedInModelEvidence() {
        let agent = NativeBrowserAgent(conversationID: UUID(), request: "查一下")
        _ = agent.register(.init(provider: "Bing", sources: [
            .init(title: "First", url: "https://example.com/one", excerpt: "One"),
            .init(title: "Second", url: "https://example.org/two", excerpt: "Two")
        ]))
        let answer = agent.answerWithCitations("Known [1]. Unsupported [2].", evidence: #"{"url":"https://example.com/one"}"#)
        XCTAssertEqual(answer, "Known [1]. Unsupported.\n\n来源：[1](<https://example.com/one>)")
    }

    func testMessageFailureReasonRoundTripsThroughCodable() throws {
        let original = Message(
            role: .assistant,
            answer: "",
            emptyOutcome: .failed,
            failureReason: "Mac 模型无法处理这次聊天内容。请检查草稿或切换模型。"
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(Message.self, from: data)
        XCTAssertEqual(decoded.emptyOutcome, .failed)
        XCTAssertEqual(decoded.failureReason, original.failureReason)
    }
}
