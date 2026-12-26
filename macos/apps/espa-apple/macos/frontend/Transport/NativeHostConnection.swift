// SPDX-License-Identifier: MIT
import AgentContracts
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

    #if os(macOS)
    private struct ClientReady: Encodable { let workspaceId, launchId: String }
    private struct ClientReceipt: Decodable { let ready: Bool; let workspaceId, launchId: String }
    private var confirmedLaunch: String?
    private var requestedLauncher = false

    static func packagedLauncher(for url: URL) -> URL? {
        let suffix = ["Contents", "Helpers", "ESPA.app"]
        guard url.pathComponents.suffix(suffix.count).elementsEqual(suffix) else { return nil }
        let owner = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return owner.pathExtension == "app" ? owner : nil
    }

    private func reconnectPackagedClient(after error: Error) async {
        // The Dock can reopen the sandboxed client without its service owner.
        guard !requestedLauncher, (error as? URLError)?.code == .cannotConnectToHost,
              Bundle.main.bundleIdentifier == "app.espa2.dev",
              let owner = Self.packagedLauncher(for: Bundle.main.bundleURL),
              NSWorkspace.shared.urlsForApplications(withBundleIdentifier: "app.espa2.launcher").contains(where: {
                  $0.standardizedFileURL.path == owner.standardizedFileURL.path
              }),
              NSRunningApplication.runningApplications(withBundleIdentifier: "app.espa2.launcher").isEmpty else { return }
        requestedLauncher = true
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        _ = try? await NSWorkspace.shared.openApplication(at: owner, configuration: configuration)
    }
    #endif

    private struct Catalog: Codable {
        var nativeLaunchId: String? = nil
        struct Model: Codable {
            let id, name, engine, device: String
            let imageLimit: Int?
            let location, source, weightFormat, availability, precision: String?
            let ordinaryMacChatOnly: Bool?
            let textToolCalls: Bool?
            let turnLimits: NativeHostModel.TurnLimits?
            let contextWindow: Int?
            let contextBaseline: NativeHostModel.ContextBaseline?

            var nativeModel: NativeHostModel {
                NativeHostModel(id: id, name: name, imageLimit: imageLimit, location: location, source: source,
                                weightFormat: weightFormat, availability: availability,
                                ordinaryMacChatOnly: ordinaryMacChatOnly, textToolCalls: textToolCalls,
                                turnLimits: turnLimits, contextWindow: contextWindow, precision: precision,
                                contextBaseline: contextBaseline)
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
        let chatRuns: Bool?
        var runRecoveryAPI: Int? = nil
        var agentControlVersion: Int? = nil
        var agentManifest: NativeAgentManifest? = nil
        let chatWebPolicy: Int?
        let chatParallelSearch: Int?
        var chatMultiSourceSearch: Int? = nil
        let botWebPolicy: Int?
        let toolReceiptVersion: Int?
        let nativeWorkbenchLink: Bool?
        let localTaskEngine: Bool?
        let workbenchWebSearchTool: Bool?
        let nativePhoneInference: Bool?
        let nativePhoneWorkSelections: Bool?
        let nativeWebSearch: Bool?
        let hostResources: Bool?
        let modelDownloads: Bool?
        let modelFolderImports: Bool?
        let modelTrials: Bool?
        /// Set by ESPA's coding-agent gateway on the Mac's own catalog.
        let codingAgent: Bool?
        var privacyMasking: Int? = nil
        var approvalModes: Bool? = nil
        var agentEngine: String? = nil
        var chatApprovalVersion: Int? = nil
        var chatOperations: [String]? = nil
        var chatTaskVersion: Int? = nil
        var chatTaskSourcesVersion: Int? = nil
        var chatTaskOperations: [String]? = nil
        var chatMailAccountsVersion: Int? = nil
        var chatMailRevision: Int? = nil
        var serviceAccountsVersion: Int? = nil
        var robotConnectionsVersion: Int? = nil
        var smtpMailVersion: Int? = nil
        var smtpProxyVersion: Int? = nil
        var projectApprovalVersion: Int? = nil
        var workspaceApprovalVersion: Int? = nil
        var modelCatalogError: String? = nil
        var modelPackageAPI: Int? = nil
        var modelSetupRequired: Bool? = nil
        var modelPackageOptions: [NativeModelPackageOption]? = nil
        var modelMemory: [String: NativeEngineMemory]? = nil
        var modelJobLookup: Bool? = nil
        var modelSourceAPI: Int? = nil
        var modelRuntimeAPI: Int? = nil
    }

    private struct ModelDownloadRequest: Encodable {
        let workspaceId, action: String
        var modelId: String? = nil
        var path: String? = nil
        var id: String? = nil
        var requestId: String? = nil
    }

    #if os(macOS)
    struct PackageRequest: Encodable {
        struct Source: Encodable {
            let kind: String
            var path: String?
        }
        let workspaceId: String
        var action: String
        var source: Source?
        var combinationId, scope, planId, jobId, requestId, generationId, mirror: String?

        init(_ operation: NativePackageAction, workspace: String) {
            workspaceId = workspace
            switch operation {
            case .catalog: action = "packageCatalog"
            case let .checkUpdates(selectedMirror):
                action = "packageCheckUpdates"
                mirror = selectedMirror
            case let .preview(combination, mode, folder, selectedMirror):
                action = "packagePreview"
                mirror = selectedMirror
                combinationId = combination
                scope = mode == "upgrade" ? "full" : mode
                let kind = mode == "upgrade" ? "upgrade" : mode == "components" ? "none" : folder == nil ? "download" : "local"
                source = .init(kind: kind,
                               path: folder?.standardizedFileURL.path)
            case .job(let id): action = "packageJob"; jobId = id
            case .confirm(let id): action = "packageConfirm"; planId = id
            case .cancel(let id): action = "packageCancel"; jobId = id
            case .rollback(let id): action = "packageRollback"; generationId = id
            }
            if ["packageConfirm", "packageCancel", "packageRollback"].contains(action) {
                requestId = UUID().uuidString.lowercased()
            }
        }
    }
    #endif

    private struct ModelTrialRequest: Encodable {
        let workspaceId, action: String
        var id, modelId, prompt: String?
    }

    private struct ChatBody: Encodable, Sendable {
        let workspaceMode: ESPAMode?
        let requestId, workspaceId, conversationId, modelId: String
        let botId: String?
        let messages: [NativeChatTurn]
        let localActions: [String]?
        let publicWebSearchEnabled: Bool?
        let webNetworkMode: String?
        let webParallelSearch: Bool?
        let webMultiSourceSearch: Bool?
        let webCitationVersion: Int?
        let webPageIcons: Bool?
        let chatOperations: [String]?
        let chatTaskVersion: Int?
        let chatTaskSourcesVersion: Int?
        let chatTaskOperations: [String]?
        let chatMailAccountVersion, chatMailRevision: Int?
        let chatMailAccountId: String?
        let chatMailChannelVersion: Int?
        let chatMailChannel, chatMailVerificationId: String?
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
        let approvalMode: String?
        let chatApprovalVersion: Int?
        let projectApprovalVersion: Int?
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

    struct LocalActionResult: Encodable {
        let id: UUID
        let requestId: UUID
        let output: String
        let chatApprovalVersion: Int?
        var projectApprovalVersion: Int? = nil
        let runId, callId: String?
        var operation: String? = nil
    }

    #endif
    private struct LocalActionReceipt: Decodable { let ok: Bool }
    #if os(macOS)
    private struct ManagementReceiptEnvelope: Decodable { let receipt: NativeToolReceipt? }
    #endif

    private struct ToolReceiptFrame: Decodable { let receipt: HostReceiptEvidence }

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
        let sequence: Int?
        let usage: ChatTransferRecord.RunUsage?
        let mailDraftRetained, taskDraftRetained: Bool?
        let privacy: HostPrivacyEvidence?
        let masking: HostMaskingEvidence?
        let runtimeAPI, position: Int?
        let phase: String?
        let chatApprovalVersion: Int?
        let projectApprovalVersion: Int?
        let parentCallId, engineStepId, engineMessageId: String?
        let completedBytes, totalBytes: Int64?
        let requestId, modelId, engine, device, text, error, name, status, destination, detail, finishReason: String?
        /// Coding-agent tool frames: the call they track, the card kind and its payload.
        let answer: String?
        let replace: Bool?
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
        let limit, reserve: Int?
        let compactedMessages: Int?
        let parts: [ChatTransferRecord.ContextUsage.Part]?
        let estimated: Bool?
        let webVersion: Int?
        let webProgress: NativeWebProgress?
        let webCitations: [NativeWebCitation]?
        let webReferenceDetails: [NativeWebCitation.Detail]?
        let webAnswerPhase: String?
        let metrics: Metrics?
        let generation: Generation?
        #if os(macOS)
        let actionPending: Bool?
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
    #if os(macOS)
    private var chatRuns: [UUID: MacChatRun] = [:]
    private var recentRecipient: MacMailRecipientHint?
    private var activeApprovals = Set<UUID>()
    private var approvalEpoch = 0
    private var agentCardsAvailable = false
    private var browserCardsAvailable = false
    private var serviceAccountTicket = UUID()
    private var smtpTicket = UUID()
    private var smtpProxySupported = false

    private enum ServiceAccountError: LocalizedError {
        case changed, exists, limit, unconfirmed
        var errorDescription: String? {
            switch self {
            case .changed: interfaceText("服务账号已变更，请刷新后重试。")
            case .exists: interfaceText("此服务账号已添加。")
            case .limit: interfaceText("最多可添加 32 个服务账号。")
            case .unconfirmed: interfaceText("无法确认本机服务账号状态，请刷新后核对。")
            }
        }
    }

    struct ServiceAccountRequest: Encodable {
        let workspaceId, action: String
        private(set) var revision: Int?
        private(set) var provider, identifier, accountId: String?

        init(_ command: NativeServiceCommand, workspaceID: String, snapshot: NativeServiceAccounts?) throws {
            guard NativeServiceAccounts.validWorkspaceID(workspaceID) else { throw ServiceAccountError.changed }
            workspaceId = workspaceID
            if command != .list {
                guard let snapshot, snapshot.workspaceId == workspaceID else { throw ServiceAccountError.changed }
                revision = snapshot.revision
            }
            switch command {
            case .list: action = "list"
            case .add(let name, let value):
                guard NativeServiceAccounts.validIdentifier(value, provider: name) else { throw ServiceAccountError.changed }
                action = "add"
                provider = name
                identifier = value
            case .disable(let id), .enable(let id), .remove(let id), .setDefault(let id), .clearDefault(let id):
                guard let snapshot, let account = snapshot.accounts.first(where: { $0.id == id }) else {
                    throw ServiceAccountError.changed
                }
                accountId = id
                switch command {
                case .disable where account.enabled: action = "disable"
                case .enable where !account.enabled: action = "enable"
                case .remove where !account.enabled: action = "remove"
                case .setDefault, .clearDefault:
                    let select = command == .setDefault(id)
                    guard account.enabled, account.operations.count == 1, let operation = account.operations.first,
                          (snapshot.defaults[operation] == id) != select else { throw ServiceAccountError.changed }
                    action = select ? "default" : "clearDefault"
                default: throw ServiceAccountError.changed
                }
            }
        }

        func accepts(_ result: NativeServiceAccounts, previous: NativeServiceAccounts?) -> Bool {
            guard result.workspaceId == workspaceId else { return false }
            if action == "list" { return true }
            guard let previous, previous.workspaceId == workspaceId, previous.revision == revision,
                  result.revision == previous.revision + 1 else { return false }
            if action == "add" {
                guard let added = result.accounts.last else { return false }
                return result.accounts.dropLast().elementsEqual(previous.accounts) && result.defaults == previous.defaults &&
                    added.enabled && added.provider == provider && added.identifier == identifier
            }
            guard let id = accountId, let target = previous.accounts.first(where: { $0.id == id }),
                  previous.accounts.filter({ $0.id != id }) == result.accounts.filter({ $0.id != id }) else { return false }
            var defaults = previous.defaults
            let updated = result.accounts.first { $0.id == id }
            switch action {
            case "enable", "disable":
                guard let updated, updated.provider == target.provider, updated.identifier == target.identifier,
                      updated.operations == target.operations, updated.enabled == (action == "enable") else { return false }
                if !updated.enabled { defaults = defaults.filter { $0.value != id } }
            case "remove":
                guard updated == nil else { return false }
            case "default", "clearDefault":
                guard updated == target, let operation = target.operations.first else { return false }
                defaults[operation] = action == "default" ? id : nil
            default: return false
            }
            return result.defaults == defaults
        }
    }

    struct MailAccountRequest: Encodable {
        let workspaceId, action: String
        private(set) var revision: Int?
        private(set) var email, loginId, accountId: String?
        private(set) var publicWebSearchEnabled: Bool?
        private(set) var webNetworkMode: String?

        init(_ command: NativeMailCommand, workspaceID: String, snapshot: NativeMailAccounts?, webEnabled: Bool) throws {
            workspaceId = workspaceID
            if command != .list {
                guard let snapshot, snapshot.matches(workspace: workspaceID) else { throw Failure.changed }
                revision = snapshot.revision
            }
            switch command {
            case .list: action = "list"
            case .login(let address):
                guard snapshot?.login == nil, NativeMailAccounts.validEmail(address.lowercased()) else {
                    throw Failure.host(interfaceText("请选择受支持的个人网页邮箱。"))
                }
                action = "login"
                email = address.lowercased()
            case .verify(let id), .cancel(let id):
                guard let login = snapshot?.login, login.id == id else { throw Failure.changed }
                if command == .verify(id), !login.isValid { throw Failure.changed }
                action = command == .verify(id) ? "verify" : "cancel"
                loginId = id
            case .setDefault(let id), .logout(let id), .remove(let id):
                guard let account = snapshot?.accounts.first(where: { $0.id == id }) else { throw Failure.changed }
                if command == .setDefault(id) {
                    guard account.isValid else { throw Failure.changed }
                    action = "default"
                } else { action = command == .logout(id) ? "logout" : "remove" }
                accountId = id
            }
            if action == "login" || action == "verify" {
                guard webEnabled else { throw Failure.host(interfaceText("请开启 Mac 联网后再登录邮箱。")) }
                publicWebSearchEnabled = true
                webNetworkMode = "follow"
            }
        }
    }

    static func negotiatedChatOperations(_ advertised: [String]?) -> Set<String> {
        guard let advertised else { return [] }
        let unique = Set(advertised)
        guard unique.count == advertised.count else { return [] }
        return unique.intersection(["mail_send"])
    }

    private func stopAnswering(_ run: MacChatRun) {
        run.stopSubmitting()
        if let id = run.pendingProposalID {
            localTools.approve(id, false)
            localTools.finishHandoff(id, resume: false)
        }
    }

    private func dismissApprovals() {
        approvalEpoch += 1
        recentRecipient = nil
        for id in activeApprovals {
            localTools.approve(id, false)
            localTools.finishHandoff(id, resume: false)
        }
        activeApprovals.removeAll()
    }
    #endif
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
                $0.endpoint.url.port != nil && ![8771, 8781, 39771].contains($0.endpoint.url.port ?? 0)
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
        #if os(macOS)
        workspace.clearServiceAccounts()
        defer { if epoch == generation { workspace.clearServiceAccounts() } }
        #endif
        #if DEBUG && os(macOS)
        let isLoopbackFixture = loopbackFixture != nil
        #else
        let isLoopbackFixture = false
        #endif
        let endpoint: ServerEndpoint?
        #if os(macOS)
        #if DEBUG
        endpoint = loopbackFixture?.endpoint ?? (try? ServerEndpoint(NativeWorkbenchClient.macOrigin))
        #else
        endpoint = try? ServerEndpoint(NativeWorkbenchClient.macOrigin)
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
                let localCatalog = (response as? HTTPURLResponse)?.statusCode == 200
                if (response as? HTTPURLResponse)?.statusCode == 404 {
                    try Task.checkCancellation()
                    guard epoch == generation, scope == endpoint.displayName else { return }
                    workspace.clearServiceAccounts()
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
                workspace.hostAgentEngineSearches = catalog.agentEngine == "opencode"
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
                #if os(macOS)
                let supportsApprovalModes = endpoint.isLoopback && !isLoopbackFixture && catalog.approvalModes == true
                let approvalVersion = supportsApprovalModes && catalog.chatApprovalVersion == 1 ? 1 : nil
                let projectVersion = supportsApprovalModes && catalog.codingAgent == true && catalog.projectApprovalVersion == 1 ? 1 : nil
                let workspaceVersion = supportsApprovalModes && catalog.localTaskEngine == true && catalog.workspaceApprovalVersion == 1 ? 1 : nil
                let agentCards = (approvalVersion == 1 || projectVersion == 1) && catalog.macChatAgentTools == true
                let browserCards = agentCards && catalog.macChatBrowserTools == true
                let chatReady = approvalVersion == 1 && agentCards &&
                    catalog.chatRuns == true && catalog.chatWebPolicy == 1 && catalog.privacyMasking == 1
                let chatOperations: Set<String> = chatReady
                    ? Self.negotiatedChatOperations(catalog.chatOperations) : []
                let taskCapabilities = Self.negotiatedChatOperations(catalog.chatTaskOperations)
                let smtp = localCatalog && chatReady && catalog.smtpMailVersion == 1 && catalog.serviceAccountsVersion == 1 &&
                    catalog.chatTaskVersion == 1 && taskCapabilities.contains("mail_send")
                var taskOperations = catalog.chatTaskVersion == 1 && catalog.chatMailAccountsVersion == 1 &&
                    catalog.chatMailRevision.map(NativeMailAccounts.validRevision) == true
                    ? chatOperations.intersection(taskCapabilities) : []
                if smtp { taskOperations.insert("mail_send") }
                if endpoint.isLoopback, workspaceID == catalog.workspaceId {
                    container.chat.restrictMacWebAccess(workspaceID: catalog.workspaceId,
                        runs: catalog.chatRuns == true && catalog.chatWebPolicy == 1,
                        parallel: catalog.chatParallelSearch == 1, multiSource: catalog.chatMultiSourceSearch == 1, bots: catalog.botWebPolicy == 1,
                        chatOperations: chatOperations, taskPlanning: taskOperations.contains("mail_send"))
                }
                if workspaceID != catalog.workspaceId || workspace.chatApprovalVersion != approvalVersion ||
                    workspace.projectApprovalVersion != projectVersion ||
                    (workspace.supportsMacParallelSearch && catalog.chatParallelSearch != 1) ||
                    (workspace.supportsMacMultiSourceSearch && catalog.chatMultiSourceSearch != 1) ||
                    (workspace.supportsMacChatWebPolicy && catalog.chatWebPolicy != 1) ||
                    (workspace.supportsMacChatRuns && catalog.chatRuns != true) ||
                    (workspace.supportsBotWebPolicy && catalog.botWebPolicy != 1) ||
                    agentCardsAvailable != agentCards || browserCardsAvailable != browserCards || catalog.privacyMasking != 1 {
                    dismissApprovals()
                    if workspaceID != catalog.workspaceId || workspace.projectApprovalVersion != projectVersion ||
                        !agentCards || catalog.privacyMasking != 1 || (browserCardsAvailable && !browserCards) {
                        container.chat.stopProjectTurn()
                    }
                }
                agentCardsAvailable = agentCards
                browserCardsAvailable = browserCards
                workspace.supportsApprovalModes = supportsApprovalModes
                workspace.chatApprovalVersion = approvalVersion
                workspace.chatOperations = chatOperations
                workspace.chatTaskVersion = taskOperations.isEmpty ? nil : 1
                workspace.chatTaskSourcesVersion = localCatalog && !taskOperations.isEmpty && catalog.chatTaskSourcesVersion == 1 ? 1 : nil
                workspace.chatTaskOperations = taskOperations
                workspace.projectApprovalVersion = projectVersion
                if !isLoopbackFixture, endpoint.isLoopback {
                    let grants = WorkspaceTaskWebGrants.shared
                    if !container.settings.publicWebSearchEnabled || !container.settings.hasWebSearchPreference ||
                        workspaceVersion != 1 || catalog.workbenchWebSearchTool != true {
                        grants.withdraw()
                    }
                    Task { await grants.cancelPending() }
                }
                workspace.workspaceApprovalVersion = workspaceVersion
                #else
                let approvalVersion: Int? = nil
                #endif
                display(catalog, on: workspace, live: true)
                #if os(macOS)
                let localModels = endpoint.isLoopback && localCatalog && catalog.modelCatalogError == nil
                if localModels && catalog.modelPackageAPI == 1 {
                    workspace.managePackages = { [weak self, weak workspace] operation in
                        guard let self, let workspace, self.epoch == generation, workspace.online,
                              workspace.workspaceID == catalog.workspaceId, workspace.managePackages != nil else {
                            throw Failure.changed
                        }
                        let result: NativePackageReply = try await self.sendManagementRequest(
                            "model-downloads", input: PackageRequest(operation, workspace: catalog.workspaceId),
                            endpoint: endpoint, paired: paired, generation: generation, workspaceID: catalog.workspaceId)
                        guard self.epoch == generation, workspace.workspaceID == catalog.workspaceId,
                              result.job == nil || result.job?.workspaceId == catalog.workspaceId else { throw Failure.changed }
                        return result
                    }
                } else { workspace.managePackages = nil }
                workspace.modelSetupRequired = localModels && catalog.modelSetupRequired == true
                workspace.modelPackageOptions = localModels ? (catalog.modelPackageOptions ?? []) : []
                workspace.modelMemory = localModels ? (catalog.modelMemory ?? [:]) : [:]
                configureServiceAccounts(on: workspace, version: catalog.serviceAccountsVersion,
                                         local: endpoint.isLoopback && localCatalog) { [weak self] input, current in
                    guard let self else { throw ServiceAccountError.changed }
                    return try await self.sendManagementRequest("service-accounts", input: input, endpoint: endpoint,
                        paired: paired, generation: generation, workspaceID: input.workspaceId, isCurrent: current)
                }
                configureSMTP(container: container, enabled: smtp, allowProxy: catalog.smtpProxyVersion == 1,
                              endpoint: endpoint, paired: paired, generation: generation)
                workspace.workbenchOrigin = isLoopbackFixture ? nil : "http://127.0.0.1:39773"
                let supportsModelFolderImport = catalog.modelDownloads == true && catalog.modelFolderImports == true
                workspace.supportsModelFolderImport = supportsModelFolderImport
                if catalog.agentControlVersion == 1, endpoint.isLoopback, !isLoopbackFixture {
                    workspace.manageAgent = { [weak self, weak workspace] input in
                        guard let self, let workspace, self.epoch == generation, workspace.online,
                              workspace.workspaceID == input.workspaceId, input.workspaceId == catalog.workspaceId else {
                            throw Failure.changed
                        }
                        let value: NativeAgentControl = try await self.sendManagementRequest(
                            "agent-control", input: input, endpoint: endpoint, paired: paired,
                            generation: generation, workspaceID: input.workspaceId)
                        guard self.epoch == generation, workspace.online, workspace.workspaceID == input.workspaceId,
                              value.matches(input.workspaceId) else { throw Failure.changed }
                        return value
                    }
                } else { workspace.manageAgent = nil }
                if catalog.modelDownloads == true {
                    workspace.manageModelDownloads = { [weak self, weak workspace] action in
                        guard let self, let workspace, self.epoch == generation,
                              workspace.online, workspace.workspaceID == catalog.workspaceId else { throw Failure.changed }
                        let input: ModelDownloadRequest
                        switch action {
                        case .catalog: input = .init(workspaceId: catalog.workspaceId, action: "catalog")
                        case .job(let id): input = .init(workspaceId: catalog.workspaceId, action: "job", id: id)
                        case .download(let id):
                            guard catalog.modelSourceAPI == 1 else { throw Failure.host("请更新 Mac 模型服务，以原格式下载权重。") }
                            input = .init(workspaceId: catalog.workspaceId, action: "download", modelId: id,
                                          requestId: UUID().uuidString.lowercased())
                        case .importDirectory(let url):
                            guard catalog.modelSourceAPI == 1, supportsModelFolderImport, url.isFileURL else {
                                throw Failure.host("此 Mac 版本暂不支持导入模型文件夹。")
                            }
                            input = .init(workspaceId: catalog.workspaceId, action: "import",
                                          path: url.standardizedFileURL.path, requestId: UUID().uuidString.lowercased())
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
                    var snapshot = catalog
                    snapshot.modelMemory = nil
                    let cached = try JSONEncoder().encode(snapshot)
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
                            workspaceID: request.workspaceId, requireReceipt: catalog.toolReceiptVersion == 1)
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
                            workspaceID: input.workspaceId, requireReceipt: catalog.toolReceiptVersion == 1)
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
                if !isLoopbackFixture, catalog.privacyMasking == 1, catalog.nativeWebSearch == true {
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
                workspace.supportsMacChatRuns = endpoint.isLoopback && catalog.chatRuns == true
                workspace.supportsMacChatWebPolicy = workspace.supportsMacChatRuns && catalog.chatWebPolicy == 1
                workspace.supportsMacParallelSearch = workspace.supportsMacChatWebPolicy && catalog.chatParallelSearch == 1
                workspace.supportsMacMultiSourceSearch = workspace.supportsMacChatWebPolicy && catalog.chatMultiSourceSearch == 1
                workspace.cancelMacChatRun = { [weak self] id in
                    // The producer may already have queued its final event and removed this run.
                    guard let self, let run = self.chatRuns[id] else { return nil }
                    self.stopAnswering(run)
                    return try await run.cancel()
                }
                workspace.interruptPendingMacRun = { [weak self] workspaceID, conversation, id, action in
                    guard let self, endpoint.isLoopback, catalog.chatRuns == true else { throw Failure.changed }
                    if let active = self.chatRuns[id] { self.stopAnswering(active) }
                    let control = Self.session(endpoint: endpoint)
                    defer { control.finishTasksAndInvalidate() }
                    let run = MacChatRun(requestID: id, conversationID: conversation, workspaceID: workspaceID,
                                         session: control, exactLookup: catalog.runRecoveryAPI == 1) { path in
                        guard self.scope == endpoint.displayName, self.workspaceID == workspaceID else { throw Failure.changed }
                        return try await self.authorizedRequest(path, endpoint: endpoint, paired: paired)
                    }
                    try await run.prepare(body: Data(), restoring: true, webEnabled: action != .revokeWeb)
                    if action == .cancel { return try await run.cancel() }
                    return true
                }
                #endif
                workspace.generate = { [weak self, weak workspace] request in
                    guard let self, let workspace, self.scope == endpoint.displayName, workspace.online,
                          self.workspaceID == request.workspaceID,
                          request.workspaceID == catalog.workspaceId,
                          request.coding == nil || (workspace.supportsCoding && workspace.projectApprovalVersion == 1 &&
                                                    request.projectApprovalVersion == 1 && catalog.projectApprovalVersion == 1),
                          request.webMultiSourceSearch == nil || (catalog.chatMultiSourceSearch == 1 && workspace.supportsMacMultiSourceSearch),
                          request.webParallelSearch == nil || (catalog.chatParallelSearch == 1 && workspace.supportsMacParallelSearch),
                          request.webNetworkMode == nil || (endpoint.isLoopback && catalog.chatRuns == true && catalog.chatWebPolicy == 1 && workspace.supportsMacChatWebPolicy) else {
                        return AsyncThrowingStream { $0.finish(throwing: Failure.changed) }
                    }
                    guard catalog.privacyMasking == 1, workspace.privacyMaskingVersion == 1 else {
                        return AsyncThrowingStream { $0.finish(throwing: Failure.host(interfaceText("请更新 Mac 服务以保护隐私。"))) }
                    }
                    return self.stream(request, endpoint: endpoint, paired: paired, models: catalog.models,
                                       workspace: workspace, approvalVersion: approvalVersion,
                                       supportsLocalActions: catalog.macLocalActions == true,
                                       supportsBrowserOpening: catalog.macBrowserOpening == true,
                                       supportsChatBrowser: catalog.macChatBrowserTools == true,
                                       supportsChatBrowserPreview: catalog.macChatBrowserPreview == true,
                                       supportsChatAgent: catalog.macChatAgentTools == true,
                                       supportsRobots: catalog.robotConnectionsVersion == 1,
                                       exactLookup: catalog.runRecoveryAPI == 1)
                }
                #if os(macOS)
                // ESPA's coding agent runs on this Mac only (never through a paired device).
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
                #if os(macOS)
                await configureMailAccounts(catalog, container: container, endpoint: endpoint,
                                            paired: paired, generation: generation)
                guard !Task.isCancelled && epoch == generation else { return }
                if workspace.supportsMacChatRuns {
                    container.chat.restorePendingMacChatRun()
                    let store = container.conversationStore
                    for id in await store.pendingMacRunDeletions(workspace: catalog.workspaceId) {
                        do {
                            let base = try await authorizedRequest("runs", endpoint: endpoint, paired: paired)
                            try await MacChatRun.purge(conversation: id, workspace: catalog.workspaceId, using: base, session: session)
                            try await store.acknowledgeMacRunDeletion(workspace: catalog.workspaceId, conversation: id)
                        } catch { break }
                    }
                }
                #endif
                container.chat.applyPreferredMacLumiToEmptyChat()
                #if os(macOS)
                if let id = catalog.nativeLaunchId, endpoint.isLoopback, localCatalog,
                   !isLoopbackFixture, id != confirmedLaunch, UUID(uuidString: id) != nil {
                    let receipt: ClientReceipt = try await sendManagementRequest(
                        "client-ready", input: ClientReady(workspaceId: catalog.workspaceId, launchId: id),
                        endpoint: endpoint, paired: paired, generation: generation, workspaceID: catalog.workspaceId)
                    guard !Task.isCancelled, epoch == generation else { return }
                    guard receipt.ready, receipt.launchId == id, receipt.workspaceId == catalog.workspaceId else {
                        throw Failure.changed
                    }
                    confirmedLaunch = id
                }
                #endif
            } catch {
                guard !Task.isCancelled && epoch == generation else { return }
                forgetLive(workspace)
                #if os(macOS)
                if endpoint.isLoopback && !isLoopbackFixture {
                    await reconnectPackagedClient(after: error)
                    guard !Task.isCancelled, epoch == generation else { return }
                }
                #endif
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

    #if os(macOS)
    typealias ServiceAccountTransport = @MainActor (ServiceAccountRequest, @MainActor () -> Bool) async throws -> NativeServiceAccounts

    func configureServiceAccounts(on workspace: NativeChatWorkspace, version: Int?, local: Bool,
                                  send: @escaping ServiceAccountTransport) {
        guard local, version == 1, workspace.online, let id = workspace.workspaceID,
              NativeServiceAccounts.validWorkspaceID(id) else {
            workspace.clearServiceAccounts()
            return
        }
        guard workspace.manageServiceAccounts == nil else { return }
        // Retained buttons must never apply an old decision to a newer snapshot, even after reconnecting.
        let ticket = UUID(), original = workspace.serviceAccounts
        serviceAccountTicket = ticket
        var busy = false
        workspace.manageServiceAccounts = { [weak self, weak workspace] command in
            guard let self, let workspace, !busy else { throw ServiceAccountError.changed }
            let current: @MainActor () -> Bool = {
                self.serviceAccountTicket == ticket && workspace.online && workspace.workspaceID == id &&
                    workspace.manageServiceAccounts != nil && workspace.serviceAccounts == original
            }
            guard current(), !Task.isCancelled else { throw ServiceAccountError.changed }
            let input = try ServiceAccountRequest(command, workspaceID: id, snapshot: original)
            busy = true
            defer { busy = false }
            do {
                let result = try await send(input, current)
                guard current(), !Task.isCancelled else { throw ServiceAccountError.changed }
                guard input.accepts(result, previous: original) else { throw ServiceAccountError.unconfirmed }
                workspace.manageServiceAccounts = nil
                workspace.serviceAccounts = result
                self.configureServiceAccounts(on: workspace, version: version, local: local, send: send)
                return result
            } catch {
                if current() {
                    workspace.clearServiceAccounts()
                    if let failure = error as? ServiceAccountError, failure != .unconfirmed {
                        self.configureServiceAccounts(on: workspace, version: version, local: local, send: send)
                    }
                }
                throw error as? ServiceAccountError ?? .unconfirmed
            }
        }
    }

    struct SMTPVerificationRequest: Encodable {
        let workspaceId, accountId: String
        let revision: Int
        let verificationId: String
        let smtpProxyVersion: Int?
        let revoke: Bool?

        init(workspaceId: String, accountId: String, revision: Int, verificationId: String,
             usesProxy: Bool = false, revoke: Bool = false) {
            self.workspaceId = workspaceId
            self.accountId = accountId
            self.revision = revision
            self.verificationId = verificationId
            self.smtpProxyVersion = usesProxy && !revoke ? 1 : nil
            self.revoke = revoke ? true : nil
        }
    }

    private func configureSMTP(container: AppContainer, enabled: Bool, allowProxy: Bool,
                               endpoint: ServerEndpoint, paired: String, generation: Int) {
        let workspace = container.nativeWorkspace
        if smtpProxySupported != allowProxy {
            smtpProxySupported = allowProxy
            workspace.verifySMTP = nil
        }
        guard enabled, endpoint.isLoopback, let id = workspace.workspaceID, workspace.manageServiceAccounts != nil else {
            workspace.verifySMTP = nil
            workspace.revokeSMTP = nil
            return
        }
        guard workspace.verifySMTP == nil else { return }
        let ticket = UUID()
        smtpTicket = ticket
        workspace.revokeSMTP = { [weak self] account, revision, verification in
            await NativeSMTPTool.shared.revoke(verificationID: verification)
            let request = SMTPVerificationRequest(workspaceId: id, accountId: account, revision: revision,
                                                  verificationId: verification, revoke: true)
            let _: [String: Int64]? = try? await self?.sendManagementRequest("smtp-verification", input: request,
                endpoint: endpoint, paired: paired, generation: generation, workspaceID: id)
        }
        workspace.verifySMTP = { [weak self, weak container] account, snapshot in
            guard let self, let container, let revoke = container.nativeWorkspace.revokeSMTP,
                  snapshot.workspaceId == id, snapshot.defaults["mail_send"] == account.id,
                  snapshot.accounts.contains(account), account.enabled,
                  NativeServiceAccounts.smtpProvider(account.identifier) == account.provider,
                  account.operations == ["mail_send"] else { throw ServiceAccountError.changed }
            let loginEpoch = container.chat.mailLoginEpoch
            let current: @MainActor @Sendable () -> Bool = {
                let workspace = container.nativeWorkspace
                return self.epoch == generation && self.smtpTicket == ticket && self.scope == endpoint.displayName &&
                    self.workspaceID == id && workspace.workspaceID == id && workspace.online &&
                    workspace.verifySMTP != nil && workspace.manageServiceAccounts != nil && workspace.smtpSelected &&
                    workspace.serviceAccounts == snapshot && workspace.supportsTaskPlanning &&
                    container.settings.macRunWebEnabled && container.chat.mailLoginEpoch == loginEpoch && !Task.isCancelled
            }
            guard current() else { throw ServiceAccountError.changed }
            let verification = try await NativeSMTPTool.shared.verify(workspaceID: id, accountID: account.id,
                sender: account.identifier, allowProxy: allowProxy, current: { await current() })
            do {
                guard let proxy = await NativeSMTPTool.shared.usesProxy(verificationID: verification),
                      !proxy || allowProxy, current() else { throw ServiceAccountError.changed }
                let request = SMTPVerificationRequest(workspaceId: id, accountId: account.id, revision: snapshot.revision,
                                                      verificationId: verification, usesProxy: proxy)
                let result: [String: Int64] = try await self.sendManagementRequest("smtp-verification", input: request,
                    endpoint: endpoint, paired: paired, generation: generation, workspaceID: id, isCurrent: current)
                guard current(), result.count == 1, let expiresAt = result["expiresAt"] else { throw Failure.invalid }
                return (verification, expiresAt)
            } catch {
                await revoke(account.id, snapshot.revision, verification)
                throw error
            }
        }
    }

    private func configureMailAccounts(_ catalog: Catalog, container: AppContainer, endpoint: ServerEndpoint,
                                       paired: String, generation: Int) async {
        let workspace = container.nativeWorkspace
        let chat = container.chat
        let id = catalog.workspaceId
        if let previous = workspace.mailAccounts, previous.workspaceId != id {
            workspace.cancelMailHandoff?()
            chat.mailAccountID = nil
            workspace.mailAccounts = nil
        }
        let advertised = catalog.chatMailAccountsVersion != nil || catalog.chatMailRevision != nil
        guard endpoint.isLoopback, workspace.chatOperations.contains("mail_send"),
              catalog.chatMailAccountsVersion == 1, let revision = catalog.chatMailRevision,
              NativeMailAccounts.validRevision(revision) else {
            // Partial or unknown account negotiation must not fall back to an A1 task session.
            workspace.chatMailAccountsVersion = advertised ? 0 : nil
            workspace.cancelMailHandoff?()
            workspace.manageMailAccounts = nil
            chat.updateMailAccounts(nil)
            return
        }
        workspace.chatMailAccountsVersion = 1
        workspace.manageMailAccounts = { [weak self, weak container] command in
            guard let self, let container else { throw Failure.changed }
            return try await self.manageMail(command, container: container, endpoint: endpoint, paired: paired,
                                             generation: generation, workspaceID: id)
        }
        if workspace.mailAccounts?.revision != revision {
            if workspace.mailAccounts != nil { chat.updateMailAccounts(nil) }
            _ = try? await workspace.manageMailAccounts?(.list)
        } else {
            chat.updateMailAccounts(workspace.mailAccounts)
        }
    }

    private func manageMail(_ command: NativeMailCommand, container: AppContainer, endpoint: ServerEndpoint,
                            paired: String, generation: Int, workspaceID: String) async throws -> NativeMailAccounts {
        let workspace = container.nativeWorkspace
        let chat = container.chat
        let original = workspace.mailAccounts
        let loginEpoch = chat.mailLoginEpoch
        func current() -> Bool {
            self.epoch == generation && self.scope == endpoint.displayName && endpoint.isLoopback &&
                workspace.online && workspace.workspaceID == workspaceID && workspace.chatMailAccountsVersion == 1 &&
                workspace.chatOperations.contains("mail_send")
        }
        guard current() else { throw Failure.changed }
        do {
            let input = try MailAccountRequest(command, workspaceID: workspaceID, snapshot: original,
                                               webEnabled: container.settings.macRunWebEnabled)
            func perform() async throws -> NativeMailAccounts {
                try await self.sendManagementRequest("chat-mail-accounts", input: input, endpoint: endpoint,
                    paired: paired, generation: generation, workspaceID: workspaceID, isCurrent: {
                        current() && (command == .list || workspace.mailAccounts == original) &&
                        (input.publicWebSearchEnabled != true ||
                            (chat.mailLoginEpoch == loginEpoch && container.settings.macRunWebEnabled))
                    })
            }
            let result: NativeMailAccounts
            if input.publicWebSearchEnabled == true {
                guard workspace.cancelMailHandoff == nil else { throw Failure.changed }
                let handoff = Task { try await perform() }
                workspace.cancelMailHandoff = { handoff.cancel() }
                defer { workspace.cancelMailHandoff = nil }
                result = try await withTaskCancellationHandler {
                    try await handoff.value
                } onCancel: { handoff.cancel() }
            } else {
                result = try await perform()
            }
            guard current(), result.matches(workspace: workspaceID),
                  workspace.mailAccounts == original || workspace.mailAccounts == result else { throw Failure.changed }
            chat.updateMailAccounts(result)
            if command != .list {
                // The window may have closed or the account may have expired during the handoff.
                return try await manageMail(.list, container: container, endpoint: endpoint, paired: paired,
                                            generation: generation, workspaceID: workspaceID)
            }
            return result
        } catch {
            if current() {
                if command == .list {
                    if workspace.mailAccounts == original { chat.updateMailAccounts(nil) }
                } else {
                    _ = try? await workspace.manageMailAccounts?(.list)
                    if loginEpoch != chat.mailLoginEpoch, case .login(let email) = command,
                       workspace.mailAccounts?.login?.email == email.lowercased() {
                        chat.cancelMailLogin()
                    }
                }
            }
            throw error
        }
    }
    #endif

    private func display(_ catalog: Catalog, on workspace: NativeChatWorkspace, live: Bool) {
        workspace.workspaceID = catalog.workspaceId
        workspaceID = catalog.workspaceId
        workspace.bots = catalog.bots
        workspace.sections = catalog.sections ?? []
        workspace.supportsAvatarPhotos = live && catalog.botAvatarPhotos == true
        workspace.supportsBotDefaultModel = live && catalog.botDefaultModel == true
        workspace.privacyMaskingVersion = live ? (catalog.privacyMasking ?? 0) : nil
        workspace.supportsHostResources = live && catalog.hostResources == true
        workspace.supportsLocalTaskEngine = live && catalog.localTaskEngine == true
        workspace.supportsWorkbenchWebSearchTool = live && catalog.workbenchWebSearchTool == true
        workspace.supportsBotWebPolicy = live && catalog.botWebPolicy == 1
        workspace.supportsNativePhoneInference = live && catalog.nativePhoneInference == true
        workspace.supportsNativePhoneWorkSelections = live && catalog.nativePhoneWorkSelections == true
        #if os(macOS)
        workspace.supportsDailyAppTools = live && catalog.macDailyApps == true
        workspace.supportsToolReceipts = live && catalog.toolReceiptVersion == 1
        workspace.supportsBotLifecycle = live && catalog.botLifecycle == true
        workspace.supportsBotReordering = live && catalog.botReordering == true
        #endif
        func isLocalMacLumi(_ model: Catalog.Model) -> Bool {
            model.device == "mac" && model.location == "local" && model.source == "lumi"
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
        workspace.modelCatalogError = live ? catalog.modelCatalogError : nil
        workspace.agentManifest = live ? catalog.agentManifest : nil
        workspace.supportsModelJobLookup = live && catalog.modelJobLookup == true
        workspace.supportsOriginalModelSources = live && catalog.modelSourceAPI == 1
        workspace.supportsModelRuntimeProgress = live && catalog.modelRuntimeAPI == 1
        let unavailable = live ? (catalog.unavailableModels ?? []).filter(isLocalMacLumi) : []
        workspace.unavailableModels = (macModels + unavailable).filter { !readyIDs.contains($0.id) }
            .map(\.nativeModel) + legacy
        workspace.online = live
    }

    private func forgetLive(_ workspace: NativeChatWorkspace) {
        #if os(macOS)
        workspace.clearServiceAccounts()
        dismissApprovals()
        agentCardsAvailable = false
        browserCardsAvailable = false
        workspace.supportsApprovalModes = false
        workspace.chatApprovalVersion = nil
        workspace.chatOperations = []
        workspace.chatTaskVersion = nil
        workspace.chatTaskSourcesVersion = nil
        workspace.chatTaskOperations = []
        workspace.cancelMailHandoff?()
        workspace.manageMailAccounts = nil
        workspace.mailAccounts = nil
        workspace.chatMailAccountsVersion = nil
        workspace.projectApprovalVersion = nil
        workspace.workspaceApprovalVersion = nil
        #endif
        workspaceID = nil
        workspace.online = false
        workspace.workbenchOrigin = nil
        workspace.models = []
        workspace.unavailableModels = []
        workspace.modelCatalogError = nil
        workspace.modelSetupRequired = false
        workspace.modelPackageOptions = []
        #if os(macOS)
        workspace.modelMemory = [:]
        workspace.managePackages = nil
        workspace.manageAgent = nil
        workspace.agentReviewRunID = nil
        #endif
        workspace.agentManifest = nil
        workspace.supportsModelJobLookup = false
        workspace.supportsOriginalModelSources = false
        workspace.supportsModelRuntimeProgress = false
        workspace.supportsModelFolderImport = false
        workspace.manageModelDownloads = nil
        workspace.manageModelTrials = nil
        workspace.hostAgentEngineSearches = false
        workspace.generate = nil
        workspace.privacyMaskingVersion = nil
        workspace.supportsMacChatRuns = false
        workspace.supportsMacChatWebPolicy = false
        workspace.supportsMacParallelSearch = false
        workspace.supportsMacMultiSourceSearch = false
        workspace.supportsBotWebPolicy = false
        workspace.interruptPendingMacRun = nil
        workspace.supportsCoding = false
        workspace.coding = nil
        workspace.loadResources = nil
        workspace.searchWeb = nil
        workspace.offersNativePublicResearch = false
        workspace.supportsHostResources = false
        workspace.supportsLocalTaskEngine = false
        workspace.supportsWorkbenchWebSearchTool = false
        workspace.supportsNativePhoneInference = false
        workspace.supportsNativePhoneWorkSelections = false
        workspace.manageBot = nil
        workspace.manageBotSections = nil
        workspace.workbenchLinkCandidates = nil
        workspace.activateWorkbench = nil
        workspace.supportsDailyAppTools = false
        workspace.supportsToolReceipts = false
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
                              chatRuns: catalog.chatRuns, chatWebPolicy: catalog.chatWebPolicy,
                              chatParallelSearch: catalog.chatParallelSearch, chatMultiSourceSearch: catalog.chatMultiSourceSearch, botWebPolicy: catalog.botWebPolicy,
                              toolReceiptVersion: catalog.toolReceiptVersion, nativeWorkbenchLink: catalog.nativeWorkbenchLink,
                              localTaskEngine: catalog.localTaskEngine, workbenchWebSearchTool: catalog.workbenchWebSearchTool,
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

    #if os(macOS)
    nonisolated static func modelManagementError(_ code: String?) -> String {
        switch code {
        case "source_outside_roots": "请选择本机模型目录内的权重。"
        case "plan_expired", "catalog_changed", "source_changed": "目录或文件已变化，请重新预览后确认。"
        case "weights_mismatch": "权重不匹配，请检查版本及所有分片。"
        case "memory_limit": "当前内存预算不足，请调高引擎预算或释放内存后重试。"
        case "memory_headroom": "当前可用内存不足，请关闭部分应用释放内存后重试。"
        case "core_conflict": "当前核心仍被其他模型使用，无法切换。"
        case "already_committing": "已经开始提交，完成后可回滚。"
        case "model_busy": "已有安装任务，请稍后重试。"
        case "package_incompatible", "component_missing": "当前加速包不兼容或组件不完整。"
        case "local_weights_required": "请先选择本机已有的匹配权重文件夹。本次不会下载权重。"
        case "ambiguous_local_weights": "有多份匹配权重，请选择要使用的本机文件夹。"
        case "disk": "可用磁盘空间不足。"
        case "package_timeout": "未收到安装回执，请刷新任务状态。"
        case "workspace_changed": "工作区已变更，请重新打开模型管理。"
        case "model_download_service_offline": "Mac 模型管理服务暂不可用，请检查服务是否已启动。"
        case "model_download_version": "请更新 Mac 模型管理器，以原格式登记权重。"
        case "model_download_expired": "模型任务记录已过期，请刷新模型库。"
        case "model_download_timeout": "模型服务响应超时。请先刷新检查任务状态，避免重复提交。"
        case "model_download_unauthorized": "模型管理服务授权失败，请检查宿主和管理器版本。"
        case "model_download_source_missing": "找不到所选权重。请确认磁盘已连接，重新选择文件或目录。"
        case "model_download_source_permission": "无法读取所选权重。请检查文件和所在目录的读取权限。"
        case "model_download_source_outside_roots": "请先将模型复制到 ~/Library/Application Support/ESPA2-Dev/home/models/，再选择副本。"
        case "model_download_source_format": "未找到支持的权重。请选择 SafeTensors 或 GGUF 文件或对应目录。"
        case "model_download_source_mixed": "目录中包含多种权重格式。请直接选择目标 SafeTensors 或 GGUF 文件。"
        case "model_download_source_changed": "所选权重已发生变化，请重新选择。"
        case "model_download_missing_config": "缺少 config.json。请选择包含配置文件和权重分片的模型目录。"
        case "model_download_invalid_config": "无法读取模型配置。请检查 config.json 的 JSON 格式和 model_type 字段。"
        case "model_download_missing_index": "缺少分片索引。请将 model.safetensors.index.json 与权重放在同一目录。"
        case "model_download_missing_shard": "缺少权重分片，请对照索引将全部原始分片放在同一目录。"
        case "model_download_source_invalid": "权重校验失败。请检查文件格式、索引和分片完整性。"
        case "model_download_source_conflict": "这个名称或目录已关联其他模型。请核对已有模型和所选目录。"
        case "model_download_request_conflict": "请求编号已被其他任务使用。请刷新任务状态后重新提交。"
        case "model_download_model_busy", "model_download_busy": "已有模型准备任务正在进行，请等待任务完成。"
        case "model_download_conflict": "请求与已有模型或任务冲突。请刷新模型库并核对登记记录。"
        case "model_download_registry_write": "无法保存模型记录。请检查磁盘空间与登记目录写入权限。"
        case "model_download_memory_limit": "当前内存预算不足。请在已有模型中查看可分配内存。"
        case "model_download_memory_headroom": "当前可用内存不足。请关闭部分应用释放内存后重试。"
        case "model_download_runtime_not_installed": "缺少运行组件。请检查本机 LUMI 安装是否完整。"
        case "model_download_runtime_incompatible": "当前运行组件不兼容。请检查 LUMI 版本与权重格式。"
        case "model_download_rejected": "模型服务未接受请求，且未返回可识别的原因。请核对权重和服务版本。"
        case "invalid_model_download_request": "宿主未接受模型管理参数。请刷新目录并重新选择。"
        case "invalid_model_download_response": "模型服务返回的内容无法读取。请刷新模型库并检查服务版本。"
        case "host_auth_required", "model_download_requires_mac": "本机宿主未授权此次操作，请从这台 Mac 的 ESPA 打开模型管理。"
        case "release_pending": "ESPA 正在完成升级。请等安装结束后刷新模型库。"
        case "not_found": "此版本的本机宿主不支持模型管理，请更新 ESPA。"
        case "mac_host_unavailable": "无法连接 ESPA 宿主。请检查本机服务，恢复连接后再刷新模型库。"
        default: "未能确认模型管理请求。请刷新模型库，确认任务状态。"
        }
    }
    #endif

    static func prepareManagementRequest<Input: Encodable>(_ request: inout URLRequest, path: String, input: Input) throws {
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(input)
        #if os(macOS)
        // Opening the restricted page or reopening it to verify the account can exceed the local API timeout.
        if path == "chat-mail-accounts", let mail = input as? MailAccountRequest,
           mail.action == "login" || mail.action == "verify" {
            request.timeoutInterval = 60
        }
        #endif
    }

    private func sendManagementRequest<Input: Encodable, Output: Decodable>(
        _ path: String, input: Input, endpoint: ServerEndpoint, paired: String, generation: Int, workspaceID: String,
        requireReceipt: Bool = false, isCurrent: @MainActor () -> Bool = { true }
    ) async throws -> Output {
        var request = try await authorizedRequest(path, endpoint: endpoint, paired: paired)
        try Task.checkCancellation()
        guard epoch == generation, scope == endpoint.displayName, self.workspaceID == workspaceID,
              isCurrent() else { throw Failure.changed }
        try Self.prepareManagementRequest(&request, path: path, input: input)
        #if os(macOS)
        let operation: (name: String, botID: String?)?
        if path == "bot-profile", let profile = input as? NativeBotProfileRequest {
            operation = ("bot." + profile.action.rawValue, profile.botId)
        } else if path == "bot-sections", let section = input as? NativeBotSectionRequest {
            operation = ("section." + section.action.rawValue, section.botId)
        } else {
            operation = nil
        }
        let runID = UUID(), callID = UUID()
        if operation != nil {
            request.setValue(runID.uuidString.lowercased(), forHTTPHeaderField: "X-ESPA-Run-ID")
            request.setValue(callID.uuidString.lowercased(), forHTTPHeaderField: "X-ESPA-Call-ID")
        }
        #endif
        let session = Self.session(endpoint: endpoint)
        defer { session.finishTasksAndInvalidate() }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await NativeWorkbenchClient.send(request, using: session)
        } catch {
            #if os(macOS)
            if path == "model-downloads", let failure = error as? URLError, failure.code != .cancelled, !Task.isCancelled {
                throw Failure.host(Self.modelManagementError(failure.code == .timedOut ? "model_download_timeout" : "mac_host_unavailable"))
            }
            if operation != nil, !Task.isCancelled, (error as? URLError)?.code != .cancelled {
                throw Failure.host("未收到 Bot 操作回执，请刷新后核对当前状态。")
            }
            #endif
            throw error
        }
        guard let reply = response as? HTTPURLResponse, reply.mimeType == "application/json" else {
            #if os(macOS)
            if path == "model-downloads" { throw Failure.host(Self.modelManagementError("invalid_model_download_response")) }
            #endif
            throw Failure.invalid
        }
        #if os(macOS)
        if path == "model-downloads" {
            guard reply.statusCode == 200 else {
                let reason = (try? decoder.decode(ManagementRejection.self, from: data))?.error
                throw Failure.host(Self.modelManagementError(reason))
            }
            do { return try decoder.decode(Output.self, from: data) }
            catch { throw Failure.host(Self.modelManagementError("invalid_model_download_response")) }
        }
        if path == "agent-control" {
            guard reply.statusCode == 200 else {
                switch (try? decoder.decode(ManagementRejection.self, from: data))?.error {
                case "task_not_active": throw Failure.host(interfaceText("任务已结束，请刷新列表。"))
                case "agent_revision_stale": throw Failure.host("配置已变化，已重新读取。请核对后再操作。")
                case "agent_approval_expired": throw Failure.host("审批已失效，请检查本轮最新状态。")
                case "mcp_not_ready": throw Failure.host("本机 MCP 握手失败，请重新连接。")
                case "invalid_skill": throw Failure.host("技能名或指令无效，最多可保存 32 个技能。")
                default: throw Failure.host("Agent 操作未确认，请刷新核对。")
                }
            }
            return try decoder.decode(Output.self, from: data)
        }
        let toolReceipt = operation == nil ? nil : try decoder.decode(ManagementReceiptEnvelope.self, from: data).receipt
        if requireReceipt && reply.statusCode == 200 && toolReceipt == nil { throw Failure.invalid }
        if let operation, let receipt = toolReceipt {
            guard receipt.matches(workspaceID: workspaceID, botID: operation.botID, conversationID: nil, runID: runID.uuidString),
                  UUID(uuidString: receipt.callId) == callID, receipt.deviceId == "local-mac",
                  receipt.operation == operation.name else { throw Failure.invalid }
            if receipt.status == .uncertain { throw Failure.host(receipt.message) }
        }
        #endif
        return try decodeManagementReply(data, path: path, status: reply.statusCode)
    }

    func decodeManagementReply<Output: Decodable>(_ data: Data, path: String, status: Int) throws -> Output {
        #if os(macOS)
        if path == "service-accounts" {
            guard status == 200 else {
                switch (status, (try? decoder.decode(ManagementRejection.self, from: data))?.error) {
                case (409, "service_account_changed"): throw ServiceAccountError.changed
                case (409, "service_account_exists"): throw ServiceAccountError.exists
                case (409, "service_account_limit"): throw ServiceAccountError.limit
                default: throw ServiceAccountError.unconfirmed
                }
            }
            guard let snapshot = try? decoder.decode(Output.self, from: data) else { throw ServiceAccountError.unconfirmed }
            return snapshot
        }
        #endif
        guard status == 200 else {
            let accountConflict = path == "chat-mail-accounts" && status == 409
            switch (try? decoder.decode(ManagementRejection.self, from: data))?.error {
            case "invalid_mail_account_request": throw Failure.host(interfaceText("请核对发件邮箱和所选操作。"))
            case "mail_account_changed": throw Failure.host(interfaceText("邮箱状态已变更，请核对后重试。"))
            case "mail_account_unavailable": throw Failure.host(interfaceText("此邮箱已失效，请本人重新登录。"))
            case "mail_login_unavailable": throw Failure.host(interfaceText("无法打开受限邮箱窗口，请检查 Mac 网络或自行登录处理。"))
            case "mail_login_not_inbox" where accountConflict:
                throw Failure.host(interfaceText("尚未进入支持的收件箱。请重新登录，看到收件箱后再核验。"))
            case "mail_login_identity" where accountConflict:
                throw Failure.host(interfaceText("无法确认当前登录的是你指定的邮箱，已停止绑定。"))
            case "mail_login_not_retained" where accountConflict:
                throw Failure.host(interfaceText("登录窗口中的账号已核对，但独立重开后未能核验。请自行处理，勿在聊天中输入密码。"))
            case "mail_login_failed": throw Failure.host(interfaceText("未核实指定的邮箱，请本人重新登录并核对账号。"))
            case "mail_login_busy": throw Failure.host(interfaceText("已有邮箱正在登录，请先完成或取消。"))
            case "mail_accounts_unavailable": throw Failure.host(interfaceText("本机发件账号暂不可用，请检查 Mac 服务。"))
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
            case "model_download_version": throw Failure.host("请更新 Mac 模型管理器，以原格式登记权重。")
            case "model_download_expired": throw Failure.host("模型任务记录已过期，请刷新模型库。")
            case "model_download_timeout": throw Failure.host("模型服务响应超时。请刷新检查任务状态。")
            case "model_download_unauthorized": throw Failure.host("模型管理服务授权失败，请检查宿主和管理器版本。")
            case "model_download_busy": throw Failure.host("已有同名模型或其他准备任务，请刷新确认。")
            case "model_trial_unauthorized", "model_trial_timeout": throw Failure.host("试跑服务授权失败或响应超时。")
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

    nonisolated static func encodeChatBody(_ turn: NativeChatRequest, localActions: [String],
                                           publicWebSearchEnabled: Bool?, approvalVersion: Int?) throws -> (Data, PrivacySummary) {
        guard turn.mail?.binding?.smtpVerificationID == nil else { throw Failure.invalid }
        if turn.coding != nil {
            guard turn.projectApprovalVersion == 1, ["ask", "auto"].contains(turn.approvalMode ?? ""),
                  !turn.restoresMacChatRun, !turn.usesMacChatRun, turn.webParallelSearch == nil,
                  turn.webNetworkMode == nil, publicWebSearchEnabled == turn.publicWebSearchEnabled else {
                throw Failure.invalid
            }
        } else if turn.projectApprovalVersion != nil { throw Failure.invalid }
        if turn.coding == nil, !turn.restoresMacChatRun, turn.approvalMode == "ask", approvalVersion != 1 {
            throw Failure.host("当前 Mac 服务不支持每步确认，请更新服务或重新选择执行方式。")
        }
        if turn.mail != nil || turn.task != nil, !turn.restoresMacChatRun {
            guard turn.usesMacChatRun, turn.botID == nil, turn.coding == nil, turn.allowsLocalActions,
                  turn.task == nil ? turn.matchesMailInput : turn.matchesTaskInput,
                  turn.webNetworkMode == "follow", publicWebSearchEnabled == true, approvalVersion == 1,
                  ["ask", "auto"].contains(turn.approvalMode ?? ""),
                  localActions.contains("chat-app"), Set(localActions).count == localActions.count,
                  localActions.allSatisfy({ ["chat-app", "text-tools"].contains($0) ||
                      ($0 == "robot" && turn.task != nil && turn.mail == nil) }) else { throw Failure.invalid }
        }
        let opts = turn.options
        let account = turn.restoresMacChatRun ? nil : turn.mail?.binding
        let task = turn.restoresMacChatRun ? nil : turn.task?.scope
        let payload = ChatBody(workspaceMode: turn.workspaceMode, requestId: turn.id.uuidString, workspaceId: turn.workspaceID,
            conversationId: turn.conversationID.uuidString, modelId: turn.modelID,
            botId: turn.botID, messages: turn.messages,
            localActions: localActions.isEmpty ? nil : localActions,
            publicWebSearchEnabled: publicWebSearchEnabled,
            webNetworkMode: turn.webNetworkMode,
            webParallelSearch: turn.webParallelSearch, webMultiSourceSearch: turn.webMultiSourceSearch,
            webCitationVersion: turn.workspaceMode == .chat && turn.usesMacChatRun &&
                publicWebSearchEnabled == true && !turn.restoresMacChatRun ? 1 : nil,
            webPageIcons: turn.workspaceMode == .chat && turn.usesMacChatRun && turn.webNetworkMode == "follow" &&
                turn.approvalMode == "auto" && publicWebSearchEnabled == true && !turn.restoresMacChatRun ? true : nil,
            chatOperations: turn.restoresMacChatRun ? nil : turn.chatOperations,
            chatTaskVersion: task?.version, chatTaskSourcesVersion: task?.sourcesVersion, chatTaskOperations: task?.operations,
            chatMailAccountVersion: account == nil && task == nil ? nil : 1,
            chatMailRevision: task?.revision ?? account?.revision,
            chatMailAccountId: task?.selectedID ?? account?.selectedID,
            chatMailChannelVersion: task?.smtpVerificationID == nil ? nil : 1,
            chatMailChannel: task?.smtpVerificationID == nil ? nil : "smtp",
            chatMailVerificationId: task?.smtpVerificationID,
            temperature: opts?.temperature, topP: opts?.topP, topK: opts?.topK,
            repetitionPenalty: opts?.repetitionPenalty, maxTokens: opts?.maxTokens,
            contextLength: opts?.contextLength, thinkingEnabled: opts?.thinkingEnabled,
            systemPrompt: opts?.systemPrompt,
            coding: turn.coding.map { CodingBody(directory: $0.directory, mode: $0.mode.rawValue) },
            approvalMode: turn.approvalMode, chatApprovalVersion: turn.coding == nil ? approvalVersion : nil,
            projectApprovalVersion: turn.projectApprovalVersion)
        var parts = [turn.privacy].compactMap { $0 }
        if let prompt = payload.systemPrompt, !prompt.isEmpty {
            parts.append(PrivacyDetector.scan(prompt, source: .system).summary)
        }
        if let directory = payload.coding?.directory {
            parts.append(PrivacyDetector.scan(directory, source: .workspace).summary)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try encoder.encode(payload), PrivacySummary.combine(parts))
    }

    #if os(macOS)
    private func respond(_ action: ChatApprovalEvent, owner: ChatApprovalOwner, proposal: MacNativeToolState.Proposal,
                         turn: NativeChatRequest, run: MacChatRun?, localActions: [String], workspace: NativeChatWorkspace,
                         endpoint: ServerEndpoint, paired: String, session: URLSession, stream: URLSessionTask,
                         progress: (String) throws -> Void) async throws {
        var proposal = proposal
        proposal.handoffConversation = turn.conversationID
        let generation = approvalEpoch
        let mail = action.operation == "mail_send" ? run?.mail ?? turn.mail : nil
        func current() -> Bool {
            generation == approvalEpoch && (run != nil || stream.state == .running) &&
            scope == endpoint.displayName && workspaceID == turn.workspaceID &&
            agentCardsAvailable && workspace.online && workspace.supportsApprovalModes &&
            (mail.map { workspace.supportsMail($0) } ?? true) &&
            (turn.task.map { workspace.supportsTaskPlanning &&
                (!["mail_send", "understand"].contains(action.operation) || workspace.supportsTask($0.scope)) } ?? true) &&
            (turn.coding == nil ? workspace.chatApprovalVersion == 1 : workspace.projectApprovalVersion == 1 && workspace.supportsCoding) &&
            workspace.privacyMaskingVersion == 1 && turn.macRunWebAccess?.revoked != true &&
            turn.macRunStop?.requested != true && action.unexpired && !Task.isCancelled
        }
        func allows() -> Bool {
            guard current(), localActions.contains(proposal.capability) else { return false }
            if turn.workspaceMode == .work, !action.operation.hasPrefix("coding.") { return false }
            if turn.workspaceMode == .chat, !["web_search", "web_fetch", "find_in_page"].contains(action.operation) { return false }
            if turn.task != nil, ["understand", "mail_send"].contains(action.operation),
               turn.macRunWebAccess?.changedMailChoice == true { return false }
            if turn.coding != nil, action.operation.hasPrefix("coding.") {
                return run == nil && proposal.matchesProject(action.operation, owner: owner)
            }
            let web = turn.publicWebSearchEnabled && (turn.workspaceMode == .chat || localTools.allowBotBrowser)
            if ChatApprovalEvent.robotOperations.contains(action.operation),
               !localActions.contains("robot") || !web || turn.coding != nil || turn.mail != nil { return false }
            if action.operation.hasPrefix("browser_") || proposal.kind == "chat-handoff" ||
                (run?.followsMacNetwork == true && ["wechat_send", "meeting_schedule"].contains(action.operation)) {
                guard browserCardsAvailable, localActions.contains("chat-browser") else { return false }
            }
            if let run {
                let consent = turn.restoresMacChatRun ? turn.restoredParallelSearch : turn.webParallelSearch
                let multiConsent = turn.restoresMacChatRun ? turn.restoredMultiSourceSearch : turn.webMultiSourceSearch == true
                return workspace.supportsMacChatRuns && (!run.followsMacNetwork || workspace.supportsMacChatWebPolicy) &&
                    (!run.multiSourceSearch || (multiConsent && workspace.supportsMacMultiSourceSearch)) &&
                    run.allowsRestoredAction(proposal, event: action, owner: owner, webEnabled: web,
                                             parallelConsent: consent == true && workspace.supportsMacParallelSearch)
            }
            return web && action.operation != "mac_reminder_create" &&
                (turn.isBotChat || action.operation != "find_in_page") &&
                proposal.matches(action.operation, approvalMode: owner.approvalMode, parallelSearch: false)
        }
        guard owner.deviceId == "local-mac", endpoint.isLoopback else { throw Failure.invalid }
        guard current() else { try progress(action.unexpired ? "blocked" : "expired"); return }
        run?.pendingProposalID = proposal.id
        defer { run?.pendingProposalID = nil }
        var output = "declined"
        if allows() {
            activeApprovals.insert(proposal.id)
            let expiry = min(action.expiresAt ?? 0, mail?.binding?.expiresAt ?? Int64.max)
            turn.macRunWebAccess?.reviewingMail = mail?.binding != nil || action.operation == "understand"
            let suggestion = run != nil && action.operation == "understand" && proposal.matchesClarification()
                ? recentRecipient?.suggestion(for: turn, accounts: workspace.activeMailAccounts) : nil
            let result = await localTools.resolveChatApproval(proposal, expiresAt: expiry,
                                                              checkEvery: run == nil ? .milliseconds(300) : .seconds(5),
                                                              suggestedRecipient: suggestion) {
                guard let run else { return stream.state == .running }
                // A transient lookup failure does not prove this durable card was answered.
                return (try? await run.isPending(proposal.id)) ?? true
            }
            turn.macRunWebAccess?.reviewingMail = false
            activeApprovals.remove(proposal.id)
            try Task.checkCancellation()
            guard let result, current() else { try progress(action.unexpired ? "stopped" : "expired"); return }
            if allows() {
                if action.operation == "understand" {
                    if run?.clarifiedMail(result.output, accounts: workspace.activeMailAccounts) != nil { output = result.output }
                } else if ChatApprovalEvent.robotOperations.contains(action.operation) {
                    output = result.output == "allow-app-action" ? result.output : "declined"
                } else if mail == nil || result.output.hasPrefix("allow-app-action-edited\n") {
                    output = result.output
                }
            }
            try progress(output.hasPrefix("allow-app-action") || output == "resume-browser" ? "allow_selected" : "deny_selected")
        } else {
            try progress("blocked")
        }
        guard current() else { try progress(action.unexpired ? "stopped" : "expired"); return }
        let result = LocalActionResult(id: proposal.id, requestId: turn.id, output: output,
                                       chatApprovalVersion: owner.chatApprovalVersion, projectApprovalVersion: owner.projectApprovalVersion,
                                       runId: run == nil ? turn.id.uuidString : owner.runId.uuidString.lowercased(),
                                       callId: action.callId,
                                       operation: ChatApprovalEvent.robotOperations.contains(action.operation) ||
                                           (turn.chatOperations ?? turn.chatTaskOperations)?.contains(action.operation) == true ? action.operation : nil)
        let body = try JSONEncoder().encode(result)
        try progress("submitting")
        let delivered: MacChatRun.Delivery
        func canSend() -> Bool { current() && (output == "declined" || allows()) }
        if let run {
            delivered = try await run.answerProposal(body, isCurrent: canSend)
        } else {
            let request = try await authorizedRequest("local-action-result", endpoint: endpoint, paired: paired)
            delivered = try await MacChatRun.sendAnswer(body, to: request, session: session, isCurrent: canSend)
        }
        switch delivered {
        case .acknowledged:
            if action.operation == "understand" {
                run?.rememberClarification(output, accounts: workspace.activeMailAccounts)
                turn.macRunWebAccess?.clarifiedMail = run?.mail
            } else if action.operation == "mail_send" {
                run?.rememberApprovedRecipient(output, event: action)
            }
            try progress("acknowledged")
            if run != nil, let mail, let binding = mail.binding, let verification = binding.smtpVerificationID,
               turn.task?.scope.smtpVerificationID == verification,
               let delivery = MacSMTPSubmission(owner: owner, event: action, mail: mail, proposal: proposal, output: output) {
                let hostEpoch = epoch
                await delivery.execute(current: { allows() }, post: { request in
                    let reply: [String: Bool] = try await self.sendManagementRequest("mail-submission", input: request,
                        endpoint: endpoint, paired: paired, generation: hostEpoch, workspaceID: turn.workspaceID,
                        isCurrent: { request.action == "complete" || allows() })
                    return reply == ["ok": true]
                }, submit: { final, check in
                    await NativeSMTPTool.shared.send(workspaceID: binding.workspaceId, accountID: binding.id,
                        sender: final.from, verificationID: verification, callID: action.callId,
                        to: final.to, subject: final.subject, body: final.body, current: check)
                })
            }
        case .unconfirmed: try progress("unconfirmed")
        case .notSent: try progress("not_sent")
        case .stopped: try progress("stopped")
        }
    }
    #endif

    private func stream(_ turn: NativeChatRequest, endpoint: ServerEndpoint, paired: String,
                        models: [Catalog.Model], workspace: NativeChatWorkspace, approvalVersion: Int?, supportsLocalActions: Bool,
                        supportsBrowserOpening: Bool, supportsChatBrowser: Bool, supportsChatBrowserPreview: Bool, supportsChatAgent: Bool,
                        supportsRobots: Bool, exactLookup: Bool) -> AsyncThrowingStream<NativeChatEvent, Error> {
        AsyncThrowingStream { continuation in
            let session = Self.session(endpoint: endpoint)
            let task = Task { @MainActor [self] in
                activeStreams[turn.id] = session
                defer {
                    activeStreams.removeValue(forKey: turn.id)
                    #if os(macOS)
                    chatRuns.removeValue(forKey: turn.id)
                    if turn.usesMacChatRun { turn.macRunWebAccess?.onRevoke = nil }
                    #endif
                    session.invalidateAndCancel()
                }
                var record = ChatTransferRecord(id: turn.id, model: models.first(where: { $0.id == turn.modelID })?.name ?? turn.modelID)
                record.modelID = turn.modelID
                record.privacyPreview = turn.privacy
                continuation.yield(.progress(record))
                #if os(iOS)
                var nearbyRouteID: UUID?
                #endif
                do {
                    let model = models.first(where: { $0.id == turn.modelID })
                    #if os(macOS)
                    let replay = turn.restoresMacChatRun && turn.usesMacChatRun && endpoint.isLoopback &&
                        turn.botID == nil && turn.coding == nil
                    #else
                    let replay = false
                    #endif
                    guard replay || model?.nativeModel.supportsConversation(isBot: turn.botID != nil) == true else {
                        throw NativeHostHTTPFailure.modelUnavailable
                    }
                    let lumi = replay || model?.engine == "LUMI"
                    var localActions: [String] = turn.allowsLocalActions ? [] : ["source-answer"]
                    #if os(macOS)
                    if turn.coding == nil, turn.allowsLocalActions, supportsLocalActions, turn.botID != nil, lumi,
                       !turn.isBotChat || !supportsChatAgent {
                        localActions = localTools.enabledActions(supportsBrowserOpening: supportsBrowserOpening,
                                                                allowsBrowser: turn.publicWebSearchEnabled)
                    }
                    if turn.allowsLocalActions, model?.textToolCalls == true { localActions.append("text-tools") }
                    let browserRequest = turn.usesMacChatRun && !turn.restoresMacChatRun && turn.botID == nil &&
                        turn.coding == nil && approvalVersion == 1 && turn.messages.last?.role == "user" &&
                        turn.messages.last?.content.range(of: #"^\s*(?:浏览器操作|微信发送|腾讯会议|预约会议并转微信)[：:]\s*\S"#, options: .regularExpression) != nil
                    if turn.allowsLocalActions, turn.publicWebSearchEnabled, (turn.webNetworkMode == nil || browserRequest), turn.mail == nil, turn.task == nil,
                       supportsChatBrowser, localTools.allowBotBrowser, lumi {
                        localActions.append("chat-browser")
                        if supportsChatBrowserPreview { localActions.append("chat-preview") }
                    }
                    if turn.allowsLocalActions, supportsChatAgent, lumi {
                        localActions.append("chat-app")
                        if supportsRobots, endpoint.isLoopback, approvalVersion == 1, turn.publicWebSearchEnabled,
                           localTools.allowBotBrowser, turn.coding == nil, turn.mail == nil {
                            localActions.append("robot")
                        }
                        if localActions.contains("chat-browser") { localActions.append("chat-handoff") }
                        if turn.coding == nil, turn.webNetworkMode == nil, turn.botID == nil, turn.mail == nil, turn.task == nil, localTools.directory != nil { localActions.append("command") }
                    }
                    if turn.workspaceMode == .chat || turn.workspaceMode == .work {
                        localActions = localActions.filter { ["text-tools", "chat-app", "source-answer"].contains($0) }
                    }
                    let publicWebSearchEnabled: Bool? = turn.publicWebSearchEnabled
                    let resource = turn.coding != nil || turn.isBotChat || model?.ordinaryMacChatOnly == true || !turn.allowsLocalActions || !localActions.isEmpty ? "local-chat" : "chat"
                    #else
                    let canBrowse = turn.publicWebSearchEnabled && supportsChatBrowser && lumi
                    if canBrowse {
                        localActions.append("chat-browser")
                        if supportsChatBrowserPreview { localActions.append("chat-preview") }
                    }
                    // Mobile gateway exposes only `/chat`; Mac-local approval routes (`local-chat`) stay loopback-only.
                    let publicWebSearchEnabled: Bool? = canBrowse
                    let resource = "chat"
                    #endif
                    @MainActor func sameWorkspace() -> Bool {
                        scope == endpoint.displayName && (workspaceID == turn.workspaceID || (turn.usesMacChatRun && workspaceID == nil))
                    }
                    var request: URLRequest
                    do { request = try await authorizedRequest(resource, endpoint: endpoint, paired: paired) }
                    catch NativeWorkbenchClient.Failure.offline where turn.usesMacChatRun { throw URLError(.cannotConnectToHost) }
                    guard sameWorkspace() else { throw Failure.changed }
                    request.httpMethod = "POST"
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue("application/x-ndjson", forHTTPHeaderField: "Accept")
                    let (body, preview) = try await Task.detached { [localActions] in
                        try Self.encodeChatBody(turn, localActions: localActions, publicWebSearchEnabled: publicWebSearchEnabled,
                                                approvalVersion: approvalVersion)
                    }.value
                    if !replay { record.privacyPreview = preview }
                    try Task.checkCancellation()
                    guard sameWorkspace() else { throw Failure.changed }
                    if !replay, turn.macRunWebAccess?.revoked == true { throw CancellationError() }
                    #if os(macOS)
                    if !replay {
                        guard workspace.online, workspaceID == turn.workspaceID,
                              turn.coding == nil ? workspace.chatApprovalVersion == approvalVersion :
                                workspace.supportsCoding && workspace.projectApprovalVersion == 1,
                              workspace.privacyMaskingVersion == 1,
                              !turn.usesMacChatRun || workspace.supportsMacChatRuns,
                              turn.task.map({ endpoint.isLoopback && workspace.supportsTask($0.scope) &&
                                  lumi && model?.nativeModel.hasVerifiedLocalWeights == true }) ?? true,
                              turn.mail.map({ endpoint.isLoopback && workspace.supportsMacChatWebPolicy &&
                                  workspace.supportsMail($0) && lumi && model?.nativeModel.hasVerifiedLocalWeights == true }) ?? true,
                              turn.webMultiSourceSearch == nil || workspace.supportsMacMultiSourceSearch,
                              turn.webParallelSearch == nil || workspace.supportsMacParallelSearch else { throw Failure.changed }
                    }
                    #endif
                    request.httpBody = body
                    #if os(iOS)
                    nearbyRouteID = NearbyTransport.shared.routeID(for: request)
                    #endif
                    #if os(macOS)
                    var run: MacChatRun?
                    if turn.usesMacChatRun {
                        guard endpoint.isLoopback, turn.botID == nil, turn.coding == nil else { throw Failure.invalid }
                        if !turn.restoresMacChatRun,
                           turn.macRunWebAccess?.revoked == true || turn.macRunStop?.requested == true {
                            throw CancellationError()
                        }
                        let service = MacChatRun(requestID: turn.id, conversationID: turn.conversationID, workspaceID: turn.workspaceID,
                                                 session: session, exactLookup: exactLookup) { resource in
                            guard sameWorkspace() else { throw Failure.changed }
                            do { return try await self.authorizedRequest(resource, endpoint: endpoint, paired: paired) }
                            catch NativeWorkbenchClient.Failure.offline { throw URLError(.cannotConnectToHost) }
                        }
                        chatRuns[turn.id] = service
                        run = service
                        turn.macRunWebAccess?.onRevoke = { [weak service, weak self] in
                            guard let self, let service else { return }
                            self.stopAnswering(service)
                            Task {
                                do { try await service.revokeWeb() }
                                catch {
                                    continuation.finish(throwing: service.pendingWebRevocation
                                        ? MacRunWebAccess.UnconfirmedRevocation() : error)
                                }
                            }
                        }
                        try await service.prepare(body: body, restoring: turn.restoresMacChatRun,
                                                  webEnabled: turn.publicWebSearchEnabled && turn.macRunWebAccess?.revoked != true,
                                                  followMacNetwork: turn.webNetworkMode == "follow",
                                                  parallelSearch: turn.webParallelSearch == true,
                                                  multiSourceSearch: turn.webMultiSourceSearch == true || turn.restoredMultiSourceSearch,
                                                  mail: turn.mail, task: turn.task)
                        if service.hostQueued, let stage = ModelRuntimeProgress(api: 1, phase: "hostQueued", position: service.queuePosition) {
                            continuation.yield(.modelProgress(stage))
                        }
                    }
                    #endif
                    record.sentBytes = body.count
                    var expectedRunID = turn.id.uuidString
                    #if os(macOS)
                    if let run {
                        guard let runID = run.runID else { throw Failure.invalid }
                        expectedRunID = runID.uuidString
                    }
                    #endif
                    var receiptCallIDs = Set<String>()
                    var approvals: ChatApprovals?
                    var webLedger = NativeWebLedger()
                    var received = 0
                    var started = false
                    var lastOutputReport = ContinuousClock.now
                    #if os(macOS)
                    var seenLocalProposals: Set<UUID> = []
                    #endif
                    @MainActor func readStream(_ request: URLRequest) async throws {
                        // AsyncBytes needs the session's authentication and redirect delegate at task scope.
                        let (bytes, response) = try await session.bytes(for: request,
                            delegate: session.delegate as? any URLSessionTaskDelegate)
                        #if os(macOS)
                        if let http = response as? HTTPURLResponse, run != nil {
                            if [502, 503, 504].contains(http.statusCode) { throw URLError(.cannotConnectToHost) }
                            if http.statusCode == 410 { throw Failure.host("此运行的事件已清理。") }
                        }
                        #endif
                        var errorBody = Data()
                        if let http = response as? HTTPURLResponse, http.statusCode != 200,
                           http.mimeType == "application/json" {
                            for try await byte in bytes {
                                errorBody.append(byte)
                                if errorBody.count > 4096 { break }
                            }
                        }
                        try Self.validate(response, type: "application/x-ndjson", errorBody: errorBody)
                        var line = Data()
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
                            #if os(macOS)
                            if let run, try !run.shouldConsume(frame.sequence) {
                                line.removeAll(keepingCapacity: true)
                                continue
                            }
                            #endif
                            #if os(macOS)
                            let agentStep = frame.type == "agentStep" ? try decoder.decode(AgentStep.self, from: line) : nil
                            #endif
                            let projectAttempt = turn.coding != nil && frame.type == "toolAttempt"
                            let owner = (frame.chatApprovalVersion != nil || frame.projectApprovalVersion != nil) &&
                                (projectAttempt || ["start", "localAction", "approval", "taskStep"].contains(frame.type))
                                ? try decoder.decode(ChatApprovalOwner.self, from: line) : nil
                            let approval = owner != nil && frame.type != "start" && frame.type != "taskStep"
                                ? try decoder.decode(ChatApprovalEvent.self, from: line) : nil
                            #if os(macOS)
                            // Keep the cursor before the card if checking a buffered proposal loses the connection.
                            var stillPending = frame.actionPending
                            if let run, frame.type == "localAction", stillPending == true,
                               let id = frame.proposal?.id, approval != nil {
                                if turn.mail != nil || turn.task != nil,
                                   approval?.operation == "mail_send" || approval?.operation == "understand",
                                   !MacNativeToolState.Proposal.hasOnlyMailFields(in: line) { throw Failure.invalid }
                                stillPending = try await run.isPending(id)
                            }
                            try run?.consume(line)
                            let inspection = run == nil ? frame.privacy?.summary : run?.inspection
                            let masking = run == nil ? frame.masking?.summary : run?.masking
                            let suppressWeb = turn.usesMacChatRun && (turn.macRunWebAccess?.revoked == true || run?.webRevoked == true)
                            #else
                            let inspection = frame.privacy?.summary
                            let masking = frame.masking?.summary
                            let suppressWeb = false
                            #endif
                            let taskStep = frame.type == "taskStep" ? try decoder.decode(ChatTaskStep.self, from: line) : nil
                            let receiptFrame = frame.type == "toolReceipt" ? try decoder.decode(ToolReceiptFrame.self, from: line).receipt : nil
                            let webEvent = frame.webVersion != nil && ["webTraffic", "webInterrupted", "webSources"].contains(frame.type)
                                ? try decoder.decode(NativeWebEvent.self, from: line) : nil
                            let receipt = receiptFrame?.receipt
                            line.removeAll(keepingCapacity: true)
                            record.receivedBytes = received
                            record.updatedAt = Date()
                            if started && turn.coding != nil && approvals == nil && !["error", "failed"].contains(frame.type) {
                                throw Failure.invalid
                            }
                            switch frame.type {
                            #if os(macOS)
                            case "agentStep":
                                guard started, sameWorkspace(), let run, let step = agentStep,
                                      step.matches(workspace: turn.workspaceID, run: run.runID, request: turn.id,
                                                   conversation: turn.conversationID) else { throw Failure.invalid }
                                record.steps.append(.init(name: step.name, status: step.status))
                                if step.status == "awaiting_approval" && !replay {
                                    workspace.agentReviewRunID = step.runId
                                } else if workspace.agentReviewRunID == step.runId {
                                    workspace.agentReviewRunID = nil
                                }
                                continuation.yield(.progress(record))
                            #endif
                            case "modelProgress":
                                guard started, frame.requestId == turn.id.uuidString, frame.modelId == turn.modelID,
                                      frame.conversationId == turn.conversationID.uuidString,
                                      let stage = ModelRuntimeProgress(api: frame.runtimeAPI, phase: frame.phase,
                                          position: frame.position, completed: frame.completedBytes, total: frame.totalBytes)
                                else { continue }
                                continuation.yield(.modelProgress(stage))
                            case "start", "done":
                                guard frame.requestId == turn.id.uuidString, frame.modelId == turn.modelID,
                                      frame.device == "mac", let engine = frame.engine, !engine.isEmpty,
                                      (!replay && model?.ordinaryMacChatOnly != true && turn.task == nil) || engine == "LUMI",
                                      frame.conversationId == nil || frame.conversationId == turn.conversationID.uuidString,
                                      started == (frame.type == "done") else { throw Failure.invalid }
                                if !started {
                                    #if os(macOS)
                                    let deviceID = run != nil || resource == "local-chat" ? "local-mac" : "service"
                                    #else
                                    let deviceID: String? = nil
                                    #endif
                                    if turn.coding != nil, owner?.engineSessionId == nil {
                                        // Folder errors can precede session creation. Only an error may follow.
                                        guard owner?.projectApprovalVersion == 1, owner?.chatApprovalVersion == nil else { throw Failure.invalid }
                                    } else if let owner {
                                        guard owner.matches(turn, runID: expectedRunID, deviceID: deviceID) else { throw Failure.invalid }
                                        approvals = ChatApprovals(owner)
                                    } else if turn.mail != nil || turn.task != nil || turn.coding != nil || approvalVersion == 1 && (!replay || turn.approvalMode == "ask") {
                                        throw Failure.invalid
                                    }
                                }
                                #if os(macOS)
                                if !started, run?.hostQueued == true, let stage = ModelRuntimeProgress(api: 1, phase: "checking") {
                                    continuation.yield(.modelProgress(stage))
                                }
                                #endif
                                started = true
                                record.executedOn = .mac
                                record.engine = engine
                                if frame.type == "done", frame.conversationId == turn.conversationID.uuidString {
                                    record.privacyInspection = inspection
                                    record.masking = masking
                                }
                                if frame.type == "done" && turn.usesMacChatRun {
                                    record.finishMacRun(reason: frame.finishReason)
                                } else {
                                    record.state = frame.type == "done" ? .completed : .generating
                                }
                                if let metrics = frame.metrics, metrics.source == "mac-inference-process" {
                                    record.processCPUPercent = metrics.cpuPercent
                                    record.residentMemoryBytes = metrics.residentMemoryBytes
                                }
                                continuation.yield(.progress(record))
                                if frame.type == "done" {
                                    if frame.taskDraftRetained == true, turn.task != nil,
                                       frame.conversationId == turn.conversationID.uuidString,
                                       !suppressWeb || turn.macRunWebAccess?.mailAccountChanged == true {
                                        continuation.yield(.taskDraftRetained)
                                    }
                                    if frame.mailDraftRetained == true, turn.mail != nil || turn.task != nil,
                                       frame.conversationId == turn.conversationID.uuidString,
                                       !suppressWeb || turn.macRunWebAccess?.mailAccountChanged == true {
                                        continuation.yield(.mailDraftRetained)
                                    }
                                    if let answer = frame.answer {
                                        #if os(macOS)
                                        let visible = run?.replayAnswer(saved: turn.savedMacRunAnswer, terminal: answer) ?? answer
                                        #else
                                        let visible = answer
                                        #endif
                                        continuation.yield(.replaceAnswer(visible))
                                    }
                                    let generation = frame.generation.flatMap {
                                        NativeGenerationMeasurement(outputTokens: $0.outputTokens,
                                                                    decodeTokensPerSecond: $0.decodeTokensPerSecond)
                                    }
                                    let citations = !suppressWeb && turn.workspaceMode == .chat && turn.usesMacChatRun &&
                                        turn.publicWebSearchEnabled && frame.conversationId == turn.conversationID.uuidString &&
                                        frame.finishReason == "stop" && frame.answer?.isEmpty == false
                                        ? NativeWebCitation.attaching(frame.webReferenceDetails, to: frame.webCitations) : nil
                                    continuation.yield(.finished(modelID: turn.modelID, modelName: record.model ?? turn.modelID,
                                                                 engine: engine, reachedOutputLimit: frame.finishReason == "length",
                                                                 generation: generation, webCitations: citations))
                                    continuation.finish()
                                    return
                                }
                            case "delta", "reasoning":
                                #if os(macOS)
                                if replay, run?.webRevoked == true { continue }
                                #endif
                                guard started, let delta = frame.text else { throw Failure.invalid }
                                if let phase = frame.webAnswerPhase, frame.type == "delta", delta.isEmpty,
                                   turn.workspaceMode == .chat, turn.usesMacChatRun, turn.publicWebSearchEnabled,
                                   !suppressWeb, ["analyze", "compose", "verify", "revise"].contains(phase) {
                                    record.webAnswerPhase = phase
                                    continuation.yield(.progress(record))
                                    continue
                                }
                                let firstOutput = record.firstOutputAt == nil && !delta.isEmpty
                                if !delta.isEmpty { record.firstOutputAt = record.firstOutputAt ?? Date() }
                                let now = ContinuousClock.now
                                if firstOutput || lastOutputReport.duration(to: now) >= .milliseconds(500) {
                                    lastOutputReport = now
                                    continuation.yield(.progress(record))
                                }
                                if frame.type == "reasoning" {
                                    continuation.yield(.reasoning(delta))
                                } else if frame.replace == true {
                                    guard frame.requestId == nil || frame.requestId == turn.id.uuidString,
                                          frame.conversationId == nil || frame.conversationId == turn.conversationID.uuidString
                                    else { throw Failure.invalid }
                                    continuation.yield(.replaceAnswer(delta))
                                } else {
                                    continuation.yield(.answer(delta))
                                }
                            case "browserPage":
                                guard started, localActions.contains("chat-browser"), frame.requestId == turn.id.uuidString,
                                      frame.modelId == turn.modelID, frame.device == "mac",
                                      let url = frame.url.flatMap(URL.init(string:)), url.scheme == "https", url.host != nil,
                                      url.user == nil, url.password == nil else { throw Failure.invalid }
                                let image = frame.thumbnail.flatMap { $0.count < 44_000 ? Data(base64Encoded: $0) : nil }
                                continuation.yield(.browserPage(.init(url: url, title: frame.title ?? "", thumbnail: image,
                                                                      text: frame.text ?? "", toolName: frame.name ?? "")))
                            case "toolAttempt":
                                if projectAttempt {
                                    guard started, sameWorkspace(), let approval, let owner, owner == approvals?.owner else { throw Failure.invalid }
                                    try approvals?.track(approval)
                                }
                            case "taskStep":
                                guard started, sameWorkspace(), turn.task != nil, let owner, owner == approvals?.owner,
                                      frame.requestId == turn.id.uuidString, frame.conversationId == turn.conversationID.uuidString,
                                      frame.modelId == turn.modelID, frame.device == "mac", frame.engine == "LUMI"
                                else { throw Failure.invalid }
                                if suppressWeb { continue }
                                guard let taskStep else { throw Failure.invalid }
                                try taskStep.apply(to: &record)
                                continuation.yield(.progress(record))
                            case "approval":
                                guard started, sameWorkspace(), let approval, let owner, owner == approvals?.owner else { throw Failure.invalid }
                                if receiptCallIDs.contains(approval.callId) || suppressWeb { continue }
                                try approvals?.apply(approval, to: &record)
                                continuation.yield(.progress(record))
                            case "toolReceipt":
                                #if os(macOS)
                                if (resource == "local-chat" || turn.usesMacChatRun), let deviceID = receipt?.deviceId,
                                   deviceID != "local-mac" { throw Failure.invalid }
                                #endif
                                guard started, sameWorkspace(), let receipt,
                                      approvals?.matches(callID: receipt.callId, operation: receipt.operation, deviceID: receipt.deviceId) != false,
                                      webLedger.applyReceipt(receipt, webProgress: suppressWeb ? nil : frame.webProgress,
                                                             to: &record, for: turn, runID: expectedRunID)
                                else { throw Failure.invalid }
                                if let index = record.steps.lastIndex(where: { $0.callID == receipt.callId }) {
                                    record.steps[index].privacyInspection = receiptFrame?.privacy
                                }
                                receiptCallIDs.insert(receipt.callId)
                                #if os(macOS)
                                if receipt.operation == "mail_send", !replay {
                                    recentRecipient = suppressWeb ? nil : run?.acceptedRecipient(for: turn)
                                }
                                #endif
                                continuation.yield(.progress(record))
                            case "tool":
                                guard started, let name = frame.name, let status = frame.status else { throw Failure.invalid }
                                // A model step describes intent. Only host approval events establish execution.
                                if approvals != nil, frame.parentCallId == nil {
                                    if turn.coding != nil, let step = frame.engineStepId, let message = frame.engineMessageId,
                                       let hostID = approvals?.projectCallID(message: message, step: step),
                                       let index = record.steps.lastIndex(where: { $0.callID == hostID }),
                                       record.steps[index].name.hasPrefix("coding.") {
                                        var monitor = PrivacyMasker(destination: .monitor)
                                        record.steps[index].kind = frame.kind.flatMap(CodingStepKind.init(rawValue:)) ?? .other
                                        if let command = frame.command { record.steps[index].command = monitor.mask(command, source: .toolArguments) }
                                        if let path = frame.path { record.steps[index].path = monitor.mask(path, source: .toolArguments) }
                                        if let output = frame.output { record.steps[index].output = monitor.mask(output, source: .toolResult) }
                                        if let exitCode = frame.exitCode { record.steps[index].exitCode = exitCode }
                                        if let files = frame.files, !files.isEmpty { record.steps[index].files = files }
                                        continuation.yield(.progress(record))
                                        continue
                                    }
                                    if let callID = frame.callId, status == "未获授权" || status == "failed" {
                                        if let stepID = frame.engineStepId, let messageID = frame.engineMessageId,
                                           record.steps.contains(where: { $0.engineStepID == stepID && $0.engineMessageID == messageID }) {
                                            continue
                                        }
                                        let key = "engine/" + callID
                                        record.steps.removeAll { $0.callID == key }
                                        var step = ChatTransferRecord.Step(name: name, status: status)
                                        step.callID = key
                                        step.engineStepID = frame.engineStepId
                                        step.engineMessageID = frame.engineMessageId
                                        record.steps.append(step)
                                        continuation.yield(.progress(record))
                                    }
                                    continue
                                }
                                if turn.usesHostWebProgress, let version = frame.webVersion {
                                    guard version == 1, sameWorkspace(), let callID = frame.callId, !callID.isEmpty,
                                          ["联网搜索", "网页读取", "页内查找"].contains(name) else { throw Failure.invalid }
                                    // Engine step IDs and MCP receipt IDs have separate namespaces.
                                    let key = "engine/" + callID
                                    record.steps.removeAll { $0.callID == key }
                                    if status == "running" || status == "未获授权" || status == "failed" {
                                        var step = ChatTransferRecord.Step(name: name, status: status)
                                        step.callID = key
                                        record.steps.append(step)
                                    }
                                    continuation.yield(.progress(record))
                                    continue
                                }
                                #if os(macOS)
                                // The native proposal and its receipt own the status for these actions.
                                if Self.localApprovalToolNames.contains(name) { continue }
                                #endif
                                var monitor = PrivacyMasker(destination: .monitor)
                                let detail = turn.coding == nil ? nil : frame.detail.map { monitor.mask($0, source: .toolArguments) }
                                if let callID = frame.callId, !callID.isEmpty {
                                    // Coding step: one card per call, updated in place as output and diffs arrive.
                                    let index: Int
                                    if let existing = record.steps.lastIndex(where: { $0.callID == callID }) {
                                        index = existing
                                        if !receiptCallIDs.contains(callID) { record.steps[index].status = status }
                                    } else {
                                        record.steps.append(.init(name: name, status: status, destination: frame.destination, detail: detail))
                                        index = record.steps.count - 1
                                        record.steps[index].callID = callID
                                    }
                                    record.steps[index].kind = frame.kind.flatMap(CodingStepKind.init(rawValue:)) ?? .other
                                    record.steps[index].parentCallID = frame.parentCallId
                                    if !receiptCallIDs.contains(callID), let detail, !detail.isEmpty { record.steps[index].detail = detail }
                                    if turn.coding != nil {
                                        if let command = frame.command { record.steps[index].command = monitor.mask(command, source: .toolArguments) }
                                        if let path = frame.path { record.steps[index].path = monitor.mask(path, source: .toolArguments) }
                                        if let output = frame.output { record.steps[index].output = monitor.mask(output, source: .toolResult) }
                                        if let exitCode = frame.exitCode { record.steps[index].exitCode = exitCode }
                                        if let files = frame.files, !files.isEmpty { record.steps[index].files = files }
                                    }
                                } else if status != "running", let index = record.steps.lastIndex(where: { $0.name == name && $0.status == "running" }) {
                                    record.steps[index].status = status
                                    if let detail, !detail.isEmpty {
                                        record.steps[index].detail = detail
                                    }
                                } else {
                                    record.steps.append(.init(name: name, status: status, destination: frame.destination, detail: detail))
                                }
                                if frame.destination == "network" { record.externalToolActivity = true }
                                if turn.usesHostWebProgress { record.redactLegacyWebDetails() }
                                continuation.yield(.progress(record))
                            #if os(macOS)
                            case "localAction":
                                guard started, sameWorkspace(), frame.requestId == turn.id.uuidString, frame.modelId == turn.modelID,
                                      (run == nil && frame.conversationId == nil) || frame.conversationId == turn.conversationID.uuidString,
                                      frame.device == "mac", let proposal = frame.proposal,
                                      seenLocalProposals.insert(proposal.id).inserted else { throw Failure.invalid }
                                if run != nil, stillPending != true { continue }
                                if turn.macRunWebAccess?.revoked == true { continue }
                                if approvals != nil || owner != nil {
                                    guard let owner, owner == approvals?.owner, let approval, stillPending == true,
                                          !receiptCallIDs.contains(approval.callId),
                                          approvals?.take(approval, id: proposal.id, handoff: proposal.kind == "chat-handoff") == true
                                    else { throw Failure.invalid }
                                    guard turn.coding == nil ? approvalVersion == 1 : turn.projectApprovalVersion == 1 else {
                                        try approval.update(&record, status: "no_channel")
                                        continuation.yield(.progress(record))
                                        throw Failure.host("当前连接不支持此确认操作。请更新 Mac 服务。")
                                    }
                                    try await respond(approval, owner: owner, proposal: proposal, turn: turn, run: run,
                                                      localActions: localActions, workspace: workspace, endpoint: endpoint,
                                                      paired: paired, session: session, stream: bytes.task) { status in
                                        try approval.update(&record, status: status)
                                        record.updatedAt = Date()
                                        continuation.yield(.progress(record))
                                    }
                                    continue
                                }
                                guard turn.coding == nil else { throw Failure.invalid }
                                let restoredRun = turn.restoresMacChatRun || run?.followsMacNetwork == true ? run : nil
                                let available = localActions.contains(proposal.capability)
                                guard available || restoredRun != nil else { throw Failure.invalid }
                                @MainActor func canConfirm() -> Bool {
                                    guard let restoredRun else { return true }
                                    return available && restoredRun.allowsRestoredAction(proposal.capability,
                                        webEnabled: turn.publicWebSearchEnabled && (turn.workspaceMode == .chat || localTools.allowBotBrowser),
                                        localReminder: proposal.localReminder == true,
                                        enginePermission: proposal.allowsAlways == true || proposal.workingDirectory != nil || proposal.alwaysPattern != nil,
                                        webLookup: proposal.webLookup == true)
                                }
                                let index = record.steps.count
                                let label = proposal.activityLabel
                                var confirmedProposal = proposal
                                confirmedProposal.handoffConversation = turn.conversationID
                                if restoredRun != nil || proposal.fields?.isEmpty == false { confirmedProposal.reuseConsent = false }
                                record.steps.append(.init(name: label,
                                                          status: proposal.kind == "chat-handoff" ? "等待你操作网页" : confirmedProposal.reuseConsent == true ? "已授权" : "等待确认", destination: label))
                                var result = MacNativeToolState.Receipt(output: "declined", status: "未获授权", attemptedNetwork: false)
                                if canConfirm() {
                                    continuation.yield(.progress(record))
                                    run?.pendingProposalID = proposal.id
                                    let decision = await localTools.resolve(confirmedProposal)
                                    run?.pendingProposalID = nil
                                    if turn.macRunWebAccess?.revoked == true {
                                        record.steps[index].status = "已停止"
                                        continue
                                    }
                                    if canConfirm() { result = decision }
                                }
                                if result.attemptedNetwork { record.externalToolActivity = true }
                                record.steps[index].status = result.status
                                record.updatedAt = Date()
                                continuation.yield(.progress(record))
                                try Task.checkCancellation()
                                guard sameWorkspace() else { throw Failure.changed }
                                let receipt = LocalActionResult(id: proposal.id, requestId: turn.id, output: result.output,
                                                                chatApprovalVersion: nil, runId: nil, callId: nil)
                                if let run {
                                    _ = try await run.answerProposal(try JSONEncoder().encode(receipt))
                                } else {
                                    let accepted: LocalActionReceipt = try await sendManagementRequest("local-action-result",
                                        input: receipt, endpoint: endpoint, paired: paired, generation: epoch, workspaceID: turn.workspaceID)
                                    guard accepted.ok else { throw Failure.invalid }
                                }
                            #endif
                            case "webTraffic", "webInterrupted", "webSources":
                                guard started, sameWorkspace() else { throw Failure.invalid }
                                if suppressWeb { continue }
                                if let webEvent {
                                    if let owner = approvals?.owner, owner.deviceId != webEvent.deviceId {
                                        throw Failure.invalid
                                    }
                                    guard webLedger.apply(webEvent, to: &record, for: turn, runID: expectedRunID)
                                    else { throw Failure.invalid }
                                } else {
                                    guard frame.type == "webTraffic", let site = frame.site, let kind = frame.kind,
                                          kind == "request" || kind == "response" else { throw Failure.invalid }
                                    if turn.usesHostWebProgress { continue }
                                    record.appendWebsiteTraffic(upload: kind == "request", site: site, title: frame.title ?? site,
                                                                text: frame.text, bytes: frame.bytes)
                                }
                                continuation.yield(.progress(record))
                            case "usage":
                                guard started, sameWorkspace(), let usage = frame.usage, usage.isValid else { throw Failure.invalid }
                                record.runUsage = usage
                                continuation.yield(.progress(record))
                            case "contextCompaction":
                                guard started, sameWorkspace(), frame.requestId == turn.id.uuidString,
                                      frame.modelId == turn.modelID, frame.conversationId == turn.conversationID.uuidString,
                                      let status = frame.status, status == "running" || status == "done" else { continue }
                                let key = "context/" + turn.id.uuidString
                                if let index = record.steps.firstIndex(where: { $0.callID == key }) {
                                    record.steps[index].status = status
                                } else {
                                    var step = ChatTransferRecord.Step(name: interfaceText("上下文压缩"),
                                                                       status: status, destination: "device")
                                    step.callID = key
                                    record.steps.append(step)
                                }
                                continuation.yield(.progress(record))
                            case "context":
                                guard started, sameWorkspace(), let limit = frame.limit, (1...1_048_576).contains(limit),
                                      let parts = frame.parts, parts.count <= 16,
                                      parts.allSatisfy({ $0.key.count <= 32 && (0...1_048_576).contains($0.tokens) })
                                else { throw Failure.invalid }
                                record.contextUsage = .init(limit: limit, reserve: frame.reserve, parts: parts,
                                    estimated: frame.estimated ?? false, compactedMessages: frame.compactedMessages.flatMap {
                                        (1...1024).contains($0) ? $0 : nil
                                    })
                                continuation.yield(.progress(record))
                            case "changes":
                                guard started else { throw Failure.invalid }
                                record.codeChanges = .init(turnID: frame.messageId, directory: frame.directory, files: frame.files ?? [])
                                continuation.yield(.progress(record))
                            case "error", "failed":
                                if started, frame.requestId == turn.id.uuidString,
                                   frame.conversationId == turn.conversationID.uuidString,
                                   inspection != nil || masking != nil {
                                    record.masking = masking
                                    record.privacyInspection = inspection
                                    continuation.yield(.progress(record))
                                }
                                if frame.error == "cancelled" { throw CancellationError() }
                                if turn.usesMacChatRun && turn.botID == nil {
                                    throw MacRunFailure(code: frame.error)
                                }
                                if let failure = NativeHostHTTPFailure.modelFailure(code: frame.error) { throw failure }
                                if let message = MacRunFailure.serviceMessage(code: frame.error) { throw Failure.host(message) }
                                throw Failure.host(interfaceText("Mac 推理失败"))
                            default:
                                // Frames from a newer Mac host that this build does not draw yet are skipped, not fatal.
                                guard started else { throw Failure.invalid }
                            }
                        }
                        throw URLError(.networkConnectionLost)
                    }
                    #if os(macOS)
                    var stalledReads = 0
                    #endif
                    while true {
                        #if os(macOS)
                        let previousSequence = run?.sequence
                        if let run { request = try await run.eventsRequest() }
                        #endif
                        do {
                            try await readStream(request)
                            return
                        } catch {
                            #if os(macOS)
                            if let run, MacChatRun.retryable(error), !Task.isCancelled {
                                stalledReads = run.sequence == previousSequence ? stalledReads + 1 : 0
                                guard stalledReads < 3 else { throw error }
                                try await Task.sleep(for: .seconds(1))
                                continue
                            }
                            #endif
                            throw error
                        }
                    }
                } catch {
                    #if os(macOS)
                    // A cancellation frame can arrive before the separate revocation request returns.
                    if chatRuns[turn.id]?.pendingWebRevocation == true {
                        continuation.finish(throwing: MacRunWebAccess.UnconfirmedRevocation())
                        return
                    }
                    #elseif os(iOS)
                    if !Task.isCancelled { NearbyTransport.shared.recordTransportFailure(error, routeID: nearbyRouteID) }
                    #endif
                    record.updatedAt = Date()
                    if Task.isCancelled || error is CancellationError { record.state = .cancelled }
                    else if let failure = error as? MacRunFailure {
                        record.state = failure.state
                        record.statusDetail = failure.errorDescription
                    }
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
