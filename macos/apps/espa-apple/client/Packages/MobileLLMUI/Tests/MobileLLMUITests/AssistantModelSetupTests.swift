// SPDX-License-Identifier: MIT
import XCTest
import LLMCore
import AppRuntime
import AgentRuntime
@testable import MobileLLMUI

private actor SetupEngine: LLMEngine {
    private(set) var directories: [URL] = []
    func load(model: LLMModel, variant: LLMVariant, weightsDir: URL,
              progress: @escaping @Sendable (Double) -> Void) async throws {
        directories.append(weightsDir); progress(1)
    }
    func unload() async {}
    nonisolated func generate(messages: [ChatTurn], params: Sampling) -> AsyncThrowingStream<EngineDelta, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

@MainActor final class AssistantModelSetupTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dapa-setup-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func defaults() -> UserDefaults { UserDefaults(suiteName: "dapa-test-" + UUID().uuidString)! }
    private func makeGGUF(at file: URL) throws -> Data {
        let bytes = Data([0x47, 0x47, 0x55, 0x46, 3, 0, 0, 0] + Array(repeating: 0, count: 32))
        try bytes.write(to: file); return bytes
    }

    func testExistingFileLoadsFromOriginalPathAndRemovalPreservesWeights() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("existing.gguf")
        let bytes = try makeGGUF(at: file)
        let engine = SetupEngine()
        let settings = AppSettings(defaults: defaults(), localOnly: false, unifiedSetup: false)
        let container = AppContainer(engine: engine, downloadBase: directory.appendingPathComponent("managed"),
            downloader: { _, _, _, _ in XCTFail("Import must not download weights") }, settings: settings,
            conversationStore: ConversationStore(directory: directory.appendingPathComponent("chats")))
        let model = try await container.models.localLibrary.add(file)
        container.models.refreshInstalled()
        try await container.useLocalModelForSetup(model, variant: model.defaultVariantValue)
        let directories = await engine.directories
        XCTAssertEqual(directories.map { $0.standardizedFileURL.path }, [directory.standardizedFileURL.path])
        XCTAssertEqual(container.models.active?.model.id, model.id)
        XCTAssertFalse(container.chat.isOnlineActive)
        XCTAssertEqual(container.chat.activeConversation?.modelID, model.id)
        let reopened = LocalModelLibrary(directory: directory.appendingPathComponent("managed"))
        await reopened.load()
        XCTAssertEqual(reopened.models.map(\.id), [model.id])
        XCTAssertTrue(reopened.isAccessible(model.defaultVariantValue))
        try await reopened.forgetAll()
        try await container.models.removeImportedReference(model.defaultVariantValue)
        XCTAssertTrue(container.models.localLibrary.models.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testPhoneQwenImportReusesGGUFReferenceAfterReopeningLibrary() async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(Qwen36GGUF.fileName)
        _ = try makeGGUF(at: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(Qwen36GGUF.bytes))
        try handle.close()
        let managed = folder.appendingPathComponent("managed")
        let library = LocalModelLibrary(directory: managed)
        let imported = try await library.add(file, selection: .phoneQwen)
        XCTAssertTrue(Qwen36GGUF.matches(imported.defaultVariantValue))
        let reopened = LocalModelLibrary(directory: managed)
        let duplicate = try await reopened.add(folder, selection: .phoneQwen)
        XCTAssertEqual(duplicate.id, imported.id)
        XCTAssertEqual(duplicate.defaultVariantValue.id, imported.defaultVariantValue.id)
        XCTAssertTrue(reopened.isAccessible(duplicate.defaultVariantValue))
        XCTAssertEqual(reopened.models.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("freetoken_weight.json").path))
    }

    func testFTWOnlyImportLeavesOtherWeightsAndSavedReferencesUntouched() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("existing.gguf")
        let bytes = try makeGGUF(at: file)
        let managed = directory.appendingPathComponent("managed")
        let library = LocalModelLibrary(directory: managed)
        do {
            _ = try await library.add(file, requiringQwenFTW: true)
            XCTFail("The FTW-only picker accepted GGUF weights")
        } catch LocalModelImportError.invalid { }
        XCTAssertTrue(library.models.isEmpty)
        let reopened = LocalModelLibrary(directory: managed)
        await reopened.load()
        XCTAssertTrue(reopened.models.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testOneActionDownloadsThenLoadsWithoutSecondSelection() async throws {
        let directory = try root()
        let installed = directory.appendingPathComponent("download-finished")
        let engine = SetupEngine()
        let settings = AppSettings(defaults: defaults(), localOnly: false, unifiedSetup: false)
        let container = AppContainer(engine: engine, downloadBase: directory,
            downloader: { _, _, _, progress in try Data([1]).write(to: installed); progress(1) },
            device: DeviceTier(physicalMemoryBytes: 128_000_000_000, isPhone: false), settings: settings,
            conversationStore: ConversationStore(directory: directory.appendingPathComponent("chats")),
            installProbe: { _, _ in FileManager.default.fileExists(atPath: installed.path) })
        // The download can finish before the model registry and conversation writes drain.
        addTeardownBlock { @MainActor in
            defer { try? FileManager.default.removeItem(at: directory) }
            await container.chat.flushForTermination()
            try await container.models.eraseDownloadedData()
        }
        let model = LLMCatalog.bonsai8b
        let variant = try XCTUnwrap(model.variant(engine: .llamaCpp, quant: .binary1bit))
        XCTAssertTrue(container.allowsNewLocalSelection(variant))
        try await container.useLocalModelForSetup(model, variant: variant)
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.path))
        XCTAssertEqual(container.models.active?.model.id, model.id)
        XCTAssertEqual(container.models.active?.variant.id, variant.id)
        let loads = await engine.directories.count
        XCTAssertEqual(loads, 1)
        XCTAssertEqual(container.chat.activeConversation?.modelID, model.id)
    }

    func testNewLocalSelectionsRespectInstallationAndEngineSupport() async throws {
        let model = LLMCatalog.bonsai8b
        let mlx = try XCTUnwrap(model.variant(engine: .mlx, quant: .binary1bit))
        let gguf = try XCTUnwrap(model.variant(engine: .llamaCpp, quant: .binary1bit))
        for unified in [false, true] {
            let directory = try root()
            defer { try? FileManager.default.removeItem(at: directory) }
            let settings = AppSettings(defaults: defaults(), localOnly: true, unifiedSetup: unified)
            let container = AppContainer(engine: SetupEngine(), downloadBase: directory,
                downloader: { _, _, _, _ in XCTFail("Ineligible selections must not download") }, settings: settings,
                conversationStore: ConversationStore(directory: directory.appendingPathComponent("chats")),
                installProbe: { variant, _ in variant.id == mlx.id })
            #if os(iOS) && targetEnvironment(simulator)
            let allowsMLX = false
            #else
            let allowsMLX = !settings.usesMacLumiForLocalChat
            #endif
            XCTAssertEqual(container.allowsNewLocalSelection(gguf), !unified)
            XCTAssertEqual(container.allowsNewLocalSelection(gguf, phoneCompute: true), !unified)
            XCTAssertEqual(container.allowsNewLocalSelection(mlx), !unified && allowsMLX)
            if !allowsMLX || unified {
                let previousID = container.chat.activeID
                do {
                    try await container.useLocalModelForSetup(model, variant: mlx)
                    XCTFail("Ineligible selections must fail before switching conversations")
                } catch is CloudModelSetupError {}
                XCTAssertEqual(container.chat.activeID, previousID)
            }

            container.models.refreshInstalled()
            XCTAssertEqual(container.models.restoreSelection(model, variant: mlx)?.variant.id, mlx.id)
            XCTAssertEqual(container.allowsNewLocalSelection(mlx), allowsMLX)
            XCTAssertEqual(container.allowsNewLocalSelection(mlx, phoneCompute: true), allowsMLX)
            #if os(iOS)
            settings.phoneComputeVariantID = mlx.id
            XCTAssertEqual(container.isConfiguredPhoneComputeVariant(mlx), allowsMLX)
            #endif
        }
    }

    #if os(iOS)
    func testWrongModelCannotClaimAnotherInstalledVariantOrReplaceTheDraft() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = LLMCatalog.bonsai8b
        let other = LLMCatalog.bonsai4b
        let gguf = try XCTUnwrap(model.variant(engine: .llamaCpp, quant: .binary1bit))
        let settings = AppSettings(defaults: defaults(), localOnly: false, unifiedSetup: true)
        let engine = SetupEngine()
        let container = AppContainer(engine: engine, downloadBase: directory,
            downloader: { _, _, _, _ in XCTFail("Invalid selections must not download") }, settings: settings,
            conversationStore: ConversationStore(directory: directory.appendingPathComponent("chats")),
            installProbe: { variant, _ in variant == gguf })
        container.models.refreshInstalled()
        container.chat.draft = "unfinished"
        XCTAssertEqual(container.setupVariants(for: model, phoneCompute: false), [gguf])
        XCTAssertNil(container.models.restoreSelection(other, variant: gguf))
        do {
            try await container.preparePhoneComputeModel(other, variant: gguf)
            XCTFail("An unrelated model cannot register this artifact")
        } catch is CloudModelSetupError {}
        do {
            try await container.useLocalModelForSetup(other, variant: gguf)
            XCTFail("Setup must reject the invalid pair before changing the chat")
        } catch is CloudModelSetupError {}
        let selected = await container.activateForConversation(other, variant: gguf)
        XCTAssertFalse(selected)
        XCTAssertNil(settings.phoneComputeVariantID)
        XCTAssertNil(container.chat.activeID)
        XCTAssertEqual(container.chat.draft, "unfinished")
        let loads = await engine.directories
        XCTAssertTrue(loads.isEmpty)
        await container.chat.flushForTermination()
    }

    func testUnifiedLocalThreadCannotSendThroughAnArmedServiceOrMissingVariant() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = LLMCatalog.bonsai8b
        let gguf = try XCTUnwrap(model.variant(engine: .llamaCpp, quant: .binary1bit))
        let missing = try XCTUnwrap(model.variant(engine: .mlx, quant: .binary1bit))
        let settings = AppSettings(defaults: defaults(), localOnly: false, unifiedSetup: true)
        let container = AppContainer(engine: SetupEngine(), downloadBase: directory,
            downloader: { _, _, _, _ in XCTFail("Missing history must not trigger a download") }, settings: settings,
            conversationStore: ConversationStore(directory: directory.appendingPathComponent("chats")),
            installProbe: { variant, _ in variant == gguf })
        container.models.refreshInstalled()
        XCTAssertNotNil(container.models.restoreSelection(model, variant: gguf))
        let service = OnlineService(id: "approved", name: "Approved", baseURL: "https://example.org/v1",
                                    modelID: "remote", isEnabled: true)
        settings.upsertOnlineService(service)
        let chat = container.chat
        let onlineID = try XCTUnwrap(chat.newConversation()?.id)
        var local = Conversation(modelID: model.id, variantID: missing.id)
        local.messages = [Message(role: .user, answer: "private history")]
        chat.conversations.append(local)
        chat.select(local.id)
        chat.draft = "unfinished"
        XCTAssertFalse(chat.isOnlineActive)
        XCTAssertNil(chat.resolvePersistedVariantID?(model.id, missing.id))
        XCTAssertFalse(chat.canSend)
        chat.send()
        XCTAssertEqual(chat.draft, "unfinished")
        XCTAssertTrue(chat.activateOnlineService(service))
        XCTAssertNotEqual(chat.activeID, local.id)
        XCTAssertTrue(chat.isOnlineActive)
        XCTAssertTrue(chat.hasModel)
        chat.select(local.id)
        XCTAssertEqual(chat.draft, "unfinished")
        let selected = await container.activateForConversation(model, variant: gguf)
        XCTAssertTrue(selected)
        XCTAssertTrue(chat.canSend)
        XCTAssertFalse(chat.isOnlineActive)
        chat.select(onlineID)
        XCTAssertTrue(chat.isOnlineActive)
        XCTAssertTrue(chat.hasModel)
        await chat.flushForTermination()
    }
    #endif

    func testCloudSetupStartsNewConversationAndPreservesProtocolOnReopen() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let prefs = defaults()
        let credentials = EphemeralOpenAICredentialStore()
        let settings = AppSettings(defaults: prefs, localOnly: false, unifiedSetup: true)
        let container = AppContainer(engine: SetupEngine(), downloadBase: directory,
            downloader: { _, _, _, _ in XCTFail("Cloud setup must not download") }, settings: settings,
            conversationStore: ConversationStore(directory: directory.appendingPathComponent("chats")),
            openAICredentials: credentials)
        let previous = container.chat.newConversation()?.id
        let previousIndex = try XCTUnwrap(container.chat.conversations.firstIndex { $0.id == previous })
        container.chat.conversations[previousIndex].messages.append(Message(role: .user, answer: "private local history"))
        let service = OnlineService(id: "test-claude", name: "Claude", baseURL: CloudProviderPreset.claude.baseURL,
            modelID: "chosen-claude", apiProtocol: .chatCompletions)
        try await container.useCloudModelForSetup(service, apiKey: "test-only-key")
        XCTAssertTrue(container.chat.isOnlineActive)
        XCTAssertNotEqual(container.chat.activeConversation?.id, previous)
        XCTAssertTrue(container.chat.activeConversation?.messages.isEmpty == true)
        XCTAssertEqual(container.chat.conversations.first { $0.id == previous }?.messages.first?.answer, "private local history")
        XCTAssertEqual(try credentials.loadAPIKey(serviceID: service.id), "test-only-key")
        XCTAssertTrue(settings.isCloudServiceApproved(service.id))
        settings.openAIOnlineEnabled = false
        container.chat.restoreConversationModelIfNeeded()
        XCTAssertEqual(settings.onlineActiveService?.apiProtocol, .chatCompletions)
        XCTAssertFalse(String(describing: prefs.dictionaryRepresentation()).contains("test-only-key"))
    }

    func testUnifiedSetupPreservesLegacyWeightsButDoesNotSelectOrDownloadThem() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("existing.gguf")
        let bytes = try makeGGUF(at: file)
        let settings = AppSettings(defaults: defaults(), localOnly: true, unifiedSetup: true)
        let engine = SetupEngine()
        let container = AppContainer(engine: engine, downloadBase: directory.appendingPathComponent("managed"),
            downloader: { _, _, _, _ in XCTFail("Unified setup must not download legacy weights") }, settings: settings,
            conversationStore: ConversationStore(directory: directory.appendingPathComponent("chats")))
        let model = try await container.models.localLibrary.add(file)
        container.models.refreshInstalled()
        let variant = model.defaultVariantValue
        XCTAssertTrue(container.models.isChatReady(variant))
        XCTAssertEqual(container.models.restoreSelection(model, variant: variant)?.variant.id, variant.id)
        XCTAssertEqual(container.models.pairedWorkspaceModel(modelID: model.id, variantID: variant.id)?.variant.id, variant.id)
        XCTAssertEqual(container.allowsNewLocalSelection(variant), !settings.usesMacLumiForLocalChat)
        XCTAssertEqual(container.allowsNewLocalSelection(variant, phoneCompute: true), !settings.usesMacLumiForLocalChat)
        let mlx = try XCTUnwrap(container.models.catalog.flatMap(\.variants).first { $0.engine == .mlx })
        XCTAssertFalse(container.allowsNewLocalSelection(mlx))
        let systemModel = try XCTUnwrap(container.models.catalog.first { $0.defaultVariantValue.isSystemProvided })
        XCTAssertEqual(container.allowsNewLocalSelection(systemModel.defaultVariantValue), !settings.usesMacLumiForLocalChat)
        XCTAssertFalse(container.allowsNewLocalSelection(systemModel.defaultVariantValue, phoneCompute: true))

        await container.bootstrapPhoneCompute()
        settings.phoneComputeVariantID = variant.id
        XCTAssertTrue(container.isConfiguredPhoneComputeVariant(variant))
        let reopened = AppContainer(engine: engine, downloadBase: directory.appendingPathComponent("managed"),
            downloader: { _, _, _, _ in XCTFail("Restoring the configured model must not download") }, settings: settings,
            conversationStore: ConversationStore(directory: directory.appendingPathComponent("chats")))
        await reopened.bootstrapPhoneCompute()
        XCTAssertEqual(reopened.models.active?.variant.id, variant.id)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testUpgradeAndOldConversationDoNotAutomaticallyEnableCloud() async throws {
        let prefs = defaults()
        let old = AppSettings(defaults: prefs, localOnly: false, unifiedSetup: false)
        old.upsertOnlineService(OnlineService(id: "legacy", name: "Legacy", baseURL: "https://api.example/v1", modelID: "m", isEnabled: true))
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConversationStore(directory: directory)
        let oldChat = ChatStore(engine: SetupEngine(), store: store, settings: old, activeModel: nil)
        _ = oldChat.newConversation()
        let upgraded = AppSettings(defaults: prefs, localOnly: false, unifiedSetup: true)
        XCTAssertFalse(upgraded.openAIOnlineEnabled)
        XCTAssertFalse(upgraded.isCloudServiceApproved("legacy"))
        // Exercise the actual restoration path with the legacy conversation already active.
        let chat = ChatStore(engine: SetupEngine(), store: store, settings: upgraded, activeModel: nil)
        chat.conversations = oldChat.conversations
        let id = try XCTUnwrap(oldChat.activeConversation?.id)
        chat.select(id)
        chat.restoreConversationModelIfNeeded()
        XCTAssertFalse(upgraded.openAIOnlineEnabled)
        XCTAssertFalse(upgraded.isCloudServiceApproved("legacy"))
    }
}
