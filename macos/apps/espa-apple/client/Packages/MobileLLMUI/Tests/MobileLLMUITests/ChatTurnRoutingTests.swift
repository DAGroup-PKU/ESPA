// SPDX-License-Identifier: MIT

import AgentRuntime
import XCTest
@testable import LLMCore
@testable import MobileLLMUI

@MainActor
private final class TurnProbe: AgentRunRequestBuilding {
    let engine = RecordingEngine()
    let host = NativeHostModel(id: "lumi-managed:fixture", name: "Fixture", location: "local",
                               source: "lumi", weightFormat: "GGUF", availability: "prepared")
    var preparations: [(id: UUID, text: String)] = []
    var requests: [NativeChatRequest] = []
    var queries: [String] = []

    func prepareSubmission(conversationID: UUID, userTurnID: UUID, assistantMessageID: UUID,
                           text: String, imageRefs: [ImageRef]) throws -> AgentRunSubmissionPreparation {
        preparations.append((assistantMessageID, text))
        throw AgentExecutionError.internalInvariant("Refuse the submission to detect unintended fallback")
    }
}

@MainActor
final class ChatTurnRoutingTests: XCTestCase {
    private let original = "帮我查 Swift 6 迁移指南"
    private let edited = "帮我查 Swift 5 迁移指南"

    func testRoutesChooseOneOwnerAfterAdmission() throws {
        let runs = AgentRunStore(executor: UnavailableAgentExecutor(), requestBuilder: TurnProbe())
        for paired in [false, true] {
            for agent in [nil, runs] {
                XCTAssertNil(ChatTurnRoute(readyForTurn: false, usesHost: paired, agentRuns: agent, browseRequest: nil))
                let search = try XCTUnwrap(ChatTurnRoute(readyForTurn: false, usesHost: paired, agentRuns: agent,
                                                         browseRequest: "approved"))
                guard case .searchOnly("approved") = search else { return XCTFail("Expected search without generation") }
                for (query, evidence) in [(nil, false), ("approved", false), (nil, true)] as [(String?, Bool)] {
                    let route = try XCTUnwrap(ChatTurnRoute(readyForTurn: true, usesHost: paired, agentRuns: agent,
                                                            browseRequest: query, hasWebContext: evidence))
                    switch route {
                    case .host:
                        XCTAssertTrue(paired)
                    case .agent(let owner):
                        XCTAssertFalse(paired || evidence)
                        XCTAssertNil(query)
                        XCTAssertTrue(owner === agent)
                    case .direct(let request):
                        XCTAssertFalse(paired)
                        XCTAssertTrue(agent == nil || evidence || query != nil)
                        XCTAssertEqual(request, query)
                    case .searchOnly:
                        XCTFail("A ready model must not be skipped")
                    }
                }
            }
        }
    }

    private func makeChat(web: Bool = false) throws -> (ChatStore, TurnProbe) {
        let suite = "chat-routing-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appending(component: suite)
        let settings = AppSettings(defaults: defaults, keychain: nil, localOnly: true, unifiedSetup: false)
        settings.publicWebSearchEnabled = web
        settings.toolsEnabled = false
        let probe = TurnProbe()
        let model = LLMCatalog.bonsai8b
        let chat = ChatStore(engine: probe.engine, store: ConversationStore(directory: directory), settings: settings,
                             activeModel: LoadedModel(model: model, variant: model.defaultVariantValue),
                             agentRuns: AgentRunStore(executor: UnavailableAgentExecutor(), requestBuilder: probe))
        addTeardownBlock { @MainActor in
            await chat.flushForTermination()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        chat.nativeWorkspace.workspaceID = "fixture"
        chat.nativeWorkspace.online = true
        chat.nativeWorkspace.models = [probe.host]
        chat.nativeWorkspace.generate = { request in
            probe.requests.append(request)
            return AsyncThrowingStream { output in
                output.yield(.answer("paired answer"))
                output.yield(.finished(modelID: probe.host.id, modelName: probe.host.name, engine: "LUMI"))
                output.finish()
            }
        }
        chat.searchPublicWebOnDevice = { query in
            probe.queries.append(query)
            return .init(provider: "fixture", sources: [
                .init(title: "Swift", url: "https://example.org/guide", excerpt: "Fixture evidence", basis: .sourcePage)
            ])
        }
        return (chat, probe)
    }

    private func waitUntilIdle(_ chat: ChatStore) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while chat.isStreaming {
            guard ContinuousClock.now < deadline else { return XCTFail("Turn failed to settle") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func sendRegenerateAndEdit(_ chat: ChatStore) async throws -> [UUID] {
        chat.draft = original
        chat.send()
        try await waitUntilIdle(chat)
        let first = try XCTUnwrap(chat.activeConversation?.messages.last)
        let userID = try XCTUnwrap(first.parentID)
        chat.regenerate(assistantMessageID: first.id)
        try await waitUntilIdle(chat)
        let second = try XCTUnwrap(chat.activeConversation?.messages.last)
        chat.editAndResend(userMessageID: userID, newText: edited)
        try await waitUntilIdle(chat)
        let third = try XCTUnwrap(chat.activeConversation?.messages.last)
        let ids = [first.id, second.id, third.id]
        XCTAssertEqual(Set(ids).count, 3)
        XCTAssertEqual(second.parentID, userID)
        XCTAssertEqual(third.parentID, userID)
        XCTAssertEqual(chat.activeConversation?.messages.map(\.id), [userID, third.id])
        XCTAssertEqual(chat.activeConversation?.messages.first?.answer, edited)
        return ids
    }

    func testRejectedAgentTurnsDoNotFallBackToAnAvailableHostOrEngine() async throws {
        let (chat, probe) = try makeChat()
        let ids = try await sendRegenerateAndEdit(chat)
        XCTAssertEqual(probe.preparations.map(\.id), ids)
        XCTAssertEqual(probe.preparations.map(\.text), [original, original, edited])
        XCTAssertEqual(chat.activeConversation?.messages.last?.emptyOutcome, .failed)
        XCTAssertTrue(probe.requests.isEmpty)
        XCTAssertTrue(probe.queries.isEmpty)
        let calls = await probe.engine.recordedTurns
        XCTAssertTrue(calls.isEmpty)
    }

    func testPairedTurnsStayOnHostAndRestoreHistoryIfSelectionDisappearsBeforeDispatch() async throws {
        let (chat, probe) = try makeChat()
        XCTAssertTrue(chat.selectHostModel(probe.host))
        let ids = try await sendRegenerateAndEdit(chat)
        XCTAssertEqual(probe.requests.map(\.id), ids)
        XCTAssertEqual(probe.requests.map { $0.messages.map(\.content) }, [[original], [original], [edited]])
        XCTAssertTrue(probe.requests.allSatisfy { $0.modelID == probe.host.id && !$0.publicWebSearchEnabled })

        let prior = try XCTUnwrap(chat.activeConversation?.messages)
        let user = try XCTUnwrap(prior.first)
        chat.editAndResend(userMessageID: user.id, newText: "replacement")
        XCTAssertTrue(chat.isStreaming)
        // Withdraw the model before the main actor can start the asynchronous submission.
        chat.nativeWorkspace.models = []
        try await waitUntilIdle(chat)
        XCTAssertEqual(chat.activeConversation?.messages.map(\.id), prior.map(\.id))
        XCTAssertEqual(chat.activeConversation?.messages.map(\.answer), [edited, "paired answer"])
        XCTAssertEqual(probe.requests.count, 3)
        XCTAssertTrue(probe.preparations.isEmpty)
        XCTAssertTrue(probe.queries.isEmpty)
        let calls = await probe.engine.recordedTurns
        XCTAssertTrue(calls.isEmpty)
    }

    func testSearchOnlyTurnsWithNoLoadedModelBypassBothAgentAndHost() async throws {
        let (chat, probe) = try makeChat(web: true)
        chat.activeModel = nil
        XCTAssertFalse(chat.readyForTurn)
        _ = try await sendRegenerateAndEdit(chat)
        XCTAssertEqual(probe.queries, ["Swift 6 迁移指南", "Swift 6 迁移指南", "Swift 5 迁移指南"])
        let answer = try XCTUnwrap(chat.activeConversation?.messages.last)
        XCTAssertTrue(answer.answer.contains("https://example.org/guide"))
        XCTAssertNil(answer.generatedBy)
        XCTAssertTrue(probe.preparations.isEmpty)
        XCTAssertTrue(probe.requests.isEmpty)
        let calls = await probe.engine.recordedTurns
        XCTAssertTrue(calls.isEmpty)
    }

    func testTransientEvidenceBypassesAttachedJournalAndStaysOutOfTheTranscript() async throws {
        let (chat, probe) = try makeChat(web: true)
        chat.nativeWorkspace.searchWeb = chat.searchPublicWebOnDevice
        chat.draft = "local question"
        let selection = try XCTUnwrap(chat.webSearchSelection)
        try await chat.searchWebAndSend(query: "narrow query", selection: selection)
        try await waitUntilIdle(chat)
        let calls = await probe.engine.recordedTurns
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(calls.first?.last?.content.contains("Fixture evidence") == true)
        XCTAssertEqual(probe.queries, ["narrow query"])
        XCTAssertTrue(probe.preparations.isEmpty)
        XCTAssertTrue(probe.requests.isEmpty)
        XCTAssertEqual(chat.activeConversation?.messages.map(\.answer), ["local question", "ok"])
    }
}
