// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AppUI
import Foundation
import SwiftUI
import WebKit
import DAPACore
import MobileLLMUI
#if os(iOS)
import AVFoundation
import VisionKit
#endif

/// The explicit paired-host route has its own transport. The on-device engine's session stays local-only.
@MainActor
struct NativeHostConnection: ViewModifier {
    let container: AppContainer
    @AppStorage("dapa.serverOrigin") private var serverOrigin = ""
    @AppStorage("dapa.pairedOrigin.v1") private var pairedOrigin = ""
    @Environment(\.scenePhase) private var phase
    @State private var client = NativeHostClient()

    func body(content: Content) -> some View {
        content.task(id: [serverOrigin, pairedOrigin, phase == .active ? "active" : "inactive"]) {
            #if os(iOS)
            if serverOrigin.isEmpty, pairedOrigin.isEmpty,
               let origin = NearbyTransport.shared.restorablePairingOrigin() {
                // Changing the task id reruns this task with the restored Mac.
                serverOrigin = origin
                pairedOrigin = origin
                return
            }
            #endif
            await client.observe(container: container, saved: serverOrigin, paired: pairedOrigin,
                                 active: phase == .active)
        }
    }
}

@MainActor
final class NativeHostClient {
    private struct ManagementRejection: Decodable { let error: String }

    private struct Catalog: Codable {
        struct Model: Codable {
            let id, name, engine, device: String
            let imageLimit: Int?
            let location, source, weightFormat, availability: String?
            let ordinaryMacChatOnly: Bool?
            let textToolCalls: Bool?
            let turnLimits: NativeHostModel.TurnLimits?
            let contextWindow: Int?
            let contextBaseline: NativeHostModel.ContextBaseline?

            var nativeModel: NativeHostModel {
                NativeHostModel(id: id, name: name, imageLimit: imageLimit, location: location, source: source,
                                weightFormat: weightFormat, availability: availability,
                                ordinaryMacChatOnly: ordinaryMacChatOnly, textToolCalls: textToolCalls,
                                turnLimits: turnLimits, contextWindow: contextWindow, contextBaseline: contextBaseline)
            }
        }
        let workspaceId: String
        let bots: [NativeChatBot]
        let models: [Model]
        let unavailableModels: [Model]?
        let botManagement: Bool?
        let pairedBotEditor: Bool?
        let botAvatarPhotos: Bool?
        let botDefaultModel: Bool?
        let botLifecycle: Bool?
        let sections: [NativeBotSection]?
        let botSections: Bool?
        let botReordering: Bool?
        let macLocalActions: Bool?
        let macBrowserOpening: Bool?
        let macChatBrowserTools: Bool?
        let macChatBrowserPreview: Bool?
        let macChatAgentTools: Bool?
        let macDailyApps: Bool?
        let nativeWorkbenchLink: Bool?
        let localTaskEngine: Bool?
        let nativePhoneInference: Bool?
        let nativePhoneWorkSelections: Bool?
        let nativeWebSearch: Bool?
        let hostResources: Bool?
        let modelDownloads: Bool?
        let modelFolderImports: Bool?
        let modelTrials: Bool?
        /// Set by ESPA's coding-agent gateway on the Mac's own catalog.
        let codingAgent: Bool?
        /// The ESPA server takes "approvalMode" (auto / ask) per chat turn.
        var approvalModes: Bool? = nil
        /// "opencode": the Mac runs every LUMI chat turn through its OpenCode agent, which searches the web itself.
        var agentEngine: String? = nil
    }

    private struct ModelDownloadRequest: Encodable {
        let workspaceId, action: String
        var modelId: String? = nil
        var path: String? = nil
    }

    private struct ModelTrialRequest: Encodable {
        let workspaceId, action: String
        var id, modelId, prompt: String?
    }

    private struct ChatBody: Encodable, Sendable {
        let requestId, workspaceId, conversationId, modelId: String
        let botId: String?
        let messages: [NativeChatTurn]
        let localActions: [String]?
        let temperature: Double?
        let topP: Double?
        let topK: Int?
        let repetitionPenalty: Double?
        let maxTokens: Int?
        let contextLength: Int?
        let thinkingEnabled: Bool?
        let systemPrompt: String?
        /// Coding turns: the project folder and "build" or "plan". Omitted for ordinary chat.
        let coding: CodingBody?
        /// "auto" runs every agent step; "ask" shows ESPA's approval card first. Omitted for older hosts.
        let approvalMode: String?
    }

    private struct CodingBody: Encodable, Sendable {
        let directory: String?
        let mode: String
    }

    private struct CodingRequest: Encodable {
        let conversationId: String
        var messageId: String? = nil
    }

    private struct CodingReply: Decodable {
        let directory: String?
        let files: [CodeFileChange]?
        let conflicts: [String]?
    }

    #if os(macOS)
    private static let localApprovalToolNames: Set<String> = ["mac_project_command", "mac_read_webpage", "mac_open_webpage"]

    private struct LocalActionResult: Encodable {
        let id: UUID
        let requestId: UUID
        let output: String
    }

    #endif
    private struct LocalActionReceipt: Decodable { let ok: Bool }

    private struct Frame: Decodable {
        struct Metrics: Decodable {
            let cpuPercent: Double?
            let residentMemoryBytes: Int64?
            let source: String?
        }
        struct Generation: Decodable {
            let outputTokens: Int
            let decodeTokensPerSecond: Double?
        }
        let type: String
        let requestId, modelId, engine, device, text, error, name, status, destination, detail, finishReason: String?
        /// Coding-agent tool frames: the call they track, the card kind and its payload.
        let callId, kind, command, path, output: String?
        let exitCode: Int?
        let files: [CodeFileChange]?
        /// "changes" frames: the turn the files belong to and the project folder.
        let messageId, directory: String?
        let conversationId: String?
        let url, title, thumbnail: String?
        /// "webTraffic" frames: one real exchange between the Mac's agent and a public site.
        let site: String?
        let bytes: Int?
        let metrics: Metrics?
        let generation: Generation?
        /// "context" frames: the model's context window and what filled it on the latest step.
        let limit, reserve: Int?
        let parts: [ChatTransferRecord.ContextUsage.Part]?
        let estimated: Bool?
        #if os(macOS)
        let proposal: MacNativeToolState.Proposal?
        #endif
    }
    private enum Failure: Error, LocalizedError {
        case unpaired, offline, invalid, changed, host(String)
        var errorDescription: String? {
            switch self {
            case .unpaired: interfaceText("尚未连接已配对的 Mac。")
            case .offline: interfaceText("Mac 离线，或原生 Bot 服务尚未启动。")
            case .invalid: interfaceText("Mac 返回了无法确认的推理回执。")
            case .changed: interfaceText("工作区已变更，请重新选择 Bot 或模型。")
            case .host(let message): message
            }
        }
    }

    private var scope: String?
    private var epoch = 0
    private var workspaceID: String?
    private let decoder = JSONDecoder()
    private var profileWriteCount = 0
    private var activeStreams: [UUID: URLSession] = [:]
    #if DEBUG && os(macOS)
    struct LoopbackFixture {
        let endpoint: ServerEndpoint
        let token: String
        let defaults: UserDefaults
        let tools: MacNativeToolState
    }
    private let loopbackFixture: LoopbackFixture?

    init(loopbackFixture: LoopbackFixture? = nil) {
        precondition(loopbackFixture.map {
            $0.endpoint.url.scheme == "http" && $0.endpoint.url.host == "127.0.0.1" &&
                $0.endpoint.url.port != nil && $0.endpoint.url.port != 8771
        } ?? true)
        self.loopbackFixture = loopbackFixture
    }
    #endif

    private var rosterDefaults: UserDefaults {
        #if DEBUG && os(macOS)
        if let loopbackFixture { return loopbackFixture.defaults }
        #endif
        return .standard
    }

    #if os(macOS)
    private var localTools: MacNativeToolState {
        #if DEBUG
        if let loopbackFixture { return loopbackFixture.tools }
        #endif
        return .shared
    }
    #endif

    #if os(iOS)
    private var phoneCompute: PairedPhoneCompute?
    #endif

    func observe(container: AppContainer, saved: String, paired: String, active: Bool) async {
        epoch += 1
        let generation = epoch
        let workspace = container.nativeWorkspace
        #if DEBUG && os(macOS)
        let isLoopbackFixture = loopbackFixture != nil
        #else
        let isLoopbackFixture = false
        #endif
        let endpoint: ServerEndpoint?
        #if os(macOS)
        #if DEBUG
        endpoint = loopbackFixture?.endpoint ?? (try? ServerEndpoint("http://127.0.0.1:8771"))
        #else
        endpoint = try? ServerEndpoint("http://127.0.0.1:8771")
        #endif
        #else
        endpoint = (try? ServerEndpoint(saved)).flatMap {
            WorkspaceSessionPolicy.persistentStoreID(for: $0, explicitlyPaired: $0.displayName == paired) == nil ? nil : $0
        }
        #endif
        if scope != endpoint?.displayName {
            for session in activeStreams.values { session.invalidateAndCancel() }
            if let scope { rosterDefaults.removeObject(forKey: "dapa.native.roster.v1." + scope) }
            forgetLive(workspace)
            workspace.workspaceID = nil
            workspace.bots = []
            workspace.sections = []
            scope = endpoint?.displayName
            workspace.resourceHostID = endpoint?.displayName
            #if os(iOS)
            if endpoint.map(NearbyTransport.isNearby) != true { NearbyTransport.shared.forgetRoute() }
            phoneCompute?.close()
            phoneCompute = nil
            #endif
        }
        guard let endpoint, active else {
            forgetLive(workspace)
            #if os(iOS)
            phoneCompute?.disconnect()
            #endif
            return
        }
        let cacheKey = "dapa.native.roster.v1." + endpoint.displayName
        if workspace.workspaceID == nil, let bytes = rosterDefaults.data(forKey: cacheKey),
           let cached = try? decoder.decode(Catalog.self, from: bytes) {
            display(cached, on: workspace, live: false)
        }
        #if os(iOS)
        let usesNearbyCatalog = NearbyTransport.isNearby(endpoint)
        var conditionalCatalog: (etag: String, value: Catalog, profileWrites: Int)?
        var phoneWorker: (workspaceID: String, task: Task<Void, Never>)?
        defer { phoneWorker?.task.cancel() }
        if phoneCompute == nil,
           !usesNearbyCatalog,
           let id = WorkspaceSessionPolicy.persistentStoreID(for: endpoint, explicitlyPaired: paired == endpoint.displayName) {
            phoneCompute = PairedPhoneCompute.forNativeApp(endpoint: endpoint, container: container,
                cookieStore: RakazoWebSession.pairedDataStore(for: id).httpCookieStore)
        }
        #endif
        while !Task.isCancelled && epoch == generation {
            do {
                let observedProfileWrites = profileWriteCount
                let session = Self.session(endpoint: endpoint)
                defer { session.finishTasksAndInvalidate() }
                let catalogFromCache: Catalog?
                #if os(macOS)
                let localRequest = try await authorizedRequest("local-catalog", endpoint: endpoint, paired: paired)
                var (bytes, response) = try await session.data(for: localRequest)
                if (response as? HTTPURLResponse)?.statusCode == 404 {
                    try Task.checkCancellation()
                    guard epoch == generation, scope == endpoint.displayName else { return }
                    let request = try await authorizedRequest("catalog", endpoint: endpoint, paired: paired)
                    (bytes, response) = try await session.data(for: request)
                }
                catalogFromCache = nil
                #else
                var request = try await authorizedRequest("catalog", endpoint: endpoint, paired: paired)
                let sentCatalog = conditionalCatalog?.profileWrites == observedProfileWrites ? conditionalCatalog : nil
                if let sentCatalog { request.setValue(sentCatalog.etag, forHTTPHeaderField: "If-None-Match") }
                let (bytes, response) = try await NativeWorkbenchClient.send(request, using: session)
                let etag = usesNearbyCatalog ? Self.catalogETag(response) : nil
                if usesNearbyCatalog, (response as? HTTPURLResponse)?.statusCode == 304 {
                    guard let sentCatalog, etag == sentCatalog.etag, bytes.isEmpty else {
                        conditionalCatalog = nil
                        throw Failure.invalid
                    }
                    catalogFromCache = sentCatalog.value
                } else { catalogFromCache = nil }
                #endif
                do {
                    if catalogFromCache == nil {
                        try Self.validate(response, type: "application/json", errorBody: bytes)
                    }
                } catch NativeHostHTTPFailure.revoked {
                    #if os(iOS)
                    await Self.clearRejectedDeviceCookie(request, endpoint: endpoint, paired: paired)
                    #endif
                    throw NativeHostHTTPFailure.revoked
                }
                let catalog = try catalogFromCache ?? decoder.decode(Catalog.self, from: bytes)
                guard !Task.isCancelled && epoch == generation else { return }
                guard !catalog.workspaceId.isEmpty else { throw Failure.invalid }
                if observedProfileWrites != profileWriteCount { continue }
                #if os(iOS)
                conditionalCatalog = etag.map { ($0, catalog, observedProfileWrites) }
                if phoneWorker?.workspaceID != catalog.workspaceId || catalog.nativePhoneInference != true {
                    phoneWorker?.task.cancel()
                    phoneWorker = nil
                    if catalog.nativePhoneInference == true {
                        let id = catalog.workspaceId
                        phoneWorker = (id, Task { await NativePhoneWorkInference(container: container).poll(workspaceID: id) })
                    }
                }
                #endif
                display(catalog, on: workspace, live: true)
                #if os(macOS)
                workspace.workbenchOrigin = isLoopbackFixture ? nil : "http://127.0.0.1:5173"
                let supportsModelFolderImport = catalog.modelDownloads == true && catalog.modelFolderImports == true
                workspace.supportsModelFolderImport = supportsModelFolderImport
                if catalog.modelDownloads == true {
                    workspace.manageModelDownloads = { [weak self, weak workspace] action in
                        guard let self, let workspace, self.epoch == generation,
                              workspace.online, workspace.workspaceID == catalog.workspaceId else { throw Failure.changed }
                        let input: ModelDownloadRequest
                        switch action {
                        case .catalog: input = .init(workspaceId: catalog.workspaceId, action: "catalog")
                        case .download(let id): input = .init(workspaceId: catalog.workspaceId, action: "download", modelId: id)
                        case .importDirectory(let url):
                            guard supportsModelFolderImport, url.isFileURL else {
                                throw Failure.host("此 Mac 版本暂不支持导入模型文件夹。")
                            }
                            input = .init(workspaceId: catalog.workspaceId, action: "import",
                                          path: url.standardizedFileURL.path)
                        }
                        let result: NativeModelDownloadResponse = try await self.sendManagementRequest(
                            "model-downloads", input: input, endpoint: endpoint, paired: paired,
                            generation: generation, workspaceID: catalog.workspaceId)
                        guard self.epoch == generation, workspace.online, workspace.workspaceID == catalog.workspaceId else {
                            throw Failure.changed
                        }
                        return result
                    }
                } else { workspace.manageModelDownloads = nil }
                if catalog.modelTrials == true {
                    workspace.manageModelTrials = { [weak self, weak workspace] action in
                        guard let self, let workspace, self.epoch == generation,
                              workspace.online, workspace.workspaceID == catalog.workspaceId else { throw Failure.changed }
                        let input: ModelTrialRequest
                        switch action {
                        case .catalog: input = .init(workspaceId: catalog.workspaceId, action: "catalog")
                        case .run(let id, let model, let prompt):
                            input = .init(workspaceId: catalog.workspaceId, action: "run", id: id, modelId: model, prompt: prompt)
                        case .status(let id): input = .init(workspaceId: catalog.workspaceId, action: "status", id: id)
                        case .cancel(let id): input = .init(workspaceId: catalog.workspaceId, action: "cancel", id: id)
                        }
                        let result: NativeModelTrialResponse = try await self.sendManagementRequest(
                            "model-trials", input: input, endpoint: endpoint, paired: paired,
                            generation: generation, workspaceID: catalog.workspaceId)
                        guard self.epoch == generation, workspace.online, workspace.workspaceID == catalog.workspaceId else {
                            throw Failure.changed
                        }
                        return result
                    }
                } else { workspace.manageModelTrials = nil }
                #else
                workspace.workbenchOrigin = endpoint.displayName
                #endif
                if catalogFromCache == nil {
                    let cached = try JSONEncoder().encode(catalog)
                    if rosterDefaults.data(forKey: cacheKey) != cached {
                        rosterDefaults.set(cached, forKey: cacheKey)
                    }
                }
                #if os(macOS)
                let editorResource = catalog.botManagement == true ? "bot-profile" : nil
                #else
                let editorResource = catalog.pairedBotEditor == true &&
                    (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-DAPA-Native-Bot-Editor") == "1"
                    ? "paired-bot-profile" : nil
                #endif
                if let resource = editorResource {
                    workspace.manageBot = { [weak self, weak workspace] request in
                        guard let self, let workspace, self.epoch == generation,
                              workspace.manageBot != nil, request.workspaceId == self.workspaceID else { throw Failure.changed }
                        let receipt: NativeBotProfileReceipt = try await self.sendManagementRequest(
                            resource, input: request, endpoint: endpoint, paired: paired, generation: generation,
                            workspaceID: request.workspaceId)
                        guard receipt.bot.id == request.botId, receipt.revision.count == 64 else { throw Failure.invalid }
                        guard self.epoch == generation, workspace.workspaceID == request.workspaceId else { throw Failure.changed }
                        if request.action != .read {
                            self.profileWriteCount += 1
                            if let index = workspace.bots.firstIndex(where: { $0.id == receipt.bot.id }) {
                                workspace.bots[index] = receipt.bot
                            } else {
                                workspace.bots.append(receipt.bot)
                            }
                            self.cacheRoster(workspace, basedOn: catalog, key: cacheKey)
                        }
                        return receipt
                    }
                } else { workspace.manageBot = nil }
                if !isLoopbackFixture, catalog.nativeWorkbenchLink == true, let editorResource {
                    workspace.workbenchLinkCandidates = { [weak self, weak workspace] workspaceID, botID in
                        guard let self, let workspace, self.epoch == generation,
                              workspace.workspaceID == workspaceID, workspace.online else { throw Failure.changed }
                        let candidates: [NativeWorkbenchLinkCandidate] = try await NativeWorkbenchClient().call(
                            "link.candidates", workspaceID: workspaceID, botID: botID)
                        guard self.epoch == generation, workspace.workspaceID == workspaceID,
                              workspace.online else { throw Failure.changed }
                        return candidates
                    }
                    workspace.activateWorkbench = { [weak self, weak workspace] workspaceID, botID, existingBotID in
                        guard let self, let workspace, self.epoch == generation,
                              workspace.workspaceID == workspaceID, workspace.online else { throw Failure.changed }
                        let activated: LocalActionReceipt
                        if let existingBotID {
                            activated = try await NativeWorkbenchClient().call(
                                "link.bind", workspaceID: workspaceID, botID: botID, input: ["existingBotId": .string(existingBotID)])
                        } else {
                            activated = try await NativeWorkbenchClient().call("link.create", workspaceID: workspaceID, botID: botID)
                        }
                        guard activated.ok, self.epoch == generation,
                              workspace.workspaceID == workspaceID else { throw Failure.changed }
                        let receipt: NativeBotProfileReceipt = try await self.sendManagementRequest(
                            editorResource, input: ["action": "read", "workspaceId": workspaceID, "botId": botID],
                            endpoint: endpoint, paired: paired, generation: generation, workspaceID: workspaceID)
                        guard self.epoch == generation, workspace.workspaceID == workspaceID,
                              receipt.bot.id == botID, receipt.bot.workbenchLinked,
                              let index = workspace.bots.firstIndex(where: { $0.id == botID }) else { throw Failure.changed }
                        self.profileWriteCount += 1
                        workspace.bots[index] = receipt.bot
                        self.cacheRoster(workspace, basedOn: catalog, key: cacheKey)
                    }
                } else {
                    workspace.workbenchLinkCandidates = nil
                    workspace.activateWorkbench = nil
                }
                #if os(macOS)
                if catalog.botSections == true {
                    workspace.manageBotSections = { [weak self, weak workspace] input in
                        guard let self, let workspace, self.epoch == generation,
                              input.workspaceId == self.workspaceID else { throw Failure.changed }
                        let receipt: NativeBotSectionReceipt = try await self.sendManagementRequest(
                            "bot-sections", input: input, endpoint: endpoint, paired: paired, generation: generation,
                            workspaceID: input.workspaceId)
                        guard self.epoch == generation, workspace.workspaceID == input.workspaceId,
                              receipt.workspaceId == input.workspaceId else { throw Failure.changed }
                        self.profileWriteCount += 1
                        workspace.sections = receipt.sections
                        let bots = workspace.bots.map { bot in
                            var updated = bot
                            updated.sectionId = receipt.assignments[bot.id]
                            return updated
                        }
                        if let order = receipt.order {
                            let byID = Dictionary(bots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                            let known = Set(order)
                            workspace.bots = order.compactMap { byID[$0] } + bots.filter { !known.contains($0.id) }
                        } else {
                            workspace.bots = bots
                        }
                        self.cacheRoster(workspace, basedOn: catalog, key: cacheKey)
                    }
                } else { workspace.manageBotSections = nil }
                #endif
                let resourceClient = NativeWorkbenchClient()
                if !isLoopbackFixture, catalog.nativeWebSearch == true {
                    workspace.searchWeb = { [weak self, weak workspace] query in
                        guard let self, let workspace, self.epoch == generation, self.scope == endpoint.displayName,
                              workspace.online, workspace.workspaceID == catalog.workspaceId else { throw Failure.changed }
                        let evidence: NativeWebSearchEvidence = try await resourceClient.call(
                            "browser.search", workspaceID: catalog.workspaceId, botID: "native-browser",
                            input: ["query": .string(query), "provider": .string("bing")])
                        guard self.epoch == generation, self.scope == endpoint.displayName,
                              workspace.online, workspace.workspaceID == catalog.workspaceId else { throw Failure.changed }
                        return evidence
                    }
                } else { workspace.searchWeb = nil }
                if !isLoopbackFixture, catalog.hostResources == true {
                    workspace.loadResources = { [weak self, weak workspace] in
                        guard let self, let workspace, self.epoch == generation,
                              workspace.online, workspace.workspaceID == catalog.workspaceId else { throw Failure.changed }
                        let snapshot: NativeResourceSnapshot
                        do { snapshot = try await resourceClient.resources() }
                        catch NativeWorkbenchClient.Failure.unsupported { snapshot = .unsupported }
                        guard self.epoch == generation, workspace.online,
                              workspace.workspaceID == catalog.workspaceId else { throw Failure.changed }
                        return snapshot
                    }
                } else {
                    workspace.supportsHostResources = false
                    workspace.loadResources = nil
                }
                #if os(macOS)
                workspace.offersNativePublicResearch = endpoint.isLoopback && !isLoopbackFixture
                #endif
                workspace.generate = { [weak self] request in
                    guard let self, self.scope == endpoint.displayName,
                          self.workspaceID == request.workspaceID else {
                        return AsyncThrowingStream { $0.finish(throwing: Failure.changed) }
                    }
                    return self.stream(request, endpoint: endpoint, paired: paired, models: catalog.models,
                                       supportsLocalActions: catalog.macLocalActions == true,
                                       supportsBrowserOpening: catalog.macBrowserOpening == true,
                                       supportsChatBrowser: catalog.macChatBrowserTools == true,
                                       supportsChatBrowserPreview: catalog.macChatBrowserPreview == true,
                                       supportsChatAgent: catalog.macChatAgentTools == true)
                }
                // The Mac's OpenCode agent searches and reads pages itself (espa-web), for paired phones too.
                workspace.hostAgentEngineSearches = catalog.agentEngine == "opencode"
                #if os(macOS)
                // ESPA's coding agent runs on this Mac only (never through a paired device).
                workspace.supportsApprovalModes = endpoint.isLoopback && !isLoopbackFixture && catalog.approvalModes == true
                if endpoint.isLoopback, !isLoopbackFixture, catalog.codingAgent == true {
                    workspace.supportsCoding = true
                    workspace.coding = { [weak self] action in
                        guard let self, self.epoch == generation, self.scope == endpoint.displayName else { throw Failure.changed }
                        let path: String, input: CodingRequest, workspaceID: String
                        switch action {
                        case .changes(let workspace, let conversation):
                            (path, input, workspaceID) = ("coding/changes", .init(conversationId: conversation.uuidString), workspace)
                        case .revert(let workspace, let conversation, let turn):
                            (path, input, workspaceID) = ("coding/revert", .init(conversationId: conversation.uuidString, messageId: turn), workspace)
                        }
                        let reply: CodingReply = try await self.sendManagementRequest(path, input: input, endpoint: endpoint,
                            paired: paired, generation: generation, workspaceID: workspaceID)
                        return NativeCodingResult(directory: reply.directory, files: reply.files ?? [],
                                                  conflicts: reply.conflicts ?? [])
                    }
                } else {
                    workspace.supportsCoding = false
                    workspace.coding = nil
                }
                #endif
                container.chat.applyPreferredMacLumiToEmptyChat()
            } catch {
                guard !Task.isCancelled && epoch == generation else { return }
                forgetLive(workspace)
                if case NativeHostHTTPFailure.revoked = error {
                    #if os(iOS)
                    conditionalCatalog = nil
                    phoneWorker?.task.cancel()
                    phoneWorker = nil
                    #endif
                    for session in activeStreams.values { session.invalidateAndCancel() }
                    workspace.workspaceID = nil
                    workspace.bots = []
                    workspace.sections = []
                    rosterDefaults.removeObject(forKey: cacheKey)
                }
            }
            #if os(iOS)
            await phoneCompute?.refresh()
            #endif
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }

    private func display(_ catalog: Catalog, on workspace: NativeChatWorkspace, live: Bool) {
        workspace.workspaceID = catalog.workspaceId
        workspaceID = catalog.workspaceId
        workspace.bots = catalog.bots
        workspace.sections = catalog.sections ?? []
        workspace.supportsAvatarPhotos = live && catalog.botAvatarPhotos == true
        workspace.supportsBotDefaultModel = live && catalog.botDefaultModel == true
        workspace.supportsHostResources = live && catalog.hostResources == true
        workspace.supportsLocalTaskEngine = live && catalog.localTaskEngine == true
        workspace.supportsNativePhoneInference = live && catalog.nativePhoneInference == true
        workspace.supportsNativePhoneWorkSelections = live && catalog.nativePhoneWorkSelections == true
        #if os(macOS)
        workspace.supportsDailyAppTools = live && catalog.macDailyApps == true
        workspace.supportsBotLifecycle = live && catalog.botLifecycle == true
        workspace.supportsBotReordering = live && catalog.botReordering == true
        #endif
        func isLocalMacLumi(_ model: Catalog.Model) -> Bool {
            model.device == "mac" && model.location == "local" && model.source == "lumi"
                && model.nativeModel.supportsConversation(isBot: false)
        }
        let macModels = live ? catalog.models.filter(isLocalMacLumi) : []
        let ready = macModels.filter {
            $0.nativeModel.hasVerifiedLocalWeights && ($0.availability == "loaded" || $0.availability == "prepared")
        }
        let readyIDs = Set(ready.map(\.id))
        let legacy = live && catalog.unavailableModels == nil ? catalog.models.filter {
            $0.device == "mac" && $0.location == nil && $0.engine == "LUMI"
                && ($0.id.hasPrefix("lumi:") || $0.id.hasPrefix("lumi-managed:"))
        }.map {
            NativeHostModel(id: $0.id, name: $0.name, location: "local", source: "lumi", availability: "format-unverified")
        } : []
        workspace.models = ready.map(\.nativeModel)
        let unavailable = live ? (catalog.unavailableModels ?? []).filter(isLocalMacLumi) : []
        workspace.unavailableModels = (macModels + unavailable).filter { !readyIDs.contains($0.id) }
            .map(\.nativeModel) + legacy
        workspace.online = live
    }

    private func forgetLive(_ workspace: NativeChatWorkspace) {
        workspaceID = nil
        workspace.online = false
        workspace.workbenchOrigin = nil
        workspace.models = []
        workspace.unavailableModels = []
        workspace.supportsModelFolderImport = false
        workspace.manageModelDownloads = nil
        workspace.manageModelTrials = nil
        workspace.generate = nil
        workspace.supportsCoding = false
        workspace.hostAgentEngineSearches = false
        workspace.coding = nil
        workspace.loadResources = nil
        workspace.searchWeb = nil
        workspace.offersNativePublicResearch = false
        workspace.supportsHostResources = false
        workspace.supportsLocalTaskEngine = false
        workspace.supportsNativePhoneInference = false
        workspace.supportsNativePhoneWorkSelections = false
        workspace.manageBot = nil
        workspace.manageBotSections = nil
        workspace.workbenchLinkCandidates = nil
        workspace.activateWorkbench = nil
        workspace.supportsDailyAppTools = false
        workspace.supportsBotLifecycle = false
        workspace.supportsAvatarPhotos = false
        workspace.supportsBotDefaultModel = false
        workspace.supportsBotReordering = false
    }

    private func cacheRoster(_ workspace: NativeChatWorkspace, basedOn catalog: Catalog, key: String) {
        let updated = Catalog(workspaceId: catalog.workspaceId, bots: workspace.bots, models: catalog.models,
                              unavailableModels: catalog.unavailableModels,
                              botManagement: catalog.botManagement, pairedBotEditor: catalog.pairedBotEditor,
                              botAvatarPhotos: catalog.botAvatarPhotos, botDefaultModel: catalog.botDefaultModel,
                              botLifecycle: catalog.botLifecycle,
                              sections: workspace.sections, botSections: catalog.botSections, botReordering: catalog.botReordering,
                              macLocalActions: catalog.macLocalActions, macBrowserOpening: catalog.macBrowserOpening,
                              macChatBrowserTools: catalog.macChatBrowserTools, macChatBrowserPreview: catalog.macChatBrowserPreview,
                              macChatAgentTools: catalog.macChatAgentTools, macDailyApps: catalog.macDailyApps,
                              nativeWorkbenchLink: catalog.nativeWorkbenchLink,
                              localTaskEngine: catalog.localTaskEngine,
                              nativePhoneInference: catalog.nativePhoneInference,
                              nativePhoneWorkSelections: catalog.nativePhoneWorkSelections,
                              nativeWebSearch: catalog.nativeWebSearch,
                              hostResources: catalog.hostResources, modelDownloads: catalog.modelDownloads,
                              modelFolderImports: catalog.modelFolderImports, modelTrials: catalog.modelTrials,
                              codingAgent: catalog.codingAgent, approvalModes: catalog.approvalModes,
                              agentEngine: catalog.agentEngine)
        if let bytes = try? JSONEncoder().encode(updated) {
            rosterDefaults.set(bytes, forKey: key)
        }
    }

    private func sendManagementRequest<Input: Encodable, Output: Decodable>(
        _ path: String, input: Input, endpoint: ServerEndpoint, paired: String, generation: Int, workspaceID: String
    ) async throws -> Output {
        var request = try await authorizedRequest(path, endpoint: endpoint, paired: paired)
        try Task.checkCancellation()
        guard epoch == generation, scope == endpoint.displayName, self.workspaceID == workspaceID else { throw Failure.changed }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(input)
        let session = Self.session(endpoint: endpoint)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await NativeWorkbenchClient.send(request, using: session)
        guard let reply = response as? HTTPURLResponse, reply.mimeType == "application/json" else { throw Failure.invalid }
        guard reply.statusCode == 200 else {
            switch (try? decoder.decode(ManagementRejection.self, from: data))?.error {
            case "bot_editor_not_allowed", "bot_editor_action_not_allowed": throw Failure.host("这台设备没有 Bot 编辑权限。请在 Mac 配对管理器核对。")
            case "bot_profile_changed": throw Failure.host("Bot 资料已在其他窗口修改，请重新打开编辑器。")
            case "bot_default_model_unavailable": throw Failure.host("所选默认模型已不可用，请选择其他 Mac 模型。")
            case "bot_archived": throw Failure.host("这个 Bot 已归档，无法在 iPhone 编辑。")
            case "workspace_changed", "unknown_bot": throw Failure.changed
            case "invalid_bot_profile": throw Failure.host("Bot 资料格式不正确，或超出长度限制。")
            case "invalid_bot_section": throw Failure.host("请输入 1–60 个字符的分组名称。")
            case "bot_section_name_conflict": throw Failure.host("已有同名分组，请换一个名称。")
            case "bot_section_changed", "unknown_bot_section": throw Failure.host("分组已变更，请重新选择。")
            case "bot_order_changed", "invalid_bot_order": throw Failure.host("Bot 的顺序或分组已变更，请重新拖动。")
            case "model_download_service_offline": throw Failure.host("Mac 模型管理服务暂不可用，请检查服务版本。")
            case "model_download_rejected": throw Failure.host("无法开始准备模型，请检查文件夹或等待当前任务完成。")
            case "invalid_model_download_response", "invalid_model_download_request":
                throw Failure.host("Mac 未能确认本次模型准备请求。")
            case "model_trial_service_offline": throw Failure.host("Mac 试跑服务暂不可用。")
            case "model_trial_rejected": throw Failure.host("Mac 无法开始这次试跑。请检查现有试跑或缩短提示。")
            case "model_trial_unavailable": throw Failure.host("试跑记录已过期，或此 Mac 尚未配置该模型。")
            case "invalid_model_trial_request", "invalid_model_trial_response":
                throw Failure.host("Mac 未能确认本次模型试跑。")
            case "no_coding_session": throw Failure.host("这个对话还没有改动过项目文件。")
            case "unknown_turn": throw Failure.host("这一轮的改动已撤销，或已不在当前会话中。")
            case "coding_engine_failed": throw Failure.host("撤销没有完成，文件保持原样。请稍后重试。")
            default: throw Failure.host("未能完成 Bot 操作。请确认 Mac 的原生 Bot 服务已更新并正在运行。")
            }
        }
        return try decoder.decode(Output.self, from: data)
    }

    fileprivate static func session(endpoint: ServerEndpoint? = nil) -> URLSession {
        NativeWorkbenchClient.session(endpoint: endpoint)
    }

    private func authorizedRequest(_ resource: String, endpoint: ServerEndpoint, paired: String) async throws -> URLRequest {
        #if DEBUG && os(macOS)
        if let loopbackFixture {
            guard endpoint == loopbackFixture.endpoint else { throw Failure.changed }
            let url = endpoint.url.appendingPathComponent("__dapa/native/v1").appendingPathComponent(resource)
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            request.setValue("Bearer " + loopbackFixture.token, forHTTPHeaderField: "Authorization")
            return request
        }
        #endif
        return try await NativeWorkbenchClient.authorizedRequest(resource, endpoint: endpoint, paired: paired)
    }

    #if os(iOS)
    private static func catalogETag(_ response: URLResponse) -> String? {
        guard let tag = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag"),
              tag.hasPrefix("W/\""), tag.hasSuffix("\"") else { return nil }
        let value = tag.dropFirst(3).dropLast().utf8
        return value.count == 64 && value.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } ? tag : nil
    }

    private static func clearRejectedDeviceCookie(_ request: URLRequest, endpoint: ServerEndpoint, paired: String) async {
        if NearbyTransport.isNearby(endpoint) {
            NearbyTransport.shared.revokeStored(for: endpoint, responseTo: request)
            return
        }
        guard let id = WorkspaceSessionPolicy.persistentStoreID(for: endpoint, explicitlyPaired: endpoint.displayName == paired),
              let host = endpoint.url.host?.lowercased(),
              let sent = request.value(forHTTPHeaderField: "Cookie") else { return }
        let fields = sent.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        let store = RakazoWebSession.pairedDataStore(for: id).httpCookieStore
        for cookie in await store.allCookies() where cookie.name == "__Host-dapa_device"
            && cookie.isSecure && cookie.path == "/" && cookie.domain.lowercased() == host
            && fields.contains(cookie.name + "=" + cookie.value) {
            await store.deleteCookie(cookie)
        }
    }
    #endif

    private static func validate(_ response: URLResponse, type: String, errorBody: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw Failure.invalid }
        if let failure = NativeHostHTTPFailure.classify(status: http.statusCode, mime: http.mimeType, body: errorBody) {
            throw failure
        }
        guard http.mimeType == type else { throw Failure.invalid }
    }

    private func stream(_ turn: NativeChatRequest, endpoint: ServerEndpoint, paired: String,
                        models: [Catalog.Model], supportsLocalActions: Bool,
                        supportsBrowserOpening: Bool, supportsChatBrowser: Bool, supportsChatBrowserPreview: Bool, supportsChatAgent: Bool) -> AsyncThrowingStream<NativeChatEvent, Error> {
        AsyncThrowingStream { continuation in
            let session = Self.session(endpoint: endpoint)
            let task = Task { @MainActor in
                activeStreams[turn.id] = session
                defer {
                    activeStreams.removeValue(forKey: turn.id)
                    session.invalidateAndCancel()
                }
                var record = ChatTransferRecord(id: turn.id, model: models.first(where: { $0.id == turn.modelID })?.name ?? turn.modelID)
                record.modelID = turn.modelID
                record.privacy = turn.privacy
                continuation.yield(.progress(record))
                #if os(iOS)
                var nearbyRouteID: UUID?
                #endif
                do {
                    guard let model = models.first(where: { $0.id == turn.modelID }),
                          model.nativeModel.supportsConversation(isBot: turn.botID != nil) else {
                        throw NativeHostHTTPFailure.modelUnavailable
                    }
                    var localActions: [String] = turn.allowsLocalActions ? [] : ["source-answer"]
                    #if os(macOS)
                    if turn.allowsLocalActions, supportsLocalActions, turn.botID != nil, model.engine == "LUMI" {
                        localActions = localTools.enabledActions(supportsBrowserOpening: supportsBrowserOpening,
                                                                allowsBrowser: turn.publicWebSearchEnabled)
                    }
                    if turn.allowsLocalActions, model.textToolCalls == true { localActions.append("text-tools") }
                    if turn.allowsLocalActions, turn.publicWebSearchEnabled, supportsChatBrowser, localTools.allowBotBrowser, model.engine == "LUMI" {
                        localActions.append("chat-browser")
                        if supportsChatBrowserPreview { localActions.append("chat-preview") }
                    }
                    if turn.allowsLocalActions, supportsChatAgent, model.engine == "LUMI" {
                        localActions.append("chat-app")
                        if localActions.contains("chat-browser") { localActions.append("chat-handoff") }
                        if turn.botID == nil, localTools.directory != nil { localActions.append("command") }
                    }
                    #else
                    if turn.publicWebSearchEnabled, supportsChatBrowser, model.engine == "LUMI" {
                        localActions.append("chat-browser")
                        if supportsChatBrowserPreview { localActions.append("chat-preview") }
                    }
                    #endif
                    #if os(macOS)
                    let resource = model.ordinaryMacChatOnly == true || !turn.allowsLocalActions || !localActions.isEmpty ? "local-chat" : "chat"
                    #else
                    // Mobile gateway exposes only `/chat`; Mac-local approval routes (`local-chat`) stay loopback-only.
                    let resource = "chat"
                    #endif
                    var request = try await authorizedRequest(resource, endpoint: endpoint, paired: paired)
                    guard scope == endpoint.displayName, workspaceID == turn.workspaceID else { throw Failure.changed }
                    let opts = turn.options
                    let payload = ChatBody(requestId: turn.id.uuidString, workspaceId: turn.workspaceID,
                        conversationId: turn.conversationID.uuidString, modelId: turn.modelID,
                        botId: turn.botID, messages: turn.messages,
                        localActions: localActions.isEmpty ? nil : localActions,
                        temperature: opts?.temperature, topP: opts?.topP, topK: opts?.topK,
                        repetitionPenalty: opts?.repetitionPenalty, maxTokens: opts?.maxTokens,
                        contextLength: opts?.contextLength, thinkingEnabled: opts?.thinkingEnabled,
                        systemPrompt: opts?.systemPrompt,
                        coding: turn.coding.map { CodingBody(directory: $0.directory, mode: $0.mode.rawValue) },
                        approvalMode: turn.approvalMode)
                    request.httpMethod = "POST"
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue("application/x-ndjson", forHTTPHeaderField: "Accept")
                    let body = try await Task.detached {
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = .withoutEscapingSlashes
                        return try encoder.encode(payload)
                    }.value
                    try Task.checkCancellation()
                    guard scope == endpoint.displayName, workspaceID == turn.workspaceID else { throw Failure.changed }
                    request.httpBody = body
                    #if os(iOS)
                    nearbyRouteID = NearbyTransport.shared.routeID(for: request)
                    #endif
                    // AsyncBytes needs the session's authentication and redirect delegate at task scope.
                    let (bytes, response) = try await session.bytes(for: request,
                        delegate: session.delegate as? any URLSessionTaskDelegate)
                    var errorBody = Data()
                    if let http = response as? HTTPURLResponse, http.statusCode != 200,
                       http.mimeType == "application/json" {
                        for try await byte in bytes {
                            errorBody.append(byte)
                            if errorBody.count > 4096 { break }
                        }
                    }
                    try Self.validate(response, type: "application/x-ndjson", errorBody: errorBody)
                    record.sentBytes = body.count
                    var received = 0
                    var line = Data()
                    var started = false
                    var lastOutputReport = ContinuousClock.now
                    #if os(macOS)
                    var seenLocalProposals: Set<UUID> = []
                    #endif
                    for try await byte in bytes {
                        try Task.checkCancellation()
                        guard scope == endpoint.displayName else { throw Failure.changed }
                        received += 1
                        if byte != 10 {
                            guard line.count < 1_048_576 else { throw Failure.invalid }
                            line.append(byte)
                            continue
                        }
                        guard !line.isEmpty else { continue }
                        let frame = try decoder.decode(Frame.self, from: line)
                        line.removeAll(keepingCapacity: true)
                        record.receivedBytes = received
                        record.updatedAt = Date()
                        switch frame.type {
                        case "start", "done":
                            guard frame.requestId == turn.id.uuidString, frame.modelId == turn.modelID,
                                  frame.device == "mac", let engine = frame.engine, !engine.isEmpty,
                                  model.ordinaryMacChatOnly != true || engine == "LUMI",
                                  started == (frame.type == "done") else { throw Failure.invalid }
                            started = true
                            record.executedOn = .mac
                            record.engine = engine
                            record.state = frame.type == "done" ? .completed : .generating
                            if let metrics = frame.metrics, metrics.source == "mac-inference-process" {
                                record.processCPUPercent = metrics.cpuPercent
                                record.residentMemoryBytes = metrics.residentMemoryBytes
                            }
                            continuation.yield(.progress(record))
                            if frame.type == "done" {
                                let generation = frame.generation.flatMap {
                                    NativeGenerationMeasurement(outputTokens: $0.outputTokens,
                                                                decodeTokensPerSecond: $0.decodeTokensPerSecond)
                                }
                                continuation.yield(.finished(modelID: turn.modelID, modelName: record.model ?? turn.modelID,
                                                             engine: engine, reachedOutputLimit: frame.finishReason == "length",
                                                             generation: generation))
                                continuation.finish()
                                return
                            }
                        case "delta", "reasoning":
                            guard started, let delta = frame.text else { throw Failure.invalid }
                            let firstOutput = record.firstOutputAt == nil && !delta.isEmpty
                            if !delta.isEmpty { record.firstOutputAt = record.firstOutputAt ?? Date() }
                            let now = ContinuousClock.now
                            if firstOutput || lastOutputReport.duration(to: now) >= .milliseconds(500) {
                                lastOutputReport = now
                                continuation.yield(.progress(record))
                            }
                            continuation.yield(frame.type == "delta" ? .answer(delta) : .reasoning(delta))
                        case "browserPage":
                            guard started, localActions.contains("chat-browser"), frame.requestId == turn.id.uuidString,
                                  frame.modelId == turn.modelID, frame.device == "mac",
                                  let url = frame.url.flatMap(URL.init(string:)), url.scheme == "https", url.host != nil,
                                  url.user == nil, url.password == nil else { throw Failure.invalid }
                            let image = frame.thumbnail.flatMap { $0.count < 44_000 ? Data(base64Encoded: $0) : nil }
                            continuation.yield(.browserPage(.init(url: url, title: frame.title ?? "", thumbnail: image,
                                                                  text: frame.text ?? "", toolName: frame.name ?? "")))
                        case "tool":
                            guard started, let name = frame.name, let status = frame.status else { throw Failure.invalid }
                            #if os(macOS)
                            // The native proposal and its receipt own the status for these actions.
                            if Self.localApprovalToolNames.contains(name) { continue }
                            #endif
                            if let callID = frame.callId, !callID.isEmpty {
                                // Coding step: one card per call, updated in place as output and diffs arrive.
                                let index: Int
                                if let existing = record.steps.lastIndex(where: { $0.callID == callID }) {
                                    index = existing
                                    record.steps[index].status = status
                                } else {
                                    record.steps.append(.init(name: name, status: status, destination: frame.destination, detail: frame.detail))
                                    index = record.steps.count - 1
                                    record.steps[index].callID = callID
                                }
                                record.steps[index].kind = frame.kind.flatMap(CodingStepKind.init(rawValue:)) ?? .other
                                if let detail = frame.detail, !detail.isEmpty { record.steps[index].detail = detail }
                                if let command = frame.command { record.steps[index].command = command }
                                if let path = frame.path { record.steps[index].path = path }
                                if let output = frame.output { record.steps[index].output = output }
                                if let exitCode = frame.exitCode { record.steps[index].exitCode = exitCode }
                                if let files = frame.files, !files.isEmpty { record.steps[index].files = files }
                            } else if status != "running", let index = record.steps.lastIndex(where: { $0.name == name && $0.status == "running" }) {
                                record.steps[index].status = status
                                if let detail = frame.detail, !detail.isEmpty {
                                    record.steps[index].detail = detail
                                }
                            } else {
                                record.steps.append(.init(name: name, status: status, destination: frame.destination, detail: frame.detail))
                            }
                            if frame.destination == "network" { record.externalToolActivity = true }
                            continuation.yield(.progress(record))
                        #if os(macOS)
                        case "localAction":
                            guard started, frame.requestId == turn.id.uuidString, frame.modelId == turn.modelID,
                                  frame.conversationId == nil || frame.conversationId == turn.conversationID.uuidString,
                                  frame.device == "mac", let proposal = frame.proposal,
                                  localActions.contains(proposal.capability),
                                  seenLocalProposals.insert(proposal.id).inserted else { throw Failure.invalid }
                            let index = record.steps.count
                            let isBrowser = ["browser", "chat-browser", "chat-handoff"].contains(proposal.kind)
                            let label = isBrowser ? "Mac 浏览器" : proposal.kind == "chat-app" ? "Mac 应用" : "Mac 命令"
                            record.steps.append(.init(name: label,
                                                      status: proposal.kind == "chat-handoff" ? "等待你操作网页" : proposal.reuseConsent == true ? "已授权" : "等待确认", destination: label))
                            continuation.yield(.progress(record))
                            let result = await localTools.resolve(proposal)
                            if result.attemptedNetwork { record.externalToolActivity = true }
                            record.steps[index].status = result.status
                            record.updatedAt = Date()
                            continuation.yield(.progress(record))
                            try Task.checkCancellation()
                            guard scope == endpoint.displayName, workspaceID == turn.workspaceID else { throw Failure.changed }
                            let actionReceipt: LocalActionReceipt = try await sendManagementRequest(
                                "local-action-result", input: LocalActionResult(id: proposal.id, requestId: turn.id, output: result.output),
                                endpoint: endpoint, paired: paired, generation: epoch, workspaceID: turn.workspaceID)
                            guard actionReceipt.ok else { throw Failure.invalid }
                        #endif
                        case "webTraffic":
                            guard started, let site = frame.site, let kind = frame.kind,
                                  kind == "request" || kind == "response" else { throw Failure.invalid }
                            record.appendWebsiteTraffic(upload: kind == "request", site: site, title: frame.title ?? site,
                                                        text: frame.text, bytes: frame.bytes)
                            continuation.yield(.progress(record))
                        case "context":
                            guard started, let limit = frame.limit, limit > 0, let parts = frame.parts,
                                  parts.count <= 16 else { throw Failure.invalid }
                            record.contextUsage = .init(limit: limit, reserve: frame.reserve,
                                                        parts: parts.map { .init(key: String($0.key.prefix(32)), tokens: max(0, $0.tokens)) },
                                                        estimated: frame.estimated ?? false)
                            continuation.yield(.progress(record))
                        case "changes":
                            guard started else { throw Failure.invalid }
                            record.codeChanges = .init(turnID: frame.messageId, directory: frame.directory, files: frame.files ?? [])
                            continuation.yield(.progress(record))
                        case "error", "failed":
                            if let failure = NativeHostHTTPFailure.modelFailure(code: frame.error) { throw failure }
                            if frame.error == "cancelled" { throw CancellationError() }
                            throw Failure.host(String((frame.error ?? "Mac 推理失败").prefix(400)))
                        default:
                            // Frames from a newer Mac host that this build does not draw yet are skipped, not fatal.
                            guard started else { throw Failure.invalid }
                        }
                    }
                    throw Failure.invalid
                } catch {
                    #if os(iOS)
                    if !Task.isCancelled { NearbyTransport.shared.recordTransportFailure(error, routeID: nearbyRouteID) }
                    #endif
                    record.updatedAt = Date()
                    if Task.isCancelled || error is CancellationError { record.state = .cancelled }
                    else if (error as? NativeHostHTTPFailure)?.isModelRejection == true { record.state = .failed }
                    else { record.state = .interrupted }
                    continuation.yield(.progress(record))
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel(); session.invalidateAndCancel() }
        }
    }
}

#if os(iOS)
/// A paired-device credential can be obtained without loading the Docker workspace.
struct NativeMacPairingView: View {
    private let initialAddress: String?

    init(initialAddress: String? = nil) {
        self.initialAddress = initialAddress
    }

    @AppStorage("dapa.serverOrigin") private var saved = ""
    @AppStorage("dapa.pairedOrigin.v1") private var paired = ""
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var code = ""
    @State private var busy = false
    @State private var notice: String?
    @State private var pairedDevice = false
    @State private var confirmDisconnect = false
    @State private var nearbyPreference = NearbyTransport.Preference.automatic
    @State private var additionalHost = ""
    @State private var scanningInvitation = false

    private var nearbyInvite: NearbyInvitation? {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return try? NearbyInvitation(url: url)
    }

    private var isCurrent: Bool { pairedDevice && (address == saved || nearbyInvite?.workspaceOrigin == saved) }

    var body: some View {
        NavigationStack {
            Form {
                Section(interfaceText("Mac 配对邀请或 HTTPS 地址")) {
                    TextField(interfaceText("dapa://nearby… 或 https://…"), text: $address)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .accessibilityIdentifier("native-pair.origin")
                        .disabled(busy)
                    if DataScannerViewController.isSupported {
                        Button(interfaceText("扫描 Mac 配对二维码"), systemImage: "qrcode.viewfinder") {
                            Task {
                                if await AVCaptureDevice.requestAccess(for: .video), DataScannerViewController.isAvailable {
                                    scanningInvitation = true
                                } else {
                                    notice = interfaceText("请允许 ESPA 使用相机，或粘贴 Mac 上显示的邀请。")
                                }
                            }
                        }.disabled(busy)
                    }
                }
                if nearbyInvite != nil {
                    Section(interfaceText("连接方式")) {
                        Picker(interfaceText("优先使用"), selection: $nearbyPreference) {
                            ForEach(NearbyTransport.Preference.allCases) { choice in Text(choice.label).tag(choice) }
                        }
                        .accessibilityIdentifier("native-pair.transport")
                        TextField(interfaceText("额外的 Mac IPv4 / IPv6 地址"), text: $additionalHost)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        if isCurrent {
                            Button(interfaceText("保存连接方式")) {
                                do {
                                    guard let invite = nearbyInvite,
                                          let endpoint = try? ServerEndpoint(saved),
                                          let record = NearbyTransport.shared.paired(for: endpoint) else { return }
                                    try NearbyTransport.shared.update(record, invite: includeAdditionalHost(invite),
                                                                      preference: nearbyPreference)
                                    notice = interfaceText("已保存连接方式。")
                                    additionalHost = ""
                                    address = NearbyTransport.shared.paired(for: endpoint)?.invite.url.absoluteString ?? address
                                } catch { notice = error.localizedDescription }
                            }.disabled(busy)
                        }
                    }
                }
                if isCurrent {
                    Label(interfaceText("已配对"), systemImage: "checkmark.circle.fill")
                    if let method = NearbyTransport.shared.activeTransportLabel(for: saved) {
                        Text(method).foregroundStyle(.secondary).accessibilityIdentifier("native-pair.active-transport")
                    }
                    Button(interfaceText("断开此 Mac"), role: .destructive) { confirmDisconnect = true }.disabled(busy)
                } else {
                    Section {
                        TextField(interfaceText("六位配对码"), text: $code)
                            .keyboardType(.numberPad).textContentType(.oneTimeCode)
                            .accessibilityIdentifier("native-pair.code")
                        Button(busy ? interfaceText("正在配对…") : interfaceText("连接 Mac")) { Task { await connect() } }
                            .disabled(busy || code.count != 6 || address.isEmpty)
                            .accessibilityIdentifier("native-pair.connect")
                    } footer: {
                        Text(interfaceText("在 Mac 打开「手机配对」，开启连接入口，扫码或粘贴邀请，再输入六位码。Tailscale HTTPS 入口仍可用。"))
                    }
                }
                if let notice { Text(notice).foregroundStyle(.secondary) }
            }
            .navigationTitle(interfaceText("连接 Mac"))
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(interfaceText("完成")) { dismiss() }.disabled(busy) } }
            .interactiveDismissDisabled(busy)
            .confirmationDialog(interfaceText("断开此 Mac 并撤销这部 iPhone 的配对？"), isPresented: $confirmDisconnect) {
                Button(interfaceText("断开连接"), role: .destructive) { Task { await disconnect() } }
            }
            .sheet(isPresented: $scanningInvitation) {
                NavigationStack {
                    MacPairingScanner { value in
                        address = value
                        scanningInvitation = false
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .navigationTitle(interfaceText("扫描 Mac 配对二维码"))
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(interfaceText("取消")) { scanningInvitation = false }
                        }
                    }
                }
            }
            .task {
                address = initialAddress ?? saved
                guard let endpoint = try? ServerEndpoint(saved) else { return }
                if NearbyTransport.isNearby(endpoint) {
                    if saved == paired, let record = NearbyTransport.shared.paired(for: endpoint),
                       initialAddress == nil || nearbyInvite?.workspaceOrigin == saved {
                        if initialAddress == nil { address = record.invite.url.absoluteString }
                        nearbyPreference = record.preference
                        pairedDevice = true
                    }
                    return
                }
                guard address == saved,
                      let id = WorkspaceSessionPolicy.persistentStoreID(for: endpoint, explicitlyPaired: paired == endpoint.displayName)
                else { return }
                let cookies = await RakazoWebSession.pairedDataStore(for: id).httpCookieStore.allCookies()
                pairedDevice = cookies.contains { $0.name == "__Host-dapa_device" && $0.isSecure &&
                    $0.domain.lowercased() == endpoint.url.host?.lowercased() &&
                    ($0.expiresDate.map { $0 > Date() } ?? true) }
            }
        }
    }

    @MainActor private func disconnect() async {
        guard !busy else { return }
        busy = true
        notice = nil
        defer { busy = false }
        let retiringAddress = saved
        let retiringPairing = paired
        let confirmed = (try? await NativeWorkbenchClient().unpair()) == true
        guard saved == retiringAddress, paired == retiringPairing else { return }
        if let endpoint = try? ServerEndpoint(retiringAddress) {
            if NearbyTransport.isNearby(endpoint) {
                NearbyTransport.shared.revokeStored(for: endpoint)
            } else {
                await RakazoWebSession.forgetPairedWorkspace(at: endpoint,
                                                            explicitlyPaired: retiringPairing == endpoint.displayName)
            }
            guard saved == retiringAddress, paired == retiringPairing else { return }
            UserDefaults.standard.removeObject(forKey: "dapa.native.roster.v1." + endpoint.displayName)
        }
        saved = ""
        paired = ""
        address = ""
        pairedDevice = false
        notice = confirmed ? interfaceText("已撤销此 iPhone 的配对。") : interfaceText("已清除此 iPhone 的连接。Mac 未确认撤销，可在 Mac 的手机配对列表中撤销此设备。")
    }

    @MainActor private func connect() async {
        guard !busy else { return }
        busy = true; notice = nil
        defer { busy = false }
        do {
            if let nearbyInvite {
                let invite = try includeAdditionalHost(nearbyInvite)
                try await NearbyTransport.shared.pair(invite: invite, code: code, preference: nearbyPreference)
                address = invite.url.absoluteString
                saved = invite.workspaceOrigin
                paired = saved
                code = ""
                additionalHost = ""
                pairedDevice = true
                return
            }
            let endpoint = try ServerEndpoint(address.trimmingCharacters(in: .whitespacesAndNewlines))
            guard let id = WorkspaceSessionPolicy.persistentStoreID(for: endpoint, explicitlyPaired: true),
                  !NearbyTransport.isNearby(endpoint),
                  code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) })
            else { notice = interfaceText("请输入 Mac 的 HTTPS 地址和六位配对码。"); return }
            let store = RakazoWebSession.pairedDataStore(for: id).httpCookieStore
            let cookies = await store.allCookies()
            let url = endpoint.url.appendingPathComponent("__dapa_pair")
            var request = URLRequest(url: url, timeoutInterval: 12)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(endpoint.displayName, forHTTPHeaderField: "Origin")
            let cf = cookies.filter { $0.name == "CF_Authorization" && $0.isSecure &&
                $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() == endpoint.url.host?.lowercased() &&
                ($0.expiresDate.map { $0 > Date() } ?? true) }
            if !cf.isEmpty { request.setValue(HTTPCookie.requestHeaderFields(with: cf)["Cookie"], forHTTPHeaderField: "Cookie") }
            request.httpBody = try JSONEncoder().encode(["code": code, "name": "ESPA iPhone"])
            let session = NativeHostClient.session()
            defer { session.finishTasksAndInvalidate() }
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if http.statusCode == 429 { notice = interfaceText("尝试次数过多，请稍后重试。"); return }
            guard http.statusCode == 200, let raw = http.value(forHTTPHeaderField: "Set-Cookie"),
                  let cookie = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": raw], for: url).first(where: {
                      $0.name == "__Host-dapa_device" && $0.isSecure && $0.isHTTPOnly && $0.path == "/" &&
                      $0.domain.lowercased() == endpoint.url.host?.lowercased()
                  }) else { notice = interfaceText("配对未完成。请核对 Mac 地址、网关登录和配对码有效期。"); return }
            await store.setCookie(cookie)
            let stored = await store.allCookies()
            guard stored.contains(where: {
                $0.name == cookie.name && $0.value == cookie.value && $0.isSecure && $0.isHTTPOnly &&
                    $0.path == "/" && $0.domain.lowercased() == endpoint.url.host?.lowercased()
            }) else {
                notice = interfaceText("iPhone 未能保存配对。请在 Mac 生成新的配对码后重试。")
                return
            }
            code = ""; address = endpoint.displayName; saved = address; paired = address
            pairedDevice = true
        } catch { notice = error.localizedDescription }
    }

    private func includeAdditionalHost(_ invite: NearbyInvitation) throws -> NearbyInvitation {
        let host = additionalHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return invite }
        let existing = invite.hosts.filter { $0 != host.lowercased() }
        return try NearbyInvitation(fingerprint: invite.fingerprint, hosts: [host] + Array(existing.prefix(11)))
    }
}

private struct MacPairingScanner: UIViewControllerRepresentable {
    let recognized: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(recognized: recognized) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced, recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true, isGuidanceEnabled: true, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: DataScannerViewController, coordinator: Coordinator) {
        uiViewController.stopScanning()
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let recognized: (String) -> Void
        init(recognized: @escaping (String) -> Void) { self.recognized = recognized }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            for item in addedItems {
                guard case .barcode(let barcode) = item, let payload = barcode.payloadStringValue,
                      let url = URL(string: payload) else { continue }
                let value: String
                if let invite = try? NearbyInvitation(url: url) {
                    value = invite.url.absoluteString
                } else if let invite = try? WorkspaceInvitation(url: url),
                          WorkspaceSessionPolicy.canUseDevicePairing(for: invite.endpoint) {
                    value = invite.endpoint.displayName
                } else {
                    continue
                }
                dataScanner.stopScanning()
                recognized(value)
                return
            }
        }
    }
}
#endif
