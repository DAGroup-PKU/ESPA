// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import XCTest
@testable import MobileLLMUI

final class HuggingFacePapersTests: XCTestCase {
    private static let now = ISO8601DateFormatter().date(from: "2026-11-29T23:05:00Z")!
    private static let day = "2026-11-30"

    private func request(_ query: String) throws -> HuggingFacePapers.Request {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        return try XCTUnwrap(HuggingFacePapers.Request(query, now: Self.now, calendar: calendar))
    }

    func testScreenshotQueryUsesOfficialFeedAndOrdersTheRequestedDayByVotes() async throws {
        let request = try request("列出 11-30 的 hugging face daily paper")
        XCTAssertEqual(request.day, Self.day)
        XCTAssertEqual(request.limit, 3)
        let result = try await HuggingFacePapers.answer(request) { url in
            XCTAssertEqual(url.host, "huggingface.co")
            XCTAssertEqual(url.path, "/api/daily_papers")
            XCTAssertEqual(url.queryItems, [.init(name: "date", value: Self.day)])
            return Data("""
                [
                  {"title":"Second paper","summary":"A passage from the authors.","publishedAt":"2026-11-24",
                   "paper":{"id":"2611.24578","upvotes":17,"submittedOnDailyAt":"2026-11-30T00:00:00Z"}},
                  {"title":"Older issue","paper":{"id":"2611.35000","upvotes":100,"submittedOnDailyAt":"2026-11-27T00:00:00Z"}},
                  {"title":"First paper",
                   "paper":{"id":"2611.35081","upvotes":25,"submittedOnDailyAt":"2026-11-30T00:00:00Z","ai_summary":"This is a source summary."}},
                  {"title":"First paper again","paper":{"id":"2611.35081","upvotes":25,"submittedOnDailyAt":"2026-11-30T00:00:00Z"}}
                ]
                """.utf8)
        }
        XCTAssertNil(result.mirror)
        XCTAssertFalse(result.failed)
        XCTAssertTrue(result.text.contains("Hugging Face 每日论文 · 2026-11-30"))
        XCTAssertTrue(result.text.contains("1. [First paper](https://huggingface.co/papers/2611.35081) · 25 赞"))
        XCTAssertTrue(result.text.contains("2. [Second paper](https://huggingface.co/papers/2611.24578) · 17 赞"))
        XCTAssertTrue(result.text.contains("https://huggingface.co/papers/date/2026-11-30"))
        XCTAssertFalse(result.text.contains("Older issue"))
        XCTAssertFalse(result.text.contains("First paper again"))
    }

    func testDatedMirrorOnlyFollowsTransportFailureAndReportsItsProvenance() async throws {
        let request = try request("HF 11/27 daily papers top 2 with titles and links")
        let report = try await HuggingFacePapers.answer(request) { url in
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.path, "/api/daily_papers")
            XCTAssertEqual(url.queryItems, [.init(name: "date", value: "2026-11-27")])
            if url.host == "huggingface.co" { throw URLError(.timedOut) }
            XCTAssertEqual(url.host, "hf-mirror.com")
            return Data("""
                [{"title":"Exact issue","paper":{"id":"2611.34051","upvotes":147,"submittedOnDailyAt":"2026-11-27T00:00:00Z"}},
                 {"title":"Stale issue","paper":{"id":"2611.35081","upvotes":200,"submittedOnDailyAt":"2026-11-30T00:00:00Z"}}]
                """.utf8)
        }
        XCTAssertEqual(report.mirror, "hf-mirror.com")
        XCTAssertFalse(report.failed)
        XCTAssertTrue(report.text.contains("Read via HF Mirror"))
        XCTAssertTrue(report.text.contains("https://huggingface.co/papers/2611.34051"))
        XCTAssertTrue(report.text.contains("https://hf-mirror.com/papers/date/2026-11-27"))
        XCTAssertFalse(report.text.contains("Stale issue"))

        let rejected = try await HuggingFacePapers.answer(request) { url in
            XCTAssertEqual(url.host, "huggingface.co")
            throw PhoneWebSearch.PublicHTTPStatus(code: 400)
        }
        XCTAssertTrue(rejected.failed)
        XCTAssertNil(rejected.mirror)
    }

    func testInterpretationIsSharedAcrossDateFormsAndInvalidDaysMakeNoRequests() async throws {
        for text in ["11-30", "11/30", "2026/11/30", "11月30号", "2026年11月30日", "today"] {
            let request = try request("列出 \(text) 的 Hugging Face dailynpaper 前两篇")
            XCTAssertEqual(request.day, Self.day, text)
            XCTAssertEqual(request.limit, 2, text)
            XCTAssertFalse(request.invalidDate, text)
        }
        XCTAssertEqual(try request("Hugging Face daily papers from the day before yesterday").day, "2026-11-28")
        for text in ["2-30", "2026-11-31", "11-27 和 11-30"] {
            let request = try request("列出 \(text) 的 Hugging Face daily papers")
            XCTAssertTrue(request.invalidDate)
            let report = try await HuggingFacePapers.answer(request) { _ in
                XCTFail("An invalid or conflicting issue date must not be sent")
                return Data()
            }
            XCTAssertTrue(report.failed)
            XCTAssertTrue(report.text.contains("有效日期"))
        }
    }

    func testEmptyExplicitDateDoesNotReturnAnotherDayAndOutageDoesNotInventPapers() async throws {
        let yesterday = try request("Hugging Face 昨日 Daily Papers 前五篇")
        XCTAssertEqual(yesterday.limit, 5)
        let empty = try await HuggingFacePapers.answer(yesterday) { url in
            XCTAssertEqual(url.queryItems, [.init(name: "date", value: "2026-11-29")])
            return Data("[]".utf8)
        }
        XCTAssertTrue(empty.text.contains("2026-11-29"))
        XCTAssertFalse(empty.text.contains("最近一期"))
        XCTAssertFalse(empty.failed)
        let failed = try await HuggingFacePapers.answer(yesterday) { _ in throw URLError(.timedOut) }
        XCTAssertTrue(failed.failed)
        XCTAssertTrue(failed.text.contains("暂时无法核实"))
        XCTAssertTrue(failed.text.contains("https://huggingface.co/papers/date/2026-11-29"))
    }

    func testLatestAvailableDateIsVerifiedAndDisclosed() async throws {
        let request = try request("Hugging Face 最新 Daily Papers")
        let answer = try await HuggingFacePapers.answer(request) { url in
            if url.queryItems?.first == .init(name: "date", value: Self.day) { return Data("[]".utf8) }
            let previous: String = """
                [{"title":"Previous issue","paper":{"id":"2611.24578","upvotes":17,"submittedOnDailyAt":"2026-11-27T00:00:00Z"}}]
                """
            XCTAssertTrue(url.queryItems == [.init(name: "limit", value: "25")]
                          || url.queryItems == [.init(name: "date", value: "2026-11-27")])
            return Data(previous.utf8)
        }
        XCTAssertTrue(answer.text.contains("2026-11-30 暂未列出论文"))
        XCTAssertTrue(answer.text.contains("官方完整榜单](https://huggingface.co/papers/date/2026-11-27)"))
    }

    func testPublisherDateBoundaryDistinguishesTodayLatestAndExactDate() async throws {
        let latest = try request("Hugging Face 最新论文")
        let today = try request("Hugging Face 今日论文")
        let exact = try request("2026-11-30 每日huggingface论文")
        let download: HuggingFacePapers.Download = { url in
            if url.queryItems == [.init(name: "date", value: Self.day)] {
                throw PhoneWebSearch.PublicHTTPStatus(code: 400)
            }
            return Data("""
                [{"title":"Previous issue","paper":{"id":"2611.24578","upvotes":17,"submittedOnDailyAt":"2026-11-27T00:00:00Z"}}]
                """.utf8)
        }
        let mostRecent = try await HuggingFacePapers.answer(latest, download: download)
        XCTAssertTrue(mostRecent.text.contains("每日论文 · 2026-11-27"))
        XCTAssertTrue(mostRecent.text.contains("Previous issue"))
        // Today's issue is not out yet: the latest one is listed, labelled with its own date.
        let todays = try await HuggingFacePapers.answer(today, download: download)
        XCTAssertTrue(todays.text.hasPrefix("2026-11-30 暂未列出论文。以下是最近一期。"))
        XCTAssertTrue(todays.text.contains("每日论文 · 2026-11-27"))
        XCTAssertTrue(todays.text.contains("Previous issue"))
        XCTAssertTrue(todays.text.contains("https://huggingface.co/papers/date/2026-11-27"))
        let exactAnswer = try await HuggingFacePapers.answer(exact) { url in
            XCTAssertEqual(url.queryItems, [.init(name: "date", value: Self.day)])
            return try await download(url)
        }
        XCTAssertFalse(exactAnswer.text.contains("2026-11-27"))
    }

    func testFollowUpKeepsThePublicationSourceOnlyWhenTheConversationEstablishedIt() throws {
        let text = "2026-11-30 每日论文"
        let query = try XCTUnwrap(HuggingFacePapers.contextualQuery(text, previous: "huggingface今日论文"))
        XCTAssertEqual(try request(query).day, Self.day)
        XCTAssertNil(HuggingFacePapers.contextualQuery(text, previous: "arXiv 今日论文"))
    }

    func testOfficialListingURLAndChineseRankUseTheRequestedDateAndLimit() async throws {
        let ranking = try request("https://huggingface.co/papers 的今日前十名")
        XCTAssertEqual(ranking.day, Self.day)
        XCTAssertEqual(ranking.limit, 10)
        XCTAssertFalse(ranking.landingOnly)
        XCTAssertFalse(ranking.allowsLatestAvailable)
        XCTAssertFalse(ranking.english)
        XCTAssertEqual(try request("查一下今日 Hugging Face Papers 排名前十的文章").limit, 10)
        let url = try request("https://huggingface.co/papers/date/2026-11-27")
        XCTAssertEqual(url.day, "2026-11-27")
        XCTAssertFalse(url.landingOnly)
        XCTAssertFalse(url.allowsLatestAvailable)
        XCTAssertNil(HuggingFacePapers.Request("https://huggingface.co/papers/2611.35081"))
        XCTAssertNil(HuggingFacePapers.Request("https://huggingface.co.evil.example/papers 的今日前十名"))
        XCTAssertNil(HuggingFacePapers.Request("https://huggingface.co/papers 有关蒸馏的论文"))
    }

    func testConversationalDailyPapersQueriesUseTheOfficialDatedList() throws {
        for query in [
            "huggingface今日论文如何",
            "告诉我今日huggingface的daily papers",
            "今天 HF 上有啥论文值得一看？",
            "Tell me today's Hugging Face papers",
            "How are today's Hugging Face papers?",
        ] {
            let papers = try request(query)
            XCTAssertEqual(papers.day, Self.day, query)
            XCTAssertEqual(papers.limit, 3, query)
            XCTAssertFalse(papers.landingOnly, query)
            XCTAssertFalse(papers.allowsLatestAvailable, query)
        }
        XCTAssertFalse(try request("Hugging Face 每日论文官网上有哪些文章？").landingOnly)
        XCTAssertNil(HuggingFacePapers.Request("告诉我如何提交论文到 Hugging Face Daily Papers"))
        XCTAssertNil(HuggingFacePapers.Request("说说 HF 今天有哪些机器人论文"))
    }

    func testMisspelledCollectionKeepsDateLimitAndRequestedFields() throws {
        let query = "帮我搜 hugging face 的 dailynpaper，列出 2026-11-30 官网排名前 3 篇的标题和链接。"
        let ranking = try request(query)
        XCTAssertEqual(ranking.day, Self.day)
        XCTAssertEqual(ranking.limit, 3)
        XCTAssertEqual(ranking.period, .exact)
        XCTAssertFalse(ranking.includesSummary)
        XCTAssertFalse(ranking.landingOnly)
        XCTAssertFalse(ranking.english)
        XCTAssertTrue(try request("Hugging Face daliy papers top 2 with titles and summaries").includesSummary)
        XCTAssertNil(HuggingFacePapers.Request("查一下其他网站的 dailynpaper 前 3 篇"))
        XCTAssertNil(HuggingFacePapers.Request("Hugging Face dailynpaper 上有关蒸馏的论文标题和链接"))
    }

    func testOfficialLinkAndNoUnrequestedTopicOrInstructionRouting() async throws {
        let request = try request("帮我找一下 Hugging Face Daily Papers 的官网链接")
        let answer = try await HuggingFacePapers.answer(request) { _ in
            XCTFail("The official landing address is sufficient")
            return Data()
        }
        XCTAssertTrue(answer.text.contains("https://huggingface.co/papers"))
        XCTAssertNil(HuggingFacePapers.Request("怎么把论文提交到 Hugging Face Daily Papers？"))
        XCTAssertNil(HuggingFacePapers.Request("Hugging Face Daily Papers 上有关蒸馏的论文"))
        XCTAssertNil(HuggingFacePapers.Request("Hugging Face 最近有什么新闻？"))
    }

    func testEverydayPhrasingsReachTheDailyPapersListing() throws {
        for text in ["今日hugging face 的daily paper是什么", "hugging face今天的论文是哪些", "今天HF上有什么新论文",
                     "推荐几篇今天hugging face的daily paper", "介绍一下今天的hugging face daily papers",
                     "hugging face daily paper今天更新了吗", "hugging face 今日论文都是什么内容",
                     "帮我总结一下今天hugging face的论文", "HF daily paper 今天的是啥",
                     "what's on hugging face daily papers today", "What are today’s Hugging Face daily papers?"] {
            XCTAssertEqual(HuggingFacePapers.Request(text)?.period, .today, text)
        }
        // A topic or a different question still goes to ordinary search.
        XCTAssertNil(HuggingFacePapers.Request("hugging face上关于强化学习的论文"))
        XCTAssertNil(HuggingFacePapers.Request("hugging face daily paper 怎么提交"))
    }
}
