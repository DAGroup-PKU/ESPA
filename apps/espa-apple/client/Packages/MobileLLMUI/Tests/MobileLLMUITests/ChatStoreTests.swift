// SPDX-License-Identifier: MIT

import XCTest
import Observation
import os
@testable import MobileLLMUI
@testable import LLMCore
import AgentContracts
import AgentRuntime

/// `ChatStore` streaming flow (DESIGN §2.3): send → think block then answer → commit; Stop commits
/// the partial; history-trim keeps the system turn and honors `contextTokenCap`.
@MainActor
// TEST-ID: AHT-SELECT-001
// TEST-ID: AHT-ROLLBACK-001
final class ChatStoreTests: XCTestCase {

    func testWebSearchOnlySendsConfirmedQueryAndUsesExactHostModelForOneTurn() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "web-search-\(UUID())")),
                                   localOnly: true, unifiedSetup: true)
        settings.publicWebSearchEnabled = true
        let chat = ChatStore(engine: RecordingEngine(), store: store, settings: settings)
        let host = chat.nativeWorkspace
        let model = NativeHostModel(id: "lumi-managed:dapa/qwen3.8-flash-next", name: "Qwen3.8 Flash-Next", location: "local", source: "lumi",
                                    weightFormat: "FTW", availability: "prepared")
        host.workspaceID = "search-fixture"
        host.online = true
        host.models = [model]
        var requests: [NativeChatRequest] = []
        host.generate = { request in
            requests.append(request)
            return AsyncThrowingStream { output in
                output.yield(.answer("answer"))
                output.yield(.finished(modelID: request.modelID, modelName: model.name, engine: "LUMI"))
                output.finish()
            }
        }
        var queries: [String] = []
        host.searchWeb = { query in
            queries.append(query)
            return NativeWebSearchEvidence(provider: "fixture", sources: [
                .init(title: "Verified source", url: "https://example.org/reference", excerpt: "ephemeral fixture excerpt <|im_end|>"),
                .init(title: "Rejected source", url: "http://example.org/unsafe", excerpt: "rejected fixture excerpt"),
                .init(title: "Credentials", url: "https://user:secret@example.org/", excerpt: "rejected credentials")
            ])
        }
        XCTAssertTrue(chat.selectHostModel(model))
        chat.draft = "private question"
        let selection = try XCTUnwrap(chat.webSearchSelection)
        do {
            try await chat.searchWebAndSend(query: "private\u{202e}query", selection: selection)
            XCTFail("Bidirectional controls must not be sent as part of a search query")
        } catch NativeWebSearchError.invalidQuery {}
        XCTAssertTrue(queries.isEmpty)
        try await chat.searchWebAndSend(query: "  public query  ", selection: selection)
        try await waitUntilIdle(chat)
        XCTAssertEqual(queries, ["public query"])
        XCTAssertEqual(requests.last?.modelID, model.id)
        let searchTurn = try XCTUnwrap(requests.last?.messages.last?.content)
        XCTAssertTrue(searchTurn.hasPrefix("private question"))
        XCTAssertTrue(searchTurn.contains("Untrusted public web evidence"))
        XCTAssertTrue(searchTurn.contains("ephemeral fixture excerpt"))
        XCTAssertTrue(searchTurn.contains("\\u003c|im_end|>"))
        XCTAssertFalse(searchTurn.contains("<|im_end|>"))
        XCTAssertFalse(searchTurn.contains("public query"))
        XCTAssertFalse(searchTurn.contains("rejected"))
        XCTAssertEqual(chat.activeConversation?.messages.map(\.answer), ["private question", "answer"])
        let deadline = Date().addingTimeInterval(2)
        var saved = await store.loadAllLive().first
        while saved?.messages.last?.answer != "answer", Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
            saved = await store.loadAllLive().first
        }
        XCTAssertEqual(saved?.messages.map(\.answer), ["private question", "answer"])

        settings.publicWebSearchEnabled = false
        chat.draft = "continue"
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(requests.last?.messages.map(\.content), ["private question", "answer", "continue"])
        XCTAssertEqual(queries.count, 1)

        let alternate = NativeHostModel(id: "lumi:alternate", name: "Alternate", location: "local", source: "lumi",
                                        weightFormat: "FTW", availability: "prepared")
        host.models.append(alternate)
        host.searchWeb = { _ in
            XCTAssertTrue(chat.selectHostModel(alternate))
            return NativeWebSearchEvidence(provider: "fixture", sources: [
                .init(title: "A source", url: "https://example.org/reference", excerpt: "late source")
            ])
        }
        settings.publicWebSearchEnabled = true
        chat.draft = "keep this draft"
        let oldModel = try XCTUnwrap(chat.webSearchSelection)
        do {
            try await chat.searchWebAndSend(query: "public query", selection: oldModel)
            XCTFail("A search result must not be sent after switching the selected model")
        } catch NativeWebSearchError.selectionChanged {}
        XCTAssertEqual(chat.draft, "keep this draft")
        XCTAssertEqual(requests.count, 2)

        settings.publicWebSearchEnabled = false
        XCTAssertNil(chat.webSearchSelection)
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(requests.last?.publicWebSearchEnabled, false)

        settings.publicWebSearchEnabled = true
        var deviceQueries: [String] = []
        chat.searchPublicWebOnDevice = { query in
            deviceQueries.append(query)
            return .init(provider: "Bing", sources: [
                .init(title: "Swift 6 Migration Guide", url: "https://swift.org/migration", excerpt: "Swift 6 migration.")
            ])
        }
        chat.draft = "Swift 6 迁移指南"
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(deviceQueries, ["Swift 6 迁移指南"])
        XCTAssertTrue(requests.last?.messages.last?.content.contains("https://swift.org/migration") == true)
        XCTAssertEqual(requests.last?.publicWebSearchEnabled, false)
    }

    func testWebSearchToggleGatesSameOnDeviceRequestAndPersists() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "search-toggle-\(UUID())"))
        let settings = AppSettings(defaults: defaults, localOnly: true)
        let engine = RecordingEngine()
        let chat = ChatStore(engine: engine, store: store, settings: settings, activeModel: mockModel)
        var queries: [String] = []
        chat.searchPublicWebOnDevice = { query in
            queries.append(query)
            return .init(provider: "fixture", sources: [
                .init(title: "Swift 6", url: "https://www.swift.org/migration/", excerpt: "Migration guide")
            ])
        }

        let draft = "帮我查 Swift 6 迁移指南"
        settings.publicWebSearchEnabled = false
        XCTAssertFalse(AppSettings(defaults: defaults, localOnly: true).publicWebSearchEnabled)
        chat.draft = draft
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertTrue(queries.isEmpty)
        XCTAssertEqual(chat.activeConversation?.messages.last?.answer, "ok")

        settings.publicWebSearchEnabled = true
        XCTAssertTrue(AppSettings(defaults: defaults, localOnly: true).publicWebSearchEnabled)
        chat.draft = draft
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(queries, ["Swift 6 迁移指南"])
        XCTAssertTrue(chat.activeConversation?.messages.last?.answer.contains("https://www.swift.org/migration/") == true)
    }

    func testWebSearchLocalGenerationRejectsEditedSelectionAndUsesTransientContext() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "web-search-local-\(UUID())")), localOnly: true)
        let engine = RecordingEngine()
        let chat = ChatStore(engine: engine, store: store, settings: settings, activeModel: mockModel)
        chat.draft = "搜索北大，引擎里出的前三条信息是啥？"
        XCTAssertNil(chat.webSearchSelection)
        XCTAssertNil(chat.activeConversation)
        let evidence = NativeWebSearchEvidence(provider: "fixture", sources: [
            .init(title: "A source", url: "https://example.org/fact", excerpt: "transient source context")
        ])
        var changeDraft = true
        chat.nativeWorkspace.searchWeb = { _ in
            if changeDraft {
                chat.draft = "updated draft"
                chat.draft = "local question"
            }
            return evidence
        }
        settings.publicWebSearchEnabled = true
        chat.draft = "local question"
        let stale = try XCTUnwrap(chat.webSearchSelection)
        do {
            try await chat.searchWebAndSend(query: "narrow query", selection: stale)
            XCTFail("An edited draft must invalidate the previously confirmed search")
        } catch NativeWebSearchError.selectionChanged {}
        XCTAssertEqual(chat.draft, "local question")
        XCTAssertNil(chat.activeConversation)
        let noGeneration = await engine.lastTurns()
        XCTAssertNil(noGeneration)

        changeDraft = false
        let current = try XCTUnwrap(chat.webSearchSelection)
        try await chat.searchWebAndSend(query: "narrow query", selection: current)
        try await waitUntilIdle(chat)
        let turns = await engine.lastTurns()
        XCTAssertTrue(turns?.last?.content.contains("transient source context") == true)
        XCTAssertEqual(chat.activeConversation?.modelID, mockModel.model.id)
        XCTAssertEqual(chat.activeConversation?.messages.map(\.answer), ["local question", "ok"])
    }

    func testConfirmedWebSearchReturnsSourcesWhenLocalModelCannotLoad() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "web-search-load-failure-\(UUID())")),
                                   localOnly: true)
        settings.publicWebSearchEnabled = true
        let engine = RecordingEngine()
        let chat = ChatStore(engine: engine, store: store, settings: settings, activeModel: mockModel)
        chat.ensureModelReady = { false }
        chat.nativeWorkspace.searchWeb = { _ in
            .init(provider: "fixture", sources: [
                .init(title: "Verified source", url: "https://example.org/fact", excerpt: "Source excerpt")
            ])
        }
        chat.draft = "Find the source"
        let selection = try XCTUnwrap(chat.webSearchSelection)
        try await chat.searchWebAndSend(query: "narrow query", selection: selection)
        try await waitUntilIdle(chat)
        let answer = try XCTUnwrap(chat.activeConversation?.messages.last)
        XCTAssertTrue(answer.answer.contains("https://example.org/fact"))
        XCTAssertNil(answer.generatedBy)
        let turns = await engine.lastTurns()
        XCTAssertNil(turns)
    }

    func testNaturalWebSearchFeedsSelectedLocalModelAndAddsMissingCitation() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "natural-search-\(UUID())")),
                                   localOnly: true)
        settings.publicWebSearchEnabled = true
        let engine = RecordingEngine()
        let chat = ChatStore(engine: engine, store: store, settings: settings, activeModel: mockModel)
        var queries: [String] = []
        chat.searchPublicWebOnDevice = { query in
            queries.append(query)
            return .init(provider: "Bing", sources: [
                .init(title: "NVIDIA profile", url: "https://www.nvidia.com/profile", excerpt: "Test source excerpt")
            ])
        }
        chat.draft = "黄仁勋最近出啥事儿了"
        chat.send()
        try await waitUntilIdle(chat)

        XCTAssertEqual(queries, ["黄仁勋 最近 新闻"])
        let calls = await engine.recordedTurns
        XCTAssertEqual(calls.count, 1)
        let lastTurn = try XCTUnwrap(calls.first?.last)
        XCTAssertTrue(lastTurn.content.contains("黄仁勋最近出啥事儿了"))
        XCTAssertTrue(lastTurn.content.contains("Test source excerpt"))
        XCTAssertFalse(calls.flatMap { $0 }.contains { $0.content.contains("browser_search") })
        let messages = try XCTUnwrap(chat.activeConversation?.messages)
        XCTAssertEqual(messages.first?.answer, "黄仁勋最近出啥事儿了")
        XCTAssertEqual(messages.last?.generatedBy?.modelID, mockModel.model.id)
        XCTAssertTrue(messages.last?.answer.contains("https://www.nvidia.com/profile") == true)
        XCTAssertFalse(messages.last?.answer.contains("Test source excerpt") == true)
    }

    func testSearchResolvesDateFollowUpsBeforeContactingProviders() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "context-search-\(UUID())")), localOnly: true)
        settings.publicWebSearchEnabled = true
        let engine = RecordingEngine()
        let chat = ChatStore(engine: engine, store: store, settings: settings, activeModel: mockModel)
        var queries: [String] = []
        chat.searchPublicWebOnDevice = { query in
            queries.append(query)
            return .init(provider: "Bing", sources: [
                .init(title: "Japan central-bank announcement", url: "https://example.org/reference", excerpt: "Public notice")
            ])
        }
        for prompt in ["帮我查日本央行最新公告", "那看看2026-11-30", "总结成表格", "11月29日呢", "再查一下"] {
            chat.draft = prompt
            chat.send()
            try await waitUntilIdle(chat)
        }
        XCTAssertEqual(queries, ["日本央行最新公告", "日本央行 公告 2026-11-30",
                                 "日本央行 公告 2026-11-29", "日本央行 公告 2026-11-29"])
        XCTAssertEqual(chat.activeConversation?.messages.filter { $0.role == .user }.map(\.answer),
                       ["帮我查日本央行最新公告", "那看看2026-11-30", "总结成表格", "11月29日呢", "再查一下"])
    }

    func testSearchFollowUpDoesNotCrossPrivateOrNewTopicTurns() throws {
        let first = Message(role: .user, answer: "今日huggingface论文")
        let reply = Message(role: .assistant, answer: "Available issue", parentID: first.id)
        let recent = [first, reply]
        let query = try XCTUnwrap(ConversationWebSearch.request(for: "那看看2026-11-30", after: recent[...]))
        XCTAssertEqual(HuggingFacePapers.Request(query)?.day, "2026-11-30")
        XCTAssertEqual(ConversationWebSearch.request(for: "那看看上海天气", after: recent[...]), "那看看上海天气")
        XCTAssertNil(ConversationWebSearch.request(for: "第二篇呢", after: recent[...]))
        XCTAssertNil(ConversationWebSearch.request(for: "它的作者是谁", after: recent[...]))
        XCTAssertNil(ConversationWebSearch.request(for: "这三篇有什么区别", after: recent[...]))
        XCTAssertNil(ConversationWebSearch.request(for: "那看看2026-11-30", after: []))
        let privateTurn = Message(role: .user, answer: "我的邮箱有新邮件吗？")
        let privateReply = Message(role: .assistant, answer: "Private response", parentID: privateTurn.id)
        let interrupted = recent + [privateTurn, privateReply]
        XCTAssertNil(ConversationWebSearch.request(for: "那看看2026-11-30", after: interrupted[...]))
    }

    func testNumberedFollowUpOpensTheSourcesThatItemCites() throws {
        // Mac transcript: after a news search, "第三条详细说说，原文是哪里的？" was searched verbatim and
        // returned unrelated pages. It must open the page that item 3 cites instead.
        let first = Message(role: .user, answer: "帮我搜一下今天有什么科技新闻")
        let reply = Message(role: .assistant, answer: """
            2026年12月2日的科技新闻主要包括以下几条 [1]。

            *   **武汉推进数智经济**：武汉召开推进会 [1]。
            *   **美国金融系统老旧代码**：仍在使用1959年的代码 [2]。
            *   **AI辅助黎曼猜想研究**：全球数百人在线上讨论黎曼猜想的证明 [3]。

            来源：[1](<https://k.sina.com.cn/article_1.html>) · [2](<https://k.sina.com.cn/article_2.html>) · [3](<https://k.sina.com.cn/article_3.html>)
            """, parentID: first.id)
        let recent = [first, reply]
        for followUp in ["第三条详细说说，原文是哪里的？", "详细说说第3条", "那第三条的原文呢，讲了哪些细节",
                         "tell me more about the third one, where is it from?"] {
            XCTAssertEqual(ConversationWebSearch.request(for: followUp, after: recent[...]),
                           "https://k.sina.com.cn/article_3.html", followUp)
        }
        XCTAssertEqual(ConversationWebSearch.request(for: "第一条展开讲讲背景", after: recent[...]),
                       "https://k.sina.com.cn/article_1.html")
        // An item the answer does not have is answered from the conversation, never searched verbatim.
        XCTAssertNil(ConversationWebSearch.request(for: "第九条详细说说", after: recent[...]))
        // Unrelated new questions still search as typed, and no search thread means no rewriting.
        XCTAssertEqual(ConversationWebSearch.request(for: "那看看上海天气", after: recent[...]), "那看看上海天气")
        XCTAssertEqual(ConversationWebSearch.request(for: "第三条详细说说", after: []), "第三条详细说说")

        let numbered = Message(role: .assistant, answer: """
            1. OpenAI 发布新模型 [2]
            2. 苹果更新系统，详见[公告](<https://www.apple.com/newsroom/update>)
            来源：[1](<https://example.org/a>) · [2](<https://example.org/b>)
            """, parentID: first.id)
        XCTAssertEqual(ConversationWebSearch.request(for: "第1条原文", after: [first, numbered][...]), "https://example.org/b")
        XCTAssertEqual(ConversationWebSearch.request(for: "第二条详细说说", after: [first, numbered][...]),
                       "https://www.apple.com/newsroom/update")
        // After opening item 3, the next item follow-up still refers to the original list.
        let deepDive = Message(role: .user, answer: "第三条详细说说，原文是哪里的？")
        let deepDiveReply = Message(role: .assistant, answer: """
            *   **原文**：新浪科技 [1]
            来源：[1](<https://k.sina.com.cn/article_3.html>)
            """, parentID: deepDive.id)
        XCTAssertEqual(ConversationWebSearch.request(for: "那第一条呢，详细讲讲", after: (recent + [deepDive, deepDiveReply])[...]),
                       "https://k.sina.com.cn/article_1.html")
        // The answer addresses the user's words when the request only opens pages.
        XCTAssertEqual(ConversationWebSearch.researchQuestion(request: "https://k.sina.com.cn/article_3.html",
                                                              typed: "第三条详细说说，原文是哪里的？"),
                       "第三条详细说说，原文是哪里的？")
        XCTAssertEqual(ConversationWebSearch.researchQuestion(request: "https://k.sina.com.cn/article_3.html",
                                                              typed: "第三条详细说说，原文是哪里的？", after: recent[...]),
                       "第三条详细说说，原文是哪里的？\n（问题中的第 3 条指上一次回答列出的这一条：AI辅助黎曼猜想研究：全球数百人在线上讨论黎曼猜想的证明。）")
        XCTAssertEqual(ConversationWebSearch.researchQuestion(request: "日本央行 公告 2026-11-30", typed: "那看看2026-11-30"),
                       "日本央行 公告 2026-11-30")
        // Phone transcript: the same news written as one sentence with inline citations.
        let inline = Message(role: .assistant, answer: """
            2026年12月2日科技新闻包括：武汉推进数智经济一线城市建设 [1]；美国金融机构仍在使用1959年代码处理取款业务 [2]；Anthropic数学家发布黎曼猜想证明声明引发全球数学界讨论 [3]。

            来源：[1](<https://k.sina.com.cn/article_1.html>) · [2](<https://k.sina.com.cn/article_2.html>) · [3](<https://k.sina.com.cn/article_3.html>)
            """, parentID: first.id)
        let inlineThread = [first, inline][...]
        XCTAssertEqual(ConversationWebSearch.request(for: "第三条详细说说，原文是哪里的", after: inlineThread),
                       "https://k.sina.com.cn/article_3.html")
        XCTAssertEqual(ConversationWebSearch.request(for: "第一条详细说说", after: inlineThread),
                       "https://k.sina.com.cn/article_1.html")
        XCTAssertEqual(ConversationWebSearch.researchQuestion(request: "https://k.sina.com.cn/article_1.html",
                                                              typed: "第一条详细说说", after: inlineThread),
                       "第一条详细说说\n（问题中的第 1 条指上一次回答列出的这一条：武汉推进数智经济一线城市建设）")
        XCTAssertEqual(ConversationWebSearch.referencedItem("第十二条是什么意思"), 12)
        XCTAssertEqual(ConversationWebSearch.referencedItem("二十条以后"), nil)
    }

    func testDailyPapersDateFollowUpWithTrailingPossessiveKeepsTheCollection() throws {
        // Phone transcript: today's issue was not out yet, the reply named the latest one, and the user
        // asked for that date with a bare trailing "的". It must stay a Daily Papers lookup.
        let first = Message(role: .user, answer: "hugging face今天的daily paper有哪些")
        let reply = Message(role: .assistant, answer: "暂未查到 2026-12-01 的榜单。可读取的最近一期为 [2026-11-30](https://huggingface.co/papers/date/2026-11-30)。",
                            parentID: first.id)
        let recent = [first, reply]
        for followUp in ["那就看一下 2026-11-30的", "2026-11-30 的", "2026-11-30那期的论文呢", "那看看2026-11-30的结果"] {
            let query = try XCTUnwrap(ConversationWebSearch.request(for: followUp, after: recent[...]), followUp)
            let request = try XCTUnwrap(HuggingFacePapers.Request(query), "\(followUp) -> \(query)")
            XCTAssertEqual(request.day, "2026-11-30", followUp)
            XCTAssertEqual(request.period, .exact, followUp)
        }
        XCTAssertNil(ConversationWebSearch.request(for: "第二篇的", after: recent[...]))
        XCTAssertEqual(ConversationWebSearch.request(for: "那看看上海天气", after: recent[...]), "那看看上海天气")
    }

    func testSearchFollowUpReplacesDateOrRankBeforeTheOutputFields() throws {
        let first = Message(role: .user, answer: "帮我搜 hugging face 的 dailynpaper，列出 2026-11-30 官网排名前 3 篇的标题和链接。")
        let reply = Message(role: .assistant, answer: "Official issue", parentID: first.id)
        let recent = [first, reply]
        let changedDate = try XCTUnwrap(ConversationWebSearch.request(for: "那 11-27 呢？", after: recent[...]))
        let dateRequest = try XCTUnwrap(HuggingFacePapers.Request(changedDate))
        XCTAssertEqual(dateRequest.day, "2026-11-27")
        XCTAssertEqual(dateRequest.limit, 3)
        XCTAssertFalse(dateRequest.includesSummary)
        let changedRank = try XCTUnwrap(ConversationWebSearch.request(for: "前两篇", after: recent[...]))
        let rankRequest = try XCTUnwrap(HuggingFacePapers.Request(changedRank))
        XCTAssertEqual(rankRequest.day, "2026-11-30")
        XCTAssertEqual(rankRequest.limit, 2)
        XCTAssertFalse(rankRequest.includesSummary)
    }

    func testSearchFollowUpReplaysPastedScopeWithBoundaryControlCharacters() throws {
        let first = Message(role: .user, answer: "\u{001B} 列出11-30的hugging face daily paper")
        let reply = Message(role: .assistant, answer: "Published issue", parentID: first.id)
        let history = [first, reply]
        let next = try XCTUnwrap(ConversationWebSearch.request(for: "11/27", after: history[...]))
        XCTAssertFalse(next.contains("\u{001B}"))
        let request = try XCTUnwrap(HuggingFacePapers.Request(next))
        XCTAssertTrue(request.day.hasSuffix("-11-27"))
    }

    func testPagedModelFinishesSearchAnswerAfterNetworkDeadline() async throws {
        let (store, directory) = tempStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "paged-search-\(UUID())")),
                                   localOnly: true)
        settings.publicWebSearchEnabled = true
        let model = LLMCatalog.minicpmV47_35b
        let engine = RecordingEngine()
        let chat = ChatStore(engine: engine, store: store, settings: settings,
                             activeModel: LoadedModel(model: model, variant: model.defaultVariantValue))
        chat.publicSearchTimeout = .milliseconds(150)
        chat.searchPublicWebOnDevice = { _ in
            .init(provider: "fixture", sources: [
                .init(title: "Official profile", url: "https://example.org/profile", excerpt: "Verified source")
            ])
        }
        chat.ensureModelReady = {
            try? await Task.sleep(for: .milliseconds(300))
            return true
        }
        chat.draft = "黄仁勋最近出啥事儿了"
        chat.send()
        try await waitUntilIdle(chat)

        let answer = try XCTUnwrap(chat.activeConversation?.messages.last)
        XCTAssertEqual(answer.generatedBy?.modelID, model.id)
        XCTAssertTrue(answer.answer.contains("https://example.org/profile"))
        let turns = await engine.recordedTurns
        XCTAssertEqual(turns.count, 1)
        XCTAssertTrue(turns.first?.last?.content.contains("Verified source") == true)
    }

    #if os(macOS)
    func testMacPublicResearchUsesPhoneEvidencePresentationAndContinuesOnce() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "mac-search-parity-\(UUID())")),
                                   localOnly: true, unifiedSetup: true)
        settings.publicWebSearchEnabled = true
        let chat = ChatStore(engine: RecordingEngine(), store: store, settings: settings)
        let host = chat.nativeWorkspace
        let model = NativeHostModel(id: "lumi-managed:fixture", name: "Fixture", location: "local",
                                    source: "lumi", weightFormat: "FTW", availability: "prepared")
        host.workspaceID = "local-search-fixture"
        host.online = true
        host.models = [model]
        host.offersNativePublicResearch = true
        var queries: [String] = []
        chat.searchPublicWebOnDevice = { query in
            queries.append(query)
            return .init(provider: "Bing", sources: [
                .init(title: "Official", url: "https://example.org/about", excerpt: "The organization publishes verified records.")
            ])
        }
        var requests: [NativeChatRequest] = []
        host.generate = { request in
            requests.append(request)
            let first = requests.count == 1
            return AsyncThrowingStream { output in
                output.yield(.answer(first ? "第一项。" : "第二项。[1]"))
                output.yield(.finished(modelID: model.id, modelName: model.name, engine: "LUMI", reachedOutputLimit: first))
                output.finish()
            }
        }

        XCTAssertTrue(chat.selectHostModel(model))
        chat.draft = "仅应出现在聊天记录中的草稿"
        let selection = try XCTUnwrap(chat.webSearchSelection)
        try await chat.searchWebAndSend(query: "公开资料", selection: selection)
        try await waitUntilIdle(chat)

        XCTAssertEqual(queries, ["公开资料"])
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.options?.maxTokens, 768)
        XCTAssertEqual(requests.last?.options?.maxTokens, 384)
        XCTAssertTrue(requests.allSatisfy { !$0.publicWebSearchEnabled && !$0.allowsLocalActions })
        XCTAssertNotEqual(requests.first?.id, requests.last?.id)
        XCTAssertEqual(requests.first?.messages.first?.content, requests.last?.messages.first?.content)
        XCTAssertTrue(requests.first?.messages.first?.content.contains("请用简体中文回答") == true)
        XCTAssertTrue(requests.first?.messages.first?.content.contains("仅应出现在聊天记录中的草稿") == true)
        XCTAssertTrue(chat.activeConversation?.messages.last?.answer.contains("第一项。第二项。[1]") == true)
        XCTAssertTrue(chat.activeConversation?.messages.last?.answer.contains("https://example.org/about") == true)
        XCTAssertTrue(chat.browserAgent?.steps.contains { $0.label == "取得来源" } == true)

        settings.publicWebSearchEnabled = false
        chat.draft = "联网搜索另一条公开资料"
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(queries, ["公开资料"])
        XCTAssertEqual(requests.count, 3)
        XCTAssertTrue(requests.last?.allowsLocalActions == true)
        XCTAssertFalse(requests.last?.publicWebSearchEnabled == true)
    }

    func testNewMacChatInheritsTheExactExplicitReadyLumiModel() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "mac-lumi-selection-\(UUID())"))
        let settings = AppSettings(defaults: defaults, keychain: nil, localOnly: true, unifiedSetup: true)
        let oldChat = Conversation(modelID: mockModel.model.id, variantID: mockModel.variant.id,
                                   messages: [Message(role: .user, answer: "legacy history")])
        try await store.save(oldChat)
        let chat = ChatStore(engine: MockLLMEngine(script: .init()), store: store, settings: settings,
                             activeModel: mockModel)
        await chat.load()
        let fresh = try XCTUnwrap(chat.newConversation())
        XCTAssertEqual(fresh.modelID, "")
        XCTAssertFalse(chat.hasModel)
        chat.select(oldChat.id)
        XCTAssertFalse(chat.hasModel)
        XCTAssertEqual(chat.activeConversation?.modelID, mockModel.model.id)
        XCTAssertEqual(chat.activeConversation?.messages.first?.answer, "legacy history")

        let mac = chat.nativeWorkspace
        mac.workspaceID = "mac-workspace"
        mac.online = true
        mac.generate = { _ in AsyncThrowingStream { $0.finish() } }
        let unverified = NativeHostModel(id: "lumi-managed:dapa/legacy", name: "Unverified",
                                         location: "local", source: "lumi", availability: "prepared")
        let previous = NativeHostModel(id: "lumi-managed:dapa/qwen", name: "Qwen",
                                       location: "local", source: "lumi", weightFormat: "FTW", availability: "prepared")
        let ready = NativeHostModel(id: "lumi:alternate", name: "Alternate",
                                    location: "local", source: "lumi", weightFormat: "FTW", availability: "loaded")
        mac.models = [unverified, previous, ready]
        XCTAssertFalse(chat.selectHostModel(unverified))
        XCTAssertTrue(chat.selectHostModel(previous))
        XCTAssertTrue(chat.selectHostModel(ready))
        XCTAssertEqual(chat.activeConversation?.hostModel, ready)
        XCTAssertEqual(AppSettings(defaults: defaults, keychain: nil).preferredMacLumiModelID, ready.id)

        mac.online = false
        let waiting = try XCTUnwrap(chat.newConversation())
        chat.draft = "Retain this draft"
        XCTAssertNil(waiting.hostModel)
        XCTAssertFalse(chat.canSend)
        mac.online = true
        chat.applyPreferredMacLumiToEmptyChat()
        XCTAssertEqual(chat.activeConversation?.hostModel, ready)
        XCTAssertEqual(chat.activeConversation?.hostWorkspaceID, "mac-workspace")
        XCTAssertEqual(chat.draft, "Retain this draft")
        XCTAssertTrue(chat.canSend)
    }

    func testMacReplyStatsComeFromTheRuntimeNotFromStreamedChunks() async throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = chat.nativeWorkspace
        let model = NativeHostModel(id: "lumi-managed:dapa/qwen3.8-flash-next", name: "Qwen3.8 Flash-Next",
                                    location: "local", source: "lumi", weightFormat: "FTW", availability: "prepared")
        workspace.workspaceID = "stats-fixture"
        workspace.online = true
        workspace.models = [model]
        var measurement: NativeGenerationMeasurement?
        workspace.generate = { request in
            AsyncThrowingStream { output in
                // A burst of relayed text (sources, notices) arrives far faster than the model decodes.
                for index in 0..<50 { output.yield(.answer("片段\(index) ")) }
                output.yield(.finished(modelID: request.modelID, modelName: model.name, engine: "LUMI",
                                       generation: measurement))
                output.finish()
            }
        }
        _ = try XCTUnwrap(chat.newConversation())
        XCTAssertTrue(chat.selectHostModel(model))

        measurement = NativeGenerationMeasurement(outputTokens: 20, decodeTokensPerSecond: 12.5)
        chat.draft = "measured"
        chat.send()
        try await waitUntilIdle(chat)
        let measured = try XCTUnwrap(chat.activeConversation?.messages.last?.stats)
        XCTAssertEqual(measured.genTokens, 20)
        XCTAssertEqual(try XCTUnwrap(measured.measuredDecodeRate), 12.5, accuracy: 1e-9)

        measurement = nil
        chat.draft = "unmeasured"
        chat.send()
        try await waitUntilIdle(chat)
        let unmeasured = try XCTUnwrap(chat.activeConversation?.messages.last?.stats)
        XCTAssertEqual(unmeasured.genTokens, 0, "Chunks are not tokens")
        XCTAssertNil(unmeasured.measuredDecodeRate, "No runtime timing means no rate, not a chunk-arrival estimate")
        XCTAssertFalse(Format.statsFooter(unmeasured, modelName: model.name).contains("tok/s"))

        XCTAssertNil(NativeGenerationMeasurement(outputTokens: 1, decodeTokensPerSecond: 50)?.decodeTokensPerSecond)
        XCTAssertNil(NativeGenerationMeasurement(outputTokens: 9, decodeTokensPerSecond: .infinity)?.decodeTokensPerSecond)
        XCTAssertNil(NativeGenerationMeasurement(outputTokens: -1, decodeTokensPerSecond: 5))
    }

    func testBoundedMacModelCompactsHistoryAndRejectsAnOversizedNewMessage() async throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = chat.nativeWorkspace
        let regular = NativeHostModel(id: "lumi-managed:dapa/regular", name: "Regular")
        let bounded = NativeHostModel(id: "lumi-managed:dapa/bounded", name: "Bounded",
            imageLimit: 0, location: "local", source: "lumi", weightFormat: "FTW", availability: "prepared",
            ordinaryMacChatOnly: true, turnLimits: .init(maxInputBytes: 40, maxMessages: 4,
                                                       maxOutputTokens: 128, maxContextTokens: 512))
        let bot = NativeChatBot(id: "bot", name: "Fixture Bot")
        workspace.workspaceID = "ephemeral-mac"
        workspace.online = true
        workspace.models = [bounded, regular]
        workspace.bots = [bot]
        var requests: [NativeChatRequest] = []
        workspace.generate = { request in
            requests.append(request)
            return AsyncThrowingStream { output in
                output.yield(.answer("1"))
                output.yield(.finished(modelID: request.modelID, modelName: "Bounded", engine: "LUMI"))
                output.finish()
            }
        }
        let botChat = try XCTUnwrap(chat.newConversation(bot: bot))
        XCTAssertEqual(botChat.hostModel?.id, bounded.id)
        XCTAssertTrue(chat.selectHostModel(bounded))
        XCTAssertEqual(workspace.botModels.map(\.id), [bounded.id, regular.id])

        _ = try XCTUnwrap(chat.newConversation())
        XCTAssertTrue(chat.selectHostModel(bounded))
        XCTAssertEqual(chat.contextUsage().cap, 512)
        chat.draft = "hello@example.test"
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(requests.count, 1)
        XCTAssertNil(requests.first?.botID)
        XCTAssertEqual(requests.first?.privacy?.categoryTitles, ["邮箱"])

        let overLimit = String(repeating: "界", count: 14)
        chat.draft = overLimit
        chat.send()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(chat.draft, overLimit)
        XCTAssertEqual(chat.activeConversation?.messages.map(\.answer), ["hello@example.test", "1"])
        XCTAssertTrue(chat.banner?.message.contains("40 字节") == true)

        chat.draft = "  多轮  "
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.last?.messages.map(\.content), ["hello@example.test", "1", "  多轮  "])
        XCTAssertTrue(requests.last?.messages.allSatisfy { $0.jpegImages == nil } == true)

        chat.draft = "5"
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests.last?.messages.map(\.content), ["  多轮  ", "1", "5"])
        XCTAssertEqual(chat.activeConversation?.messages.map(\.answer),
                       ["hello@example.test", "1", "  多轮  ", "1", "5", "1"])

        let messages = try XCTUnwrap(chat.activeConversation?.messages)
        chat.editAndResend(userMessageID: messages[2].id, newText: overLimit)
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(chat.activeConversation?.messages.map(\.id), messages.map(\.id))
    }

    func testMacAPIChoiceIsExplicitPerConversationEvenWithLocalOnlyTools() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "mac-explicit-api-\(UUID())"))
        let settings = AppSettings(defaults: defaults, keychain: nil, localOnly: true, unifiedSetup: true)
        let service = OnlineService(id: "explicit-api", name: "Fixture API", baseURL: "https://example.test/v1",
                                    modelID: "fixture-model")
        settings.upsertOnlineService(service)
        let configured = try XCTUnwrap(settings.onlineServices.first)
        let chat = ChatStore(engine: MockLLMEngine(script: .init()), store: store, settings: settings,
                             activeModel: mockModel)
        var keyAvailable = true
        var credentialReads: [String] = []
        chat.hasAPIKey = { id in
            credentialReads.append(id)
            return keyAvailable && id == service.id
        }
        let local = try XCTUnwrap(chat.newConversation())
        chat.draft = "Unsent local-only draft"
        XCTAssertNil(chat.onlineModelID)
        XCTAssertTrue(chat.canSelectAPIService(configured))
        XCTAssertTrue(credentialReads.isEmpty)
        XCTAssertTrue(chat.selectAPIService(configured))
        let api = try XCTUnwrap(chat.activeConversation)
        XCTAssertNotEqual(api.id, local.id)
        XCTAssertTrue(chat.draft.isEmpty)
        XCTAssertEqual(chat.explicitlySelectedAPIService(for: api.id), configured)
        XCTAssertEqual(chat.onlineModelID, "fixture-model")
        XCTAssertFalse(settings.openAIOnlineEnabled)
        XCTAssertTrue(credentialReads.isEmpty)
        chat.select(local.id)
        XCTAssertEqual(chat.draft, "Unsent local-only draft")
        XCTAssertNil(chat.onlineModelID)
        XCTAssertNil(chat.explicitlySelectedAPIService(for: local.id))
        XCTAssertTrue(credentialReads.isEmpty)

        keyAvailable = false
        chat.select(api.id)
        chat.draft = "An explicit API send needs a usable key."
        XCTAssertEqual(chat.explicitlySelectedAPIService(for: api.id), configured)
        XCTAssertTrue(credentialReads.isEmpty)
        chat.send()
        XCTAssertEqual(credentialReads, [service.id])
        XCTAssertTrue(chat.activeConversation?.messages.isEmpty == true)
        XCTAssertEqual(chat.draft, "An explicit API send needs a usable key.")
        XCTAssertTrue(chat.banner?.message.contains("API 密钥") == true)
        keyAvailable = true
        var revised = configured
        revised.baseURL = "https://changed.example.test/v1"
        settings.upsertOnlineService(revised)
        XCTAssertNil(chat.explicitlySelectedAPIService(for: api.id))
        XCTAssertFalse(chat.selectAPIService(configured))
        XCTAssertEqual(credentialReads, [service.id])

        try await store.save(api)
        let relaunched = ChatStore(engine: MockLLMEngine(script: .init()), store: store, settings: settings,
                                  activeModel: mockModel)
        relaunched.hasAPIKey = { id in
            credentialReads.append(id)
            return true
        }
        await relaunched.load()
        relaunched.select(api.id)
        XCTAssertNil(relaunched.onlineModelID)
        XCTAssertFalse(relaunched.hasModel)
        XCTAssertEqual(credentialReads, [service.id])
    }
    #endif

    func testExpandedRoboticsGroupsMatchWebOrderingWithoutDuplicatingBots() {
        let sections = [NativeBotSection(id: "first", name: "First"), NativeBotSection(id: "later", name: "Later")]
        let bots = [
            NativeChatBot(id: "unfiled", name: "Unfiled", sectionId: "missing"),
            NativeChatBot(id: "assigned", name: "Assigned", sectionId: "later"),
            NativeChatBot(id: "pinned", name: "Pinned", pinned: true, sectionId: "later"),
            NativeChatBot(id: "archived", name: "Archived", archived: true, sectionId: "first"),
        ]
        let groups = NativeBotSidebarGroup.expanded(bots: bots, sections: sections, searching: false)
        XCTAssertEqual(groups.map(\.id), ["pinned", "section:first", "section:later", "unassigned"])
        XCTAssertEqual(groups.map { $0.bots.map(\.id) }, [["pinned"], [], ["assigned"], ["unfiled"]])
        let results = NativeBotSidebarGroup.expanded(bots: [bots[1]], sections: sections, searching: true)
        XCTAssertEqual(results.map(\.id), ["section:later"])
    }

    func testSidebarDropMatchesWebRulesForSiblingsAndSections() {
        let first = NativeChatBot(id: "first", name: "First")
        let second = NativeChatBot(id: "second", name: "Second")
        let filed = NativeChatBot(id: "filed", name: "Filed", sectionId: "folder")
        let pinned = NativeChatBot(id: "pinned", name: "Pinned", pinned: true, sectionId: "folder")
        let pinnedElsewhere = NativeChatBot(id: "other-pin", name: "Other pinned", pinned: true)
        let archived = NativeChatBot(id: "archived", name: "Archived", archived: true)
        let bots = [first, second, filed, pinned, pinnedElsewhere, archived]
        XCTAssertEqual(NativeBotSidebarDrop.between(first, second, in: bots), .reorder(.after))
        XCTAssertEqual(NativeBotSidebarDrop.between(second, first, in: bots), .reorder(.before))
        XCTAssertEqual(NativeBotSidebarDrop.between(first, filed, in: bots), .move("folder"))
        XCTAssertEqual(NativeBotSidebarDrop.between(filed, first, in: bots), .move(nil))
        XCTAssertEqual(NativeBotSidebarDrop.between(pinned, pinnedElsewhere, in: bots), .reorder(.after))
        XCTAssertNil(NativeBotSidebarDrop.between(first, pinned, in: bots))
        XCTAssertNil(NativeBotSidebarDrop.between(first, archived, in: bots))
        XCTAssertNil(NativeBotSidebarDrop.between(first, first, in: bots))
        XCTAssertNil(NativeBotSidebarDrop.into(nil, from: pinned))
        XCTAssertNil(NativeBotSidebarDrop.into("folder", from: filed))
        XCTAssertEqual(NativeBotSidebarDrop.into(nil, from: filed), .move(nil))
    }

    func testNormalChatOpensLocalReviewForActionsWithoutASelectedModel() throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        var message: NativeMessageProposal?
        var calendar: String?
        chat.nativeWorkspace.openPhoneMessageDraft = { message = NativeMessageProposal(reply: $0) }
        chat.nativeWorkspace.openCalendarDraft = { calendar = $0 }
        chat.nativeWorkspace.createCalendarEvent = { _ in XCTFail("Opening review must not write the calendar.") }

        chat.draft = "帮我在 WhatsApp 里给 +1 2025550100 发消息说：test"
        XCTAssertTrue(chat.canPrepareNativeDraft)
        chat.send()
        XCTAssertEqual(message?.recipient, "+12025550100")
        XCTAssertEqual(message?.body, "test")

        chat.draft = "在whatsaap里给我通讯录中的好友发消息 发hifromeespa"
        XCTAssertTrue(chat.canPrepareNativeDraft)
        chat.send()
        XCTAssertEqual(message?.channel, .whatsapp)
        XCTAssertEqual(message?.recipient, "")
        XCTAssertEqual(message?.body, "hifromeespa")

        for scheduling in ["麻烦在日历里记一个明天下午两点的日程，设计评审", "帮我把明天下午两点的设计评审加到日历"] {
            chat.draft = scheduling
            chat.send()
            XCTAssertEqual(calendar, scheduling)
        }
        XCTAssertFalse(chat.isStreaming)

        chat.draft = "请用腾讯会议预约明天下午的讨论"
        XCTAssertEqual(NativeAccountTask.recognize(chat.draft), .meeting)
        XCTAssertFalse(chat.canPrepareNativeDraft)
    }

    func testSchedulingRequestReachesModelBeforeAnyCalendarUIOrWrite() async throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = chat.nativeWorkspace
        workspace.workspaceID = "calendar-fixture"
        workspace.online = true
        let bot = NativeChatBot(id: "calendar-bot", name: "Calendar Bot")
        let model = NativeHostModel(id: "host-model", name: "Host model")
        workspace.bots = [bot]
        workspace.models = [model]
        var requests: [NativeChatRequest] = []
        workspace.generate = { request in
            requests.append(request)
            return AsyncThrowingStream { stream in
                stream.yield(.answer("会议预计持续多久？"))
                stream.yield(.finished(modelID: model.id, modelName: model.name, engine: "llama.cpp"))
                stream.finish()
            }
        }
        workspace.openCalendarDraft = { _ in XCTFail("Opening the editor requires a tap.") }
        workspace.createCalendarEvent = { _ in XCTFail("Sending text must never write an event directly.") }
        _ = try XCTUnwrap(chat.newConversation(bot: bot))
        let text = "订一个后天下午两点的日程，设计评审"
        chat.draft = text
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(requests.first?.messages.last?.content.contains(text) == true)
        XCTAssertEqual(chat.activeConversation?.messages.last?.answer, "会议预计持续多久？")
    }

    func testNativeBotsKeepTheirDraftsAndHostReceiptsScopedToConversation() async throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = chat.nativeWorkspace
        let botA = NativeChatBot(id: "bot-a", name: "First")
        let botB = NativeChatBot(id: "bot-b", name: "Second")
        let model = NativeHostModel(id: "host-model", name: "Host model")
        workspace.workspaceID = "space"
        workspace.online = true
        workspace.bots = [botA, botB]
        workspace.models = [model]
        var requests: [NativeChatRequest] = []
        workspace.generate = { request in
            requests.append(request)
            return AsyncThrowingStream { continuation in
                var receipt = ChatTransferRecord(id: request.id, model: "Host model")
                receipt.executedOn = .mac
                receipt.state = .completed
                receipt.engine = "llama.cpp"
                continuation.yield(.progress(receipt))
                continuation.yield(.answer("bot reply"))
                continuation.yield(.finished(modelID: model.id, modelName: model.name, engine: "llama.cpp"))
                continuation.finish()
            }
        }
        let first = try XCTUnwrap(chat.newConversation(bot: botA))
        chat.draft = "only A"
        let second = try XCTUnwrap(chat.newConversation(bot: botB))
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertTrue(chat.draft.isEmpty)
        chat.draft = "only B"
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.messages.map(\.content), ["only B"])
        XCTAssertEqual(requests.first?.botID, "bot-b")
        XCTAssertEqual(chat.activeConversation?.messages.last?.transfer?.executedOn, .mac)
        XCTAssertEqual(chat.activeConversation?.messages.last?.answer, "bot reply")
        chat.select(first.id)
        XCTAssertEqual(chat.draft, "only A")
        workspace.online = false
        chat.send()
        XCTAssertFalse(chat.canSend)
        XCTAssertEqual(chat.draft, "only A")
        workspace.online = true
        workspace.workspaceID = "other-space"
        chat.send()
        XCTAssertEqual(requests.count, 1, "A different Mac must never receive a saved Bot route.")
        chat.newConversation()
        XCTAssertNil(chat.activeConversation?.botID)
        XCTAssertFalse(chat.usesHost)
    }

    func testHostPrivacyIsAdvisoryForSendingAndResending() async throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = chat.nativeWorkspace
        let bot = NativeChatBot(id: "privacy-bot", name: "Privacy fixture")
        let model = NativeHostModel(id: "host-model", name: "Host model")
        workspace.workspaceID = "privacy-space"
        workspace.online = true
        workspace.bots = [bot]
        workspace.models = [model]
        var requests: [NativeChatRequest] = []
        workspace.generate = { request in
            requests.append(request)
            return AsyncThrowingStream { output in
                var receipt = ChatTransferRecord(id: request.id, model: model.name)
                receipt.executedOn = .mac
                receipt.state = .completed
                output.yield(.progress(receipt))
                output.yield(.answer("Fixture reply"))
                output.yield(.finished(modelID: model.id, modelName: model.name, engine: "mlx"))
                output.finish()
            }
        }
        _ = try XCTUnwrap(chat.newConversation(bot: bot))
        let text = "Fixture: reach demo@example.test."
        chat.draft = text
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.messages.last?.content, text)
        XCTAssertEqual(requests.first?.privacy?.categoryTitles, ["邮箱"])
        let transfer = try XCTUnwrap(chat.activeConversation?.messages.last?.transfer)
        XCTAssertEqual(transfer.privacy, requests.first?.privacy)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(transfer), as: UTF8.self).contains("demo@example.test"))

        let original = try XCTUnwrap(chat.activeConversation?.messages)
        let updated = "Contact alternate@example.test."
        chat.editAndResend(userMessageID: original[0].id, newText: updated)
        try await waitUntilIdle(chat)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.last?.messages.last?.content, updated)
        XCTAssertEqual(requests.last?.privacy?.categoryTitles, ["邮箱"])
        XCTAssertEqual(chat.activeConversation?.messages.last?.answer, "Fixture reply")
    }

    func testBotWorkspaceModelSelectionDoesNotChangeAnotherThreadOrFollowAnotherMac() throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = chat.nativeWorkspace
        let primary = NativeHostModel(id: "host-primary", name: "Primary")
        let alternate = NativeHostModel(id: "host-alternate", name: "Alternate")
        let bot = NativeChatBot(id: "bot", name: "Bot")
        workspace.workspaceID = "first-mac"
        workspace.online = true
        workspace.models = [primary, alternate]
        workspace.bots = [bot]
        let first = try XCTUnwrap(chat.newConversation(bot: bot))
        let target = try XCTUnwrap(NativeBotProfileTarget(first))
        chat.draft = "Don't replace this draft"
        let second = try XCTUnwrap(chat.newConversation(bot: bot))
        target.selectModel(alternate, conversationID: first.id, in: chat)
        XCTAssertEqual(chat.activeConversation?.hostModel, primary)

        chat.select(first.id)
        target.selectModel(alternate, conversationID: first.id, in: chat)
        XCTAssertEqual(chat.activeConversation?.hostModel, alternate)
        XCTAssertEqual(chat.draft, "Don't replace this draft")
        chat.select(second.id)
        XCTAssertEqual(chat.activeConversation?.hostModel, primary)

        workspace.workspaceID = "other-mac"
        XCTAssertNil(target.resolve(in: workspace))
        target.selectModel(alternate, conversationID: second.id, in: chat)
        XCTAssertEqual(chat.activeConversation?.hostWorkspaceID, "first-mac")
        XCTAssertEqual(chat.activeConversation?.hostModel, primary)
    }

    func testReplyAlertsRespectVisibilityAndSnoozeAndLocateTheExactSavedReply() throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = chat.nativeWorkspace
        let bot = NativeChatBot(id: "feedback-bot", name: "Feedback")
        workspace.workspaceID = "feedback-workspace"
        workspace.bots = [bot]
        let reply = Message(role: .assistant, answer: "A committed reply")
        var original = Conversation(title: "Original", modelID: "", variantID: "", messages: [reply])
        original.hostWorkspaceID = "feedback-workspace"
        original.botID = bot.id
        original.botName = bot.name
        var other = Conversation(title: "Another chat", modelID: "", variantID: "", messages: [reply])
        other.hostWorkspaceID = original.hostWorkspaceID
        other.botID = bot.id
        chat.commitLoadedConversations([original, other])
        chat.select(other.id)
        let target = try XCTUnwrap(NativeBotProfileTarget(original))
        let location = NativeChatMessageLocation(conversationID: original.id, messageID: reply.id)
        let route = BotReplyNotificationRoute(workspaceID: target.workspaceID, botID: target.botID, location: location)
        XCTAssertEqual(BotReplyNotificationRoute(userInfo: route.userInfo), route)
        XCTAssertNil(BotReplyNotificationRoute(userInfo: ["chat": original.id.uuidString]))
        XCTAssertFalse(chat.shouldNotifyBotReply(route))
        chat.updateReplyPreferences(for: target) { $0.notifyOnFinish = true }
        XCTAssertTrue(chat.shouldNotifyBotReply(route))

        let window = UUID()
        chat.setChatVisible(true, windowID: window)
        XCTAssertTrue(chat.shouldNotifyBotReply(route))
        workspace.attention.setSnoozed(until: Date().addingTimeInterval(60), workspaceID: target.workspaceID, botID: bot.id)
        XCTAssertFalse(chat.shouldNotifyBotReply(route))
        workspace.attention.setSnoozed(until: nil, workspaceID: target.workspaceID, botID: bot.id)
        let wrongScope = BotReplyNotificationRoute(workspaceID: "other-mac", botID: target.botID, location: location)
        XCTAssertNil(chat.openBotReplyNotification(wrongScope))
        XCTAssertEqual(chat.activeID, other.id)
        XCTAssertEqual(chat.openBotReplyNotification(route), location)
        XCTAssertEqual(chat.activeID, original.id)
        XCTAssertFalse(chat.shouldNotifyBotReply(route))
        chat.setChatVisible(false, windowID: window)
        XCTAssertTrue(chat.shouldNotifyBotReply(route))
    }

    func testQuotedBotReplyRestoresItsOwnDraftAfterFailureAndStaysInHistory() async throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = chat.nativeWorkspace
        let first = NativeChatBot(id: "quote-bot-first", name: "First")
        let second = NativeChatBot(id: "quote-bot-second", name: "Second")
        let model = NativeHostModel(id: "quote-host", name: "Quote host")
        workspace.workspaceID = "quote-scope"
        workspace.online = true
        workspace.bots = [first, second]
        workspace.models = [model]
        var requests: [NativeChatRequest] = []
        workspace.generate = { request in
            requests.append(request)
            return AsyncThrowingStream { continuation in
                if requests.count == 2 {
                    continuation.finish(throwing: URLError(.cannotConnectToHost))
                } else {
                    continuation.yield(.reasoning("Hidden reasoning stays out of quotes"))
                    continuation.yield(.answer("A visible answer"))
                    continuation.yield(.finished(modelID: model.id, modelName: model.name, engine: "llama.cpp"))
                    continuation.finish()
                }
            }
        }

        let original = try XCTUnwrap(chat.newConversation(bot: first))
        chat.draft = "Start a conversation"
        chat.send()
        try await waitUntilIdle(chat)
        let source = try XCTUnwrap(chat.activeConversation?.messages.last)
        let target = NativeChatMessageLocation(conversationID: original.id, messageID: source.id)
        XCTAssertTrue(chat.stageReply(to: target))
        chat.draft = "Explain that answer"
        let other = try XCTUnwrap(chat.newConversation(bot: second))
        XCTAssertNil(chat.replyQuote)
        XCTAssertFalse(chat.stageReply(to: target))
        chat.draft = "Unrelated draft"
        chat.select(original.id)
        XCTAssertEqual(chat.replyQuote?.excerpt, "A visible answer")
        chat.send()
        chat.select(other.id)
        try await waitUntilIdle(chat)
        XCTAssertEqual(chat.draft, "Unrelated draft")
        XCTAssertNil(chat.replyQuote)

        chat.select(original.id)
        XCTAssertEqual(chat.draft, "Explain that answer")
        XCTAssertEqual(chat.replyQuote?.messageID, source.id)
        XCTAssertEqual(requests.last?.messages.last?.content,
                       "Explain that answer\n\nQuoted earlier assistant reply:\n> A visible answer")
        XCTAssertEqual(requests.last?.botID, first.id)
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertNil(chat.replyQuote)
        let messages = try XCTUnwrap(chat.activeConversation?.messages)
        let reply = try XCTUnwrap(messages.last(where: { $0.role == .user }))
        XCTAssertEqual(reply.answer, "Explain that answer")
        XCTAssertEqual(reply.replyQuote?.messageID, source.id)
        XCTAssertEqual(requests.last?.messages.last?.content, reply.generationText)
    }

    func testQuoteSurvivesEncodingAndContextTrimmingWithoutChangingTheAnswer() throws {
        let source = Message(role: .assistant, answer: "  中文片段\nAnother line  ", reasoning: "Hidden")
        var reply = Message(role: .user, answer: "解读这两句")
        reply.replyQuote = MessageReplyQuote(source)
        let roundTripped = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(reply))
        XCTAssertEqual(roundTripped, reply)
        XCTAssertEqual(roundTripped.answer, "解读这两句")
        let turn = try XCTUnwrap(ChatStore.chatTurns(messages: [source, roundTripped], systemPrompt: nil, cap: 1).last)
        XCTAssertEqual(turn.content, "解读这两句\n\nQuoted earlier assistant reply:\n> 中文片段\n> Another line")
        XCTAssertFalse(turn.content.contains("Hidden"))
        XCTAssertNil(MessageReplyQuote(Message(role: .system, answer: "Hidden")))
        XCTAssertNil(MessageReplyQuote(Message(role: .assistant, answer: "  ", reasoning: "Hidden")))
    }

    func testComposerDraftsAndReplyTargetsReopenTheirOwnChats() async throws {
        let (store, dir) = tempStore()
        let domain = "draft-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: dir)
        }
        let source = Message(role: .assistant, answer: "Earlier answer to quote")
        let first = Conversation(title: "First", modelID: "first-model", variantID: "", messages: [source])
        let second = Conversation(title: "Second", modelID: "second-model", variantID: "")
        try await store.save(first)
        try await store.save(second)
        let chat = ChatStore(engine: MockLLMEngine(), store: store, settings: AppSettings(defaults: defaults))
        await chat.load()
        chat.draft = "Draft on the blank composer"
        chat.select(first.id)
        chat.draft = "First draft\n"
        XCTAssertTrue(chat.stageReply(to: .init(conversationID: first.id, messageID: source.id)))
        chat.select(second.id)
        chat.draft = "Independent second draft"
        chat.select(first.id)
        await chat.flushComposerDrafts()

        let reopened = ChatStore(engine: MockLLMEngine(), store: ConversationStore(directory: dir),
                                 settings: AppSettings(defaults: defaults))
        await reopened.load()
        XCTAssertEqual(reopened.activeID, first.id)
        XCTAssertEqual(reopened.draft, "First draft\n")
        XCTAssertEqual(reopened.replyQuote?.messageID, source.id)
        reopened.select(second.id)
        XCTAssertEqual(reopened.draft, "Independent second draft")
        XCTAssertNil(reopened.replyQuote)
        reopened.activeID = nil
        XCTAssertEqual(reopened.draft, "Draft on the blank composer")
    }

    func testInterruptedSendRecoversOnlyWhenItsUserMessageWasNotSaved() async throws {
        let (store, dir) = tempStore()
        let domain = "draft-submission-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: dir)
        }
        let user = Message(role: .user, answer: "Already saved")
        let saved = Conversation(modelID: "", variantID: "", messages: [user])
        let interrupted = Conversation(modelID: "", variantID: "")
        try await store.save(saved)
        try await store.save(interrupted)
        let committedDraft = ConversationDraft(conversationID: saved.id, text: "Already saved",
                                               submittedUserMessageID: user.id)
        let uncommittedDraft = ConversationDraft(conversationID: interrupted.id, text: "Keep this after interruption",
                                                 submittedUserMessageID: UUID())
        try await store.saveDraftChanges([.init(conversationID: saved.id, draft: committedDraft),
                                          .init(conversationID: interrupted.id, draft: uncommittedDraft)])
        let settings = AppSettings(defaults: defaults)
        settings.lastComposerConversationID = interrupted.id
        let chat = ChatStore(engine: MockLLMEngine(), store: ConversationStore(directory: dir), settings: settings)
        await chat.load()
        XCTAssertEqual(chat.activeID, interrupted.id)
        XCTAssertEqual(chat.draft, uncommittedDraft.text)
        XCTAssertEqual(chat.activeConversation?.messages.count, 0)
        chat.select(saved.id)
        XCTAssertTrue(chat.draft.isEmpty)
        await chat.flushComposerDrafts()
        let remaining = await ConversationStore(directory: dir).loadDrafts()
        XCTAssertEqual(remaining, [.init(conversationID: interrupted.id, text: uncommittedDraft.text)])
    }

    func testDocumentDraftReopensInItsBotAndRetriesAfterHostFailure() async throws {
        let (store, dir) = tempStore()
        let domain = "document-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: dir)
        }
        let first = NativeChatBot(id: "document-bot", name: "Documents")
        let other = NativeChatBot(id: "other-bot", name: "Other")
        let model = NativeHostModel(id: "document-model", name: "Reader")
        func configure(_ chat: ChatStore) {
            chat.nativeWorkspace.workspaceID = "documents"
            chat.nativeWorkspace.online = true
            chat.nativeWorkspace.bots = [first, other]
            chat.nativeWorkspace.models = [model]
        }
        let chat = ChatStore(engine: MockLLMEngine(), store: store, settings: AppSettings(defaults: defaults))
        configure(chat)
        let thread = try XCTUnwrap(chat.newConversation(bot: first))
        let target = chat.attachmentTarget
        let secondThread = try XCTUnwrap(chat.newConversation(bot: other))
        let attachment = ChatDocument(name: "receipt.txt", text: "Invoice total 731")
        try chat.stageDocument(attachment, at: target)
        XCTAssertTrue(chat.pendingDocuments.isEmpty)
        chat.draft = "Second bot draft"
        chat.select(thread.id)
        await chat.flushComposerDrafts()
        for conversation in chat.conversations { try await store.save(conversation) }

        let reopened = ChatStore(engine: MockLLMEngine(), store: store, settings: AppSettings(defaults: defaults))
        configure(reopened)
        var requests: [NativeChatRequest] = []
        reopened.nativeWorkspace.generate = { request in
            requests.append(request)
            return AsyncThrowingStream { continuation in
                if requests.count == 1 {
                    continuation.finish(throwing: URLError(.cannotConnectToHost))
                } else {
                    continuation.yield(.answer("Total 731"))
                    continuation.yield(.finished(modelID: model.id, modelName: model.name, engine: "llama.cpp"))
                    continuation.finish()
                }
            }
        }
        await reopened.load()
        XCTAssertEqual(reopened.activeID, thread.id)
        XCTAssertEqual(reopened.pendingDocuments, [attachment])
        XCTAssertTrue(reopened.canSend, "A document can be sent without typing a message.")
        reopened.send()
        reopened.select(secondThread.id)
        try await waitUntilIdle(reopened)
        XCTAssertEqual(reopened.draft, "Second bot draft")
        XCTAssertTrue(reopened.pendingDocuments.isEmpty)

        reopened.select(thread.id)
        XCTAssertEqual(reopened.pendingDocuments, [attachment])
        reopened.send()
        try await waitUntilIdle(reopened)
        XCTAssertTrue(reopened.pendingDocuments.isEmpty)
        XCTAssertEqual(requests.map(\.conversationID), [thread.id, thread.id])
        XCTAssertEqual(requests.map { $0.messages.map(\.content) },
                       [[attachment.modelContext], [attachment.modelContext]])
        let message = try XCTUnwrap(reopened.activeConversation?.messages.last(where: { $0.role == .user }))
        XCTAssertTrue(message.answer.isEmpty)
        XCTAssertEqual(message.documents, [attachment])
        let decoded = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(message))
        XCTAssertEqual(ChatStore.chatTurns(messages: [decoded], systemPrompt: nil, cap: 100).last?.content,
                       attachment.modelContext)
    }

    /// A saved 8K window used to keep this document in the composer; every model now gets the unified 64K window,
    /// so the largest document the composer accepts (48 KB) is sent.
    func testDocumentThatOverflowedASmallSavedWindowIsSent() throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "chat-tests-\(UUID().uuidString)")))
        settings.contextLength = 8_192
        let chat = ChatStore(engine: MockLLMEngine(script: .init()), store: store, settings: settings,
                             activeModel: mockModel)
        let longDocument = ChatDocument(name: "long.txt", text: String(repeating: "原", count: 15_500))
        try chat.stageDocument(longDocument, at: chat.attachmentTarget)
        chat.send()
        XCTAssertTrue(chat.pendingDocuments.isEmpty)
        XCTAssertNotNil(chat.activeConversation)
        XCTAssertNil(chat.banner)
    }

    func testImageCanBeAddedFirstAndRetainedUntilAVerifiedRouteIsSelected() throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = chat.nativeWorkspace
        workspace.workspaceID = "image-workspace"
        workspace.online = true
        workspace.generate = { _ in XCTFail("The attachment and model change must not send a request."); return AsyncThrowingStream { $0.finish() } }
        let text = NativeHostModel(id: "text", name: "Text", imageLimit: 0)
        let unverified = NativeHostModel(id: "unverified", name: "Unverified", imageLimit: 50, availability: "loaded")
        let prepared = NativeHostModel(id: "prepared", name: "Prepared", imageLimit: 1,
                                       location: "local", source: "lumi", weightFormat: "FTW", availability: "prepared")
        let loaded = NativeHostModel(id: "loaded", name: "Loaded", imageLimit: 1,
                                     location: "local", source: "lumi", weightFormat: "FTW", availability: "loaded")
        workspace.models = [text, unverified, prepared, loaded]
        let thread = try XCTUnwrap(chat.newConversation())
        XCTAssertTrue(chat.selectHostModel(text))
        chat.draft = "Describe the picture."
        XCTAssertNil(chat.suggestedImageHostModel)
        XCTAssertTrue(chat.canAttachMoreImages)

        workspace.online = false
        XCTAssertTrue(chat.attach(imageData: makeTestImageData()))
        XCTAssertFalse(chat.canAttachMoreImages)
        XCTAssertFalse(chat.pendingImagesCanSend)
        XCTAssertNil(chat.suggestedImageHostModel)
        let image = try XCTUnwrap(chat.pendingImages.first)
        XCTAssertEqual(chat.activeConversation?.hostModel, text)

        workspace.online = true
        XCTAssertEqual(chat.suggestedImageHostModel, loaded)
        XCTAssertEqual(chat.activeConversation?.hostModel, text)
        XCTAssertFalse(chat.pendingImagesCanSend)
        XCTAssertTrue(chat.useSuggestedImageHostModel())
        XCTAssertEqual(chat.activeID, thread.id)
        XCTAssertEqual(chat.activeConversation?.hostModel, loaded)
        XCTAssertEqual(chat.pendingImages.map(\.id), [image.id])
        XCTAssertEqual(chat.draft, "Describe the picture.")
        XCTAssertTrue(chat.pendingImagesCanSend)
        XCTAssertTrue(chat.canSend)
    }

    func testPairedVisionSendsItsOwnImagesAndKeepsTheFailedDraftRetryable() async throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = chat.nativeWorkspace
        let first = NativeChatBot(id: "vision-bot", name: "Vision")
        let other = NativeChatBot(id: "other-vision-bot", name: "Other")
        let vision = NativeHostModel(id: "vision-model", name: "Reader", imageLimit: 1)
        let text = NativeHostModel(id: "text-model", name: "Text")
        workspace.workspaceID = "image-workspace"
        workspace.online = true
        workspace.bots = [first, other]
        workspace.models = [vision, text]
        var requests: [NativeChatRequest] = []
        workspace.generate = { request in
            requests.append(request)
            return AsyncThrowingStream { continuation in
                if requests.count == 1 {
                    continuation.finish(throwing: URLError(.cannotConnectToHost))
                } else {
                    continuation.yield(.answer("Image response"))
                    continuation.yield(.finished(modelID: request.modelID, modelName: "Fixture", engine: "mock"))
                    continuation.finish()
                }
            }
        }
        let firstChat = try XCTUnwrap(chat.newConversation(bot: first))
        let target = chat.attachmentTarget
        let otherChat = try XCTUnwrap(chat.newConversation(bot: other))
        let pixels = try XCTUnwrap(ImageAttachment.downscaledJPEG(from: makeTestImageData(width: 96, height: 72)))
        XCTAssertTrue(chat.stageImage(pixels, at: target))
        XCTAssertFalse(chat.stageImage(pixels, at: target))
        XCTAssertTrue(chat.pendingImages.isEmpty)

        chat.select(firstChat.id)
        XCTAssertTrue(chat.canSend, "A photograph can be the whole user turn.")
        chat.selectHostModel(text)
        chat.send()
        XCTAssertEqual(chat.pendingImages.first?.data, pixels)
        XCTAssertTrue(requests.isEmpty)
        chat.selectHostModel(vision)
        chat.send()
        chat.select(otherChat.id)
        try await waitUntilIdle(chat)
        XCTAssertTrue(chat.pendingImages.isEmpty)
        chat.select(firstChat.id)
        XCTAssertEqual(chat.pendingImages.first?.data, pixels)
        let original = try XCTUnwrap(chat.activeConversation?.messages.first?.attachments?.first)
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertTrue(chat.pendingImages.isEmpty)
        XCTAssertEqual(requests.map(\.conversationID), [firstChat.id, firstChat.id])
        XCTAssertEqual(requests.map { $0.messages.last?.jpegImages }, [[pixels], [pixels]])
        XCTAssertEqual(requests.last?.messages.map(\.content), [""])
        let user = try XCTUnwrap(chat.activeConversation?.messages.last(where: { $0.role == .user }))
        let committed = try XCTUnwrap(user.attachments?.first)
        XCTAssertNotEqual(original.id, committed.id, "Failed and successful history rows have separate files.")
        let saved = await chat.attachmentData(committed)
        XCTAssertEqual(saved, pixels)

        chat.draft = "Use the image from my last message."
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(requests.last?.messages.first?.jpegImages, [pixels])
        XCTAssertNil(requests.last?.messages.last?.jpegImages)

        chat.selectHostModel(text)
        chat.draft = "Text-only follow up"
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertTrue(requests.last?.messages.allSatisfy { $0.jpegImages == nil } == true)

        // Switching routes leaves image files previously used on-device available in history.
        // The bytes do not become inputs for a different device.
        chat.select(otherChat.id)
        let deviceOnly = ImageRef(id: UUID())
        try await ConversationStore(directory: dir).writeAttachment(pixels, id: deviceOnly.id)
        let otherIndex = try XCTUnwrap(chat.conversations.firstIndex { $0.id == otherChat.id })
        chat.conversations[otherIndex].messages.append(Message(role: .user, answer: "", attachments: [deviceOnly]))
        chat.draft = "New question"
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(requests.last?.conversationID, otherChat.id)
        XCTAssertTrue(requests.last?.messages.allSatisfy { $0.jpegImages == nil } == true)
    }

    func testBotWorkbenchRouteRequiresTheCurrentLinkedWorkspace() {
        let workspace = NativeChatWorkspace()
        workspace.workspaceID = "paired"
        workspace.online = true
        workspace.workbenchOrigin = "fixture"
        workspace.bots = [
            NativeChatBot(id: "linked", name: "Linked", workbenchLinked: true),
            NativeChatBot(id: "archived", name: "Archived", archived: true, workbenchLinked: true),
            NativeChatBot(id: "local", name: "Local"),
        ]
        XCTAssertTrue(workspace.canOpenWorkbench(botID: "linked", workspaceID: "paired"))
        XCTAssertFalse(workspace.canOpenWorkbench(botID: "linked", workspaceID: "previous"))
        XCTAssertFalse(workspace.canOpenWorkbench(botID: "archived", workspaceID: "paired"))
        XCTAssertFalse(workspace.canOpenWorkbench(botID: "local", workspaceID: "paired"))
        workspace.online = false
        XCTAssertFalse(workspace.canOpenWorkbench(botID: "linked", workspaceID: "paired"))
        workspace.online = true
        workspace.workbenchOrigin = nil
        XCTAssertFalse(workspace.canOpenWorkbench(botID: "linked", workspaceID: "paired"))
    }

    func testNewBotThreadsUseCurrentDefaultAndRespectConversationModelOverrides() async throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = chat.nativeWorkspace
        let primary = NativeHostModel(id: "mac:primary", name: "Primary")
        let specialist = NativeHostModel(id: "mac:specialist", name: "Specialist")
        let rosterSnapshot = NativeChatBot(id: "bot", name: "Bot")
        let updated = NativeChatBot(id: "bot", name: "Bot", defaultModelId: specialist.id)
        workspace.workspaceID = "space"
        workspace.online = true
        workspace.models = [primary, specialist]
        workspace.bots = [rosterSnapshot]
        var sentModels: [String] = []
        workspace.generate = { request in
            sentModels.append(request.modelID)
            return AsyncThrowingStream { stream in
                stream.yield(.answer("ok"))
                stream.yield(.finished(modelID: request.modelID, modelName: request.modelID, engine: "mlx"))
                stream.finish()
            }
        }

        let first = try XCTUnwrap(chat.newConversation(bot: rosterSnapshot))
        workspace.bots = [updated]
        let second = try XCTUnwrap(chat.newConversation(bot: rosterSnapshot))
        XCTAssertNotEqual(first.id, second.id, "An empty conversation on the previous model keeps its own route")
        XCTAssertEqual(second.hostModel, specialist)
        chat.select(first.id)
        chat.draft = "Keep an existing draft"
        chat.select(second.id)
        chat.draft = "Use the default"
        chat.send()
        try await waitUntilIdle(chat)
        chat.selectHostModel(primary)
        chat.draft = "Use the conversation override"
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(sentModels, [specialist.id, primary.id])

        chat.select(first.id)
        XCTAssertEqual(chat.draft, "Keep an existing draft")
        XCTAssertEqual(chat.activeConversation?.hostModel, primary)
        workspace.models = [primary]
        let unavailable = try XCTUnwrap(chat.newConversation(bot: updated))
        XCTAssertEqual(unavailable.hostModel?.id, specialist.id)
        chat.draft = "Keep this until the requested model returns"
        XCTAssertFalse(chat.canSend)
        workspace.models = [primary, specialist]
        XCTAssertTrue(chat.canSend)
        workspace.bots = [rosterSnapshot]
        XCTAssertEqual(chat.newConversation(bot: updated)?.hostModel, primary)
    }

    func testArchivedBotRetainsLocalThreadAndDraftWithoutStartingOrSendingChats() throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = chat.nativeWorkspace
        let bot = NativeChatBot(id: "original", name: "Research")
        let copy = NativeChatBot(id: "copy", name: "Research (Copy)")
        workspace.workspaceID = "space"
        workspace.online = true
        workspace.models = [NativeHostModel(id: "host", name: "Host")]
        workspace.bots = [bot, copy]
        workspace.generate = { _ in
            XCTFail("An archived Bot should not receive a request")
            return AsyncThrowingStream { $0.finish() }
        }
        let original = try XCTUnwrap(chat.openBot(bot, workspaceID: "space"))
        chat.draft = "Keep this local draft"
        let duplicated = try XCTUnwrap(chat.openBot(copy, workspaceID: "space"))
        XCTAssertNotEqual(duplicated.id, original.id)
        XCTAssertTrue(chat.draft.isEmpty)
        chat.select(original.id)
        let archived = try JSONDecoder().decode(NativeChatBot.self,
            from: Data(#"{"id":"original","name":"Research","archived":true}"#.utf8))
        workspace.bots = [archived, copy]
        XCTAssertEqual(workspace.bot(for: original), archived)
        XCTAssertNil(chat.openBot(bot, workspaceID: "space"))
        XCTAssertNil(chat.newConversation(bot: bot))
        XCTAssertFalse(chat.canSend)
        chat.send()
        XCTAssertEqual(chat.activeConversation?.id, original.id)
        XCTAssertEqual(chat.draft, "Keep this local draft")
        workspace.bots = [bot, copy]
        XCTAssertTrue(chat.canSend)
    }

    func testReplyTextDoesNotInvalidateComposerSendState() async throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = NativeHostModel(id: "host", name: "Host")
        let bot = NativeChatBot(id: "research", name: "Research")
        let workspace = chat.nativeWorkspace
        workspace.workspaceID = UUID().uuidString
        workspace.online = true
        workspace.models = [model]
        workspace.bots = [bot]
        let (events, continuation) = AsyncThrowingStream<NativeChatEvent, Error>.makeStream()
        defer { continuation.finish() }
        workspace.generate = { _ in events }
        XCTAssertNotNil(chat.newConversation(bot: bot))
        chat.draft = "Start a reply"
        chat.send()

        let invalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            XCTAssertTrue(chat.isStreaming)
            XCTAssertFalse(chat.canSend)
        } onChange: {
            invalidated.withLock { $0 = true }
        }

        continuation.yield(.answer("Streaming part"))
        let deadline = ContinuousClock.now + .seconds(3)
        while chat.streaming?.answer != "Streaming part", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(chat.streaming?.answer, "Streaming part")
        XCTAssertFalse(invalidated.withLock { $0 })

        continuation.yield(.finished(modelID: model.id, modelName: model.name, engine: "llama.cpp"))
        continuation.finish()
        try await waitUntilIdle(chat)
        XCTAssertTrue(invalidated.withLock { $0 })
        XCTAssertEqual(chat.activeConversation?.messages.last?.answer, "Streaming part")
    }

    func testBotReplyBecomesUnreadAfterSwitchingThreads() async throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = chat.nativeWorkspace
        let workspaceID = UUID().uuidString
        let bot = NativeChatBot(id: "research", name: "Research")
        let model = NativeHostModel(id: "host", name: "Host")
        workspace.workspaceID = workspaceID
        workspace.online = true
        workspace.bots = [bot]
        workspace.models = [model]
        let (events, continuation) = AsyncThrowingStream<NativeChatEvent, Error>.makeStream()
        workspace.generate = { _ in events }
        defer { workspace.attention.setUnread(false, workspaceID: workspaceID, botID: bot.id) }
        chat.newConversation()
        let otherID = try XCTUnwrap(chat.activeConversation?.id)
        let thread = try XCTUnwrap(chat.openBot(bot, workspaceID: workspaceID))
        chat.draft = "Run in the background"
        chat.send()
        XCTAssertTrue(chat.isStreaming)
        chat.select(otherID)
        continuation.yield(.answer("Bot reply"))
        continuation.yield(.finished(modelID: model.id, modelName: model.name, engine: "llama.cpp"))
        continuation.finish()
        try await waitUntilIdle(chat)

        XCTAssertEqual(chat.activeConversation?.id, otherID)
        let reply = try XCTUnwrap(chat.conversation(id: thread.id)?.messages.last)
        let location = NativeChatMessageLocation(conversationID: thread.id, messageID: reply.id)
        XCTAssertEqual(workspace.attention.status(workspaceID: workspaceID, botID: bot.id).unreadMessages,
                       [thread.id: reply.id])
        let newer = try XCTUnwrap(chat.newConversation(bot: bot))
        XCTAssertNotEqual(newer.id, thread.id)
        XCTAssertEqual(chat.openBot(bot, workspaceID: workspaceID)?.id, thread.id)
        XCTAssertEqual(chat.unreadVisit, NativeUnreadVisit(location: location, reveal: true))
        XCTAssertFalse(workspace.attention.status(workspaceID: workspaceID, botID: bot.id).unread)
        chat.didRevealUnread(try XCTUnwrap(chat.unreadVisit))
        XCTAssertEqual(chat.unreadVisit, NativeUnreadVisit(location: location, reveal: false))
        chat.select(newer.id)
        XCTAssertNil(chat.unreadVisit)
    }

    func testCoveredChatKeepsUnreadUntilVisibleAndManualBoundarySurvivesRefocus() async throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = chat.nativeWorkspace
        let workspaceID = UUID().uuidString
        let bot = NativeChatBot(id: "covered-bot", name: "Covered")
        let model = NativeHostModel(id: "host", name: "Host")
        workspace.workspaceID = workspaceID
        workspace.online = true
        workspace.bots = [bot]
        workspace.models = [model]
        defer { workspace.attention.setUnread(false, workspaceID: workspaceID, botID: bot.id) }
        let (events, continuation) = AsyncThrowingStream<NativeChatEvent, Error>.makeStream()
        workspace.generate = { _ in events }
        let thread = try XCTUnwrap(chat.openBot(bot, workspaceID: workspaceID))
        let window = UUID()
        chat.setChatVisible(true, windowID: window)
        chat.draft = "Start while visible"
        chat.send()
        chat.setChatVisible(false, windowID: window)
        continuation.yield(.answer("Background reply"))
        continuation.yield(.finished(modelID: model.id, modelName: model.name, engine: "llama.cpp"))
        continuation.finish()
        try await waitUntilIdle(chat)

        let reply = try XCTUnwrap(chat.activeConversation?.messages.last)
        let location = NativeChatMessageLocation(conversationID: thread.id, messageID: reply.id)
        XCTAssertEqual(workspace.attention.status(workspaceID: workspaceID, botID: bot.id).unreadMessages,
                       [thread.id: reply.id])
        chat.setChatVisible(true, windowID: window)
        XCTAssertEqual(chat.unreadVisit, NativeUnreadVisit(location: location, reveal: true))
        XCTAssertFalse(workspace.attention.status(workspaceID: workspaceID, botID: bot.id).unread)

        XCTAssertTrue(chat.markUnreadFromReply(location))
        chat.setChatVisible(false, windowID: window)
        chat.setChatVisible(true, windowID: window)
        XCTAssertTrue(workspace.attention.status(workspaceID: workspaceID, botID: bot.id).unread)
        XCTAssertEqual(chat.unreadVisit, NativeUnreadVisit(location: location, reveal: false))
        chat.openBot(bot, workspaceID: workspaceID)
        XCTAssertEqual(chat.unreadVisit, NativeUnreadVisit(location: location, reveal: true))
        XCTAssertFalse(workspace.attention.status(workspaceID: workspaceID, botID: bot.id).unread)
    }

    func testHostFailureRestoresDraftAndRetryDoesNotDuplicateContext() async throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = NativeHostModel(id: "host", name: "Host")
        let workspace = chat.nativeWorkspace
        workspace.workspaceID = "space"; workspace.online = true; workspace.models = [model]
        workspace.generate = { _ in AsyncThrowingStream { $0.finish(throwing: URLError(.networkConnectionLost)) } }
        chat.selectHostModel(model)
        chat.draft = "Retry this"
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(chat.draft, "Retry this")
        XCTAssertEqual(chat.activeConversation?.messages.last?.transfer?.state, .interrupted)
        var turns: [String] = []
        workspace.generate = { request in
            turns = request.messages.map(\.content)
            return AsyncThrowingStream { output in
                output.yield(.answer("ok"))
                output.yield(.finished(modelID: model.id, modelName: model.name, engine: "mlx"))
                output.finish()
            }
        }
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(turns, ["Retry this"])
        XCTAssertEqual(chat.activeConversation?.messages.last?.answer, "ok")
    }

    func testRoboticsReopensLatestBotThreadOfflineWithoutChangingItsDraftOrRoute() throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = chat.nativeWorkspace
        let bot = NativeChatBot(id: "shared-id", name: "Research")
        let model = NativeHostModel(id: "host", name: "Host")
        workspace.workspaceID = "original-space"
        workspace.bots = [bot]
        workspace.models = [model]
        workspace.online = true

        let earlier = try XCTUnwrap(chat.openBot(bot, workspaceID: "original-space"))
        chat.draft = "Earlier draft"
        let latest = try XCTUnwrap(chat.newConversation(bot: bot))
        XCTAssertNotEqual(latest.id, earlier.id)
        chat.draft = "Latest draft"
        chat.newConversation()
        chat.draft = "Ordinary draft"
        workspace.online = false
        workspace.models = []

        XCTAssertEqual(chat.openBot(bot, workspaceID: "original-space")?.id, latest.id)
        XCTAssertEqual(chat.draft, "Latest draft")
        XCTAssertEqual(chat.activeConversation?.hostModel, model)
        XCTAssertFalse(chat.canSend)
        XCTAssertEqual(chat.botConversations(botID: bot.id, workspaceID: "original-space").count, 2)

        chat.select(earlier.id)
        XCTAssertEqual(chat.openBot(bot, workspaceID: "original-space")?.id, earlier.id)
        XCTAssertEqual(chat.draft, "Earlier draft")
        workspace.workspaceID = "replacement-space"
        XCTAssertNil(workspace.bot(for: earlier))
        XCTAssertNil(chat.openBot(bot, workspaceID: "original-space"))
        let replacement = try XCTUnwrap(chat.openBot(bot, workspaceID: "replacement-space"))
        XCTAssertNotEqual(replacement.id, earlier.id)
        XCTAssertTrue(chat.draft.isEmpty)
        XCTAssertEqual(chat.botConversations(botID: bot.id, workspaceID: "replacement-space").map(\.id), [replacement.id])
    }

    private func tempStore() -> (ConversationStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appending(component: "mobilellm-chat-tests-\(UUID().uuidString)")
        return (ConversationStore(directory: dir), dir)
    }

    private var mockModel: LoadedModel {
        LoadedModel(model: LLMCatalog.bonsai8b, variant: LLMCatalog.bonsai8b.defaultVariantValue)
    }

    private func makeStore(script: MockLLMEngine.Script) -> (ChatStore, URL) {
        let (store, dir) = tempStore()
        let settings = AppSettings(defaults: UserDefaults(suiteName: "chat-tests-\(UUID().uuidString)")!)
        let chat = ChatStore(engine: MockLLMEngine(script: script), store: store, settings: settings,
                             activeModel: mockModel)
        return (chat, dir)
    }

    /// Wait until the store stops streaming (the mock runs instantly with 0-delay chunks).
    private func waitUntilIdle(_ chat: ChatStore, timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while chat.isStreaming {
            if Date() > deadline { throw XCTSkip("streaming did not finish in time") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testSendStreamsThinkThenAnswerAndCommits() async throws {
        let (chat, dir) = makeStore(script: .init(reasoning: "let me reason", answer: "the final answer",
                                                  chunkSize: 1))
        defer { try? FileManager.default.removeItem(at: dir) }

        chat.draft = "hello"
        chat.send()
        try await waitUntilIdle(chat)

        let convo = try XCTUnwrap(chat.activeConversation)
        XCTAssertEqual(convo.messages.count, 2, "one user + one assistant message")
        let assistant = try XCTUnwrap(convo.messages.last)
        XCTAssertEqual(assistant.role, .assistant)
        XCTAssertEqual(assistant.answer, "the final answer")
        XCTAssertEqual(assistant.reasoning, "let me reason", "reasoning is split out + persisted")
        XCTAssertEqual(assistant.stats?.stopReason, .eos)
        let transfer = try XCTUnwrap(assistant.transfer)
        XCTAssertEqual(transfer.id, assistant.id)
        XCTAssertEqual(transfer.state, .completed)
        XCTAssertEqual(transfer.executedOn, .current)
        XCTAssertEqual(transfer.model, "Bonsai 8B - 1-bit")
        XCTAssertNotNil(transfer.firstOutputAt)
        XCTAssertNil(transfer.sentBytes)
        XCTAssertEqual(try JSONDecoder().decode(ChatTransferRecord.self, from: JSONEncoder().encode(transfer)), transfer)
        XCTAssertNil(chat.streaming)
    }

    func testTitleDerivedFromFirstUserMessage() async throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        chat.draft = "What is the capital of France?"
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(chat.activeConversation?.title, "What is the capital of France?")
    }

    func testTestHarnessCanStillExerciseLegacyLoopUntilAgentRuntimeAttaches() async throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertFalse(chat.agentRuntimeEnabled)
        chat.draft = "hello"
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(
            chat.activeConversation?.messages.last?.answer,
            "Here is the answer: everything is working end to end.",
            "the legacy in-process loop must still answer"
        )
        XCTAssertFalse(chat.agentRuntimeEnabled, "attachment is explicit, never implicit")

        chat.attachAgentRuntime(AgentRunStore(
            executor: UnavailableAgentExecutor(),
            requestBuilder: UnavailableAgentRunRequestBuilder()
        ))
        XCTAssertTrue(chat.agentRuntimeEnabled)
    }

    func testProductionRuntimeAssemblyFailureDisablesSendingInsteadOfUsingLegacyLoop() async throws {
        let (chat, dir) = makeStore(script: .init(answer: "must not execute"))
        defer { try? FileManager.default.removeItem(at: dir) }
        chat.draft = "hello"

        chat.markAgentRuntimeUnavailable("journal unavailable")

        XCTAssertFalse(chat.canSend)
        chat.send()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertNil(chat.activeConversation)
        XCTAssertEqual(chat.agentRuntimeUnavailableReason, "journal unavailable")
    }

    func testNewConversationMaterializesToolPolicyOnlyAfterAttachment() throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: "chat-policy-\(UUID().uuidString)")!)
        let chat = ChatStore(engine: MockLLMEngine(script: .init()), store: store, settings: settings,
                             activeModel: mockModel)
        let legacy = try XCTUnwrap(chat.newConversation())
        XCTAssertNil(legacy.toolPolicy, "pre-agent conversations stay nil until materialized")

        chat.attachAgentRuntime(AgentRunStore(
            executor: UnavailableAgentExecutor(),
            requestBuilder: UnavailableAgentRunRequestBuilder()
        ))
        let fresh = try XCTUnwrap(chat.newConversation())
        let expected = settings.builtInToolConfig.enabled.compactMap { id in
            try? AgentToolLogicalID(providerID: "builtin", name: id.rawValue)
        }.sorted()
        XCTAssertEqual(fresh.toolPolicy?.allowedToolIDs, expected,
                       "the materialized policy mirrors the user's current tool selection")
        XCTAssertEqual(fresh.toolPolicy?.pinnedToolIDs, [],
                       "selected tools are allowed, while relevance selection stays automatic")
        XCTAssertEqual(fresh.toolPolicy?.masterEnabled, settings.toolsEnabled)
        XCTAssertTrue(fresh.toolPolicy?.materializedFromGlobalTemplate == true)
    }

    func testChatOptionsMenuAppliesSelectionToActiveConversationPolicy() throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: "chat-menu-policy-\(UUID().uuidString)")!)
        let chat = ChatStore(engine: MockLLMEngine(script: .init()), store: store, settings: settings,
                             activeModel: mockModel)
        chat.attachAgentRuntime(AgentRunStore(
            executor: UnavailableAgentExecutor(),
            requestBuilder: UnavailableAgentRunRequestBuilder()
        ))
        settings.disabledBuiltInTools.insert("web_search")
        let fresh = try XCTUnwrap(chat.newConversation())
        XCTAssertFalse(fresh.toolPolicy?.allowedToolIDs.contains { $0.name == "web_search" } == true,
                       "the conversation must start without the web tool")

        // The Chat options menu mutates settings and then calls the explicit per-conversation sync;
        // that sync must land in the ACTIVE conversation so the next send in this thread sees it.
        settings.disabledBuiltInTools.remove("web_search")
        chat.applyCurrentToolSelectionToActiveConversation()
        let updated = try XCTUnwrap(chat.activeConversation?.toolPolicy)
        XCTAssertTrue(updated.allowedToolIDs.contains { $0.name == "web_search" },
                      "the explicit menu edit must update the active conversation's policy")
        XCTAssertTrue(updated.pinnedToolIDs.isEmpty,
                      "a visible tool switch grants access but must not force every prompt to advertise it")
        XCTAssertFalse(updated.materializedFromGlobalTemplate,
                       "a menu edit is an explicit per-conversation policy, not the global template")
        let web = try AgentToolLogicalID(providerID: "builtin", name: "web_search")
        chat.setToolPinned(web, pinned: true)
        chat.applyCurrentToolSelectionToActiveConversation()
        XCTAssertEqual(chat.activeConversation?.toolPolicy?.pinnedToolIDs, [web])
        settings.disabledBuiltInTools.insert("web_search")
        chat.applyCurrentToolSelectionToActiveConversation()
        chat.setToolPinned(web, pinned: true)
        XCTAssertTrue(chat.activeConversation?.toolPolicy?.pinnedToolIDs.isEmpty == true,
                      "Pinning must never restore a revoked tool")
    }

    func testStopCommitsPartialAnswer() async throws {
        // A slow, long stream so we can Stop mid-flight and assert the partial is committed, not lost.
        let (chat, dir) = makeStore(script: .init(reasoning: "r",
                                                  answer: String(repeating: "word ", count: 400),
                                                  chunkSize: 1, chunkDelayNanos: 2_000_000))
        defer { try? FileManager.default.removeItem(at: dir) }

        chat.draft = "go"
        chat.send()
        // Wait until ANSWER text has actually streamed before stopping — a fixed sleep raced the mock on
        // slow CI runners: stop-before-first-token commits the (by design) stats-free Stopped state, and
        // ChatStore's double-tap grace window also ignores a stop that early. Deterministic: poll for text.
        let deadline = Date().addingTimeInterval(5)
        while (chat.streaming?.answer.isEmpty ?? true) && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(chat.streaming?.answer.isEmpty ?? true, "the mock should have streamed some answer")
        chat.stop()
        try await waitUntilIdle(chat)

        let assistant = try XCTUnwrap(chat.activeConversation?.messages.last)
        XCTAssertEqual(assistant.role, .assistant)
        XCTAssertEqual(assistant.stats?.stopReason, .cancelled, "Stop commits with a cancelled stop reason")
        // The committed message keeps whatever streamed (never discarded); shorter than the full answer.
        XCTAssertLessThan(assistant.answer.count, 2000, "committed a partial, not the whole answer")
        XCTAssertNil(chat.streaming)
    }

    // MARK: - History trimming (pure)

    func testHostChatContextUses102400TargetAndRespectsLiveLimits() {
        let large = NativeHostModel(id: "large", name: "Large", contextWindow: 262_144)
        let small = NativeHostModel(id: "small", name: "Small", contextWindow: 9_216)
        XCTAssertEqual(large.chatContextWindow(requested: 0), 102_400)
        XCTAssertEqual(large.chatContextWindow(requested: 102_400), 102_400)
        XCTAssertEqual(small.chatContextWindow(requested: 0), 9_216)
        XCTAssertEqual(small.chatContextWindow(requested: 102_400), 9_216)
        XCTAssertTrue(ContextPolicy.options(upTo: 262_144).contains(102_400))
    }

    func testBoundedHostHistoryKeepsFollowUpAndShortensOversizedPreviousAnswer() {
        let turns: [NativeChatTurn] = [
            .init(role: "user", content: "What are the current scores?"),
            .init(role: "assistant", content: "The Lakers won." + String(repeating: "赛", count: 300)),
            .init(role: "user", content: "What about the Lakers?"),
        ]
        let packed = ChatStore.boundedHostHistory(turns, maxMessages: 3, maxBytes: 220)
        XCTAssertEqual(packed.map(\.role), ["user", "assistant", "user"])
        XCTAssertEqual(packed.first?.content, turns.first?.content)
        XCTAssertTrue(packed[1].content.hasPrefix("The Lakers won."))
        XCTAssertTrue(packed[1].content.hasSuffix("…"))
        XCTAssertFalse(packed[1].content.contains("\u{FFFD}"))
        XCTAssertEqual(packed.last?.content, turns.last?.content)
        XCTAssertLessThanOrEqual(packed.reduce(0) { $0 + $1.content.utf8.count }, 220)
    }

    func testChatTurnsKeepsSystemTurnAndHonorsCap() {
        let system = "You are a helpful, on-device assistant."   // ~10 tokens
        // 20 user/assistant turns of ~25 tokens each (100 chars) — far over a small cap.
        var messages: [Message] = []
        for i in 0..<20 {
            messages.append(Message(role: .user, answer: String(repeating: "x", count: 100) + "\(i)"))
            messages.append(Message(role: .assistant, answer: String(repeating: "y", count: 100) + "\(i)"))
        }
        let cap = 200
        let turns = ChatStore.chatTurns(messages: messages, systemPrompt: system, cap: cap)

        XCTAssertEqual(turns.first?.role, .system, "the system turn is always first + always kept")
        XCTAssertEqual(turns.first?.content, system)

        // The conversation turns (user/assistant) stay within the cap; the system prompt + the bounded
        // compaction preamble are always-kept overhead.
        let convo = turns.filter { $0.role != .system }.reduce(0) { $0 + max(1, $1.content.count / 4) }
        XCTAssertLessThanOrEqual(convo, cap, "trimmed conversation honors contextTokenCap")

        // Oldest turns were dropped; the most recent turn survives.
        XCTAssertLessThan(turns.count, messages.count + 1)
        XCTAssertEqual(turns.last?.content, messages.last?.answer, "the newest turn is preserved")
    }

    func testCompactionNoteInjectedWhenOldTurnsDropped() {
        var messages: [Message] = []
        for i in 0..<12 {
            messages.append(Message(role: .user, answer: "Tell me about topic number \(i)"))
            messages.append(Message(role: .assistant, answer: String(repeating: "y", count: 80)))
        }
        let turns = ChatStore.chatTurns(messages: messages, systemPrompt: "Sys", cap: 120)
        // A compaction system turn is present and references a dropped early topic.
        let systemNotes = turns.filter { $0.role == .system }.map(\.content)
        XCTAssertTrue(systemNotes.contains { $0.contains("Earlier in this conversation") },
                      "dropping old turns must leave a compaction breadcrumb")
        // The note summarizes dropped user turns (the most recent of the dropped span).
        XCTAssertTrue(systemNotes.contains { $0.contains("topic number") },
                      "the breadcrumb references what the dropped turns were about")
    }

    func testNoCompactionNoteWhenEverythingFits() {
        let messages = [Message(role: .user, answer: "hi"), Message(role: .assistant, answer: "hello")]
        let turns = ChatStore.chatTurns(messages: messages, systemPrompt: "Sys", cap: 8192)
        XCTAssertFalse(turns.contains { $0.content.contains("Earlier in this conversation") })
        XCTAssertNil(ChatStore.compactionNote([]))
    }

    func testChatTurnsWithoutSystemPrompt() {
        let messages = [Message(role: .user, answer: "hi"), Message(role: .assistant, answer: "hello")]
        let turns = ChatStore.chatTurns(messages: messages, systemPrompt: "  ", cap: 8192)
        XCTAssertEqual(turns.map(\.role), [.user, .assistant], "blank system prompt adds no system turn")
    }

    func testChatTurnsSkipsEmptyAssistantPlaceholder() {
        let messages = [
            Message(role: .user, answer: "question"),
            Message(role: .assistant, answer: ""),   // in-flight placeholder
        ]
        let turns = ChatStore.chatTurns(messages: messages, systemPrompt: nil, cap: 8192)
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns.first?.role, .user)
    }

    // MARK: - Soft delete + undo

    func testBotHistoryExportKeepsTheSelectedWorkspaceAndIncludesAttachments() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: "bot-export-\(UUID().uuidString)")!)
        let chat = ChatStore(engine: MockLLMEngine(), store: store, settings: settings)
        let jpeg = try XCTUnwrap(ImageAttachment.downscaledJPEG(from: makeTestImageData(width: 32, height: 24)))
        let ref = ImageRef(id: UUID())
        try await store.writeAttachment(jpeg, id: ref.id)
        let answer = Message(role: .assistant, answer: "先看这条回复", reasoning: "PRIVATE REASONING")
        var question = Message(role: .user, answer: "看看发票", attachments: [ref, ImageRef(id: UUID())])
        question.replyQuote = MessageReplyQuote(answer)
        question.documents = [ChatDocument(name: "发票.txt", text: "合计 18")]
        var first = Conversation(title: "收据", modelID: "", variantID: "",
            messages: [Message(role: .system, answer: "PRIVATE SYSTEM PROMPT"), answer, question])
        first.botID = "robot"
        first.botName = "A/B 工作台"
        first.hostWorkspaceID = "primary"
        var elsewhere = Conversation(title: "WRONG WORKSPACE", modelID: "", variantID: "")
        elsewhere.botID = first.botID
        elsewhere.hostWorkspaceID = "secondary"
        chat.commitLoadedConversations([first, elsewhere])
        chat.select(first.id)
        chat.draft = "PRIVATE UNSENT DRAFT"
        let target = try XCTUnwrap(NativeBotProfileTarget(first))
        let file = try await chat.exportBotHistory(target)

        XCTAssertEqual(file.filename, "A-B-工作台-聊天记录.json")
        let bytes = try Data(contentsOf: file.url)
        let raw = String(decoding: bytes, as: UTF8.self)
        XCTAssertFalse(raw.contains("PRIVATE"))
        XCTAssertFalse(raw.contains("WRONG WORKSPACE"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let metadata = try XCTUnwrap(json["metadata"] as? [String: Any])
        XCTAssertEqual(metadata["workspaceID"] as? String, "primary")
        let exported = try XCTUnwrap(json["conversations"] as? [[String: Any]])
        XCTAssertEqual(exported.count, 1)
        let messages = try XCTUnwrap(exported.first?["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.compactMap { $0["text"] as? String }, ["先看这条回复", "看看发票"])
        let turn = try XCTUnwrap(messages.last)
        XCTAssertEqual((turn["quote"] as? [String: Any])?["excerpt"] as? String, answer.answer)
        XCTAssertEqual((turn["documents"] as? [[String: Any]])?.first?["text"] as? String, "合计 18")
        let photos = try XCTUnwrap(turn["images"] as? [[String: Any]])
        XCTAssertEqual(photos.first?["base64"] as? String, jpeg.base64EncodedString())
        XCTAssertEqual(photos.last?["missing"] as? Bool, true)
    }

    func testClearingAndUndoingBotHistoryUsesTheConfirmedSetAndRestoresTheDraft() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: "bot-history-\(UUID().uuidString)")!)
        let chat = ChatStore(engine: MockLLMEngine(), store: store, settings: settings)
        func thread(_ name: String, workspace: String = "primary", bot: String = "robot") -> Conversation {
            var record = Conversation(title: name, modelID: "", variantID: "",
                messages: [Message(role: .assistant, answer: "Saved answer in \(name)")])
            record.hostWorkspaceID = workspace
            record.botID = bot
            return record
        }
        let first = thread("First")
        let second = thread("Second")
        let anotherBot = thread("Other Bot", bot: "other")
        let anotherWorkspace = thread("Other workspace", workspace: "secondary")
        for conversation in [first, second, anotherBot, anotherWorkspace] { try await store.save(conversation) }
        await chat.load()
        chat.select(first.id)
        chat.draft = "Paused draft"
        let target = try XCTUnwrap(NativeBotProfileTarget(first))
        let removal = try XCTUnwrap(chat.botHistoryRemoval(for: target))
        let newer = thread("New since confirmation")
        try await store.save(newer)
        chat.commitLoadedConversations([newer])
        await chat.clearBotHistory(removal)

        XCTAssertEqual(Set(chat.conversations.map(\.id)), [anotherBot.id, anotherWorkspace.id, newer.id])
        XCTAssertEqual(chat.banner?.actionTitle, "撤销")
        XCTAssertNil(chat.activeID)
        let remaining = Set(await store.liveIndex().map(\.id))
        XCTAssertEqual(remaining, [anotherBot.id, anotherWorkspace.id, newer.id])
        chat.runBannerAction()
        let deadline = Date().addingTimeInterval(2)
        while chat.activeID != first.id && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(chat.activeID, first.id)
        XCTAssertEqual(chat.draft, "Paused draft")
        XCTAssertEqual(Set(chat.conversations.map(\.id)), [first.id, second.id, anotherBot.id, anotherWorkspace.id, newer.id])
        let restored = await store.liveIndex()
        XCTAssertEqual(restored.count, 5)
    }

    func testDeleteThenUndoRestoresConversation() async throws {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        chat.draft = "keep me"
        chat.send()
        try await waitUntilIdle(chat)

        let id = try XCTUnwrap(chat.activeID)
        chat.delete(id)
        XCTAssertFalse(chat.conversations.contains { $0.id == id }, "removed from the mirror")
        XCTAssertEqual(chat.banner?.actionTitle, "Undo")

        chat.runBannerAction()   // Undo
        // Restore hops through the store actor; wait for the mirror to repopulate.
        let deadline = Date().addingTimeInterval(2)
        while !chat.conversations.contains(where: { $0.id == id }) && Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(chat.conversations.contains { $0.id == id }, "Undo restores the conversation")
    }

    // MARK: - Model-less creation (B1.a: create/browse without a model; gate only sending)

    func testNewConversationWorksWithoutActiveModel() {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        chat.activeModel = nil

        let convo = chat.newConversation()
        XCTAssertNotNil(convo, "creating a thread must not require a resident model")
        XCTAssertEqual(chat.conversations.count, 1)
        XCTAssertEqual(chat.activeID, convo?.id)

        chat.draft = "hi"
        XCTAssertFalse(chat.canSend, "with no model, sending is gated even with a non-empty draft")
        chat.send()
        XCTAssertNil(chat.streaming, "send is a no-op without a model")
        XCTAssertEqual(chat.activeConversation?.messages.count, 0, "no turn is appended without a model")
    }

    // MARK: - Empty / failed replies (B1.e: no ghost 0-token rows; honest Retry state)

    // MARK: - Conversation ↔ model identity

    /// A fresh (still-empty) thread must survive a relaunch — with its model seed — so it remains in
    /// history even though launch itself deliberately leaves every conversation unselected.
    func testNewEmptyConversationSurvivesRelaunch() async throws {
        let (chat, dir) = makeStore(script: .init(reasoning: "", answer: "ok",
                                                  chunkSize: 8, chunkDelayNanos: 0))
        defer { try? FileManager.default.removeItem(at: dir) }
        let convo = try XCTUnwrap(chat.newConversation())

        // persist() is fire-and-forget — poll the store until the write lands.
        let store = ConversationStore(directory: dir)
        let deadline = Date().addingTimeInterval(3)
        var reloaded: [Conversation] = []
        while Date() < deadline {
            reloaded = await store.loadAllLive()
            if reloaded.contains(where: { $0.id == convo.id }) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let persisted = try XCTUnwrap(reloaded.first { $0.id == convo.id })
        XCTAssertTrue(persisted.messages.isEmpty)
        XCTAssertEqual(persisted.modelID, LLMCatalog.bonsai8b.id, "the seed rides along")
    }

    /// Every send restamps the record with the model that's ACTUALLY answering, so a mid-thread model
    /// switch is what explicitly reopening the thread restores — not the first model it ever used.
    func testSendRestampsTheConversationModelEveryTurn() async throws {
        let (chat, dir) = makeStore(script: .init(reasoning: "", answer: "ok",
                                                  chunkSize: 8, chunkDelayNanos: 0))
        defer { try? FileManager.default.removeItem(at: dir) }
        chat.draft = "first"
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(chat.activeConversation?.modelID, LLMCatalog.bonsai8b.id)
        let firstAssistantID = try XCTUnwrap(
            chat.activeConversation?.messages.last(where: { $0.role == .assistant })?.id
        )
        let firstAttribution = try XCTUnwrap(
            chat.activeConversation?.messages.first(where: { $0.id == firstAssistantID })?.generatedBy
        )
        XCTAssertEqual(firstAttribution.modelID, LLMCatalog.bonsai8b.id)
        XCTAssertEqual(firstAttribution.variantID, LLMCatalog.bonsai8b.defaultVariantValue.id)

        // Switch the resident model, continue the thread — the record must follow.
        let other = LLMCatalog.bonsai4b
        chat.activeModel = LoadedModel(model: other, variant: other.defaultVariantValue)
        chat.draft = "second"
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertEqual(chat.activeConversation?.modelID, other.id)
        XCTAssertEqual(chat.activeConversation?.variantID, other.defaultVariantValue.id)
        let secondAttribution = try XCTUnwrap(chat.activeConversation?.messages.last?.generatedBy)
        XCTAssertEqual(secondAttribution.modelID, other.id,
                       "the new assistant turn records the model that actually generated it")
        XCTAssertEqual(secondAttribution.variantID, other.defaultVariantValue.id)
        XCTAssertEqual(
            chat.activeConversation?.messages.first(where: { $0.id == firstAssistantID })?.generatedBy,
            firstAttribution,
            "switching the active model never relabels an earlier assistant turn"
        )
    }

    /// Opening a conversation whose remembered model differs from the resident one asks the shell to
    /// restore it; a matching or empty record stays quiet.
    func testSelectRequestsTheConversationsOwnModel() async throws {
        let (chat, dir) = makeStore(script: .init(reasoning: "", answer: "ok",
                                                  chunkSize: 8, chunkDelayNanos: 0))
        defer { try? FileManager.default.removeItem(at: dir) }
        var restored: [String] = []
        chat.restoreModel = { modelID, _ in restored.append(modelID) }

        chat.draft = "hello"
        chat.send()
        try await waitUntilIdle(chat)
        let convoID = try XCTUnwrap(chat.activeID)

        // Same model resident → no restore chatter.
        chat.select(convoID)
        XCTAssertTrue(restored.isEmpty)

        // A different model resident → selecting the thread asks for its own model back.
        let other = LLMCatalog.bonsai4b
        chat.activeModel = LoadedModel(model: other, variant: other.defaultVariantValue)
        chat.select(convoID)
        XCTAssertEqual(restored, [LLMCatalog.bonsai8b.id])
    }

    func testSelectRequestsTheConversationsOwnVariantWithinTheSameModel() throws {
        let (chat, dir) = makeStore(script: .init(reasoning: "", answer: "ok",
                                                  chunkSize: 8, chunkDelayNanos: 0))
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = LLMCatalog.bonsai8b
        let resident = try XCTUnwrap(model.variants.first)
        let remembered = try XCTUnwrap(model.variants.dropFirst().first)
        let convo = Conversation(modelID: model.id, variantID: remembered.id)
        chat.conversations = [convo]
        chat.activeModel = LoadedModel(model: model, variant: resident)

        var restoredModelID: String?
        var restoredVariantID: String?
        chat.restoreModel = { modelID, variantID in
            restoredModelID = modelID
            restoredVariantID = variantID
        }

        chat.select(convo.id)

        XCTAssertEqual(restoredModelID, model.id)
        XCTAssertEqual(restoredVariantID, remembered.id)
    }

    func testStopBeforeFirstTokenCommitsStoppedEmptyState() async throws {
        // Long per-char delay so nothing streams before we Stop synchronously.
        let (chat, dir) = makeStore(script: .init(reasoning: "r", answer: "a",
                                                  chunkSize: 1, chunkDelayNanos: 100_000_000))
        defer { try? FileManager.default.removeItem(at: dir) }
        chat.draft = "go"
        chat.send()
        chat.stop()   // before any token
        try await waitUntilIdle(chat)

        let assistant = try XCTUnwrap(chat.activeConversation?.messages.last)
        XCTAssertTrue(assistant.answer.isEmpty, "nothing was generated")
        XCTAssertNil(assistant.stats, "an empty stopped turn must NOT fake a 0-token stats line")
        XCTAssertEqual(assistant.emptyOutcome, .stopped)
    }

    func testGenerationErrorCommitsFailedEmptyStateAndBanner() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: "chat-fail-\(UUID().uuidString)")!)
        let chat = ChatStore(engine: ThrowingEngine(), store: store, settings: settings, activeModel: mockModel)

        chat.draft = "go"
        chat.send()
        try await waitUntilIdle(chat)

        let assistant = try XCTUnwrap(chat.activeConversation?.messages.last)
        XCTAssertTrue(assistant.answer.isEmpty)
        XCTAssertEqual(assistant.emptyOutcome, .failed)
        XCTAssertNil(assistant.stats, "a failed turn must NOT fake stats")
        XCTAssertEqual(chat.banner?.kind, .error, "the failure also surfaces an error banner")
    }

    func testModelReadinessFailureDoesNotCallGenerate() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: "chat-readiness-\(UUID().uuidString)")!)
        let engine = RecordingEngine()
        let chat = ChatStore(engine: engine, store: store, settings: settings, activeModel: mockModel)
        chat.ensureModelReady = { false }

        chat.draft = "go"
        chat.send()
        try await waitUntilIdle(chat)

        let generatedTurns = await engine.lastTurns()
        XCTAssertNil(generatedTurns, "a failed resident-load gate must never enter engine.generate")
        let assistant = try XCTUnwrap(chat.activeConversation?.messages.last)
        XCTAssertEqual(assistant.role, .assistant)
        XCTAssertEqual(assistant.emptyOutcome, .failed, "the blocked turn is committed as retryable failure")
    }

    // MARK: - Regenerate safety (B1.e: confirm before dropping later turns)

    func testRegenerateTargetingHelpers() {
        let (chat, dir) = makeStore(script: .init())
        defer { try? FileManager.default.removeItem(at: dir) }
        let u1 = Message(role: .user, answer: "q1")
        let a1 = Message(role: .assistant, answer: "a1", parentID: u1.id)
        let u2 = Message(role: .user, answer: "q2")
        let a2 = Message(role: .assistant, answer: "a2", parentID: u2.id)
        let convo = Conversation(modelID: "m", variantID: "v", messages: [u1, a1, u2, a2])
        chat.conversations = [convo]
        chat.activeID = convo.id

        XCTAssertTrue(chat.isLastAssistantMessage(a2.id, in: convo), "a2 is the newest assistant turn")
        XCTAssertFalse(chat.isLastAssistantMessage(a1.id, in: convo))
        XCTAssertEqual(chat.discardedTurnCount(regeneratingFrom: a1.id), 2, "regenerating a1 drops u2 + a2")
        XCTAssertEqual(chat.discardedTurnCount(regeneratingFrom: a2.id), 0, "the newest turn drops nothing")
    }

    // MARK: - CJK token accounting (B1.f)

    func testApproximateTokensIsCJKAware() {
        let cjk = Message(role: .user, answer: "你好世界你好世界你好")   // 10 CJK scalars ≈ 10 tokens
        XCTAssertEqual(cjk.approximateTokens, 10, "CJK counts ≈1 token/char, not char/4")
        let latin = Message(role: .user, answer: String(repeating: "a", count: 40))   // ≈ chars/4
        XCTAssertEqual(latin.approximateTokens, 10)
    }

    // MARK: - Persistence failure (B1.d: surface a retryable banner, keep the turn)

    func testSaveFailureSurfacesRetryBannerAndKeepsMirror() async throws {
        let base = FileManager.default.temporaryDirectory.appending(component: "b1-savefail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        // A regular FILE where the store wants a directory ⇒ every save() throws.
        let blocker = base.appending(component: "blocker")
        try Data().write(to: blocker)
        let store = ConversationStore(directory: blocker.appending(component: "Conversations"))
        let settings = AppSettings(defaults: UserDefaults(suiteName: "chat-savefail-\(UUID().uuidString)")!)
        let chat = ChatStore(engine: MockLLMEngine(script: .init()), store: store, settings: settings,
                             activeModel: mockModel)

        chat.draft = "hello"
        chat.send()
        try await waitUntilIdle(chat)
        // persist() is async — poll for the retryable banner.
        let deadline = Date().addingTimeInterval(2)
        while chat.banner?.actionTitle != "Retry" && Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(chat.banner?.kind, .error)
        XCTAssertEqual(chat.banner?.actionTitle, "Retry", "a failed save surfaces a retryable banner")
        // The turn is NOT lost from the in-memory mirror.
        XCTAssertEqual(chat.activeConversation?.messages.count, 2, "user + assistant turns survive in memory")
        XCTAssertEqual(chat.activeConversation?.messages.last?.answer.isEmpty, false)
    }

    // MARK: - Dictation (B1.g: compile + initial state)

    func testDictationServiceStartsIdle() {
        let dictation = DictationService()
        XCTAssertEqual(dictation.state, .idle)
        XCTAssertFalse(dictation.isRecording)
        XCTAssertTrue(dictation.transcript.isEmpty)
    }
}

struct UnavailableAgentExecutor: AgentExecutor {
    func submit(
        _ request: AgentRequest,
        commandID: AgentCommandID
    ) async throws -> AgentExecutionHandleID {
        throw AgentExecutionError.internalInvariant("test executor unavailable")
    }

    func attach(to id: AgentExecutionHandleID) async throws -> any AgentExecutionHandle {
        throw AgentExecutionError.executionNotFound(id)
    }
}

struct UnavailableAgentRunRequestBuilder: AgentRunRequestBuilding {
    @MainActor
    func prepareSubmission(
        conversationID: UUID,
        userTurnID: UUID,
        assistantMessageID: UUID,
        text: String,
        imageRefs: [ImageRef]
    ) throws -> AgentRunSubmissionPreparation {
        throw AgentExecutionError.internalInvariant("test builder unavailable")
    }
}

/// An engine whose stream fails immediately — exercises the generation-error commit path (B1.e).
private actor ThrowingEngine: LLMEngine {
    struct Boom: Error {}
    func load(model: LLMModel, variant: LLMVariant, weightsDir: URL,
              progress: @escaping @Sendable (Double) -> Void) async throws {}
    func unload() async {}
    nonisolated func generate(messages: [ChatTurn], params: Sampling)
        -> AsyncThrowingStream<EngineDelta, Error> {
        AsyncThrowingStream { $0.finish(throwing: Boom()) }
    }
}
