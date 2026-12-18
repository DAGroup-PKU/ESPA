// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import XCTest
@testable import MobileLLMUI

@MainActor
final class NativeBrowserAgentTests: XCTestCase {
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
