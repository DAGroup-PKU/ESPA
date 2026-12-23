// SPDX-License-Identifier: MIT

import Foundation
import Observation
import AppRuntime
import LLMCore
import AgentRuntime

/// User preferences (DESIGN §4 Settings): the default model, chat behavior, sampling, and appearance.
/// `@Observable` so SwiftUI bindings drive it directly; changes persist to `UserDefaults` as one small
/// Codable snapshot (chat data itself lives in files — DESIGN §2.4).
@MainActor
@Observable
public final class AppSettings {
    /// ESPA's immutable capability profile. Persisted preferences cannot enable networking.
    public let localOnly: Bool
    public let unifiedSetup: Bool
    public func isCloudServiceApproved(_ id: String) -> Bool {
        !unifiedSetup || (defaults.stringArray(forKey: "dapa.approvedCloudServices.v1") ?? []).contains(id)
    }
    private func recordCloudSelection(_ id: String) {
        var ids = Set(defaults.stringArray(forKey: "dapa.approvedCloudServices.v1") ?? [])
        ids.insert(id)
        defaults.set(ids.sorted(), forKey: "dapa.approvedCloudServices.v1")
    }
    public static let localToolIDs: Set<ToolID> = [
        .calculator, .currentDatetime, .remember, .recall,
        .createCalendarEvent, .listCalendarEvents, .createReminder
    ]
    public var effectiveMCPServers: [MCPServer] { localOnly ? [] : mcpServers }
    public var effectiveSandboxEnabled: Bool { !localOnly && sandboxEnabled }


    // MARK: Model
    public var defaultModelID: String { didSet { persist() } }
    var preferredMacLumiModelID: String? { didSet { persist() } }

    var usesMacLumiForLocalChat: Bool {
        #if os(macOS)
        unifiedSetup
        #else
        false
        #endif
    }
    var phoneComputeVariantID: String? {
        get { defaults.string(forKey: "dapa.phoneComputeVariant.v1") }
        set { defaults.set(newValue, forKey: "dapa.phoneComputeVariant.v1") }
    }
    /// Which inference engine to prefer (Auto = greenest fit; or pin MLX / llama.cpp).
    public var enginePreference: EnginePreference { didSet { persist() } }

    // MARK: Behavior
    public var systemPrompt: String { didSet { persist() } }
    public var thinkingDefault: Bool { didSet { persist() } }
    public var thinkingDisplay: ThinkingDisplayMode { didSet { persist() } }
    /// Let the model call on-device tools (calculator, date/time) via the agent loop. Off by default —
    /// it adds a round-trip and only some models call tools reliably.
    public var toolsEnabled: Bool { didSet { persist() } }
    private static let publicWebSearchDisabledKey = "espa.publicWebSearchDisabled"
    #if os(iOS)
    private static let phoneWebOptInKey = "espa.ios.publicWebSearchOptIn.v1"
    #endif
    private static let multiSourceSearchKey = "espa.mac.multiSourceSearchConsent.v1"
    private static let multiSourceParallelKey = "espa.mac.multiSourceParallelConsent.v1"
    private static let parallelSearchKey = "espa.mac.parallelSearchConsent.v1"
    public nonisolated static let publicWebSearchToolIDs: Set<ToolID> = [.webSearch, .fetchWebpage, .webFetch, .wikipedia]

    public enum DirectGrant: String, CaseIterable, Sendable {
        case web, mcp, sandbox, model
        #if os(iOS)
        case memory
        #endif
    }

    // A later re-enable must not release an operation waiting on an older card.
    public func directGrantRevision(_ grant: DirectGrant) -> String? {
        defaults.string(forKey: "espa.direct.revision." + grant.rawValue)
    }

    private func retireDirectGrant(_ grant: DirectGrant) {
        guard !loading else { return }
        defaults.set(UUID().uuidString, forKey: "espa.direct.revision." + grant.rawValue)
    }

    /// Whether chat may use public web tools.
    public var publicWebSearchEnabled: Bool {
        didSet {
            defaults.set(!publicWebSearchEnabled, forKey: Self.publicWebSearchDisabledKey)
            #if os(iOS)
            defaults.set(publicWebSearchEnabled, forKey: Self.phoneWebOptInKey)
            #endif
            hasWebSearchPreference = true
            if !publicWebSearchEnabled {
                defaults.removeObject(forKey: Self.parallelSearchKey)
                defaults.removeObject(forKey: Self.multiSourceSearchKey)
                defaults.removeObject(forKey: Self.multiSourceParallelKey)
            }
            if oldValue && !publicWebSearchEnabled {
                retireDirectGrant(.web)
                onWebSearchDisabled?()
                #if os(macOS)
                onWorkspaceWebDisabled?()
                #endif
            }
        }
    }
    @ObservationIgnored var onWebSearchDisabled: (() -> Void)?
    #if os(macOS)
    @ObservationIgnored public var onWorkspaceWebDisabled: (() -> Void)?
    #endif
    public private(set) var hasWebSearchPreference: Bool
    // The old Mac setup defaulted to on. Only an explicit shared choice can grant a chat run access.
    public var macRunWebEnabled: Bool { hasWebSearchPreference && publicWebSearchEnabled }
    public var macMultiSourceSearchAllowed: Bool { macRunWebEnabled && defaults.bool(forKey: Self.multiSourceSearchKey) }
    public var macParallelSearchAllowed: Bool {
        macRunWebEnabled && defaults.bool(forKey: macMultiSourceSearchAllowed ? Self.multiSourceParallelKey : Self.parallelSearchKey)
    }

    func setMacRunWebEnabled(_ enabled: Bool, supportsParallel: Bool, supportsMultiSource: Bool = false) {
        // An older app must never interpret a new two-provider grant as four-way fan-out.
        defaults.set(enabled && supportsParallel && !supportsMultiSource, forKey: Self.parallelSearchKey)
        defaults.set(enabled && supportsParallel && supportsMultiSource, forKey: Self.multiSourceParallelKey)
        defaults.set(enabled && supportsMultiSource, forKey: Self.multiSourceSearchKey)
        publicWebSearchEnabled = enabled
    }
    /// This preference never grants tool, network or account access.
    public var agentApprovalMode: String {
        didSet { defaults.set(agentApprovalMode, forKey: Self.agentApprovalModeKey) }
    }
    private static let agentApprovalModeKey = "espa.agentApprovalMode"
    /// Dictation language as a locale identifier (`nil` = follow the system). One recognizer = one
    /// language, so code-switching users pick explicitly via the mic's long-press menu.
    public var dictationLocale: String? { didSet { persist() } }
    /// Remote MCP servers whose tools join the agent's tool set when tools are on. Bearer tokens are kept
    /// in the Keychain, not this snapshot (A2.9) — the didSet reconciles them on every change.
    public var mcpServers: [MCPServer] {
        didSet {
            if oldValue != mcpServers { retireDirectGrant(.mcp) }
            if !loading { syncMCPTokens(old: oldValue) }
            persist()
        }
    }
    /// Which built-in tools the user deselected (raw `ToolID` values). Stored as the *disabled* set so
    /// existing choices survive upgrades; the privacy-sensitive tools (calendar / reminders / location)
    /// start deselected until the user opts in.
    public var disabledBuiltInTools: Set<String> {
        didSet {
            #if os(iOS)
            let revoked = disabledBuiltInTools.subtracting(oldValue)
            if revoked.contains(ToolID.remember.rawValue) || revoked.contains(ToolID.recall.rawValue) {
                retireDirectGrant(.memory)
            }
            #endif
            persist()
        }
    }
    /// Web-search engine priority — the first that returns results wins, the rest are fall-through. At least
    /// one is kept while `web_search` is on (the UI enforces it); an empty list falls back to both.
    public var searchEngines: [SearchEngine] {
        didSet {
            if oldValue != searchEngines { retireDirectGrant(.web) }
            persist()
        }
    }
    /// nil retains public search engines/direct page reads. A selected account stays selected if
    /// removed or made unavailable, so an in-flight or future request cannot silently change service.
    public var deepSeekWebServiceID: String? {
        didSet {
            if oldValue != deepSeekWebServiceID { retireDirectGrant(.web) }
            persist()
        }
    }
    public private(set) var sandboxConnection: OpenSandboxConnection? { didSet { persist(); notifySandboxChange() } }
    public var sandboxEnabled: Bool { didSet { persist(); notifySandboxChange() } }
    @ObservationIgnored public var onSandboxConfigurationChanged: (@MainActor () -> Void)?
    @ObservationIgnored private var sandboxSessionKey: String?

    public func configureSandbox(_ connection: OpenSandboxConnection, apiKey: String) throws {
        guard !localOnly, !apiKey.isEmpty, apiKey.utf8.count <= 4096 else { throw OpenSandboxError.invalidConfiguration }
        try keychain?.save(apiKey, account: "sandbox." + connection.id.uuidString)
        if let old = sandboxConnection, old.id != connection.id { try keychain?.delete(account: "sandbox." + old.id.uuidString) }
        sandboxSessionKey = apiKey
        sandboxConnection = connection
        sandboxEnabled = true
    }

    public func sandboxAPIKey() throws -> String? {
        guard !localOnly, let connection = sandboxConnection else { return nil }
        return try sandboxSessionKey ?? keychain?.readString(account: "sandbox." + connection.id.uuidString)
    }

    public func disconnectSandbox() throws {
        if let connection = sandboxConnection { try keychain?.delete(account: "sandbox." + connection.id.uuidString) }
        sandboxSessionKey = nil; sandboxEnabled = false; sandboxConnection = nil
    }

    private func notifySandboxChange() {
        retireDirectGrant(.sandbox)
        if !loading { onSandboxConfigurationChanged?() }
    }

    // MARK: Online models
    /// Configured OpenAI-compatible services. Each keeps its own base URL / model id / Keychain key,
    /// and at most one is enabled at a time (the active online model).
    public private(set) var onlineServices: [OnlineService] {
        didSet {
            if oldValue.contains(where: { !onlineServices.contains($0) }) { retireDirectGrant(.model) }
            persist()
        }
    }

    /// The service currently armed as the online model, or nil when none is enabled with a model id.
    public var onlineActiveService: OnlineService? {
        guard !localOnly else { return nil }
        return onlineServices.first { $0.isEnabled && !modelID(of: $0).isEmpty && isCloudServiceApproved($0.id) }
    }

    /// Stable service id of the active online model (nil = online off).
    public var onlineServiceID: String? { onlineActiveService?.id }

    /// Model identifier of the active online service (nil = online off or no model id configured).
    public var onlineModelID: String? {
        onlineActiveService.map(modelID(of:)).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Legacy single-service accessor: the FIRST configured service (the one the Mac-local config and
    /// test env seed). Kept so existing call sites, seeding, and tests keep working unchanged.
    public var openAIBaseURL: String {
        get { onlineServices.first?.baseURL ?? OpenAIServiceConfiguration.defaultBaseURL }
        set {
            ensureDefaultService()
            onlineServices[0].baseURL = OpenAIServiceConfiguration.normalizedBaseURL(newValue)
                ?? OpenAIServiceConfiguration.defaultBaseURL
        }
    }

    public var openAIModelID: String? {
        get { onlineServices.first?.modelID }
        set {
            ensureDefaultService()
            onlineServices[0].modelID = newValue
        }
    }

    /// Whether ANY online service is armed (legacy single-service toggle semantics).
    public var openAIOnlineEnabled: Bool {
        get { !localOnly && onlineServices.contains { $0.isEnabled } }
        set {
            if newValue {
                ensureDefaultService()
                setOnlineServiceEnabled(id: OnlineService.defaultID, enabled: true)
            } else {
                onlineServices = onlineServices.map { $0.withEnabled(false) }
            }
        }
    }

    /// Add or replace one service. Enabling it disables every other service (single active online model).
    public func upsertOnlineService(_ service: OnlineService) {
        guard let validatedURL = OpenAIServiceConfiguration.normalizedBaseURL(service.baseURL) else { return }
        var normalized = localOnly ? service.withEnabled(false) : service
        if normalized.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            normalized.name = Self.displayName(for: normalized.baseURL)
        }
        normalized.baseURL = validatedURL
        var updated = onlineServices
        if let index = updated.firstIndex(where: { $0.id == normalized.id }) {
            updated[index] = normalized
        } else {
            updated.append(normalized)
        }
        if normalized.isEnabled {
            recordCloudSelection(normalized.id)
            updated = updated.map { $0.id == normalized.id ? $0 : $0.withEnabled(false) }
        }
        onlineServices = updated
    }

    /// Enable/disable one service; enabling deactivates the others.
    public func setOnlineServiceEnabled(id: String, enabled: Bool) {
        guard !localOnly || !enabled,
              let index = onlineServices.firstIndex(where: { $0.id == id }) else { return }
        if enabled { recordCloudSelection(id) }
        if enabled {
            onlineServices = onlineServices.enumerated().map { offset, service in
                service.withEnabled(offset == index)
            }
        } else {
            onlineServices[index] = onlineServices[index].withEnabled(false)
        }
    }

    /// Remove a service (the caller also deletes its Keychain key).
    public func removeOnlineService(id: String) {
        onlineServices.removeAll { $0.id == id }
    }

    private func modelID(of service: OnlineService) -> String {
        service.modelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func ensureDefaultService() {
        guard !onlineServices.contains(where: { $0.id == OnlineService.defaultID }) else { return }
        onlineServices.insert(
            OnlineService(
                id: OnlineService.defaultID,
                name: "OpenAI",
                baseURL: OpenAIServiceConfiguration.defaultBaseURL
            ),
            at: 0
        )
    }

    private static func displayName(for baseURL: String) -> String {
        URL(string: baseURL)?.host ?? "Online service"
    }

    // MARK: Sampling
    public var temperature: Double { didSet { persist() } }
    public var topP: Double { didSet { persist() } }
    public var topK: Int { didSet { persist() } }
    public var repetitionPenalty: Double { didSet { persist() } }
    public var maxTokens: Int { didSet { persist() } }
    /// Output-token budget for ONLINE runs (independent of the local `maxTokens`). 0 = auto: the
    /// wire limit is omitted so the service uses the selected model's own default/maximum.
    public var onlineMaxTokens: Int { didSet { persist() } }
    public var contextLength: Int { didSet { persist() } }
    /// Context window for ONLINE services. Device RAM isn't the binding constraint (the service owns
    /// the KV cache), so this is independent of `contextLength` and defaults to a larger window.
    public var onlineContextLength: Int { didSet { persist() } }
    /// KV-cache quantization width; 0 = unquantized (advanced).
    public var kvBits: Int { didSet { persist() } }

    // MARK: iOS 26 background continuation

    /// Explicit opt-in for continued background processing (spec §19.2). Defaults OFF: ordinary
    /// open-ended chat runs are never submitted by default, and even with this on, only eligible
    /// finite runs with a truthful bounded progress model may be submitted.
    public var continuedProcessingEnabled: Bool { didSet { persist() } }

    // MARK: Appearance
    public nonisolated static let defaultInterfaceScale: Double = 1.0
    public nonisolated static let interfaceScaleRange: ClosedRange<Double> = 0.8...1.8
    public nonisolated static let interfaceScaleStep: Double = 0.1

    public var appearance: AppearanceMode { didSet { persist() } }
    public var interfaceScale: Double {
        didSet {
            let clamped = Self.clampedInterfaceScale(interfaceScale)
            if clamped != interfaceScale {
                interfaceScale = clamped
                return
            }
            defaults.set(clamped, forKey: Self.interfaceScaleKey)
        }
    }
    public var interfaceScalePercent: Int { Int((interfaceScale * 100).rounded()) }
    public var canZoomIn: Bool { interfaceScale < Self.interfaceScaleRange.upperBound - 0.001 }
    public var canZoomOut: Bool { interfaceScale > Self.interfaceScaleRange.lowerBound + 0.001 }

    @discardableResult
    public func zoomIn() -> Bool {
        let next = Self.clampedInterfaceScale(interfaceScale + Self.interfaceScaleStep)
        guard next != interfaceScale else { return false }
        interfaceScale = next
        return true
    }

    @discardableResult
    public func zoomOut() -> Bool {
        let next = Self.clampedInterfaceScale(interfaceScale - Self.interfaceScaleStep)
        guard next != interfaceScale else { return false }
        interfaceScale = next
        return true
    }

    @discardableResult
    public func resetZoom() -> Bool {
        guard interfaceScale != Self.defaultInterfaceScale else { return false }
        interfaceScale = Self.defaultInterfaceScale
        return true
    }

    public nonisolated static func clampedInterfaceScale(_ value: Double) -> Double {
        guard value.isFinite else { return defaultInterfaceScale }
        let clamped = min(interfaceScaleRange.upperBound, max(interfaceScaleRange.lowerBound, value))
        return (clamped * 100).rounded() / 100
    }

    var botSidebarMinimized: Bool {
        didSet { defaults.set(botSidebarMinimized, forKey: Self.botSidebarKey) }
    }
    var botSidebarActivity: Bool {
        didSet { defaults.set(botSidebarActivity, forKey: Self.botActivityKey) }
    }
    var lastComposerConversationID: UUID? {
        get { defaults.string(forKey: Self.lastComposerConversationKey).flatMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue?.uuidString, forKey: Self.lastComposerConversationKey) }
    }

    private static let interfaceScaleKey = "dapa.ui.interfaceScale.v1"
    private static let botSidebarKey = "dapa.robotics.sidebar-minimized"
    private static let botActivityKey = "dapa.robotics.sidebar-activity"
    private static let lastComposerConversationKey = "dapa.chat.last-composer-conversation"
    let defaults: UserDefaults
    private let key = "mobileLLM.settings.v1"
    private let fallbackDefaultModelID: String
    /// Suppresses `persist()` during the initial load so `didSet` doesn't re-write while decoding.
    private var loading = true
    /// Where MCP bearer tokens live (A2.9). Optional so tests can opt out; nil = tokens simply aren't
    /// persisted (they still work in memory for the session).
    private let keychain: KeychainBox?

    /// Default Keychain scope for MCP bearer tokens: reverse-DNS, stored this-device-only + off-backup.
    public nonisolated static var defaultKeychainService: String { "\(Bundle.main.bundleIdentifier ?? "mobileLLM").mcp" }

    public init(defaults: UserDefaults = .standard,
                fallbackDefaultModelID: String = "bonsai-8b",
                keychain: KeychainBox? = KeychainBox(service: AppSettings.defaultKeychainService),
                localOnly: Bool = Bundle.main.object(forInfoDictionaryKey: "DAPA_LOCAL_ONLY") as? Bool ?? false,
                unifiedSetup: Bool = Bundle.main.object(forInfoDictionaryKey: "DAPA_UNIFIED_SETUP") as? Bool ?? false) {
        self.localOnly = localOnly
        self.unifiedSetup = unifiedSetup
        self.defaults = defaults
        self.keychain = keychain
        self.fallbackDefaultModelID = fallbackDefaultModelID
        var outputBudgetMigrated = false
        let snap = Self.loadSnapshot(from: defaults, key: key)
        defaultModelID = snap?.defaultModelID ?? fallbackDefaultModelID
        preferredMacLumiModelID = snap?.preferredMacLumiModelID
        enginePreference = snap?.enginePreference ?? .auto
        // The stock prompt arrived after v1 shipped with no prompt at all, so seed it once into installs
        // that predate it. `systemPromptSeeded` is what makes that a migration and not a bug: without it,
        // "" is indistinguishable from "the user cleared it on purpose" and every launch would undo them.
        if let snap {
            systemPrompt = (snap.systemPromptSeeded != true && snap.systemPrompt.isEmpty)
                ? SystemPrompt.standard : SystemPrompt.updatingStockPrompt(snap.systemPrompt)
        } else {
            systemPrompt = SystemPrompt.standard
        }
        thinkingDefault = snap?.thinkingDefault ?? true
        thinkingDisplay = snap?.thinkingDisplay ?? .autoCollapse
        toolsEnabled = snap?.toolsEnabled ?? false
        #if os(iOS)
        // Older iOS launches wrote an opt-in even when the user never touched the switch.
        let discardLegacyWebGrant = defaults.object(forKey: Self.publicWebSearchDisabledKey) as? Bool == false
            && !defaults.bool(forKey: Self.phoneWebOptInKey)
        if discardLegacyWebGrant { defaults.removeObject(forKey: Self.publicWebSearchDisabledKey) }
        #endif
        let disabledWebSearch = defaults.object(forKey: Self.publicWebSearchDisabledKey) as? Bool
        hasWebSearchPreference = disabledWebSearch != nil
        // An old or interrupted settings write can leave parallel consent without its web grant.
        if disabledWebSearch != false {
            defaults.removeObject(forKey: Self.parallelSearchKey)
            defaults.removeObject(forKey: Self.multiSourceSearchKey)
            defaults.removeObject(forKey: Self.multiSourceParallelKey)
        }
        #if os(macOS)
        let legacyDisabled = defaults.object(forKey: "espa.mac.publicWebSearchDisabled") as? Bool
        publicWebSearchEnabled = !(disabledWebSearch ?? legacyDisabled ?? !unifiedSetup)
        #else
        publicWebSearchEnabled = !(disabledWebSearch ?? true)
        #endif
        agentApprovalMode = defaults.string(forKey: Self.agentApprovalModeKey) == "ask" ? "ask" : "auto"
        dictationLocale = snap?.dictationLocale ?? nil
        let (servers, migrated) = Self.loadMCPServers(from: snap, keychain: keychain)
        mcpServers = servers
        // Absent in pre-D2 snapshots → the default disabled set (privacy tools off), matching
        // `BuiltInToolConfig.defaultEnabled`, so an upgraded install behaves exactly like a fresh one.
        disabledBuiltInTools = snap?.disabledBuiltInTools ?? Self.defaultDisabledBuiltInTools
        var loadedEngines = snap?.searchEngines
            ?? [.duckduckgo, .bing, .brave, .yahoo, .marginalia]
        // Upgrade: installs that predate the Brave fallback kept the legacy two-engine default. Adding
        // Brave matches the fresh-install default and keeps the executor engine list and the run
        // ceiling in lockstep (the plan must never name a fallback the ceiling did not grant).
        if loadedEngines == [.duckduckgo, .bing] {
            loadedEngines = [.duckduckgo, .bing, .brave]
        }
        searchEngines = loadedEngines
        deepSeekWebServiceID = snap?.deepSeekWebServiceID
        sandboxConnection = snap?.sandboxConnection
        sandboxEnabled = snap?.sandboxEnabled ?? false
        if let services = snap?.onlineServices, !services.isEmpty {
            onlineServices = services
        } else if snap?.openAIBaseURL != nil || snap?.openAIModelID != nil
                    || snap?.openAIOnlineEnabled == true
        {
            // Single-service era migration: keep the default id so the already-stored Keychain key
            // (account "responses-api-key") keeps working without re-entry.
            onlineServices = [
                OnlineService(
                    id: OnlineService.defaultID,
                    name: "OpenAI",
                    baseURL: snap?.openAIBaseURL
                        .flatMap(OpenAIServiceConfiguration.normalizedBaseURL)
                        ?? OpenAIServiceConfiguration.defaultBaseURL,
                    modelID: snap?.openAIModelID,
                    isEnabled: snap?.openAIOnlineEnabled ?? false
                ),
            ]
        } else {
            onlineServices = []
        }
        temperature = snap?.temperature ?? 0.7
        topP = snap?.topP ?? 0.95
        topK = snap?.topK ?? 20
        repetitionPenalty = snap?.repetitionPenalty ?? 1.05
        let localBudgetsMigrated = snap?.localAutomaticBudgetsMigrated != true
        maxTokens = localBudgetsMigrated ? 0 : (snap?.maxTokens ?? 0)
        // 0 = auto: omit the wire limit so the online service uses the model's own default/maximum.
        // The pre-auto builds persisted 4096 as the only possible value (no UI exposed it), so a
        // snapshot without the one-time migration marker converts 4096 to auto. Once the marker is
        // written, an explicit 4096 chosen in the new UI is a real user setting and survives.
        let storedOnlineMax = snap?.onlineMaxTokens
        if snap?.onlineMaxTokensAutoMigrated == true {
            onlineMaxTokens = storedOnlineMax ?? 0
        } else {
            onlineMaxTokens = storedOnlineMax == nil ? 0 : (storedOnlineMax == 4096 ? 0 : storedOnlineMax!)
            outputBudgetMigrated = storedOnlineMax == 4096
        }
        contextLength = localBudgetsMigrated ? 0 : (snap?.contextLength ?? 0)
        onlineContextLength = snap?.onlineContextLength ?? 32_768
        kvBits = snap?.kvBits ?? 4
        continuedProcessingEnabled = snap?.continuedProcessingEnabled ?? false
        appearance = snap?.appearance ?? .system
        interfaceScale = Self.clampedInterfaceScale(
            defaults.object(forKey: Self.interfaceScaleKey) as? Double ?? Self.defaultInterfaceScale
        )
        botSidebarMinimized = defaults.bool(forKey: Self.botSidebarKey)
        botSidebarActivity = defaults.bool(forKey: Self.botActivityKey)
        if localOnly {
            onlineServices = onlineServices.map { $0.withEnabled(false) }
            sandboxEnabled = false
        }
        // Preserve toolsEnabled when upgrading from unifiedSetup unless the user turned tools off.
        let needsExplicitSelection = unifiedSetup && !defaults.bool(forKey: "dapa.unifiedModelConsent.v1")
        if needsExplicitSelection {
            defaults.removeObject(forKey: "dapa.approvedCloudServices.v1")
            onlineServices = onlineServices.map { $0.withEnabled(false) }
            mcpServers = mcpServers.map { var copy = $0; copy.isEnabled = false; return copy }
            sandboxEnabled = false
            defaults.set(true, forKey: "dapa.unifiedModelConsent.v1")
        }
        loading = false
        #if os(iOS)
        if discardLegacyWebGrant { retireDirectGrant(.web) }
        #endif
        // First launch after an update: any plaintext token was just moved into the Keychain — re-persist
        // now so the scrubbed snapshot (no plaintext) replaces the one still on disk. The same pass
        // stamps the output-budget migration marker so a later explicit 4096 is never re-migrated.
        if migrated || outputBudgetMigrated || localBudgetsMigrated || needsExplicitSelection { persist() }
    }

    /// Decode the persisted MCP servers, moving any legacy plaintext token into the Keychain and hydrating
    /// marked servers' tokens back from it. Returns whether a plaintext token was migrated (→ re-persist).
    private static func loadMCPServers(from snap: Snapshot?, keychain: KeychainBox?) -> (servers: [MCPServer], migrated: Bool) {
        let markers = snap?.mcpTokenMarkers ?? []
        var migrated = false
        let servers = (snap?.mcpServers ?? []).map { server -> MCPServer in
            var s = server
            if let plaintext = server.token, !plaintext.isEmpty {
                // Legacy: the token rode along in UserDefaults. Move it to the Keychain — and only mark it
                // migrated when the save actually LANDED; scrubbing the plaintext on a failed save would
                // destroy the only copy of the secret.
                if let keychain, (try? keychain.save(plaintext, account: server.id)) != nil {
                    migrated = true
                }
            } else if markers.contains(server.id), let keychain {
                s.token = (try? keychain.readString(account: server.id)) ?? nil
            }
            return s
        }
        return (servers, migrated)
    }

    /// Reconcile the Keychain with the current server list: store each server's token, and delete tokens
    /// for servers that were removed. Runs only after the initial load (guarded in the didSet).
    private func syncMCPTokens(old: [MCPServer]) {
        guard let keychain else { return }
        let currentIDs = Set(mcpServers.map(\.id))
        for server in old where !currentIDs.contains(server.id) {
            try? keychain.delete(account: server.id)   // removed → drop its secret
        }
        for server in mcpServers {
            if let token = server.token, !token.isEmpty {
                try? keychain.save(token, account: server.id)
            } else {
                try? keychain.delete(account: server.id)
            }
        }
    }

    /// Build the engine `Sampling` from the current settings + a per-turn thinking override.
    ///
    /// `contextLength` is a *request*: pass the model in and it's clamped to what that model was actually
    /// trained for, since asking a 4K checkpoint for 32K doesn't extend it, it degrades it. (Live case:
    /// Explore models, where the global setting has no idea what it's aimed at.)
    public func sampling(thinking: Bool, model: LLMModel? = nil, variant: LLMVariant? = nil) -> Sampling {
        Sampling(temperature: temperature, topP: topP, topK: topK,
                 repetitionPenalty: repetitionPenalty, maxTokens: maxTokens, thinking: thinking,
                 contextTokenCap: effectiveContext(for: model, variant: variant), kvBits: kvBits)
    }

    /// The context the engine really gets for a model — the setting, clamped by the model's native ceiling.
    public func effectiveContext(for model: LLMModel?, variant: LLMVariant? = nil) -> Int {
        guard let model else { return contextLength == 0 ? 8192 : contextLength }
        return ContextPolicy.effective(requested: contextLength, model: model, variant: variant)
    }

    // MARK: - Built-in tool config

    /// The built-in tools OFF on a fresh install / in a pre-D2 snapshot: everything NOT in the config's
    /// default-enabled set — i.e. the privacy-sensitive calendar / reminders / location tools. Derived from
    /// `BuiltInToolConfig.defaultEnabled` so the two never drift.
    public static let defaultDisabledBuiltInTools: Set<String> =
        Set(ToolID.allCases.map(\.rawValue))
            .subtracting(BuiltInToolConfig.defaultEnabled.map(\.rawValue))

    /// The tool set to assemble, derived from the persisted toggles: every `ToolID` except the disabled
    /// ones, plus the chosen search-engine order (falling back to both if somehow empty). Fed to
    /// `ToolRegistry.assemble(config:…)` — the single mapping from Settings to the live registry.
    public var builtInToolConfig: BuiltInToolConfig {
        var enabled = Set(ToolID.allCases).subtracting(disabledBuiltInTools.compactMap(ToolID.init(rawValue:)))
        // Older settings have a single switch for both page readers.
        if !enabled.contains(.fetchWebpage) { enabled.remove(.webFetch) }
        if localOnly { enabled.formIntersection(Self.localToolIDs) }
        let engines = searchEngines.isEmpty
            ? [SearchEngine.duckduckgo, .bing, .brave, .yahoo, .marginalia]
            : searchEngines
        return BuiltInToolConfig(searchEngines: engines, enabled: enabled)
    }

    /// Whether the model may use what it remembers about the user — the one gate the prompt injector, the
    /// memory screen, and the tools all read, written by both the Manage-tools "Memory" switch and the
    /// Memory screen's own. Keyed on `recall` because reading memory is what it authorizes: the
    /// system-prompt block IS an automatic recall, so a user who switched memory off must not keep getting
    /// it silently by another route.
    ///
    /// Deliberately NOT gated on `toolsEnabled` — the block calls nothing, so facts still reach a model
    /// given no tools. The Memory screen carries the same switch because it is the natural place to review
    /// and control the facts independently of tool calling.
    ///
    /// The setter moves `remember` with `recall`, matching the Manage-tools row (one feature, one switch):
    /// leaving `remember` on while memory is off would keep writing notes the model can never read.
    public var memoryEnabled: Bool {
        get { !disabledBuiltInTools.contains(ToolID.recall.rawValue) }
        set {
            var disabled = disabledBuiltInTools
            for id in [ToolID.remember, ToolID.recall] {
                if newValue { disabled.remove(id.rawValue) } else { disabled.insert(id.rawValue) }
            }
            disabledBuiltInTools = disabled
        }
    }

    // MARK: - Persistence

    private struct Snapshot: Codable {
        var defaultModelID: String
        var preferredMacLumiModelID: String?
        /// Optional so an older persisted snapshot (pre-engine-picker) still decodes; defaults to `.auto`.
        var enginePreference: EnginePreference?
        var systemPrompt: String
        /// One-time marker that the stock prompt has been offered; absent in pre-v1.1 snapshots.
        var systemPromptSeeded: Bool? = true
        var thinkingDefault: Bool
        var thinkingDisplay: ThinkingDisplayMode
        var toolsEnabled: Bool? = false   // optional → old snapshots decode
        var dictationLocale: String? = nil
        var mcpServers: [MCPServer]? = []
        /// Ids of servers whose bearer token lives in the Keychain (A2.9). Absent in pre-migration
        /// snapshots — the loader then treats any inline `token` as legacy plaintext to migrate.
        var mcpTokenMarkers: Set<String>? = []
        /// Built-in tool toggles (D2). Optional → a pre-D2 snapshot decodes and the loader supplies the
        /// defaults (privacy tools off; both search engines on).
        var disabledBuiltInTools: Set<String>? = nil
        var searchEngines: [SearchEngine]? = nil
        var deepSeekWebServiceID: String? = nil
        var sandboxConnection: OpenSandboxConnection? = nil
        var sandboxEnabled: Bool? = nil
        var openAIBaseURL: String? = nil
        var openAIModelID: String? = nil
        var openAIOnlineEnabled: Bool? = nil
        var onlineServices: [OnlineService]? = nil
        var temperature: Double
        var topP: Double
        var topK: Int
        var repetitionPenalty: Double
        var maxTokens: Int
        var onlineMaxTokens: Int? = nil
        /// One-time marker that the pre-auto 4096 default has been migrated to auto (0).
        var onlineMaxTokensAutoMigrated: Bool? = nil
        var localAutomaticBudgetsMigrated: Bool? = nil
        var contextLength: Int
        var onlineContextLength: Int? = nil
        var kvBits: Int
        var continuedProcessingEnabled: Bool? = nil
        var appearance: AppearanceMode
    }

    private func persist() {
        guard !loading else { return }
        // NEVER write a bearer token to UserDefaults (it rides device backups) — scrub them out and keep
        // only a marker of which servers have one. The secrets live in the Keychain (A2.9).
        let scrubbed = mcpServers.map { server -> MCPServer in var s = server; s.token = nil; return s }
        let markers = Set(mcpServers.filter { $0.token?.isEmpty == false }.map(\.id))
        let defaultService = onlineServices.first
        let snap = Snapshot(defaultModelID: defaultModelID, preferredMacLumiModelID: preferredMacLumiModelID,
                            enginePreference: enginePreference,
                            systemPrompt: systemPrompt, systemPromptSeeded: true,
                            thinkingDefault: thinkingDefault, thinkingDisplay: thinkingDisplay,
                            toolsEnabled: toolsEnabled, dictationLocale: dictationLocale,
                            mcpServers: scrubbed, mcpTokenMarkers: markers,
                            disabledBuiltInTools: disabledBuiltInTools, searchEngines: searchEngines,
                            deepSeekWebServiceID: deepSeekWebServiceID,
                            sandboxConnection: sandboxConnection, sandboxEnabled: sandboxEnabled,
                            openAIBaseURL: defaultService?.baseURL,
                            openAIModelID: defaultService?.modelID,
                            openAIOnlineEnabled: defaultService?.isEnabled ?? false,
                            onlineServices: onlineServices,
                            temperature: temperature, topP: topP, topK: topK,
                            repetitionPenalty: repetitionPenalty, maxTokens: maxTokens,
                            onlineMaxTokens: onlineMaxTokens,
                            onlineMaxTokensAutoMigrated: true,
                            localAutomaticBudgetsMigrated: true, contextLength: contextLength, onlineContextLength: onlineContextLength,
                            kvBits: kvBits,
                            continuedProcessingEnabled: continuedProcessingEnabled,
                            appearance: appearance)
        if let data = try? JSONEncoder().encode(snap) { defaults.set(data, forKey: key) }
    }

    public var hasPersistedSnapshot: Bool { defaults.data(forKey: key) != nil }

    private static func loadSnapshot(from defaults: UserDefaults, key: String) -> Snapshot? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }

    /// Restore the exact fresh-install settings and remove every MCP credential owned by this app's
    /// Keychain service. All in-memory properties are reset even if Keychain refuses deletion; that
    /// failure is thrown so the full-app erase UI can report the remaining secret truthfully.
    public func resetForDataErase() throws {
        var keychainFailure: Error?
        do {
            try keychain?.deleteAll()
        } catch {
            keychainFailure = error
        }

        #if os(iOS)
        publicWebSearchEnabled = false
        defaults.removeObject(forKey: Self.publicWebSearchDisabledKey)
        defaults.removeObject(forKey: Self.phoneWebOptInKey)
        hasWebSearchPreference = false
        #endif
        loading = true
        defaultModelID = fallbackDefaultModelID
        preferredMacLumiModelID = nil
        enginePreference = .auto
        systemPrompt = SystemPrompt.standard
        thinkingDefault = true
        thinkingDisplay = .autoCollapse
        toolsEnabled = false
        dictationLocale = nil
        mcpServers = []
        onlineServices = []
        disabledBuiltInTools = Self.defaultDisabledBuiltInTools
        searchEngines = [.duckduckgo, .bing, .brave, .yahoo, .marginalia]
        deepSeekWebServiceID = nil
        sandboxConnection = nil; sandboxEnabled = false; sandboxSessionKey = nil
        temperature = 0.7
        topP = 0.95
        topK = 20
        repetitionPenalty = 1.05
        maxTokens = 0
        onlineMaxTokens = 0
        contextLength = 0
        onlineContextLength = 32_768
        kvBits = 4
        continuedProcessingEnabled = false
        appearance = .system
        interfaceScale = Self.defaultInterfaceScale
        loading = false
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: Self.interfaceScaleKey)
        onSandboxConfigurationChanged?()

        if let keychainFailure { throw keychainFailure }
    }
}

// MARK: - Auto engine policy

public extension AppSettings {
    /// Pure Auto-policy: pick which `LLMVariant` to run for a model on this device given the engine
    /// preference. `.auto` chooses the greenest fit via the governor; ties break to the device-preferred
    /// engine — **MLX on Mac, llama.cpp on iPhone** (mmap'd weights favor the memory-tight phone) — then
    /// to the model's default quant, then to the smaller download. The explicit `.mlx` / `.llamaCpp`
    /// pin that engine's best variant, falling back to the other engine only if the model lacks it.
    ///
    /// Nonisolated + pure so it's unit-testable off the main actor; the governor call is MLX-free.
    nonisolated static func preferredVariant(for model: LLMModel, device: DeviceTier,
                                             preference: EnginePreference, context: Int) -> LLMVariant {
        var candidates: [LLMVariant]
        if let pinned = preference.pinnedEngine {
            let scoped = model.variants(for: pinned)
            candidates = scoped.isEmpty ? model.variants : scoped
        } else {
            candidates = model.variants
        }
        #if targetEnvironment(simulator)
        // MLX can't run in the simulator — never auto-pick it there when a GGUF exists (llama.cpp
        // drops to CPU and works). Activation has its own hard guard; this keeps Auto from steering
        // into it in the first place.
        let simulatorSafe = candidates.filter { $0.engine == .llamaCpp }
        if !simulatorSafe.isEmpty { candidates = simulatorSafe }
        #endif
        guard !candidates.isEmpty else { return model.defaultVariantValue }

        let tieBreakEngine: EngineKind = device.isPhone ? .llamaCpp : .mlx

        // Higher key wins: greenest fit, then the device-preferred engine, then the default quant, then
        // the smaller download (negated so smaller = larger key).
        func key(_ v: LLMVariant) -> (Int, Int, Int, Int64) {
            let fit = LLMMemoryGovernor.plan(model: model, variant: v, device: device, context: context)
            let fitRank = fit == .comfortable ? 2 : (fit.isSupported ? 1 : 0)
            let enginePref = v.engine == tieBreakEngine ? 1 : 0
            let quantPref = v.quant == model.defaultVariant ? 1 : 0
            return (fitRank, enginePref, quantPref, -v.totalOnDiskBytes)
        }
        return candidates.max { key($0) < key($1) } ?? model.defaultVariantValue
    }
}
