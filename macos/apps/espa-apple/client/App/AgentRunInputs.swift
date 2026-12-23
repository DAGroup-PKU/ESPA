// SPDX-License-Identifier: MIT

import CryptoKit
import Foundation
import AgentContracts
import AgentRuntime
import AppRuntime
import LLMCore
import MobileLLMUI

@MainActor
enum AppDirectAccess {
    static func revisions(settings: AppSettings, conversation: Conversation) -> [String: String] {
        var result: [String: String] = [:]
        for grant in AppSettings.DirectGrant.allCases {
            result["access." + grant.rawValue] = settings.directGrantRevision(grant)
        }
        result["access.tools"] = conversation.toolAccessRevision?.uuidString
        return result
    }

    static func allows(_ request: AgentRequest, tool: AgentToolLogicalID?, container: AppContainer,
                       models: OpenAIOnlineConfigurationBox) -> Bool {
        let id = request.conversationID.rawValue
        guard let conversation = container.chat.conversation(id: id) else { return false }
        let settings = container.settings
        let current = revisions(settings: settings, conversation: conversation)
        func unchanged(_ name: String) -> Bool {
            let key = "access." + name
            return request.labels.first { $0.key == key }?.value == current[key]
        }
        guard let tool else {
            guard unchanged("model"), request.modelPolicy.allowedSelections.count == 1,
                  let selection = request.modelPolicy.allowedSelections.first,
                  let configuration = models.configuration(for: selection, explicitOnly: settings.localOnly)
            else { return false }
            if models.configuration(for: selection, explicitOnly: true) != nil {
                return container.chat.explicitlySelectedAPIService(for: id)?.id == configuration.serviceID
            }
            return !settings.localOnly && settings.isCloudServiceApproved(configuration.serviceID)
                && settings.onlineServices.contains { $0.id == configuration.serviceID && $0.isEnabled }
        }
        if tool.providerID == "agent" { return true }
        guard unchanged("tools") else { return false }
        if let policy = conversation.toolPolicy {
            guard policy.masterEnabled, policy.allowedToolIDs.contains(tool) else { return false }
        } else if !settings.toolsEnabled { return false }
        if tool.providerID == "builtin" {
            if AppSettings.publicWebSearchToolIDs.contains(where: { $0.rawValue == tool.name }) {
                return !settings.localOnly && settings.publicWebSearchEnabled && unchanged("web")
            }
            if ["remember", "recall"].contains(tool.name) {
                guard settings.memoryEnabled else { return false }
                #if os(iOS)
                guard unchanged("memory"), !settings.disabledBuiltInTools.contains(tool.name) else { return false }
                #endif
            }
            return !settings.localOnly || AppSettings.localToolIDs.contains { $0.rawValue == tool.name }
        }
        if tool.providerID == "sandbox" {
            return unchanged("sandbox") && settings.effectiveSandboxEnabled && settings.sandboxConnection != nil
        }
        guard tool.providerID.hasPrefix("mcp."), unchanged("mcp"),
              let serverID = UUID(uuidString: String(tool.providerID.dropFirst(4))) else { return false }
        return settings.effectiveMCPServers.contains {
            $0.stableID == serverID && $0.isEnabled && !$0.disabledTools.contains(tool.name)
        }
    }
}

// MARK: - Submission snapshot

/// Everything execution-defining captured synchronously on the main actor at submission time. The
/// agent runtime freezes this snapshot; it never re-reads mutable app stores during recovery.
public struct AgentRunRequestSnapshot: Sendable {
    public let conversationID: UUID
    public let userTurnID: UUID
    public let text: String
    public let imageRefs: [ImageRef]
    public let messages: [Message]
    public let systemPrompt: String
    public let memoryFacts: [MemoryFact]
    public let activeSkill: Skill?
    /// Built-in packs and the explicitly selected custom pack available to online agent tasks.
    public let availableSkills: [Skill]
    public let model: LLMModel
    public let variant: LLMVariant
    public let weightsDirectory: URL
    public let thinkingEnabled: Bool
    public let contextLength: Int
    public let maxTokens: Int
    public let temperature: Double
    public let topP: Double
    public let topK: Int
    public let repetitionPenalty: Double
    public let toolsEnabled: Bool
    public let localToolNames: [String]
    /// Whether the app can adapt the app-owned memory tools for this run (the MemoryBook store seam).
    public let memorySeamAvailable: Bool
    /// Whether the EventKit seam is available for calendar/reminder tools (TCC granted lazily).
    public let eventSeamAvailable: Bool
    /// Whether the CoreLocation seam is available for the location tool (TCC granted lazily).
    public let locationSeamAvailable: Bool
    /// MCP tools explicitly discovered by the user's server setup/refresh flow (spec §13: discovery
    /// never happens during prompt compilation).
    public let mcpToolDescriptors: [AgentToolDescriptor]
    /// Host-only destinations of the user's configured web-search engines (run-ceiling enumeration).
    public let webSearchDestinations: [ExternalDestination]
    /// The conversation-persistent tool policy (spec §14). App assembly snapshots the conversation's
    /// materialized policy; the runtime freezes it with the run.
    public let toolPolicy: ConversationToolPolicy?
    /// Whether the run should use the online Responses provider (Settings toggle). The provider still
    /// fails closed at generation time if the key/model are no longer configured.
    public let onlineModelEnabled: Bool
    /// Model identifier on the compatible service; nil keeps the run local even if the toggle is on.
    public let onlineModelID: String?
    /// Stable id of the active online service (approval destination scope + Keychain account).
    public let onlineServiceID: String?
    /// Immutable lookup key for the exact non-secret endpoint configuration accepted with this run.
    public let onlineConfigurationID: String?
    /// Per-service opt-in for the service's own reasoning phase (explicit user setting, not the
    /// composer toggle, which has no meaning for online providers).
    public let onlineReasoningEnabled: Bool
    /// Per-kind context window for online runs (independent of the local `contextLength`).
    public let onlineContextLength: Int
    /// Online output budget is "auto": omit the wire limit so the service uses its own model max.
    public let onlineOutputBudgetAuto: Bool
    /// The active service's declared model output ceiling (nil/0 = unknown).
    public let onlineMaximumOutputTokens: Int?
    /// Per-conversation approval mode frozen with this run.
    public let approvalMode: AgentApprovalMode
    let accessRevisions: [String: String]
    /// Per-conversation reasoning effort (nil = service default; medium is the product default).
    public let onlineReasoningEffort: ReasoningEffort?
    public let deepSeekWebServiceID: String?
    public let executionEnvironment: OpenSandboxConnection?

    public init(
        conversationID: UUID,
        userTurnID: UUID,
        text: String,
        imageRefs: [ImageRef],
        messages: [Message],
        systemPrompt: String,
        memoryFacts: [MemoryFact],
        activeSkill: Skill?,
        model: LLMModel,
        variant: LLMVariant,
        weightsDirectory: URL,
        thinkingEnabled: Bool,
        contextLength: Int,
        maxTokens: Int,
        temperature: Double,
        topP: Double,
        topK: Int,
        repetitionPenalty: Double,
        toolsEnabled: Bool,
        localToolNames: [String],
        memorySeamAvailable: Bool,
        eventSeamAvailable: Bool,
        locationSeamAvailable: Bool,
        mcpToolDescriptors: [AgentToolDescriptor],
        webSearchDestinations: [ExternalDestination],
        toolPolicy: ConversationToolPolicy?,
        onlineModelEnabled: Bool,
        onlineModelID: String?,
        onlineServiceID: String?,
        onlineConfigurationID: String?,
        onlineReasoningEnabled: Bool,
        onlineContextLength: Int,
        onlineOutputBudgetAuto: Bool,
        onlineMaximumOutputTokens: Int?,
        approvalMode: AgentApprovalMode,
        accessRevisions: [String: String] = [:],
        onlineReasoningEffort: ReasoningEffort?,
        deepSeekWebServiceID: String? = nil,
        availableSkills: [Skill] = [],
        executionEnvironment: OpenSandboxConnection? = nil
    ) {
        self.conversationID = conversationID
        self.userTurnID = userTurnID
        self.text = text
        self.imageRefs = imageRefs
        self.messages = messages
        self.systemPrompt = systemPrompt
        self.memoryFacts = memoryFacts
        self.activeSkill = activeSkill
        self.availableSkills = availableSkills
        self.executionEnvironment = executionEnvironment
        self.model = model
        self.variant = variant
        self.weightsDirectory = weightsDirectory
        self.thinkingEnabled = thinkingEnabled
        self.contextLength = contextLength
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.repetitionPenalty = repetitionPenalty
        self.toolsEnabled = toolsEnabled
        self.localToolNames = localToolNames
        self.memorySeamAvailable = memorySeamAvailable
        self.eventSeamAvailable = eventSeamAvailable
        self.locationSeamAvailable = locationSeamAvailable
        self.mcpToolDescriptors = mcpToolDescriptors
        self.webSearchDestinations = webSearchDestinations
        self.toolPolicy = toolPolicy
        self.onlineModelEnabled = onlineModelEnabled
        self.onlineModelID = onlineModelID
        self.onlineServiceID = onlineServiceID
        self.onlineConfigurationID = onlineConfigurationID
        self.onlineReasoningEnabled = onlineReasoningEnabled
        self.onlineContextLength = onlineContextLength
        self.onlineOutputBudgetAuto = onlineOutputBudgetAuto
        self.onlineMaximumOutputTokens = onlineMaximumOutputTokens
        self.accessRevisions = accessRevisions
        self.approvalMode = approvalMode.effectiveMode
        self.onlineReasoningEffort = onlineReasoningEffort
        self.deepSeekWebServiceID = deepSeekWebServiceID
    }
}

extension AgentRunRequestSnapshot {
    /// The input freezer rebuilds snapshots per request instruction; workflow children carry the
    /// same (conversation, userTurn) as their root but a different task text.
    func withText(
        _ text: String,
        maximumOutputTokens: Int? = nil,
        reasoningEnabled: Bool? = nil,
        toolsEnabled: Bool? = nil
    ) -> AgentRunRequestSnapshot {
        let resolvedToolsEnabled = toolsEnabled ?? self.toolsEnabled
        return AgentRunRequestSnapshot(
            conversationID: conversationID,
            userTurnID: userTurnID,
            text: text,
            imageRefs: imageRefs,
            messages: messages,
            systemPrompt: systemPrompt,
            memoryFacts: memoryFacts,
            activeSkill: activeSkill,
            model: model,
            variant: variant,
            weightsDirectory: weightsDirectory,
            thinkingEnabled: reasoningEnabled ?? thinkingEnabled,
            contextLength: contextLength,
            maxTokens: maximumOutputTokens ?? maxTokens,
            temperature: temperature,
            topP: topP,
            topK: topK,
            repetitionPenalty: repetitionPenalty,
            toolsEnabled: resolvedToolsEnabled,
            localToolNames: localToolNames,
            memorySeamAvailable: memorySeamAvailable,
            eventSeamAvailable: eventSeamAvailable,
            locationSeamAvailable: locationSeamAvailable,
            mcpToolDescriptors: mcpToolDescriptors,
            webSearchDestinations: webSearchDestinations,
            // Explicitly disabling tools also discards the conversation policy. Generator-only
            // suppression is separate: it must preserve the user's policy for delegated work.
            toolPolicy: resolvedToolsEnabled ? toolPolicy : nil,
            onlineModelEnabled: onlineModelEnabled,
            onlineModelID: onlineModelID,
            onlineServiceID: onlineServiceID,
            onlineConfigurationID: onlineConfigurationID,
            onlineReasoningEnabled: reasoningEnabled ?? onlineReasoningEnabled,
            onlineContextLength: onlineContextLength,
            onlineOutputBudgetAuto: maximumOutputTokens == nil && onlineOutputBudgetAuto,
            onlineMaximumOutputTokens: onlineMaximumOutputTokens,
            approvalMode: approvalMode,
            accessRevisions: accessRevisions,
            onlineReasoningEffort: onlineReasoningEffort,
            deepSeekWebServiceID: deepSeekWebServiceID,
            availableSkills: availableSkills,
            executionEnvironment: executionEnvironment
        )
    }
}

/// The input freezer rebuilds snapshots from Settings, which would otherwise lose the workflow's
/// inherited conversation tool policy. This registry lets the assembly's snapshot closure return the
/// workflow template (the conversation's exact policy — never force-enabled, spec §2/§14/§33) for
/// every run anchored to one `/workflow` message.
@MainActor
final class AppWorkflowSnapshotRegistry {
    static let shared = AppWorkflowSnapshotRegistry()
    private var templates: [String: AgentRunRequestSnapshot] = [:]

    func removeAll() { templates.removeAll() }

    func register(conversationID: UUID, userTurnID: UUID, template: AgentRunRequestSnapshot) {
        templates[key(conversationID, userTurnID)] = template
    }

    func template(conversationID: UUID, userTurnID: UUID) -> AgentRunRequestSnapshot? {
        templates[key(conversationID, userTurnID)]
    }

    func unregister(conversationID: UUID, userTurnID: UUID) {
        templates.removeValue(forKey: key(conversationID, userTurnID))
    }

    private func key(_ conversationID: UUID, _ userTurnID: UUID) -> String {
        "\(conversationID.uuidString):\(userTurnID.uuidString)"
    }
}

// MARK: - Shared frozen-input construction

/// Shared builder used by both the request builder (submission) and the input freezer (recovery).
/// Both paths produce the exact same immutable snapshot for one request.
struct AppFrozenInputBuilder: Sendable {
    let capabilityVersion: SemanticVersion

    /// App-owned delegation marker. Root runs carry it, while every workflow child removes it.
    /// This supplies the strict authority attenuation required by the subagent boundary without
    /// arbitrarily disabling a user-selected tool capability such as MCP or Memory.
    static let workflowDelegationCapability = try! AgentCapability(
        rawValue: "workflow.delegate"
    )

    /// Stable provider identity for the online Responses API provider. The request builder, the app
    /// assembly, and the provider itself MUST derive it the same way or resolution fails.
    static let onlineProviderID = "openai.responses"
    /// Stable variant identity for the exact accepted endpoint configuration. The digest is created
    /// by the app configuration box and is safe to persist in a model selection.
    static func onlineVariantID(configurationID: String) -> String {
        "responses.config.\(configurationID)"
    }

    /// Whether the snapshot requests the online provider. Both the toggle and a non-empty model id are
    /// required; the key itself is checked later at generation time (never frozen into the run).
    static func isOnline(snapshot: AgentRunRequestSnapshot) -> Bool {
        snapshot.onlineModelEnabled
            && snapshot.onlineModelID.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                ?? false
    }

    /// Stable provider identity for one exact (model, variant) registration. The request builder and
    /// the app assembly MUST derive it the same way or the runtime cannot resolve the pinned provider.
    static func providerID(model: LLMModel, variant: LLMVariant) throws -> AgentModelProviderID {
        let legacyID = legacyProviderID(model: model, variant: variant)
        let collision = model.variants.contains { sibling in
            sibling.id != variant.id && legacyProviderID(model: model, variant: sibling) == legacyID
        }
        // The full DeepSeek variant existed before fast mode and can be pinned by older runs.
        let isOriginalDeepSeek = DeepSeek41Checkpoint.expertCount(for: variant) == 6
        if (!collision || isOriginalDeepSeek), let legacy = try? AgentModelProviderID(legacyID) {
            return legacy
        }

        // Hash the exact identities before any case folding, filtering, or truncation.
        let identity = Data("\(model.id)\u{0}\(variant.id)".utf8)
        let digest = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        return try AgentModelProviderID("local.mobilellm-artifact-v2.\(digest)")
    }

    private static func legacyProviderID(model: LLMModel, variant: LLMVariant) -> String {
        String("local.mobilellm.\(model.id).\(variant.id.sanitizedProviderComponent)".prefix(120))
    }

    /// The exact selection pinned for a run: online when the snapshot opted in, otherwise the local
    /// registration. Recovery uses the same derivation so a frozen request re-resolves identically.
    func selection(snapshot: AgentRunRequestSnapshot) throws -> AgentModelSelection {
        if Self.isOnline(snapshot: snapshot) {
            guard let modelID = snapshot.onlineModelID,
                  let configurationID = snapshot.onlineConfigurationID
            else {
                throw AgentExecutionError.internalInvariant(
                    "online snapshot missing immutable configuration identity"
                )
            }
            return try AgentModelSelection(
                providerID: AgentModelProviderID(Self.onlineProviderID),
                modelID: AgentModelID(modelID.trimmingCharacters(in: .whitespacesAndNewlines)),
                variantID: AgentModelVariantID(Self.onlineVariantID(configurationID: configurationID)),
                capabilityVersion: capabilityVersion
            )
        }
        return try registration(snapshot: snapshot).selection
    }

    func registration(
        snapshot: AgentRunRequestSnapshot
    ) throws -> LocalModelRegistration {
        try LocalModelRegistration(
            providerID: try Self.providerID(model: snapshot.model, variant: snapshot.variant),
            capabilityVersion: capabilityVersion,
            model: snapshot.model,
            variant: snapshot.variant,
            weightsDirectory: snapshot.weightsDirectory
        )
    }

    /// Finite runtime output ceiling + wire budget mode for one frozen run.
    ///
    /// Automatic mode keeps a finite accounting ceiling while letting the provider use its
    /// normal generation limit. Local accounting uses the engine context window. Online
    /// accounting also respects the provider's declared output limit when available.
    private func outputBudget(
        snapshot: AgentRunRequestSnapshot,
        maximumContextTokens: UInt64
    ) -> (mode: AgentOutputBudgetMode, maximumOutputTokens: UInt64) {
        guard Self.isOnline(snapshot: snapshot) else {
            if snapshot.maxTokens <= 0 { return (.auto, maximumContextTokens) }
            return (.explicit, min(UInt64(snapshot.maxTokens), maximumContextTokens))
        }
        let serviceCap = snapshot.onlineMaximumOutputTokens
            .flatMap { $0 > 0 ? UInt64($0) : nil }
            ?? maximumContextTokens
        if snapshot.onlineOutputBudgetAuto {
            return (.auto, min(serviceCap, maximumContextTokens))
        }
        return (.explicit, min(UInt64(snapshot.maxTokens), serviceCap, maximumContextTokens))
    }

    func frozenInputs(
        snapshot: AgentRunRequestSnapshot,
        artifactReferences: [ArtifactReference],
        historyArtifacts: [UUID: [ArtifactReference]] = [:],
        suppressModelTools: Bool = false
    ) throws -> FrozenAgentRunInputs {
        let online = Self.isOnline(snapshot: snapshot)
        // Online providers report their own ceilings (200k context); clamping to a local checkpoint's
        // native context would silently shorten an online run the user asked to keep long.
        let effectiveContext = online
            ? UInt64(snapshot.onlineContextLength)
            : UInt64(ContextPolicy.effective(requested: snapshot.contextLength, model: snapshot.model, variant: snapshot.variant))
        let reservedOutputTokens = min(1_024, max(1, effectiveContext / 4))
        let maximumInputTokens = effectiveContext - min(effectiveContext, reservedOutputTokens)
        let contextBudget = try ContextTokenBudget(
            maximumContextTokens: effectiveContext,
            reservedOutputTokens: reservedOutputTokens,
            // Keep the normal schema allowance when it fits. A short on-device context can
            // only offer its input window; ContextCompiler accounts for required messages first.
            maximumToolSchemaTokens: min(online ? 16_384 : 4_096, maximumInputTokens)
        )
        // Online reasoning is an explicit per-service setting: `.enabled` lets the service run its own
        // thinking phase (the provider then omits the reasoning field), `.disabled` asks the service
        // to skip it for fast, deterministic replies.
        let localThinkingEnabled = snapshot.thinkingEnabled
            && snapshot.model.architecture.thinkingCapable
            && snapshot.model.architecture.reasoningStyle.canThink
        let thinkingMode: AgentModelThinkingMode = (online ? snapshot.onlineReasoningEnabled : localThinkingEnabled)
            ? .enabled : .disabled
        let outputBudget = outputBudget(snapshot: snapshot, maximumContextTokens: effectiveContext)
        let generationParameters = try AgentModelGenerationParameters(
            maximumOutputTokens: outputBudget.maximumOutputTokens,
            maximumContextTokens: effectiveContext,
            temperature: snapshot.temperature,
            topP: snapshot.topP,
            topK: snapshot.topK > 0 ? UInt32(snapshot.topK) : nil,
            repetitionPenalty: snapshot.repetitionPenalty,
            thinkingMode: thinkingMode,
            seed: nil,
            outputBudgetMode: outputBudget.mode,
            reasoningEffort: online ? snapshot.onlineReasoningEffort.flatMap { AgentModelReasoningEffort(rawValue: $0.rawValue) } : nil
        )

        let baseSystem = try BaseSystemContextSource(
            sourceID: "system.base",
            revision: "app.system.v1",
            content: snapshot.systemPrompt
        )
        let skills: [SkillInstructionContextSource]
        if let skill = snapshot.activeSkill {
            skills = [try SkillInstructionContextSource(
                skillID: skill.id.uuidString,
                version: "skill.v1",
                instructions: skill.instructions
            )]
        } else {
            skills = []
        }
        let memories = snapshot.memoryFacts.map {
            try? CanonicalEnglishMemoryContextSource(
                memoryID: $0.id,
                revision: String($0.revision),
                canonicalEnglishContent: $0.text
            )
        }.compactMap { $0 }
        let localDeepSeek = !online && DeepSeek41Checkpoint.matches(snapshot.variant)
        let conversation = try snapshot.messages.compactMap { message -> ConversationTurnContextSource? in
            guard message.role != .system else { return nil }
            let attachments = historyArtifacts[message.id] ?? []
            if localDeepSeek && (message.id == snapshot.userTurnID || (message.generationText.isEmpty && attachments.isEmpty)) {
                return nil
            }
            let role: ConversationContextRole = message.role == .user ? .user : .assistant
            return try ConversationTurnContextSource(
                messageID: MessageID(rawValue: message.id),
                revision: "message.v1",
                role: role,
                content: message.generationText,
                attachments: attachments
            )
        }
        let currentUser = try CurrentUserContextSource(
            userTurnID: UserTurnID(rawValue: snapshot.userTurnID),
            revision: "turn.v1",
            content: snapshot.text,
            attachments: artifactReferences
        )

        let localTools = snapshot.localToolNames
        let toolCatalog = try AppToolCatalog.catalog(
            enabledToolNames: snapshot.toolsEnabled ? localTools : [],
            memoryAvailable: snapshot.memorySeamAvailable,
            eventSeamAvailable: snapshot.eventSeamAvailable,
            locationSeamAvailable: snapshot.locationSeamAvailable,
            mcpDescriptors: snapshot.toolsEnabled ? snapshot.mcpToolDescriptors : [],
            deepSeekWebServiceID: snapshot.deepSeekWebServiceID,
            sandboxConnection: snapshot.toolsEnabled ? snapshot.executionEnvironment : nil
        )
        let configuredPolicy = snapshot.toolPolicy
        var pinnedTools = configuredPolicy?.pinnedToolIDs ?? []
        if localDeepSeek && !Self.deepSeekNeedsWeb(snapshot.text, history: snapshot.messages, excluding: snapshot.userTurnID) {
            // iPhone's global template pins browser tools whenever search is enabled.
            // Keep their availability, but avoid adding both schemas to ordinary replies.
            let webNames = Set(AppSettings.publicWebSearchToolIDs.map(\.rawValue))
            pinnedTools.removeAll { $0.providerID == "builtin" && webNames.contains($0.name) }
        }
        let allowedTools = configuredPolicy?.allowedToolIDs ?? toolCatalog.descriptors.map(\.id.logicalID)
        #if os(iOS)
        if !snapshot.webSearchDestinations.isEmpty,
           !localDeepSeek || Self.deepSeekNeedsWeb(snapshot.text, history: snapshot.messages, excluding: snapshot.userTurnID) {
            PhoneWebToolPolicy.pinWebTools(in: &pinnedTools, available: toolCatalog.descriptors.map(\.id.logicalID),
                                           allowed: allowedTools)
        }
        #endif
        let policy = try ConversationToolPolicy(
            masterEnabled: configuredPolicy?.masterEnabled ?? snapshot.toolsEnabled,
            allowedToolIDs: allowedTools,
            pinnedToolIDs: pinnedTools,
            selectionPolicyVersion: max(configuredPolicy?.selectionPolicyVersion ?? 1,
                                        DeterministicToolSelector.memoryIntentPolicyVersion),
            materializedFromGlobalTemplate: configuredPolicy?.materializedFromGlobalTemplate ?? false
        )
        // Allowed tools are the conversation's user-selected authority ceiling, not a command to
        // advertise all of them on every pass. Keep local prompts compact and let the deterministic
        // selector rank relevance; online models get a wider, still-bounded relevant subset.
        let contextPolicyVersion: UInt32 = if !online && effectiveContext <= 2_048 {
            4
        } else if localDeepSeek {
            FrozenAgentRunInputs.compactChatContextPolicyVersion
        } else {
            2
        }
        return try FrozenAgentRunInputs(
            modelSelection: try selection(snapshot: snapshot),
            generationParameters: generationParameters,
            contextBudget: contextBudget,
            baseSystem: baseSystem,
            skills: skills,
            memories: memories,
            conversation: conversation,
            currentUser: currentUser,
            toolCatalog: toolCatalog,
            toolPolicy: policy,
            // The app can execute network reads, app-local memory, and unknownExternal operations
            // behind exact-approval receipts (web/MCP).
            availableToolCapabilities: AgentCapabilitySet([
                .networkRead, .localRead, .localWrite, .unknownExternal,
            ] + (snapshot.executionEnvironment != nil && snapshot.toolsEnabled ? [.codeExecution] : [])),
            activeSkillToolHints: [],
            explicitlyRequestedToolIDs: toolCatalog.descriptors.filter {
                $0.id.logicalID.providerID == "sandbox" && policy.allowedToolIDs.contains($0.id.logicalID)
            }.map(\.id.logicalID),
            maximumAdvertisedTools: online ? 16 : 8,
            contextPolicyVersion: contextPolicyVersion,
            approvalPolicyVersion: 1,
            suppressModelTools: suppressModelTools
        )
    }

    static func deepSeekNeedsWeb(_ text: String, history: [Message], excluding currentTurnID: UUID) -> Bool {
        if NativeBrowserIntent.isRequested(text) { return true }
        let followsUp = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .range(of: #"(?i)^(?:继续|再查|再搜|查一下来源|also\b|continue\b|what about\b|more sources\b)"#,
                   options: .regularExpression) != nil
        return followsUp && history.last(where: { $0.role == .user && $0.id != currentTurnID })
            .map { NativeBrowserIntent.isRequested($0.answer) } == true
    }

    #if os(iOS)
    /// iPhone runs search like the Mac's OpenCode agent: several searches and page reads before answering
    /// (three tool calls were not enough for search + read + a second read).
    static let modelAttemptLimit: UInt64 = 16
    static let toolInvocationLimit: UInt64 = 12
    #else
    static let modelAttemptLimit: UInt64 = 6
    static let toolInvocationLimit: UInt64 = 3
    #endif

    func request(
        snapshot: AgentRunRequestSnapshot,
        artifactReferences: [ArtifactReference],
        responseMessageID: UUID? = nil,
        sandboxWorkspaceID: SandboxWorkspaceHandleID? = nil
    ) throws -> AgentRequest {
        let selection = try selection(snapshot: snapshot)
        let online = Self.isOnline(snapshot: snapshot)
        let runID = AgentRunID(rawValue: UUID())
        let effectiveContext = online
            ? UInt64(snapshot.onlineContextLength)
            : UInt64(ContextPolicy.effective(requested: snapshot.contextLength, model: snapshot.model, variant: snapshot.variant))
        let minimumPeakMemory: UInt64 = 2_147_483_648
        let peakMemory: UInt64
        if online || snapshot.variant.isSystemProvided {
            peakMemory = minimumPeakMemory
        } else {
            // The local engine meters whole-process peak. Reserve weights, runtime overhead,
            // KV cache and process headroom, bounded by the existing device memory ceiling.
            let projected = snapshot.variant.totalOnDiskBytes + snapshot.variant.backend.runtimeOverheadBytes
                + snapshot.model.architecture.attention.kvBytes(tokens: Int(effectiveContext)) + 536_870_912
            let deviceLimit = LLMMemoryGovernor.residentCeilingBytes(for: .current)
            peakMemory = max(minimumPeakMemory, UInt64(max(0, min(projected, deviceLimit))))
        }
        // Local inference can spend time both prefilling context and reading weights for each token.
        // Scale the measured-time reservation with the engine window rather than a short model timeout.
        let (localRunTime, timeOverflow) = effectiveContext.multipliedReportingOverflow(by: 4_000)
        guard !timeOverflow else { throw AgentContractError.arithmeticOverflow(dimension: .activeMilliseconds) }
        let budget = try AgentBudget.firstReleaseDefaults(
            contextTokensPerAttempt: effectiveContext,
            outputTokens: outputBudget(snapshot: snapshot, maximumContextTokens: effectiveContext).maximumOutputTokens,
            peakMemoryBytes: peakMemory,
            activeMilliseconds: online ? 15 * 60 * 1_000 : max(15 * 60 * 1_000, localRunTime),
            modelAttempts: Self.modelAttemptLimit,
            toolInvocations: Self.toolInvocationLimit
        )
        var ceilingCapabilities = AgentCapabilitySet([
            .networkRead, .localRead, .localWrite, .unknownExternal,
            Self.workflowDelegationCapability,
        ])
        var ceilingDestinations = snapshot.webSearchDestinations
        if snapshot.memorySeamAvailable {
            ceilingDestinations.append(try ExternalDestination(
                kind: .privateDataStore,
                normalizedIdentity: "mobilellm.memory"
            ))
        }
        var ceilingDataCategories = [
            try AgentDataCategory(rawValue: "web.search"),
            try AgentDataCategory(rawValue: "user.memory"),
            try AgentDataCategory(rawValue: "mcp.call"),
        ]
        if online, let modelID = snapshot.onlineModelID {
            // The online model is data egress (spec §15.1): the run ceiling must grant exactly the
            // destination the Responses provider's prepared plan names, or approval fails closed.
            ceilingCapabilities = AgentCapabilitySet([
                .externalCommunication, .networkRead, .localRead, .localWrite, .unknownExternal,
                Self.workflowDelegationCapability,
            ])
            ceilingDestinations.append(try ExternalDestination(
                kind: .modelProvider,
                normalizedIdentity: "\(AppFrozenInputBuilder.onlineProviderID):"
                    + "\(snapshot.onlineServiceID ?? ResponsesAPIConfiguration.defaultServiceID):"
                    + "\(modelID.trimmingCharacters(in: .whitespacesAndNewlines))"
            ))
            ceilingDataCategories.append(try AgentDataCategory(rawValue: "model.inference"))
        }
        let enabledTools = Set(snapshot.localToolNames)
        let baidu = try? AppWebSearchToolAdapter.baiduDestination()
        let paidSearch = enabledTools.contains("web_search") && baidu.map(snapshot.webSearchDestinations.contains) == true
        let paidService = snapshot.deepSeekWebServiceID != nil &&
            !enabledTools.isDisjoint(with: ["web_search", "fetch_webpage"])
        if snapshot.toolsEnabled && (paidSearch || paidService) {
            ceilingDataCategories.append(try AgentDataCategory(rawValue: "web.search.billable"))
        }
        if enabledTools.contains("wikipedia") {
            ceilingDestinations.append(contentsOf: try ["en", "zh"].map {
                try AppWikipediaToolAdapter.destination(lang: $0)
            })
            ceilingDataCategories.append(try AgentDataCategory(rawValue: "web.wikipedia"))
        }
        if enabledTools.contains("fetch_webpage") || enabledTools.contains("web_fetch") {
            // The webpage reader reads user-supplied links: any public https host, enforced by the
            // tool's SSRF guards inside the boundary. http is never covered by this wildcard.
            if snapshot.deepSeekWebServiceID != nil {
                let destination = try AppDeepSeekWebToolAdapter.destination()
                if !ceilingDestinations.contains(destination) { ceilingDestinations.append(destination) }
            } else {
                ceilingDestinations.append(try ExternalDestination(
                    kind: .networkEndpoint,
                    normalizedIdentity: ExternalDestination.anyHTTPSNetworkEndpoint
                ))
            }
            ceilingDataCategories.append(try AgentDataCategory(rawValue: "web.page"))
        }
        if snapshot.eventSeamAvailable {
            if enabledTools.contains("create_calendar_event")
                || enabledTools.contains("list_calendar_events")
            {
                ceilingDestinations.append(try ExternalDestination(
                    kind: .privateDataStore,
                    normalizedIdentity: "mobilellm.calendar"
                ))
                ceilingDataCategories.append(try AgentDataCategory(rawValue: "user.calendar"))
            }
            if enabledTools.contains("create_reminder") {
                ceilingDestinations.append(try ExternalDestination(
                    kind: .privateDataStore,
                    normalizedIdentity: "mobilellm.reminders"
                ))
                ceilingDataCategories.append(try AgentDataCategory(rawValue: "user.reminders"))
            }
        }
        if snapshot.locationSeamAvailable, enabledTools.contains("current_location") {
            ceilingDestinations.append(try ExternalDestination(
                kind: .privateDataStore,
                normalizedIdentity: "mobilellm.location"
            ))
            ceilingDataCategories.append(try AgentDataCategory(rawValue: "user.location"))
        }
        for descriptor in snapshot.mcpToolDescriptors {
            let providerID = descriptor.id.logicalID.providerID
            let prefix = "mcp."
            guard providerID.hasPrefix(prefix),
                  let stableID = UUID(uuidString: String(providerID.dropFirst(prefix.count)))
            else { continue }
            ceilingDestinations.append(try ExternalDestination(
                kind: .mcpServer,
                normalizedIdentity: stableID.uuidString
            ))
        }
        var workspaceIDs: [SandboxWorkspaceHandleID] = []
        if snapshot.toolsEnabled, let environment = snapshot.executionEnvironment {
            ceilingCapabilities = AgentCapabilitySet(ceilingCapabilities.values + [.codeExecution])
            ceilingDestinations += [environment.destination] + environment.networkDestinations
            ceilingDataCategories.append(OpenSandboxConnection.dataCategory)
            workspaceIDs = [sandboxWorkspaceID ?? SandboxWorkspaceHandleID(rawValue: snapshot.conversationID)]
        }
        let ceilingAuthority = try AgentAuthorityScope(
            capabilities: ceilingCapabilities,
            destinations: ceilingDestinations,
            dataCategories: ceilingDataCategories,
            workspaceIDs: workspaceIDs
        )
        return try AgentRequest(
            id: AgentRequestID(rawValue: UUID()),
            runID: runID,
            conversationID: ConversationID(rawValue: snapshot.conversationID),
            userTurnID: UserTurnID(rawValue: snapshot.userTurnID),
            role: "assistant",
            instruction: snapshot.text,
            outputRequirement: .text,
            modelPolicy: AgentModelPolicy(
                localOnly: !online,
                allowedSelections: [selection],
                strategy: .pinned,
                requiredCapabilities: AgentModelCapabilitySet([])
            ),
            // The run ceiling enumerates every bounded destination the app may call (web engines,
            // app-owned memory, explicitly discovered MCP servers) and grants the matching
            // capabilities, so step plans validate against it exactly.
            capabilityCeiling: RunCapabilityCeiling(authority: ceilingAuthority),
            budget: budget,
            artifactReferences: artifactReferences,
            labels: try snapshot.accessRevisions.map { try AgentRequestLabel(key: $0.key, value: $0.value) },
            provenance: AgentRequestProvenance(
                source: .user,
                sourceMessageID: MessageID(rawValue: snapshot.userTurnID),
                responseMessageID: responseMessageID.map(MessageID.init(rawValue:))
            ),
            approvalMode: snapshot.approvalMode
        )
    }
}


private extension String {
    /// Lowercase namespace-safe component derived from a repo id.
    var sanitizedProviderComponent: String {
        lowercased()
            .filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
            .replacingOccurrences(of: "..", with: ".")
    }
}
