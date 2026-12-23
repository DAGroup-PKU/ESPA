// SPDX-License-Identifier: MIT

import XCTest
import AgentContracts
@testable import MobileLLMUI
@testable import LLMCore

/// The online model is a first-class selection: no local weights, no installed model, and conversations
/// remember the service identity across relaunch.
@MainActor
final class OnlineModelSelectionTests: XCTestCase {

    // iOS raises small saved requests to the unified chat window without changing the preference.
    #if os(iOS)
    private let expectedDefaultOnlineWindow = 65_536
    #else
    private let expectedDefaultOnlineWindow = 32_768
    #endif

    private func tempStore() -> (ConversationStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appending(component: "mobilellm-online-tests-\(UUID().uuidString)")
        return (ConversationStore(directory: dir), dir)
    }

    private func makeOnlineSettings() -> AppSettings {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "online-tests-\(UUID().uuidString)")!)
        settings.openAIModelID = "gateway-model"
        settings.openAIOnlineEnabled = true
        return settings
    }

    func testOnlineIdentityRoundTrips() {
        XCTAssertEqual(
            OnlineModelIdentity.conversationModelID("svc-1", model: "gateway-model"),
            "online.responses:svc-1:gateway-model"
        )
        XCTAssertEqual(
            OnlineModelIdentity.serviceParts(
                fromConversationModelID: "online.responses:svc-1:gateway-model"
            )?.serviceID,
            "svc-1"
        )
        XCTAssertNil(OnlineModelIdentity.serviceParts(fromConversationModelID: "bonsai-8b"))
        XCTAssertNil(OnlineModelIdentity.serviceParts(fromConversationModelID: "online.responses:svc-1:"))
        XCTAssertEqual(OnlineModelIdentity.displayLabel("Gateway"), "Online · Gateway")
    }

    func testOnlineSelectionMakesChatSendableWithoutAnyLocalModel() {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let chat = ChatStore(
            engine: MockLLMEngine(script: .init()),
            store: store,
            settings: makeOnlineSettings(),
            activeModel: nil
        )

        XCTAssertTrue(chat.isOnlineActive)
        XCTAssertTrue(chat.hasModel)
        XCTAssertEqual(chat.activeModelLabel, "Online · OpenAI")
        chat.draft = "hello"
        XCTAssertTrue(chat.canSend)

        let convo = chat.newConversation()
        XCTAssertEqual(convo?.modelID, "online.responses:responses-api-key:gateway-model")
        XCTAssertEqual(convo?.variantID, OnlineModelIdentity.variantID)
    }

    func testOfflineWithoutLocalModelIsNotSendable() {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: "online-off-\(UUID().uuidString)")!)
        let chat = ChatStore(
            engine: MockLLMEngine(script: .init()),
            store: store,
            settings: settings,
            activeModel: nil
        )

        XCTAssertFalse(chat.isOnlineActive)
        XCTAssertFalse(chat.hasModel)
        XCTAssertEqual(chat.activeModelLabel, "No model")
        chat.draft = "hello"
        XCTAssertFalse(chat.canSend)
    }

    func testReopeningAnOnlineConversationRearmsTheOnlineSelection() {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = makeOnlineSettings()
        let chat = ChatStore(
            engine: MockLLMEngine(script: .init()),
            store: store,
            settings: settings,
            activeModel: nil
        )
        let convo = chat.newConversation()
        XCTAssertEqual(convo?.modelID, "online.responses:responses-api-key:gateway-model")

        // User turned the online service off and opened a local thread; reopening the online thread
        // must bring the same service model back without loading any weights.
        settings.openAIOnlineEnabled = false
        settings.openAIModelID = nil
        chat.restoreConversationModelIfNeeded()

        XCTAssertTrue(settings.openAIOnlineEnabled)
        XCTAssertEqual(settings.openAIModelID, "gateway-model")
    }

    func testOnlineSendRejectsImagesWithoutLosingTheDraft() {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let chat = ChatStore(
            engine: MockLLMEngine(script: .init()),
            store: store,
            settings: makeOnlineSettings(),
            activeModel: nil
        )
        chat.draft = "what is this?"
        XCTAssertTrue(chat.attach(imageData: makeTestImageData()), "test image must stage")
        XCTAssertTrue(chat.canSend)

        chat.send()

        XCTAssertEqual(chat.draft, "what is this?", "the draft must survive an online vision rejection")
        XCTAssertEqual(chat.pendingImages.count, 1, "staged images must survive the rejection")
        XCTAssertNotNil(chat.banner, "the rejection must surface a toast")
    }

    /// With multiple services, the ACTIVE one (not the first) decides what a send uses.
    func testActiveServiceSwitchingChangesOnlineModelID() {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: "online-multi-\(UUID().uuidString)")!)
        settings.upsertOnlineService(OnlineService(
            id: "svc-a",
            name: "A",
            baseURL: "https://api.a.example",
            modelID: "model-a"
        ))
        settings.upsertOnlineService(OnlineService(
            id: "svc-b",
            name: "B",
            baseURL: "https://api.b.example",
            modelID: "model-b",
            isEnabled: true
        ))
        let chat = ChatStore(
            engine: MockLLMEngine(script: .init()),
            store: store,
            settings: settings,
            activeModel: nil
        )

        XCTAssertEqual(chat.onlineServiceID, "svc-b")
        XCTAssertEqual(chat.onlineModelID, "model-b")
        XCTAssertEqual(chat.activeModelLabel, "Online · B")

        settings.setOnlineServiceEnabled(id: "svc-a", enabled: true)
        XCTAssertEqual(chat.onlineServiceID, "svc-a")
        XCTAssertEqual(chat.onlineModelID, "model-a")
        XCTAssertEqual(chat.activeModelLabel, "Online · A")
    }

    /// The context meter for online runs uses the setting up to the service window, not a local
    /// checkpoint's native context (device RAM is not the online constraint).
    func testOnlineContextMeterUsesSettingUpToServiceWindow() {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = makeOnlineSettings()
        let chat = ChatStore(
            engine: MockLLMEngine(script: .init()),
            store: store,
            settings: settings,
            activeModel: nil
        )

        settings.onlineContextLength = 32_768
        XCTAssertEqual(chat.contextUsage().cap, expectedDefaultOnlineWindow)

        settings.onlineContextLength = 131_072
        XCTAssertEqual(chat.contextUsage().cap, 131_072)

        settings.onlineContextLength = 400_000
        XCTAssertEqual(chat.contextUsage().cap, OnlineModelIdentity.maximumContextTokens)
    }

    /// "Allow reasoning" is a per-conversation override: the composer toggle writes the thread's own
    /// value (defaulting to the service setting) instead of mutating the global service config.
    func testOnlineReasoningIsPerConversation() {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: "online-reason-\(UUID().uuidString)")!)
        settings.thinkingDefault = true   // the global default new conversations inherit
        settings.upsertOnlineService(OnlineService(
            id: OnlineService.defaultID,
            name: "Gateway",
            baseURL: "https://gateway.example.com/v1",
            modelID: "gateway-model",
            isEnabled: true
        ))
        let chat = ChatStore(
            engine: MockLLMEngine(script: .init()),
            store: store,
            settings: settings,
            activeModel: nil
        )

        // Fresh online thread: no override yet, so it follows the global Thinking default.
        let convo = chat.newConversation()
        XCTAssertEqual(chat.composerThinkingEnabled, true)
        XCTAssertNil(convo?.onlineReasoningEnabled)

        // Toggle in the composer persists ONLY this thread's override.
        chat.composerThinkingEnabled = false
        XCTAssertEqual(chat.onlineReasoningEnabled, false)
        XCTAssertEqual(chat.activeConversation?.onlineReasoningEnabled, false)
        XCTAssertEqual(
            settings.thinkingDefault,
            true,
            "the per-conversation toggle must not change the global default"
        )

        // Make the first thread non-empty so the next New Chat creates a fresh thread, which must
        // start from the global default again (no override carried over).
        if let idx = chat.conversations.firstIndex(where: { $0.id == chat.activeID }) {
            chat.conversations[idx].messages.append(Message(role: .user, answer: "hi"))
        }
        chat.newConversation()
        XCTAssertEqual(chat.composerThinkingEnabled, true)
        XCTAssertNil(chat.activeConversation?.onlineReasoningEnabled)
    }

    /// Context length is a per-conversation override for BOTH online and local threads: the override
    /// persists on the conversation, new threads fall back to the global default, and local runs are
    /// still clamped by the checkpoint's native context.
    func testConversationContextOverridePersistsPerThread() {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = makeOnlineSettings()
        let chat = ChatStore(
            engine: MockLLMEngine(script: .init()),
            store: store,
            settings: settings,
            activeModel: nil
        )
        chat.newConversation()

        XCTAssertEqual(settings.onlineContextLength, 32_768)
        XCTAssertEqual(chat.onlineContextRequest, expectedDefaultOnlineWindow)
        chat.setConversationContextLength(131_072)
        XCTAssertEqual(chat.conversationContextOverride, 131_072)
        XCTAssertEqual(chat.onlineContextRequest, 131_072)
        XCTAssertEqual(chat.contextUsage().cap, 131_072)

        // A fresh thread starts from the global default again.
        if let idx = chat.conversations.firstIndex(where: { $0.id == chat.activeID }) {
            chat.conversations[idx].messages.append(Message(role: .user, answer: "hi"))
        }
        chat.newConversation()
        XCTAssertNil(chat.conversationContextOverride)
        XCTAssertEqual(settings.onlineContextLength, 32_768)
        XCTAssertEqual(chat.onlineContextRequest, expectedDefaultOnlineWindow)

        // Local thread: override is clamped by the model's native context.
        let localSettings = AppSettings(defaults: UserDefaults(suiteName: "local-ctx-\(UUID().uuidString)")!)
        localSettings.contextLength = 8_192
        let localChat = ChatStore(
            engine: MockLLMEngine(script: .init()),
            store: store,
            settings: localSettings,
            activeModel: LoadedModel(
                model: LLMCatalog.bonsai8b,
                variant: LLMCatalog.bonsai8b.defaultVariantValue
            )
        )
        localChat.newConversation()
        localChat.setConversationContextLength(4_096)
        XCTAssertEqual(localChat.localContextRequest, 4_096)
        // A small per-thread request is raised to the unified window (bounded by the model).
        XCTAssertEqual(localChat.contextUsage().cap,
                       min(ContextPolicy.unifiedChatContext, LLMCatalog.bonsai8b.architecture.nativeContext))
        localChat.setConversationContextLength(65_536)
        XCTAssertEqual(
            localChat.contextUsage().cap,
            // The same window the composer uses: the checkpoint's native limit and this device's memory budget.
            ContextPolicy.chatWindow(requested: 65_536, model: LLMCatalog.bonsai8b, variant: LLMCatalog.bonsai8b.defaultVariantValue),
            "local context stays clamped by the checkpoint's native window"
        )
    }

    /// Sampling (temperature / top-p / max tokens) is a per-conversation override: each field can be
    /// pinned or reset to "follow the global setting" without touching the shared Settings.
    func testConversationSamplingOverridesPersistPerThread() {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = makeOnlineSettings()
        let chat = ChatStore(
            engine: MockLLMEngine(script: .init()),
            store: store,
            settings: settings,
            activeModel: nil
        )
        chat.newConversation()

        XCTAssertEqual(chat.conversationTemperature, settings.temperature, accuracy: 0.0001)
        XCTAssertEqual(settings.onlineMaxTokens, 0, "the online default is auto, not a hardcoded cap")
        XCTAssertTrue(chat.isOnlineOutputBudgetAuto, "online threads default to the service's own max")
        XCTAssertEqual(chat.conversationOutputBudgetLabel, "Auto")
        XCTAssertEqual(
            chat.conversationMaxTokens,
            expectedDefaultOnlineWindow,
            "auto maps 0 to the context-window accounting ceiling for runtime validation"
        )

        // A local thread follows the local global default; the same per-conversation override
        // mechanism applies to both paths.
        let localSettings = AppSettings(defaults: UserDefaults(suiteName: "local-sampling-\(UUID().uuidString)")!)
        let localChat = ChatStore(
            engine: MockLLMEngine(script: .init()),
            store: store,
            settings: localSettings,
            activeModel: LoadedModel(
                model: LLMCatalog.bonsai8b,
                variant: LLMCatalog.bonsai8b.defaultVariantValue
            )
        )
        localChat.newConversation()
        XCTAssertEqual(localChat.conversationMaxTokens, localSettings.maxTokens)
        XCTAssertFalse(localChat.isOnlineOutputBudgetAuto, "local engines always have a finite budget")
        localChat.setConversationMaxTokens(0)
        XCTAssertNil(
            localChat.conversationSamplingOverride?.maxTokens,
            "0 (auto) is rejected for local threads"
        )

        chat.setConversationTemperature(0.2)
        chat.setConversationMaxTokens(2_048)
        XCTAssertEqual(chat.conversationTemperature, 0.2, accuracy: 0.0001)
        XCTAssertFalse(chat.isOnlineOutputBudgetAuto)
        XCTAssertEqual(chat.conversationMaxTokens, 2_048)
        XCTAssertEqual(chat.conversationTopP, settings.topP, accuracy: 0.0001)
        XCTAssertEqual(chat.conversationSamplingOverride?.temperature, 0.2)

        // Resetting one field returns it to the global default while the other override survives.
        chat.setConversationTemperature(nil)
        XCTAssertEqual(chat.conversationTemperature, settings.temperature, accuracy: 0.0001)
        XCTAssertEqual(chat.conversationMaxTokens, 2_048)
        chat.setConversationMaxTokens(nil)
        XCTAssertTrue(chat.isOnlineOutputBudgetAuto, "resetting the override returns to global auto")
        XCTAssertNil(chat.conversationSamplingOverride?.maxTokens)

        // A thread can pin auto (0) explicitly so it survives a future global change.
        chat.setConversationMaxTokens(0)
        XCTAssertTrue(chat.isOnlineOutputBudgetAuto)
        XCTAssertEqual(chat.conversationSamplingOverride?.maxTokens, 0)
        XCTAssertEqual(chat.conversationMaxTokens, expectedDefaultOnlineWindow)
    }

    func testDirectApprovalKeepsStoredModesAndRestrictsOldFullAccess() throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = makeOnlineSettings()
        settings.agentApprovalMode = "ask"
        let chat = ChatStore(engine: MockLLMEngine(script: .init()), store: store,
                             settings: settings, activeModel: nil)
        chat.newConversation()
        for mode in [nil, .fullAccess, .ask, .safePreset] as [AgentApprovalMode?] {
            chat.conversationApprovalMode = mode
            let data = try JSONEncoder().encode(XCTUnwrap(chat.activeConversation))
            let restored = try JSONDecoder().decode(Conversation.self, from: data)
            XCTAssertEqual(restored.approvalMode, mode)
            let snapshot = restored.effectiveApprovalMode
            XCTAssertEqual(chat.effectiveApprovalMode, mode == .ask ? .ask : .safePreset)
            chat.conversationApprovalMode = mode == .ask ? .safePreset : .ask
            XCTAssertNotEqual(snapshot, chat.effectiveApprovalMode)
            XCTAssertEqual(settings.agentApprovalMode, "ask")
        }
    }

    /// Approval mode is per-conversation (nil = follow the product default Safe preset) and persists
    /// on the thread record.
    func testConversationApprovalModePersistsPerThread() {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let chat = ChatStore(
            engine: MockLLMEngine(script: .init()),
            store: store,
            settings: makeOnlineSettings(),
            activeModel: nil
        )
        chat.newConversation()

        XCTAssertNil(chat.conversationApprovalMode, "new conversations have no stored override")
        XCTAssertEqual(chat.effectiveApprovalMode, .safePreset,
                       "the product default is Safe preset (spec §15.2)")
        chat.conversationApprovalMode = .fullAccess
        XCTAssertEqual(chat.conversationApprovalMode, .fullAccess)
        XCTAssertEqual(chat.effectiveApprovalMode, .safePreset)
        XCTAssertEqual(chat.activeConversation?.approvalMode, .fullAccess)

        chat.conversationApprovalMode = .safePreset
        XCTAssertEqual(chat.activeConversation?.approvalMode, .safePreset)

        chat.conversationApprovalMode = nil
        XCTAssertNil(chat.conversationApprovalMode)
        XCTAssertEqual(chat.effectiveApprovalMode, .safePreset,
                       "clearing the override returns to the Safe preset default")
    }

    /// Reasoning effort is per-conversation (nil = medium default) and persists on the thread record.
    func testReasoningEffortPersistsPerThread() {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let chat = ChatStore(
            engine: MockLLMEngine(script: .init()),
            store: store,
            settings: makeOnlineSettings(),
            activeModel: nil
        )
        chat.newConversation()

        XCTAssertEqual(chat.effectiveReasoningEffort, .medium, "medium is the spec default")
        chat.conversationReasoningEffort = .high
        XCTAssertEqual(chat.effectiveReasoningEffort, .high)
        XCTAssertEqual(chat.activeConversation?.reasoningEffort, .high)
        chat.conversationReasoningEffort = nil
        XCTAssertEqual(chat.effectiveReasoningEffort, .medium)
    }

    /// Selecting an online API service on iOS/non-Mac must leave a paired Mac host route so the
    /// next send reaches the online provider rather than staying pinned to `usesHost`.
    func testActivateOnlineServiceLeavesMacHostRoute() throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "online-host-switch-\(UUID().uuidString)"))
        let settings = AppSettings(defaults: defaults, keychain: nil, localOnly: false, unifiedSetup: false)
        let service = OnlineService(
            id: "svc-cloud",
            name: "Qwen",
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            modelID: "qwen-max"
        )
        settings.upsertOnlineService(service)
        let chat = ChatStore(engine: MockLLMEngine(script: .init()), store: store, settings: settings, activeModel: nil)
        let macModel = NativeHostModel(id: "lumi-managed:qwen", name: "Qwen Local", location: "local",
                                       source: "lumi", weightFormat: "SafeTensors", availability: "loaded")
        chat.nativeWorkspace.workspaceID = "ws-1"
        chat.nativeWorkspace.models = [macModel]
        chat.nativeWorkspace.online = true

        XCTAssertTrue(chat.selectHostModel(macModel))
        XCTAssertTrue(chat.usesHost)
        let emptyHostID = try XCTUnwrap(chat.activeID)

        XCTAssertTrue(chat.activateOnlineService(service))
        XCTAssertFalse(chat.usesHost)
        XCTAssertTrue(chat.isOnlineActive)
        XCTAssertEqual(chat.onlineServiceID, service.id)
        XCTAssertEqual(chat.activeID, emptyHostID)

        // Non-empty Mac host history stays untouched in its own thread when switching to online.
        XCTAssertTrue(chat.selectHostModel(macModel))
        let idx = try XCTUnwrap(chat.conversations.firstIndex(where: { $0.id == emptyHostID }))
        chat.conversations[idx].messages.append(Message(role: .user, answer: "local mac history"))
        XCTAssertTrue(chat.activateOnlineService(service))
        XCTAssertFalse(chat.usesHost)
        XCTAssertTrue(chat.isOnlineActive)
        XCTAssertNotEqual(chat.activeID, emptyHostID)
        XCTAssertEqual(chat.conversation(id: emptyHostID)?.hostModel?.id, macModel.id)
    }
}
