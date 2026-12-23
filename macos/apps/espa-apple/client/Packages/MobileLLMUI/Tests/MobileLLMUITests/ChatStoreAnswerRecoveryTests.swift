// SPDX-License-Identifier: MIT

import XCTest
@testable import MobileLLMUI
@testable import LLMCore

/// A reasoning-only EOS or token limit gets one answer-only completion pass. This suite pins the boundary
/// conditions: exactly one retry, no thinking/tools on that pass, original reasoning/time retained, and no
/// recovery at all for cancellation or errors.
@MainActor
final class ChatStoreAnswerRecoveryTests: XCTestCase {

    private final class RecoveryEngine: LLMEngine, @unchecked Sendable {
        enum FirstEnd: Equatable { case eos, maxTokens, error }
        enum SecondPass { case answer(String), empty }
        struct Invocation: Sendable {
            let messages: [ChatTurn]
            let params: Sampling
        }
        struct Boom: Error {}

        private let firstEnd: FirstEnd
        private let firstAnswer: String?
        private let secondPass: SecondPass
        private let firstDelayNanos: UInt64
        private let secondDelayNanos: UInt64
        private let lock = NSLock()
        private var call = 0
        private var recorded: [Invocation] = []

        init(firstEnd: FirstEnd = .eos, secondPass: SecondPass,
             firstDelayNanos: UInt64 = 70_000_000,
             secondDelayNanos: UInt64 = 0, firstAnswer: String? = nil) {
            self.firstEnd = firstEnd
            self.firstAnswer = firstAnswer
            self.secondPass = secondPass
            self.firstDelayNanos = firstDelayNanos
            self.secondDelayNanos = secondDelayNanos
        }

        func invocations() -> [Invocation] {
            lock.lock(); defer { lock.unlock() }
            return recorded
        }

        func load(model: LLMModel, variant: LLMVariant, weightsDir: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws {}
        func unload() async {}

        func generate(messages: [ChatTurn], params: Sampling)
            -> AsyncThrowingStream<EngineDelta, Error> {
            lock.lock()
            let index = call
            call += 1
            recorded.append(Invocation(messages: messages, params: params))
            lock.unlock()
            let firstEnd = self.firstEnd
            let firstAnswer = self.firstAnswer
            let secondPass = self.secondPass
            let firstDelay = firstDelayNanos
            let secondDelay = secondDelayNanos

            return AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        if index == 0 {
                            if let firstAnswer { continuation.yield(.answer(firstAnswer)) }
                            else { continuation.yield(.reasoning("ORIGINAL_PRIVATE_REASONING")) }
                            try await Task.sleep(nanoseconds: firstDelay)
                            switch firstEnd {
                            case .eos:
                                continuation.yield(.done(Self.stats(tokens: 3, stopReason: .eos)))
                            case .maxTokens:
                                continuation.yield(.done(Self.stats(tokens: 3, stopReason: .maxTokens)))
                            case .error:
                                throw Boom()
                            }
                        } else {
                            if secondDelay > 0 { try await Task.sleep(nanoseconds: secondDelay) }
                            if case .answer(let answer) = secondPass {
                                continuation.yield(.answer(answer))
                            }
                            continuation.yield(.done(Self.stats(tokens: 2)))
                        }
                        continuation.finish()
                    } catch is CancellationError {
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }

        private static func stats(tokens: Int, stopReason: StopReason = .eos) -> Stats {
            Stats(promptTokens: 1, genTokens: tokens, promptTPS: 1,
                  tokensPerSecond: 1, peakMemoryBytes: 0, stopReason: stopReason)
        }
    }

    private func makeStore(engine: LLMEngine, webSearch: Bool = false) -> (ChatStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appending(component: "answer-recovery-\(UUID().uuidString)")
        let settings = AppSettings(defaults: UserDefaults(suiteName: "answer-recovery-\(UUID().uuidString)")!)
        settings.toolsEnabled = false
        settings.publicWebSearchEnabled = webSearch
        let model = LLMCatalog.bonsai8b
        let chat = ChatStore(engine: engine, store: ConversationStore(directory: dir), settings: settings,
                             activeModel: LoadedModel(model: model, variant: model.defaultVariantValue))
        chat.thinkingEnabled = true
        return (chat, dir)
    }

    private func waitUntilIdle(_ chat: ChatStore, timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while chat.isStreaming {
            if Date() > deadline { XCTFail("generation did not finish"); return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func testKeywordSearchContinuesAVisibleTruncatedAnswerUsingSameEvidence() async throws {
        let engine = RecoveryEngine(firstEnd: .maxTokens, secondPass: .answer("The second fact. [1]"),
                                    firstDelayNanos: 0, firstAnswer: "The first fact. ")
        let (chat, dir) = makeStore(engine: engine, webSearch: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var searched: [String] = []
        chat.searchPublicWebOnDevice = { query in
            searched.append(query)
            XCTAssertTrue(engine.invocations().isEmpty)
            return .init(provider: "Bing", sources: [
                .init(title: "Task cancellation", url: "https://example.org/tasks",
                      excerpt: "Tasks can check cancellation and throw cancellation errors.")
            ])
        }
        chat.draft = "Swift 任务取消"
        chat.send()
        try await waitUntilIdle(chat)

        let message = try XCTUnwrap(chat.activeConversation?.messages.last)
        XCTAssertTrue(message.answer.hasPrefix("The first fact. The second fact. [1]"))
        XCTAssertTrue(message.answer.contains("https://example.org/tasks"))
        XCTAssertEqual(searched, ["Swift 任务取消"])
        let calls = engine.invocations()
        XCTAssertEqual(calls.count, 2)
        XCTAssertGreaterThanOrEqual(calls[0].params.maxTokens, 768)
        XCTAssertEqual(calls[1].params.maxTokens, 384)
        XCTAssertEqual(calls[1].messages.first, calls[0].messages.first)
        XCTAssertEqual(calls[1].messages.dropFirst().first?.content, "The first fact. ")
    }

    /// A model whose first token arrives only after a long source prefill, like a paged phone model.
    private final class SlowPrefillEngine: LLMEngine, @unchecked Sendable {
        let delayNanos: UInt64
        init(delayNanos: UInt64) { self.delayNanos = delayNanos }
        func load(model: LLMModel, variant: LLMVariant, weightsDir: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws {}
        func unload() async {}
        func generate(messages: [ChatTurn], params: Sampling) -> AsyncThrowingStream<EngineDelta, Error> {
            let delay = delayNanos
            return AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        try await Task.sleep(nanoseconds: delay)
                        continuation.yield(.answer("任务可以检查取消状态。[1]"))
                        continuation.yield(.done(Stats(promptTokens: 900, genTokens: 8, promptTPS: 30,
                                                       tokensPerSecond: 9, peakMemoryBytes: 0, stopReason: .eos)))
                        continuation.finish()
                    } catch { continuation.finish() }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    func testSlowLocalModelStillAnswersSearchInsteadOfListingSources() async throws {
        // Phone transcripts: a 35B paged model loaded and then spent longer than 30 s reading the sources,
        // so "今天有什么科技新闻" ended as a bare source list. Loading time no longer counts against the
        // answer, and an on-device model gets the local first-token budget.
        let engine = SlowPrefillEngine(delayNanos: 600_000_000)
        let (chat, dir) = makeStore(engine: engine, webSearch: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        chat.publicSearchAnswerTimeout = .milliseconds(300)
        chat.localSearchAnswerTimeout = .seconds(5)
        chat.ensureModelReady = {
            try? await Task.sleep(nanoseconds: 400_000_000)
            return true
        }
        chat.searchPublicWebOnDevice = { _ in
            .init(provider: "Bing", sources: [
                .init(title: "Task cancellation", url: "https://example.org/tasks",
                      excerpt: "Tasks can check cancellation and throw cancellation errors.")
            ])
        }
        chat.draft = "Swift 任务取消"
        chat.send()
        try await waitUntilIdle(chat)

        let message = try XCTUnwrap(chat.activeConversation?.messages.last)
        XCTAssertTrue(message.answer.hasPrefix("任务可以检查取消状态。[1]"), message.answer)
        XCTAssertFalse(message.answer.contains("模型未在等待时间内完成回答"))
    }

    func testSearchCanReturnSourcesWithoutAnyModel() async throws {
        let engine = RecoveryEngine(secondPass: .empty)
        let settings = AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        settings.publicWebSearchEnabled = false
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let chat = ChatStore(engine: engine, store: ConversationStore(directory: dir), settings: settings)
        chat.draft = "Hugging Face"
        XCTAssertFalse(chat.canSend)
        settings.publicWebSearchEnabled = true
        var searched: [String] = []
        chat.searchPublicWebOnDevice = { query in
            searched.append(query)
            return .init(provider: "Bing", sources: [
                .init(title: "Hugging Face", url: "https://huggingface.co/", excerpt: "Browse public models and datasets.")
            ])
        }
        XCTAssertTrue(chat.canSend)
        chat.send()
        try await waitUntilIdle(chat)
        XCTAssertTrue(chat.activeConversation?.messages.last?.answer.contains("https://huggingface.co/") == true)
        let assistant = try XCTUnwrap(chat.activeConversation?.messages.last)
        chat.regenerate(assistantMessageID: assistant.id)
        try await waitUntilIdle(chat)
        let user = try XCTUnwrap(chat.activeConversation?.messages.first)
        chat.editAndResend(userMessageID: user.id, newText: "Hugging Face datasets")
        try await waitUntilIdle(chat)
        XCTAssertEqual(searched, ["Hugging Face", "Hugging Face", "Hugging Face datasets"])
        XCTAssertTrue(engine.invocations().isEmpty)
    }

    func testReasoningOnlyEOSRunsExactlyOneAnswerOnlyPassAndKeepsReasoning() async throws {
        let engine = RecoveryEngine(secondPass: .answer("FINAL_VISIBLE_ANSWER"),
                                    secondDelayNanos: 80_000_000)
        let (chat, dir) = makeStore(engine: engine)
        defer { try? FileManager.default.removeItem(at: dir) }

        chat.draft = "give me the result"
        chat.send()

        let finishingDeadline = Date().addingTimeInterval(3)
        var finishingDuration: TimeInterval?
        while Date() < finishingDeadline {
            if chat.streaming?.warmingNote == "Finishing answer…" {
                finishingDuration = chat.streaming?.thinkingDuration
                break
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let frozenDuration = try XCTUnwrap(finishingDuration,
                                           "the same row should surface its answer-only finishing pass")
        XCTAssertGreaterThan(frozenDuration, 0.04)
        XCTAssertEqual(chat.streaming?.reasoning, "ORIGINAL_PRIVATE_REASONING")

        try await waitUntilIdle(chat)

        let assistant = try XCTUnwrap(chat.activeConversation?.messages.last)
        XCTAssertEqual(assistant.answer, "FINAL_VISIBLE_ANSWER")
        XCTAssertEqual(assistant.reasoning, "ORIGINAL_PRIVATE_REASONING")
        XCTAssertEqual(assistant.thinkingSeconds ?? -1, frozenDuration, accuracy: 0.03,
                       "the recovery pass must not restart or replace the first reasoning clock")
        XCTAssertNil(assistant.emptyOutcome)

        let calls = engine.invocations()
        XCTAssertEqual(calls.count, 2, "one initial pass plus exactly one recovery pass")
        XCTAssertTrue(calls[0].params.thinking)
        XCTAssertFalse(calls[1].params.thinking, "the recovery pass is explicitly answer-only")
        XCTAssertEqual(calls[1].params.maxTokens, 384,
                       "the one recovery pass is bounded even if the model ignores thinking=false")
        XCTAssertTrue(calls[1].messages.first(where: { $0.role == .system })?.content
            .contains("Output only the final answer") == true)
    }

    func testSecondReasoningOnlyEOSDoesNotLoopAndCommitsNoReply() async throws {
        let engine = RecoveryEngine(secondPass: .empty)
        let (chat, dir) = makeStore(engine: engine)
        defer { try? FileManager.default.removeItem(at: dir) }

        chat.draft = "answer this"
        chat.send()
        try await waitUntilIdle(chat)

        let assistant = try XCTUnwrap(chat.activeConversation?.messages.last)
        XCTAssertEqual(engine.invocations().count, 2, "an empty recovery result is terminal, never recursive")
        XCTAssertEqual(assistant.emptyOutcome, .noReply)
        XCTAssertTrue(assistant.answer.isEmpty)
        XCTAssertEqual(assistant.reasoning, "ORIGINAL_PRIVATE_REASONING")
        XCTAssertNotNil(assistant.thinkingSeconds)
        XCTAssertNil(assistant.stats)
    }

    func testReasoningOnlyMaxTokensRunsExactlyOneAnswerOnlyPass() async throws {
        let engine = RecoveryEngine(firstEnd: .maxTokens,
                                    secondPass: .answer("RECOVERED_AFTER_TOKEN_LIMIT"))
        let (chat, dir) = makeStore(engine: engine)
        defer { try? FileManager.default.removeItem(at: dir) }

        chat.draft = "finish the answer"
        chat.send()
        try await waitUntilIdle(chat)

        let assistant = try XCTUnwrap(chat.activeConversation?.messages.last)
        XCTAssertEqual(assistant.answer, "RECOVERED_AFTER_TOKEN_LIMIT")
        XCTAssertEqual(assistant.reasoning, "ORIGINAL_PRIVATE_REASONING")
        XCTAssertNil(assistant.emptyOutcome)

        let calls = engine.invocations()
        XCTAssertEqual(calls.count, 2, "a token-limited reasoning pass gets exactly one recovery")
        XCTAssertTrue(calls[0].params.thinking)
        XCTAssertFalse(calls[1].params.thinking)
        XCTAssertEqual(calls[1].params.maxTokens, 384)
        XCTAssertTrue(calls[1].messages.first(where: { $0.role == .system })?.content
            .contains("Output only the final answer") == true)
    }

    func testReasoningOnlyMaxTokensWithEmptyRecoveryDoesNotLoopAndCommitsNoReply() async throws {
        let engine = RecoveryEngine(firstEnd: .maxTokens, secondPass: .empty)
        let (chat, dir) = makeStore(engine: engine)
        defer { try? FileManager.default.removeItem(at: dir) }

        chat.draft = "finish this"
        chat.send()
        try await waitUntilIdle(chat)

        let assistant = try XCTUnwrap(chat.activeConversation?.messages.last)
        XCTAssertEqual(engine.invocations().count, 2,
                       "an empty token-limit recovery is terminal, never recursive")
        XCTAssertEqual(assistant.emptyOutcome, .noReply)
        XCTAssertTrue(assistant.answer.isEmpty)
        XCTAssertEqual(assistant.reasoning, "ORIGINAL_PRIVATE_REASONING")
        XCTAssertNotNil(assistant.thinkingSeconds)
        XCTAssertNil(assistant.stats)
    }

    func testCancellationDuringFirstReasoningNeverStartsRecovery() async throws {
        let engine = RecoveryEngine(secondPass: .answer("must not run"), firstDelayNanos: 1_000_000_000)
        let (chat, dir) = makeStore(engine: engine)
        defer { try? FileManager.default.removeItem(at: dir) }

        chat.draft = "stop this"
        chat.send()
        let deadline = Date().addingTimeInterval(2)
        while chat.streaming?.reasoning.isEmpty != false && Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        chat.stop()
        try await waitUntilIdle(chat)

        XCTAssertEqual(engine.invocations().count, 1)
        XCTAssertEqual(chat.activeConversation?.messages.last?.emptyOutcome, .stopped)
    }

    func testErrorAfterFirstReasoningNeverStartsRecovery() async throws {
        let engine = RecoveryEngine(firstEnd: .error, secondPass: .answer("must not run"))
        let (chat, dir) = makeStore(engine: engine)
        defer { try? FileManager.default.removeItem(at: dir) }

        chat.draft = "fail this"
        chat.send()
        try await waitUntilIdle(chat)

        XCTAssertEqual(engine.invocations().count, 1)
        XCTAssertEqual(chat.activeConversation?.messages.last?.emptyOutcome, .failed)
        XCTAssertEqual(chat.activeConversation?.messages.last?.reasoning, "ORIGINAL_PRIVATE_REASONING")
        XCTAssertEqual(chat.banner?.kind, .error)
    }
}
