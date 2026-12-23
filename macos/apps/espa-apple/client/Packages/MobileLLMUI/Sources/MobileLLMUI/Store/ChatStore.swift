// SPDX-License-Identifier: MIT

import AppUI
import Foundation
import CryptoKit
import Observation
import AppRuntime
import DAPACore
import LLMCore
import AgentContracts
import AgentRuntime
#if os(iOS)
import UIKit
#endif

/// Everything `send()` mutates before an attachment reaches disk. Keeping this snapshot small and
/// explicit lets the asynchronous write path restore the composer + conversation without rolling back
/// unrelated edits such as pinning or other conversation metadata.
private struct AttachmentSendRollback: Sendable {
    let conversationID: UUID
    let userID: UUID
    var assistantID: UUID?
    let text: String
    let replyQuote: MessageReplyQuote?
    let stagedImages: [PendingImage]
    let documents: [ChatDocument]
    let originalTitle: String
    let originalModelID: String
    let originalVariantID: String
    let originalUpdatedAt: Date
    var provisionalTitle: String? = nil
    var provisionalModelID: String? = nil
    var provisionalVariantID: String? = nil
    var provisionalUpdatedAt: Date? = nil

    func accepting(assistantID: UUID, conversation: Conversation) -> Self {
        var copy = self
        copy.assistantID = assistantID
        copy.provisionalTitle = conversation.title
        copy.provisionalModelID = conversation.modelID
        copy.provisionalVariantID = conversation.variantID
        copy.provisionalUpdatedAt = conversation.updatedAt
        return copy
    }
}

private struct HostHistoryReplacement {
    let start: Int
    let previousMessages: [Message]
    let updatedAt: Date
    let droppedAttachmentsFrom: Int
}

struct NativeWebSearchSelection: Equatable {
    enum Model: Equatable {
        case host(workspaceID: String, modelID: String)
        case local(modelID: String, variantID: String)
    }

    let revision: UInt64
    let conversationID: UUID?
    let model: Model
    let draft: String
    let suggestedQuery: String
}

enum NativeWebSearchError: LocalizedError {
    case invalidQuery, selectionChanged, unavailable, noSources, contextTooSmall
    case noNewsInDateRange(String), noVerifiedSourcesForDay(String)
    case pageUnavailable(String, String?)

    var errorDescription: String? {
        switch self {
        case .invalidQuery: "请输入简短的网页检索词。"
        case .selectionChanged: "聊天、草稿或模型已更改。请重新确认搜索。"
        case .unavailable: "网页搜索暂时不可用，请检查网络后重试。"
        case .noSources: "网页搜索没有返回可用来源。"
        case .noNewsInDateRange(let dates): "暂未查到发布日期可核对、且符合 \(dates) 的新闻。"
        case .noVerifiedSourcesForDay(let day): "找到的来源无法核实 \(day) 的信息，暂时无法给出当日结果。"
        case .contextTooSmall: "所选模型的上下文放不下网页来源。请缩短问题或新建聊天后重试。"
        case .pageUnavailable(let host, let reason):
            "本机未能读取 \(host) 的网页正文。" + (reason.map { " \($0)" } ?? " 页面可能需要登录或验证。")
        }
    }
}

/// The @MainActor UI state owner (DESIGN §2.3). Holds the conversation mirror + the live streaming
/// state, talks to the `LLMEngine` actor over an `AsyncThrowingStream`, and autosaves through
/// `ConversationStore`. Only the small streaming strings mutate per token, so the message list never
/// churns mid-stream.
@MainActor
@Observable
public final class ChatStore {

    /// A reasoning-only EOS or token limit earns one answer completion attempt, not another full generation
    /// budget. Some weak reasoning models ignore `thinking=false`; this cap keeps the fallback genuinely
    /// bounded even when those discarded reasoning tokens continue until the engine's token limit.
    private static let answerRecoveryMaxTokens = 384

    public let nativeWorkspace: NativeChatWorkspace
    let replySpeech = BotReplySpeech()
    let replyNotifications = BotReplyNotifications()
    private var drafts: [UUID?: String] = [:]
    private var replyTargets: [UUID: UUID] = [:]
    @ObservationIgnored private var restoringComposer = false
    @ObservationIgnored private var editedComposerScopes: Set<UUID?> = []
    @ObservationIgnored private var pendingComposerSends: [UUID: ConversationDraft] = [:]
    @ObservationIgnored private var composerChanges: Set<UUID?> = []
    @ObservationIgnored private var composerWriteTask: Task<Void, Never>?
    @ObservationIgnored private var failedComposerWrites: Set<UUID?> = []
    @ObservationIgnored private var composerFailureBannerID: UUID?
    private(set) var restoredDraftConversationID: UUID?
    @ObservationIgnored private var visibleChatWindows: Set<UUID> = []
    @ObservationIgnored private var markedUnreadDuringVisit = false
    private(set) var unreadVisit: NativeUnreadVisit?
    private var stagedAttachments: [UUID?: [PendingImage]] = [:]
    private var stagedDocuments: [UUID?: [ChatDocument]] = [:]
    private var remoteMessageID: UUID?
    @ObservationIgnored private var cancelCurrentMacRun: (@MainActor (UUID) async throws -> Bool?)?
    @ObservationIgnored private var drainingCancelledRun: UUID?
    @ObservationIgnored private var macRunStop: MacRunStop?
    private var macRunWebAccess: MacRunWebAccess?
    @ObservationIgnored private var activeProjectConversation: UUID?
    @ObservationIgnored private var activeWebScope: (workspace: String, mode: ESPAMode, run: Bool, parallel: Bool, multiSource: Bool, botPolicy: Bool, mail: NativeChatMail?, task: NativeChatTaskScope?)?
    @ObservationIgnored private var restoreWebAtLaunch: Bool
    private let restoreParallelAtLaunch: Bool
    private let restoreMultiSourceAtLaunch: Bool
    @ObservationIgnored private var revokingDetachedRuns: Set<UUID> = []
    private var webSearchRevision: UInt64 = 0
    @ObservationIgnored private var webSearchInFlight = false
    @ObservationIgnored private var webSearchGenerationID: UUID?
    @ObservationIgnored var searchPublicWebOnDevice: @MainActor (String) async throws -> NativeWebSearchEvidence = PhoneWebSearch.research
    @ObservationIgnored var publicSearchTimeout: Duration = .seconds(45)
    @ObservationIgnored var publicSearchAnswerTimeout: Duration = .seconds(30)
    @ObservationIgnored var localSearchAnswerTimeout: Duration = .seconds(180)
    private(set) var browserAgent: NativeBrowserAgent?
    private(set) var hostBrowserConversationID: UUID?
    private(set) var hostBrowserFrames: [NativeBrowserFrame] = []
    public var hostBrowserFrameCount: Int { hostBrowserFrames.count }
    @ObservationIgnored private var pendingHostAttachmentWrite: UUID?
    private var botHistoryMutationIDs: Set<UUID> = []
    @ObservationIgnored private var imagesBeingSaved: [UUID: Data] = [:]
    private var lastTransferCheckpoint: (id: UUID, time: Date, state: ChatTransferRecord.State)?

    // MARK: - Published state

    /// The in-memory mirror of live conversations, newest first (pinned on top).
    public internal(set) var conversations: [Conversation] = []
    public var mailAccountID: String? {
        get { nativeWorkspace.selectedWebmailID }
        set {
            guard nativeWorkspace.selectedWebmailID != newValue else { return }
            nativeWorkspace.selectedWebmailID = newValue
            retireMailCards(selectionChanged: true)
        }
    }
    @ObservationIgnored public private(set) var mailLoginEpoch: UInt64 = 0

    public private(set) var workspaceMode: ESPAMode
    @ObservationIgnored private var lastThread: [ESPAMode: UUID] = [:]
    public var modeConversations: [Conversation] {
        conversations.filter { $0.resolvedMode == workspaceMode }
    }

    public private(set) var chatWebEnabled = false
    // Freeze the exact disclosure the user enabled. A refreshed catalog cannot widen a live grant.
    private var chatMultiSourceConsent = false
    private var chatParallelConsent = false
    var supportsChatMultiSource: Bool {
        supportsMacRunWeb && nativeWorkspace.supportsMacMultiSourceSearch && (!chatWebEnabled || chatMultiSourceConsent)
    }
    var supportsChatParallelSearch: Bool {
        supportsChatMultiSource && nativeWorkspace.supportsMacParallelSearch && (!chatWebEnabled || chatParallelConsent)
    }
    var workApprovalMode = "ask"

    func setChatWeb(_ enabled: Bool) {
        guard workspaceMode == .chat else { return }
        if enabled && !chatWebEnabled {
            chatMultiSourceConsent = supportsChatMultiSource
            chatParallelConsent = supportsChatParallelSearch
        }
        chatWebEnabled = enabled && supportsMacRunWeb && offersMacRunWebControl
        if !chatWebEnabled { revokeMacRunWeb() }
    }

    public func switchMode(_ mode: ESPAMode) {
        guard mode != workspaceMode, !isStreaming, !conversationEraseInProgress else { return }
        if activeID == nil, !composerRecord(in: nil).isEmpty || !pendingImages.isEmpty {
            guard newConversation() != nil else { return }
        }
        if let activeID { lastThread[workspaceMode] = activeID }
        chatWebEnabled = false
        workspaceMode = mode
        if let id = lastThread[mode], conversation(id: id)?.resolvedMode == mode {
            select(id)
        } else {
            newConversation()
        }
    }

    public var activeID: UUID? {
        didSet {
            // Every navigation path — row selection, back, delete fallback, Undo, erase — invalidates the
            // previous conversation's asynchronous model restore. Keeping this at the state boundary avoids
            // one forgotten assignment letting a slow native load switch models after the user moved on.
            if activeID != oldValue {
                if let activeID, let selected = conversation(id: activeID) {
                    if selected.resolvedMode != workspaceMode { chatWebEnabled = false }
                    workspaceMode = selected.resolvedMode
                }
                // The Mac approval sheet is window-wide. Retire a mail card before changing threads.
                if oldValue != nil {
                    nativeWorkspace.selectedWebmailID = nil
                    cancelMailLogin()
                }
                if activeWebScope?.task != nil { macRunWebAccess?.changedMailChoice = true }
                if activeWebScope?.mail != nil || macRunWebAccess?.clarifiedMail != nil || macRunWebAccess?.reviewingMail == true {
                    macRunWebAccess?.revoke()
                }
                if let oldValue, let index = conversations.firstIndex(where: { $0.id == oldValue }),
                   let message = conversations[index].messages.lastIndex(where: { $0.pendingMacChatRun == true }),
                   conversations[index].messages[message].pendingMail == true,
                   conversations[index].messages[message].pendingMacWebEnabled == true {
                    revokePendingWeb(conversation: index, message: message)
                }
                cloudFileReview = nil
                webSearchRevision &+= 1
                cancelModelRestore?()
                replySpeech.stop()
                unreadVisit = nil
                markedUnreadDuringVisit = false
                drafts[oldValue] = draft.isEmpty ? nil : draft
                stagedAttachments[oldValue] = pendingImages.isEmpty ? nil : pendingImages
                stagedDocuments[oldValue] = pendingDocuments.isEmpty ? nil : pendingDocuments
                restoreComposerText(drafts.removeValue(forKey: activeID) ?? "")
                pendingImages = stagedAttachments.removeValue(forKey: activeID) ?? []
                pendingDocuments = stagedDocuments.removeValue(forKey: activeID) ?? []
                settings.lastComposerConversationID = activeID
            }
        }
    }
    public var draft: String = "" {
        didSet {
            if draft != oldValue {
                webSearchRevision &+= 1
                if !restoringComposer { composerChanged(in: activeID) }
            }
        }
    }
    var replyQuote: MessageReplyQuote? {
        guard let activeID, let sourceID = replyTargets[activeID], sourceID != streamingMessageID,
              let source = activeConversation?.messages.first(where: { $0.id == sourceID }) else { return nil }
        return MessageReplyQuote(source)
    }

    @discardableResult
    func stageReply(to location: NativeChatMessageLocation) -> Bool {
        guard !conversationEraseInProgress, location.conversationID == activeID,
              location.messageID != streamingMessageID,
              let source = activeConversation?.messages.first(where: { $0.id == location.messageID }),
              MessageReplyQuote(source) != nil else { return false }
        replyTargets[location.conversationID] = source.id
        composerChanged(in: location.conversationID)
        return true
    }

    func clearReplyQuote() {
        if let activeID, replyTargets.removeValue(forKey: activeID) != nil {
            composerChanged(in: activeID)
        }
    }

    private func restoreComposerText(_ text: String) {
        restoringComposer = true
        draft = text
        restoringComposer = false
    }

    private func composerRecord(in id: UUID?) -> ConversationDraft {
        let documents = id == activeID ? pendingDocuments : stagedDocuments[id] ?? []
        return ConversationDraft(conversationID: id, text: id == activeID ? draft : drafts[id] ?? "",
                                 replyMessageID: id.flatMap { replyTargets[$0] },
                                 documents: documents.isEmpty ? nil : documents)
    }

    private func composerChanged(in id: UUID?) {
        guard !conversationEraseInProgress else { return }
        editedComposerScopes.insert(id)
        composerChanges.insert(id)
        scheduleComposerWrite()
    }

    func beginPhoneRequest(_ request: NativeWorkbenchComposerDraft) -> UUID? {
        guard acceptingNewActions, let id = request.sourceConversationID ?? activeID ?? newConversation()?.id,
              let i = conversations.firstIndex(where: { $0.id == id }) else { return nil }
        if conversations[i].messages.contains(where: { $0.id == request.id }) { return id }
        let user = Message(role: .user, answer: request.text)
        if conversations[i].messages.isEmpty { conversations[i].title = String(request.text.prefix(48)) }
        conversations[i].messages.append(user)
        var status = "已收到请求，正在整理要调用的工具。"
        if let action = request.accountTask, !request.fromShortcut {
            let provisional = PhoneTaskReview(text: request.text, action: action.rawValue, preparedAt: .now, plan: nil)
            status += "\n\n从原文识别到的任务：\n" + provisional.summary
        }
        conversations[i].messages.append(Message(id: request.id, role: .assistant, answer: status, parentID: user.id))
        conversations[i].updatedAt = .now
        persist(conversations[i])
        return id
    }

    func recordPhonePlan(_ review: PhoneTaskReview, conversation: UUID, message: UUID, model: String?) {
        guard let i = conversations.firstIndex(where: { $0.id == conversation }),
              let j = conversations[i].messages.firstIndex(where: { $0.id == message }) else { return }
        conversations[i].messages[j].phoneReview = review
        let source = model.map { $0 + " 已返回工具计划。" } ?? "已按原文整理待办。"
        conversations[i].messages[j].answer = source + "\n\n" + review.summary
        conversations[i].updatedAt = .now
        persist(conversations[i])
    }

    func recordPhoneEvent(conversation: UUID, message: UUID, status: String, tool: String? = nil,
                          arguments: String = "", result: String? = nil, lock: Bool = false) {
        guard let i = conversations.firstIndex(where: { $0.id == conversation }),
              let j = conversations[i].messages.firstIndex(where: { $0.id == message }) else { return }
        var turn = conversations[i].messages[j]
        if let tool {
            var runs = turn.toolRuns ?? []
            if let last = runs.lastIndex(where: { $0.name == tool && $0.result == nil }), let result {
                runs[last].result = result
            } else { runs.append(ToolRun(name: tool, arguments: arguments, result: result)) }
            turn.toolRuns = runs
        }
        if lock || (tool != nil && result != nil) { turn.phoneReview?.canOpen = !lock }
        if !status.isEmpty, !turn.answer.hasSuffix(status) { turn.answer += "\n\n" + status }
        conversations[i].messages[j] = turn
        conversations[i].updatedAt = .now
        persist(conversations[i])
    }

    public func clearSubmittedAccountDraft(_ request: NativeWorkbenchComposerDraft) {
        guard !request.fromShortcut else { return }
        let source = request.sourceConversationID ?? (draft == request.originalText ? activeID : nil)
        guard source == nil || conversations.contains(where: { $0.id == source }),
              composerRecord(in: source).text == request.originalText else { return }
        if source == activeID { draft = "" }
        else {
            drafts[source] = nil
            composerChanged(in: source)
        }
    }

    private func scheduleComposerWrite() {
        guard composerWriteTask == nil, !conversationEraseInProgress else { return }
        let epoch = persistenceEpoch
        composerWriteTask = Task { @MainActor [weak self] in
            await self?.writeComposerChanges(epoch: epoch)
        }
    }

    private func writeComposerChanges(epoch: UInt64) async {
        defer { composerWriteTask = nil }
        while persistenceEpoch == epoch, !conversationEraseInProgress, !composerChanges.isEmpty {
            let scopes = composerChanges
            composerChanges.removeAll()
            let changes = scopes.map(draftChange(in:))
            do {
                try await store.saveDraftChanges(changes)
                failedComposerWrites.subtract(scopes)
            } catch {
                guard persistenceEpoch == epoch, !conversationEraseInProgress else { return }
                failedComposerWrites.formUnion(scopes)
                if composerFailureBannerID == nil || banner?.id != composerFailureBannerID {
                    let toast = Toast(interfaceText("草稿未能保存。"), kind: .error, actionTitle: interfaceText("重试"), autoDismiss: nil)
                    composerFailureBannerID = toast.id
                    showToast(toast, action: { [weak self] in
                        guard let self else { return }
                        self.composerChanges.formUnion(self.failedComposerWrites)
                        self.scheduleComposerWrite()
                        self.retryPersist()
                    })
                }
            }
        }
    }

    private func draftChange(in id: UUID?) -> ConversationDraftChange {
        let unsent = composerRecord(in: id)
        let record = unsent.isEmpty ? id.flatMap { pendingComposerSends[$0] } : unsent
        return ConversationDraftChange(conversationID: id, draft: record)
    }

    public func flushComposerDrafts() async {
        await composerWriteTask?.value
    }

    public func flushForTermination() async {
        await persistenceTail?.value
        await flushComposerDrafts()
    }

    private func consumeComposerDraft(conversationID: UUID, userMessageID: UUID) {
        var record = composerRecord(in: conversationID)
        if !record.isEmpty {
            record.submittedUserMessageID = userMessageID
            pendingComposerSends[conversationID] = record
        }
        restoreComposerText("")
        pendingDocuments.removeAll()
        replyTargets[conversationID] = nil
        composerChanged(in: conversationID)
    }

    func replyAuthor(_ quote: MessageReplyQuote, in conversation: Conversation) -> String {
        quote.author(botName: nativeWorkspace.bot(for: conversation)?.name ?? conversation.botName)
    }
    /// Live in-flight turn; `nil` when idle.
    public private(set) var streaming: StreamingState?
    /// The id of the assistant message currently streaming, published separately from `streaming` so the
    /// thread list can decide *which* row is live WITHOUT re-reading the per-token `streaming` struct —
    /// only this leaf changes at start/stop, so the whole `ForEach` no longer re-diffs on every token.
    public private(set) var streamingMessageID: UUID? {
        didSet {
            if streamingMessageID == nil {
                webSearchGenerationID = nil
                macRunWebAccess = nil
                activeWebScope = nil
                activeProjectConversation = nil
                macRunStop = nil
            }
            guard streamingMessageID == nil, deferredLocalModelRestore else { return }
            deferredLocalModelRestore = false
            restoreConversationModelIfNeeded()
        }
    }
    @ObservationIgnored private var deferredLocalModelRestore = false
    /// The model the engine is loaded with (kept in sync with `ModelManager.active` at the app shell).
    /// An EMPTY active conversation reseeds its remembered model to follow the switch — its record was
    /// only ever a placeholder, and leaving the stale seed made a relaunch "forget" the model you had
    /// switched to before saying anything.
    public var activeModel: LoadedModel? {
        didSet {
            if activeModel?.model.id != oldValue?.model.id || activeModel?.variant.id != oldValue?.variant.id {
                webSearchRevision &+= 1
            }
            guard !suppressEmptyConversationReseed, !settings.usesMacLumiForLocalChat else { return }
            guard let m = activeModel, let i = conversations.firstIndex(where: { $0.id == activeID }),
                  conversations[i].messages.isEmpty, conversations[i].hostModel == nil, conversations[i].botID == nil,
                  conversations[i].modelID != m.model.id || conversations[i].variantID != m.variant.id
            else { return }
            conversations[i].modelID = m.model.id
            conversations[i].variantID = m.variant.id
            persist(conversations[i])
        }
    }
    /// The composer's per-thread thinking toggle (seeded from Settings' default).
    public var thinkingEnabled: Bool
    /// Dictation language passthrough (the composer owns the mic UI but not AppSettings).
    public var dictationLocale: String? {
        get { settings.dictationLocale }
        set { settings.dictationLocale = newValue }
    }
    /// Tools passthrough — the composer shows and flips the same switch Settings owns, because a tool
    /// state you can't SEE from the chat reads as "tools don't work" (applies from the next send).
    public var toolsEnabled: Bool {
        get { settings.toolsEnabled }
        set { settings.toolsEnabled = newValue }
    }
    public private(set) var banner: Toast?
    /// Images staged in the composer for the next send — already downscaled + JPEG-re-encoded (never the
    /// raw 48 MP original). Capped at `maxAttachments`; cleared when the turn is sent. Held in memory
    /// only until send stamps them onto the user turn + writes them to disk.
    public private(set) var pendingImages: [PendingImage] = []
    private(set) var pendingDocuments: [ChatDocument] = []

    struct CloudFileReview: Identifiable {
        let id = UUID()
        let destination: String
        let documentCount: Int
        let unchecked: Int
        let expires = ContinuousClock.now + .seconds(300)
        fileprivate let resume: @MainActor () -> Void
    }

    var cloudFileReview: CloudFileReview?

    func confirmCloudFiles(_ id: UUID) {
        guard let review = cloudFileReview, review.id == id else { return }
        cloudFileReview = nil
        guard review.expires > .now, acceptingNewActions else { return }
        review.resume()
    }

    // Keep the single use decision on this synchronous call stack, never in the conversation or journal.
    private func reviewCloudFiles(_ messages: [Message], confirmed: Bool,
                                  resume: @escaping @MainActor (ChatStore) -> Void) -> Bool {
        guard !usesHost, isOnlineActive else { return true }
        guard agentRuns != nil else {
            showToast(Toast(interfaceText("隐私保护服务不可用，未发送到云端。"), kind: .warning))
            return false
        }
        guard let service = chatOnlineService, let destination = cloudDestination,
              !messages.contains(where: { $0.attachments?.isEmpty == false }) else {
            showToast(Toast(interfaceText("请确认服务地址，移除图片或改用本机模型。"), kind: .warning))
            return false
        }
        let files = messages.flatMap { $0.documents ?? [] }
        guard !files.isEmpty, !confirmed else { return true }
        let owner = attachmentTarget
        let draftDigest = SHA256.hash(data: Data(draft.utf8))
        let staged = pendingDocuments.map(\.id)
        let quote = replyQuote
        let history = activeConversation?.messages.map(\.id)
        cloudFileReview = CloudFileReview(destination: destination, documentCount: files.count,
                                          unchecked: files.reduce(0) { $0 + $1.uncheckedTextCount }) { [weak self] in
            guard let self, self.attachmentTarget == owner, self.chatOnlineService == service,
                  self.cloudDestination == destination, self.pendingDocuments.map(\.id) == staged,
                  self.pendingImages.isEmpty, self.replyQuote == quote,
                  self.activeConversation?.messages.map(\.id) == history,
                  SHA256.hash(data: Data(self.draft.utf8)) == draftDigest else { return }
            resume(self)
        }
        return false
    }
    /// The durable agent runtime projection (spec §20). Nil only in tests/previews that deliberately
    /// exercise legacy chat behavior; production attaches it or fail-closes sending.
    public private(set) var agentRuns: AgentRunStore?
    /// Last agent-runtime send failure (diagnostics; toasts already surface it transiently).
    public private(set) var agentLastSendError: String?
    /// A production assembly failure disables sending instead of silently entering the legacy tool
    /// loop. Tests/previews may still intentionally construct a ChatStore without an AgentRunStore.
    public private(set) var agentRuntimeUnavailableReason: String?
    public private(set) var isPreparingAgentRuntime = false
    /// Durable workflow summaries (spec §23); nil keeps legacy behavior in tests/previews.
    public let workflowStore: WorkflowStore?
    /// App-assembled workflow launcher: (goal, conversationID, userMessageID, workflowID). The app
    /// creates the reserved parent run, persists the running message record, and drives the
    /// orchestrator to completion.
    public var workflowLaunch: (@MainActor (String, UUID, UUID, UUID) async throws -> Void)?
    /// Lifecycle admission gate (spec §19.1): while backgrounded, no new user turn enters the run
    /// pipeline. Owned by `LifecycleCoordinator`.
    public private(set) var acceptingNewActions = true
    /// Fired when a durable agent run starts, so continued-processing can submit the eligible run.
    public var onAgentRunStarted: (@MainActor (UUID) -> Void)?
    /// Fired when a durable agent run reaches a terminal state, so continued-processing can complete
    /// or settle its system task.
    public var onAgentRunTerminal: (@MainActor (UUID, AgentTerminalReason) -> Void)?
    /// Whether this store is wired to the durable agent runtime. Production requires this for sends;
    /// an unwired test/preview can still exercise the isolated legacy implementation.
    public var agentRuntimeEnabled: Bool { agentRuns != nil }

    /// Whether any workflow is currently running in this conversation's app (spec §20: the top-right
    /// Workflow entry enables itself only while a workflow is active).
    public var hasRunningWorkflow: Bool {
        workflowStore?.hasRunningWorkflow ?? false
    }

    /// The most images a single turn may carry (keeps the mtmd prefill — and memory — bounded).
    public static let maxAttachments = 3

    // MARK: - Dependencies

    private let engine: any LLMEngine
    private let store: ConversationStore
    private let settings: AppSettings
    /// The tool seams injected at app assembly (nil in tests/previews). `eventStore` / `locationProvider`
    /// back the privacy-gated calendar / reminders / location tools. A tool is assembled only when BOTH its
    /// toggle is on AND its seam is present (see `ToolRegistry.assemble`).
    private let eventStore: (any EventStoring)?
    private let locationProvider: (any LocationProviding)?
    /// What the assistant remembers about the user. Read on every send to compose the memory block into the
    /// system prompt — the automatic recall that makes memory work with a 2B model that never thinks to
    /// call `recall` — and unwrapped to its durable store when the memory tools are assembled. Public so
    /// the memory screen edits the very list the prompt is composed from.
    public let memoryBook: MemoryBook?
    /// The per-conversation skill packs (Skills v1). Optional so tests/previews that don't exercise skills
    /// construct a `ChatStore` without one; then `activeSkill` is always nil and composition falls back to
    /// the base system prompt. Public so the composer's Skill menu + management sheet reach the same store.
    public let skillStore: SkillStore?
    private var genTask: Task<Void, Never>?
    /// AppContainer uses this narrow synchronization hook when a model operation completes. Restoring a
    /// historical thread must update the engine identity without rewriting an empty, newly selected
    /// thread with a stale model from an earlier restore request.
    private var suppressEmptyConversationReseed = false
    /// The forward action attached to the current banner (Undo / Switch model), kept out of `Toast`
    /// so the value type stays `Equatable`.
    private var bannerAction: (@MainActor () -> Void)?
    private var bannerDismissTask: Task<Void, Never>?
    /// Conversations whose last autosave threw (disk full / unwritable), keyed by id so a Retry can
    /// re-persist exactly what failed. A save success clears its entry.
    private var pendingSaveFailures: [UUID: Conversation] = [:]
    /// The id of the save-failure banner currently on screen, so a burst of failures shows ONE banner
    /// (not one per turn) yet a later failure — after the banner is gone — surfaces a fresh one.
    private var persistFailureBannerID: UUID?
    /// Autosaves are ordered explicitly. Main-actor isolation does not order their work after each Task
    /// suspends in `ConversationStore`, so an untracked fire-and-forget save could otherwise land after a
    /// successful Delete All and recreate the conversation.
    private var persistenceTail: Task<Void, Never>?
    private var persistenceSequence: UInt64 = 0
    private var persistenceEpoch: UInt64 = 0
    /// Raised before an erase drains generation + autosaves. New mutations may still update transient UI,
    /// but no new conversation snapshot is allowed to enter the durable store until the erase finishes.
    private var conversationEraseInProgress = false
    /// Optimistically removed conversations stay excluded from any older launch-time disk snapshot. A
    /// `loadAllLive()` begun before the tombstone write can otherwise reinsert a chat after the user deleted
    /// it. IDs leave this set only when delete fails, Undo succeeds, or a full erase resets the session.
    private var locallyRemovedConversationIDs: Set<UUID> = []
    /// workflowID → assistant message id that already projected the workflow's final answer.
    /// Settings can be open in more than one macOS window. Each erase request owns a reservation so an
    /// earlier failing request cannot reopen persistence while another window is still deleting files.
    private var conversationEraseReservations = 0
    /// How long a soft-deleted conversation stays undoable in-session before its file is purged from disk
    /// (the privacy promise — a deleted chat mustn't linger). Matches the Undo banner's auto-dismiss.
    static let undoWindow: TimeInterval = 5
    /// Tombstones older than this are swept (hard-deleted) on the next `load()`.
    static let tombstoneRetention: TimeInterval = 24 * 60 * 60
    /// Set by the app shell: reloads the active model if it was suspended to free memory while idle.
    /// Awaited right before generation, so a suspended big model comes back on the next send.
    /// Returns false when a lazy/suspended model could not become resident. Generation must stop at that
    /// boundary instead of calling an engine that has no loaded weights.
    public var ensureModelReady: (@Sendable () async -> Bool)?

    public init(engine: any LLMEngine, store: ConversationStore, settings: AppSettings,
                activeModel: LoadedModel? = nil,
                memoryBook: MemoryBook? = nil,
                eventStore: (any EventStoring)? = nil,
                locationProvider: (any LocationProviding)? = nil,
                skillStore: SkillStore? = nil,
                agentRuns: AgentRunStore? = nil,
                workflowStore: WorkflowStore? = nil, initialMode: ESPAMode = .epsa) {
        workspaceMode = initialMode
        self.engine = engine
        self.store = store
        self.settings = settings
        restoreWebAtLaunch = settings.macRunWebEnabled
        restoreParallelAtLaunch = settings.macParallelSearchAllowed
        restoreMultiSourceAtLaunch = settings.macMultiSourceSearchAllowed
        nativeWorkspace = NativeChatWorkspace(defaults: settings.defaults)
        self.activeModel = activeModel
        self.memoryBook = memoryBook
        self.eventStore = eventStore
        self.locationProvider = locationProvider
        self.skillStore = skillStore
        self.agentRuns = agentRuns
        self.workflowStore = workflowStore
        self.thinkingEnabled = settings.thinkingDefault
        settings.onWebSearchDisabled = { [weak self] in
            guard let self else { return }
            #if os(iOS)
            // Re-enabling web access cannot resume a search confirmed under the old grant.
            self.webSearchRevision &+= 1
            if let id = self.webSearchGenerationID, id == self.streamingMessageID { self.stop() }
            #endif
            self.withdrawMacWeb(allPending: true)
        }
        nativeWorkspace.smtpWebAllowed = { [weak settings] in settings?.macRunWebEnabled == true }
        nativeWorkspace.mailChoiceChanged = { [weak self] in
            self?.nativeWorkspace.selectedWebmailID = nil
            self?.cancelMailLogin()
            self?.retireMailCards(selectionChanged: true)
        }
        if let agentRuns {
            attachAgentRuntime(agentRuns)
        }
        if let workflowStore {
            workflowStore.onWorkflowChanged = { [weak self] workflowID in
                self?.refreshWorkflowRecord(workflowID: workflowID)
            }
        }
    }

    /// Wires the durable agent runtime projection into chat. Called at app assembly after the
    /// container exists (the runtime needs a snapshot closure that reads this store).
    public func attachAgentRuntime(_ agentRuns: AgentRunStore) {
        isPreparingAgentRuntime = false
        agentRuntimeUnavailableReason = nil
        agentLastSendError = nil
        self.agentRuns = agentRuns
        agentRuns.onAnswer = { [weak self] conversationID, assistantMessageID, text, reasoning, steps in
            self?.commitAgentAnswer(
                conversationID: conversationID,
                assistantMessageID: assistantMessageID,
                text: text,
                reasoning: reasoning,
                steps: steps
            )
        }
        agentRuns.onRunFailed = { [weak self] conversationID, assistantMessageID, message in
            self?.commitAgentFailure(
                conversationID: conversationID,
                assistantMessageID: assistantMessageID,
                message: message
            )
        }
        agentRuns.onRunTerminated = { [weak self] conversationID, assistantMessageID, reason, message in
            self?.settleAgentRunTerminal(
                conversationID: conversationID,
                assistantMessageID: assistantMessageID,
                reason: reason,
                message: message
            )
        }
        agentRuns.onRunStarted = { [weak self] conversationID, assistantMessageID in
            self?.agentRunDidStart(
                conversationID: conversationID,
                assistantMessageID: assistantMessageID
            )
        }
        agentRuns.onTransferEvent = { [weak self] conversation, message, event in
            self?.observeAgentTransfer(event, messageID: message, conversationID: conversation)
        }
        agentRuns.onEphemeral = { [weak self] conversationID, kind, delta in
            guard let self, self.activeID == conversationID, self.streaming != nil else { return }
            if !delta.isEmpty { self.observeModelOutput() }
            switch kind {
            case .reasoning:
                if self.streaming?.thinkingStartedAt == nil {
                    self.streaming?.thinkingStartedAt = Date()
                }
                if self.streaming?.phase != .stopping {
                    self.streaming?.phase = .thinking
                }
                self.streaming?.reasoning += delta
            case .answer:
                self.pauseReasoningClock()
                if self.streaming?.phase != .stopping {
                    self.streaming?.phase = .answering
                }
                self.streaming?.answer += delta
            }
        }
    }

    /// Synchronize the engine selection into chat state. Explicit Models → Use operations may reseed an
    /// empty placeholder thread; historical-conversation restoration never may, because a superseded
    /// restore completing late must not overwrite the newly selected thread's remembered variant.
    public func synchronizeActiveModel(_ model: LoadedModel?, reseedEmptyConversation: Bool) {
        suppressEmptyConversationReseed = !reseedEmptyConversation
        activeModel = model
        suppressEmptyConversationReseed = false
    }

    // MARK: - Loading

    /// Hydrate chats and composer records. A last-open thread is restored when it still holds a draft.
    /// An interaction made while launch is awaiting disk takes precedence over that snapshot.
    public func load() async {
        guard !conversationEraseInProgress else { return }
        let epoch = persistenceEpoch
        let lastOpen = settings.lastComposerConversationID
        await store.sweepExpiredTombstones(olderThan: Self.tombstoneRetention)
        let loaded = await store.loadAllLive().sorted(by: Self.recency)
        let savedDrafts = await store.loadDrafts()
        guard persistenceEpoch == epoch, !conversationEraseInProgress else { return }

        // The main actor is re-entrant across the store awaits above. A user can therefore create/select
        // a thread while bootstrap is still reading memory or conversations. Merge at the commit point,
        // preferring the live value for duplicate ids.
        commitLoadedConversations(loaded)
        let restoreSelection = activeID == nil && draft.isEmpty && pendingImages.isEmpty && pendingDocuments.isEmpty
            && !editedComposerScopes.contains(nil) && lastOpen == settings.lastComposerConversationID
        restoreComposerDrafts(savedDrafts)
        if restoreSelection, let lastOpen, conversation(id: lastOpen) != nil,
           !composerRecord(in: lastOpen).isEmpty {
            activeID = lastOpen
            restoredDraftConversationID = lastOpen
        }
    }

    private func restoreComposerDrafts(_ saved: [ConversationDraft]) {
        for record in saved where !editedComposerScopes.contains(record.conversationID) {
            let id = record.conversationID
            let thread = id.flatMap(conversation(id:))
            if id != nil && thread == nil { continue }
            if let sent = record.submittedUserMessageID,
               thread?.messages.contains(where: { $0.role == .user && $0.id == sent }) == true {
                composerChanged(in: id)
                continue
            }
            let validReply = record.replyMessageID.flatMap { messageID in
                thread?.messages.first(where: { $0.id == messageID }).flatMap(MessageReplyQuote.init)?.messageID
            }
            if id == activeID {
                restoreComposerText(record.text)
                pendingDocuments = record.documents ?? []
            } else {
                drafts[id] = record.text.isEmpty ? nil : record.text
                stagedDocuments[id] = record.documents
            }
            if let id { replyTargets[id] = validReply }
            if record.submittedUserMessageID != nil || record.replyMessageID != validReply {
                composerChanged(in: id)
            }
        }
    }

    /// Commit a launch snapshot against the current live mirror. Internal so the stale-snapshot contract can
    /// be tested deterministically without adding timing hooks to the durable ConversationStore actor.
    func commitLoadedConversations(_ loaded: [Conversation]) {
        let live = conversations
        let liveIDs = Set(live.map(\.id))
        var neutralLoaded = loaded
        for conversationIndex in neutralLoaded.indices {
            for index in neutralLoaded[conversationIndex].messages.indices {
                let state = neutralLoaded[conversationIndex].messages[index].transfer?.state
                if state == .generating || state == .pending {
                    neutralLoaded[conversationIndex].messages[index].transfer?.state = .interrupted
                }
            }
            // Global web access may have been withdrawn while launch awaited the disk snapshot.
            let id = neutralLoaded[conversationIndex].id
            if !liveIDs.contains(id), !locallyRemovedConversationIDs.contains(id),
               let pending = neutralLoaded[conversationIndex].messages.lastIndex(where: { $0.pendingMacChatRun == true }),
               neutralLoaded[conversationIndex].messages[pending].pendingMacWebEnabled == true,
               neutralLoaded[conversationIndex].resolvedMode == .chat || !restoreWebAtLaunch ||
                (!restoreMultiSourceAtLaunch && neutralLoaded[conversationIndex].messages[pending].pendingMacMultiSourceSearch == true) ||
                (!restoreParallelAtLaunch && neutralLoaded[conversationIndex].messages[pending].pendingMacParallelSearch == true) {
                neutralLoaded[conversationIndex].messages[pending].pendingMacWebEnabled = false
                neutralLoaded[conversationIndex].messages[pending].pendingMacParallelSearch = false
                persist(neutralLoaded[conversationIndex])
            }
            for messageIndex in neutralLoaded[conversationIndex].messages.indices
                where neutralLoaded[conversationIndex].messages[messageIndex]
                    .workflowRecord?.dynamic != nil
            {
                neutralLoaded[conversationIndex].messages[messageIndex]
                    .workflowRecord?.isAttachedInCurrentProcess = false
            }
        }
        conversations = (live + neutralLoaded.filter {
            !liveIDs.contains($0.id) && !locallyRemovedConversationIDs.contains($0.id)
        }).sorted(by: Self.recency)
        if let selected = activeID, !conversations.contains(where: { $0.id == selected }) {
            activeID = nil
        }
    }

    private static func recency(_ a: Conversation, _ b: Conversation) -> Bool {
        if a.pinned != b.pinned { return a.pinned }
        return a.updatedAt > b.updatedAt
    }

    public var activeConversation: Conversation? {
        guard let activeID else { return nil }
        return conversations.first { $0.id == activeID }
    }

    /// Exact persisted conversation lookup for app-assembly snapshots and recovery. Runtime work is
    /// bound to its recorded conversation id, never whichever thread happens to be visible.
    public func conversation(id: UUID) -> Conversation? {
        conversations.first { $0.id == id }
    }

    /// Non-secret model identity for a selected API conversation. Keychain access belongs to send time.
    public var onlineModelID: String? {
        if settings.usesMacLumiForLocalChat { return chatOnlineService?.modelID }
        return settings.onlineModelID
    }

    /// Stable id of the active online service (Keychain account + approval destination scope).
    public var onlineServiceID: String? { chatOnlineService?.id }

    private var chatOnlineService: OnlineService? {
        if settings.usesMacLumiForLocalChat {
            return activeID.flatMap(explicitlySelectedAPIService(for:))
        }
        return settings.onlineActiveService
    }

    var cloudDestination: String? {
        guard !usesHost, isOnlineActive, let service = chatOnlineService,
              let endpoint = try? APIModelEndpoint.resolve(service.baseURL, apiProtocol: service.apiProtocol ?? .automatic,
                                                           preserveLegacyAutomatic: true) else { return nil }
        let paths: String
        switch endpoint.apiProtocol {
        case .chatCompletions: paths = "/chat/completions"
        case .responses: paths = "/responses"
        case .automatic: paths = " (Responses / Chat Completions)"
        }
        return service.name + " · " + endpoint.baseURL + paths
    }

    var hasAPIKey: ((String) -> Bool)?
    private var explicitAPISelections: [UUID: OnlineService] = [:]

    func canSelectAPIService(_ service: OnlineService) -> Bool {
        settings.usesMacLumiForLocalChat && settings.onlineServices.contains(service)
            && service.modelID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            && (try? APIModelEndpoint.resolve(service.baseURL, apiProtocol: service.apiProtocol ?? .automatic,
                                              preserveLegacyAutomatic: true)) != nil
    }

    public func explicitlySelectedAPIService(for conversationID: UUID) -> OnlineService? {
        guard let service = explicitAPISelections[conversationID], canSelectAPIService(service),
              let conversation = conversation(id: conversationID), conversation.botID == nil,
              conversation.hostModel == nil, conversation.hostWorkspaceID == nil,
              conversation.modelID == generationModel(for: service).modelID else { return nil }
        return service
    }

    @discardableResult
    public func selectAPIService(_ service: OnlineService) -> Bool {
        guard !isStreaming, !conversationEraseInProgress, activeConversation?.botID == nil,
              canSelectAPIService(service) else { return false }
        // A saved model ID does not identify the API endpoint that handled historical messages.
        // Only a binding from this session can continue that thread at the same destination.
        if let activeID, explicitlySelectedAPIService(for: activeID) == service { return true }
        return newConversation(bot: nil, apiService: service) != nil
    }

    /// Selects a configured online API service for ordinary chat, leaving any paired Mac or Bot
    /// route so the next send actually calls the online provider instead of the Mac host.
    @discardableResult
    public func activateOnlineService(_ service: OnlineService) -> Bool {
        guard !isStreaming, !conversationEraseInProgress, !settings.localOnly,
              settings.onlineServices.contains(where: { $0.id == service.id }),
              service.modelID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
              OpenAIServiceConfiguration.normalizedBaseURL(service.baseURL) != nil else { return false }
        if settings.usesMacLumiForLocalChat {
            return selectAPIService(service)
        }
        settings.setOnlineServiceEnabled(id: service.id, enabled: true)
        guard let updated = settings.onlineServices.first(where: { $0.id == service.id && $0.isEnabled }) else {
            return false
        }
        cancelModelRestore?()
        if let index = conversations.firstIndex(where: { $0.id == activeID }) {
            #if os(iOS)
            let changesDestination = settings.unifiedSetup
                && conversations[index].modelID != generationModel(for: updated).modelID
            #else
            let changesDestination = false
            #endif
            if conversations[index].botID != nil
                || ((changesDestination || conversations[index].hostModel != nil) && !conversations[index].messages.isEmpty) {
                return newConversation() != nil
            }
            if changesDestination || conversations[index].hostModel != nil || conversations[index].hostWorkspaceID != nil {
                webSearchRevision &+= 1
                conversations[index].hostModel = nil
                conversations[index].hostWorkspaceID = nil
                let seed = generationModel(for: updated)
                conversations[index].modelID = seed.modelID
                conversations[index].variantID = seed.variantID
                persist(conversations[index])
            }
        }
        return true
    }

    private func explicitAPICredentialAllowsSend() -> Bool {
        guard settings.usesMacLumiForLocalChat, let service = chatOnlineService else { return true }
        guard hasAPIKey?(service.id) == true else {
            showToast(Toast(interfaceText("请到模型管理 → API 模型接口，重新保存此服务的 API 密钥。"),
                            kind: .warning, autoDismiss: 6))
            return false
        }
        return true
    }

    /// Whether the ACTIVE thread remembers an online service identity.
    public var isOnlineThread: Bool {
        guard let convo = activeConversation else { return false }
        return OnlineModelIdentity.serviceParts(fromConversationModelID: convo.modelID) != nil
    }

    /// Effective online reasoning for the next send: the thread's explicit per-conversation override,
    /// else the global Thinking default (same default local conversations start from).
    public var onlineReasoningEnabled: Bool {
        guard isOnlineActive else { return false }
        if let convo = activeConversation, let override = convo.onlineReasoningEnabled {
            return override
        }
        return settings.thinkingDefault
    }

    /// The single composer thinking control: online threads persist their own override on the
    /// conversation record; local threads keep the session toggle.
    public var composerThinkingEnabled: Bool {
        get { isOnlineActive ? onlineReasoningEnabled : thinkingEnabled }
        set {
            if isOnlineActive, let convo = activeConversation,
               let idx = conversations.firstIndex(where: { $0.id == convo.id })
            {
                conversations[idx].onlineReasoningEnabled = newValue
                persist(conversations[idx])
            } else {
                thinkingEnabled = newValue
            }
        }
    }

    /// The active thread's per-conversation context override (nil = follow the global setting).
    public var conversationContextOverride: Int? { activeConversation?.contextLength }

    /// Context request for the next LOCAL run: thread override, else the global local setting.
    public var localContextRequest: Int { conversationContextOverride ?? settings.contextLength }

    /// Context request for the next ONLINE run: thread override, else the global online setting.
    public var onlineContextRequest: Int {
        let requested = conversationContextOverride ?? settings.onlineContextLength
        #if os(iOS)
        // Same floor as local models (ContextPolicy.unifiedChatContext): search results must not fill the window.
        return requested == 0 ? requested : max(ContextPolicy.unifiedChatContext, requested)
        #else
        return requested
        #endif
    }

    /// Persist a per-conversation context override (nil = follow the global setting again).
    public func setConversationContextLength(_ value: Int?) {
        guard let convo = activeConversation,
              let idx = conversations.firstIndex(where: { $0.id == convo.id }) else { return }
        conversations[idx].contextLength = value
        persist(conversations[idx])
    }

    private func selectedCoding(in conversation: Conversation?) -> ConversationCoding? {
        #if os(macOS)
        guard let conversation, let coding = conversation.coding else { return nil }
        if conversation.botID != nil, coding.directory == nil, conversation.botProjectSelected != true,
           !nativeWorkspace.supportsCoding { return nil }
        return coding
        #else
        return nil
        #endif
    }

    /// A selected project keeps its exit action even after the Mac loses Coding support.
    public var offersCoding: Bool {
        #if os(macOS)
        usesHost && workspaceMode != .chat && (selectedCoding(in: activeConversation) != nil ||
                     nativeWorkspace.supportsCoding && nativeWorkspace.coding != nil)
        #else
        false
        #endif
    }

    /// The active thread's coding settings (project folder, Build or Plan). Applies from the next send.
    public var conversationCoding: ConversationCoding? {
        get { activeConversation?.coding }
        set {
            guard let convo = activeConversation,
                  let idx = conversations.firstIndex(where: { $0.id == convo.id }) else { return }
            guard convo.resolvedMode != .chat else { return }
            if activeProjectConversation == convo.id, convo.coding != newValue { stop() }
            conversations[idx].coding = convo.resolvedMode == .work ? (newValue ?? .init(mode: .plan)) : newValue
            if newValue == nil {
                conversations[idx].botProjectSelected = nil
            } else if convo.botID != nil, nativeWorkspace.supportsCoding {
                conversations[idx].botProjectSelected = true
            }
            persist(conversations[idx])
        }
    }

    /// Every file the active coding conversation changed so far, as reported by the Mac host.
    public func codingChanges() async throws -> NativeCodingResult {
        guard let convo = activeConversation, let workspaceID = convo.hostWorkspaceID ?? nativeWorkspace.workspaceID,
              let coding = nativeWorkspace.coding else { throw CancellationError() }
        return try await coding(.changes(workspaceID: workspaceID, conversationID: convo.id))
    }

    /// Undo the file changes of one assistant turn (and any later turns) in the active conversation.
    @discardableResult
    public func revertCodingTurn(messageID: UUID) async throws -> [String] {
        guard let convo = activeConversation, let workspaceID = convo.hostWorkspaceID ?? nativeWorkspace.workspaceID,
              let coding = nativeWorkspace.coding,
              let idx = conversations.firstIndex(where: { $0.id == convo.id }),
              let target = conversations[idx].messages.firstIndex(where: { $0.id == messageID }),
              let turnID = conversations[idx].messages[target].transfer?.codeChanges?.turnID else { return [] }
        let result = try await coding(.revert(workspaceID: workspaceID, conversationID: convo.id, turnID: turnID))
        // The host reverted this turn and every later one: mark each of them so the cards show "已撤销".
        for i in target..<conversations[idx].messages.count where conversations[idx].messages[i].transfer?.codeChanges != nil {
            conversations[idx].messages[i].transfer?.codeChanges?.reverted = true
        }
        persist(conversations[idx])
        return result.conflicts
    }

    /// The active thread's stored approval-mode override (nil = follow the product default).
    /// Changing it applies from the next send; the mode is frozen into each run.
    public var conversationApprovalMode: AgentApprovalMode? {
        get { activeConversation?.approvalMode }
        set {
            guard let convo = activeConversation,
                  let idx = conversations.firstIndex(where: { $0.id == convo.id }) else { return }
            conversations[idx].approvalMode = newValue
            persist(conversations[idx])
        }
    }

    public var effectiveApprovalMode: AgentApprovalMode {
        activeConversation?.effectiveApprovalMode ?? .safePreset
    }

    /// The active thread's reasoning effort (nil = medium). Applies whenever reasoning is enabled.
    public var conversationReasoningEffort: ReasoningEffort? {
        get { activeConversation?.reasoningEffort }
        set {
            guard let convo = activeConversation,
                  let idx = conversations.firstIndex(where: { $0.id == convo.id }) else { return }
            conversations[idx].reasoningEffort = newValue
            persist(conversations[idx])
        }
    }

    /// Effective effort for the next send: thread override, else medium (spec §15.3).
    public var effectiveReasoningEffort: ReasoningEffort {
        conversationReasoningEffort ?? .medium
    }

    /// The active thread's sampling overrides (nil field = follow the global setting).
    public var conversationSamplingOverride: ConversationSampling? { activeConversation?.sampling }

    public var conversationTemperature: Double {
        conversationSamplingOverride?.temperature ?? settings.temperature
    }

    public var conversationTopP: Double {
        conversationSamplingOverride?.topP ?? settings.topP
    }

    /// True when the active ONLINE thread uses the service's own model output maximum (0 = auto).
    /// Local threads always have a finite engine budget, so this is always false for them.
    public var isOnlineOutputBudgetAuto: Bool {
        guard isOnlineActive else { return false }
        if let override = conversationSamplingOverride?.maxTokens { return override == 0 }
        return settings.onlineMaxTokens == 0
    }

    /// Effective finite output ceiling used for runtime accounting. Online auto mode maps 0 to the
    /// conversation's context window (the service metadata, when configured, may clamp it further).
    public var conversationMaxTokens: Int {
        if let override = conversationSamplingOverride?.maxTokens {
            if isOnlineActive && override == 0 { return onlineContextRequest }
            return override
        }
        if isOnlineActive {
            return settings.onlineMaxTokens == 0 ? onlineContextRequest : settings.onlineMaxTokens
        }
        return settings.maxTokens
    }

    /// Human-facing label for the sampling row: "Auto" when the online service picks its own max,
    /// otherwise the concrete token count.
    public var conversationOutputBudgetLabel: String {
        isOnlineOutputBudgetAuto || conversationMaxTokens == 0 ? "Auto" : "\(conversationMaxTokens)"
    }

    /// Set one per-conversation sampling field; nil restores "follow the global setting".
    public func setConversationTemperature(_ value: Double?) {
        mutateConversationSampling { $0.temperature = value }
    }

    public func setConversationTopP(_ value: Double?) {
        mutateConversationSampling { $0.topP = value }
    }

    public func setConversationMaxTokens(_ value: Int?) {
        if let value, value <= 0, !isOnlineActive { return }
        mutateConversationSampling { $0.maxTokens = value }
    }

    private func mutateConversationSampling(_ mutate: (inout ConversationSampling) -> Void) {
        guard let convo = activeConversation,
              let idx = conversations.firstIndex(where: { $0.id == convo.id }) else { return }
        var sampling = conversations[idx].sampling ?? ConversationSampling()
        mutate(&sampling)
        conversations[idx].sampling = (sampling == ConversationSampling()) ? nil : sampling
        persist(conversations[idx])
    }

    /// Whether the next turn routes to the online provider. First-class model choice: it needs no local
    /// weights and no `activeModel`, so a device with zero installed models can still chat online.
    public var isOnlineActive: Bool { onlineModelID != nil }

    public var isStreaming: Bool { streamingMessageID != nil }
    var isStreamingHere: Bool {
        guard let id = streamingMessageID else { return false }
        return activeConversation?.messages.contains(where: { $0.id == id }) == true
    }
    var nativeChatPresentation: Bool { settings.unifiedSetup }
    // Relaunch can leave the composer unassigned until the first send creates a conversation.
    private var unassignedMacModel: NativeHostModel? {
        guard activeID == nil, settings.usesMacLumiForLocalChat, nativeWorkspace.workspaceID != nil else { return nil }
        return preferredMacLumiModel
    }
    public var composerHostModel: NativeHostModel? {
        #if os(macOS)
        if let conversation = activeConversation, let live = nativeWorkspace.liveModel(for: conversation),
           live.hasVerifiedLocalWeights { return live }
        #endif
        return activeConversation?.hostModel ?? unassignedMacModel
    }
    public var usesHost: Bool { composerHostModel != nil || activeConversation?.botID != nil }
    public var hostRouteAvailable: Bool {
        guard let conversation = activeConversation else {
            return unassignedMacModel != nil && nativeWorkspace.generate != nil
        }
        return nativeWorkspace.canGenerate(conversation)
    }
    public var hasModel: Bool {
        if usesHost { return composerHostModel != nil }
        if isOnlineActive {
            #if os(iOS)
            if settings.requiresConversationModel, let conversation = activeConversation, !conversation.modelID.isEmpty {
                return conversation.modelID == currentGenerationModel()?.modelID
            }
            #endif
            return true
        }
        guard !settings.usesMacLumiForLocalChat, let activeModel else { return false }
        guard settings.requiresConversationModel, let conversation = activeConversation,
              !conversation.modelID.isEmpty else { return true }
        guard activeModel.model.id == conversation.modelID else { return false }
        guard !conversation.variantID.isEmpty,
              conversation.variantID != activeModel.variant.id else { return true }
        if let resolvePersistedVariantID {
            return resolvePersistedVariantID(conversation.modelID, conversation.variantID) == activeModel.variant.id
        }
        return activeModel.variant.matchesPersistedID(conversation.variantID)
    }
    public var readyForTurn: Bool {
        usesHost ? hostRouteAvailable : !isPreparingAgentRuntime && agentRuntimeUnavailableReason == nil && hasModel
    }
    public var composerModelLabel: String {
        if usesHost { return composerHostModel?.selectionLabel ?? interfaceText("选择模型") }
        guard hasModel else { return interfaceText("选择模型") }
        if isOnlineActive { return ModelDisplayLabel.formatted(activeModelTitle) }
        return activeModel?.subtitle ?? activeModelTitle
    }
    public var canSend: Bool {
        acceptingNewActions && !conversationEraseInProgress && !isStreaming && (readyForTurn || searchesCurrentDraft)
            && pendingMacRun == nil
            && !(activeID.map(botHistoryMutationIDs.contains) ?? false)
            && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !pendingImages.isEmpty || !pendingDocuments.isEmpty)
    }

    var searchesCurrentDraft: Bool {
        publicDraftSearchRequest != nil
    }

    private var publicDraftSearchRequest: String? {
        guard workspaceMode == .epsa, settings.publicWebSearchEnabled, !isOnlineActive, !isWorkflowDraft, replyQuote == nil,
              pendingImages.isEmpty, pendingDocuments.isEmpty, NativeBrowserIntent.permitsPublicLookup(draft),
              !macAgentOwnsWebSearch(in: activeConversation), !localAgentSearches(activeConversation)
        else { return nil }
        return ConversationWebSearch.request(for: draft, after: activeConversation?.messages[...] ?? [])
    }

    private var supportsWebSearchDraft: Bool {
        settings.localOnly && !isOnlineActive && !isWorkflowDraft
            && activeConversation?.botID == nil && pendingImages.isEmpty && pendingDocuments.isEmpty
            && replyQuote == nil
    }

    var webSearchAction: (@MainActor (String) async throws -> NativeWebSearchEvidence)? {
        #if os(iOS)
        return nativeWorkspace.searchWeb ?? searchPublicWebOnDevice
        #else
        return canResearchOnThisMac ? searchPublicWebOnDevice : nativeWorkspace.searchWeb
        #endif
    }

    var webSearchSelection: NativeWebSearchSelection? {
        guard workspaceMode == .epsa, settings.publicWebSearchEnabled, webSearchAction != nil, supportsWebSearchDraft, canSend,
              let searchRequest = publicDraftSearchRequest else { return nil }
        let model: NativeWebSearchSelection.Model
        if usesHost {
            guard let conversation = activeConversation, let workspaceID = conversation.hostWorkspaceID,
                  let exactModel = nativeWorkspace.liveModel(for: conversation),
                  exactModel.hasVerifiedLocalWeights else { return nil }
            model = .host(workspaceID: workspaceID, modelID: exactModel.id)
        } else {
            guard let exactModel = submittedLocalModel else { return nil }
            model = .local(modelID: exactModel.modelID, variantID: exactModel.variantID)
        }
        return NativeWebSearchSelection(revision: webSearchRevision, conversationID: activeID, model: model,
                                        draft: draft, suggestedQuery: PhoneWebSearch.suggestedQuery(searchRequest))
    }

    func searchWebAndSend(query rawQuery: String, selection: NativeWebSearchSelection) async throws {
        try Task.checkCancellation()
        guard let query = NativeWebSearchEvidence.confirmedQuery(rawQuery),
              NativeBrowserIntent.permitsPublicLookup(query) else { throw NativeWebSearchError.invalidQuery }
        guard webSearchSelection == selection else { throw NativeWebSearchError.selectionChanged }
        guard !webSearchInFlight, let search = webSearchAction else { throw NativeWebSearchError.unavailable }
        if HuggingFacePapers.Request(query) != nil || (usesHost && canResearchOnThisMac && isMacKeywordRequest(query, confirmed: true)) {
            send(draftProposal: nil, confirmedBrowserRequest: query)
            guard isStreaming else { throw NativeWebSearchError.selectionChanged }
            return
        }
        if !usesHost, !isOnlineActive, NativeBrowserIntent.isPublicSearchRequest(query),
           PhoneWebSearch.provinceWeatherRequest(query) != nil || PhoneWebSearch.localWeatherRequest(query) != nil {
            send(draftProposal: nil, confirmedBrowserRequest: query)
            guard isStreaming else { throw NativeWebSearchError.selectionChanged }
            return
        }
        webSearchInFlight = true
        defer { webSearchInFlight = false }
        let capture = WebsiteTrafficCapture()
        let evidence: NativeWebSearchEvidence
        do {
            evidence = try await WebsiteTrafficCapture.$current.withValue(capture) {
                if PhoneWebSearch.marketOverview(query) { return try await PhoneWebSearch.search(query) }
                if nativeWorkspace.searchWeb != nil && PhoneWebSearch.containsHan(query) {
                    do {
                        let result = try await search(query)
                        let structuredProviders = ["百度搜索 API", "中国新闻网", "央视新闻", "News feeds", "东方财富", "腾讯财经", "Yahoo Finance", "ESPN"]
                        let isStructured = result.provider.components(separatedBy: " / ").contains { structuredProviders.contains($0) }
                        return isStructured ? result : try PhoneWebSearch.relevant(bingResult: result, query: query)
                    } catch {
                        try Task.checkCancellation()
                        guard webSearchSelection == selection else { throw NativeWebSearchError.selectionChanged }
                        guard !PhoneWebSearch.isTimeSensitive(query) else { throw error }
                        return try await PhoneWebSearch.encyclopedia(query)
                    }
                }
                return try await search(query)
            }
        } catch {
            try Task.checkCancellation()
            guard webSearchSelection == selection else { throw NativeWebSearchError.selectionChanged }
            throw error
        }
        try Task.checkCancellation()
        guard webSearchSelection == selection else { throw NativeWebSearchError.selectionChanged }
        let detailed = !usesHost && PhoneWebSearch.needsDetailedAnswer(query)
        let fallbackBytes = detailed ? 4_800 : 1_800
        let fallbackTokens = detailed ? 1_200 : 450
        let maxSources = detailed ? 6 : 3
        let excerptBytes = detailed ? 720 : 240
        guard evidence.promptSuffix(maxBytes: fallbackBytes, maxTokens: fallbackTokens,
                                    maxSources: maxSources, excerptBytes: excerptBytes) != nil
        else { throw NativeWebSearchError.noSources }

        var byteBudget = fallbackBytes
        var tokenBudget = min(fallbackTokens, documentContextBudget - TokenEstimate.tokens(in: draft) - 16)
        if let limits = activeOrdinaryChatLimits, let conversation = activeConversation {
            let history = Self.hostEligibleMessages(conversation.messages)
            let texts = history.map(\.generationText) + [draft]
            byteBudget = min(byteBudget, limits.maxInputBytes - texts.reduce(0) { $0 + $1.utf8.count })
            tokenBudget = min(tokenBudget, limits.maxContextTokens - limits.maxOutputTokens
                - texts.reduce(0) { $0 + TokenEstimate.tokens(in: $1) + 8 } - 16)
            guard texts.count <= limits.maxMessages else { throw NativeWebSearchError.contextTooSmall }
        }
        guard let context = evidence.promptSuffix(maxBytes: byteBudget, maxTokens: tokenBudget,
                                                  maxSources: maxSources, excerptBytes: excerptBytes) else {
            throw NativeWebSearchError.contextTooSmall
        }
        let isQuoteLookup = evidence.provider == "Yahoo Finance" && PhoneWebSearch.marketOverview(PhoneWebSearch.suggestedQuery(selection.draft))
        capture.sources(evidence.sources)
        send(draftProposal: nil, webContext: context, isQuoteLookup: isQuoteLookup,
             webReport: usesHost ? nil : evidence.displaySources(), websiteTraffic: capture.traffic)
        guard isStreaming else { throw NativeWebSearchError.selectionChanged }
    }

    public func prepareAgentRuntime() {
        isPreparingAgentRuntime = true
        agentRuntimeUnavailableReason = nil
    }

    /// Block sends after failed assembly until a new runtime is attached.
    public func markAgentRuntimeUnavailable(_ reason: String) {
        isPreparingAgentRuntime = false
        agentRuntimeUnavailableReason = reason
        agentLastSendError = reason
    }

    /// The lifecycle coordinator calls this at the foreground→background boundary and back.
    public func setAcceptingNewActions(_ value: Bool) {
        if acceptingNewActions != value { webSearchRevision &+= 1 }
        acceptingNewActions = value
    }

    /// Header/switcher label for whatever will answer the next turn.
    public var activeModelLabel: String {
        if let service = chatOnlineService {
            return OnlineModelIdentity.displayLabel(service.name)
        }
        return (settings.usesMacLumiForLocalChat ? nil : activeModel?.subtitle) ?? "No model"
    }

    public var activeModelTitle: String {
        if let model = chatOnlineService?.modelID, !model.isEmpty { return model }
        return activeModelLabel
    }

    public var isWorkflowDraft: Bool { workspaceMode == .epsa && Self.workflowGoal(in: draft) != nil }

    public func prepareWorkflowDraft() {
        if !isWorkflowDraft { draft = "/workflow " + draft }
    }

    public func useRegularChatDraft() {
        if let goal = Self.workflowGoal(in: draft) { draft = goal }
    }

    /// The durable generation identity for the current selection: online when active, else the local
    /// model. Also used to stamp conversations so a thread remembers its model across relaunch.
    private func currentGenerationModel() -> GenerationModel? {
        if let service = chatOnlineService { return generationModel(for: service) }
        guard !settings.usesMacLumiForLocalChat else { return nil }
        return activeModel.map(GenerationModel.init)
    }

    private var submittedLocalModel: GenerationModel? {
        guard settings.requiresConversationModel, !isOnlineActive else { return nil }
        return activeModel.map(GenerationModel.init)
    }

    private func matchesSubmittedLocalModel(_ model: GenerationModel?) -> Bool {
        guard let model else { return true }
        return activeModel?.model.id == model.modelID && activeModel?.variant.id == model.variantID
    }

    private func generationModel(for service: OnlineService) -> GenerationModel {
        GenerationModel(modelID: OnlineModelIdentity.conversationModelID(service.id, model: service.modelID ?? ""),
                        variantID: OnlineModelIdentity.variantID,
                        displayName: OnlineModelIdentity.displayLabel(service.modelID ?? service.name),
                        engine: .online)
    }

    // MARK: - Composer attachments

    var canAttachMoreDocuments: Bool {
        acceptingNewActions && !conversationEraseInProgress && streaming == nil
            && pendingDocuments.count < ChatDocument.maxFiles
    }

    var attachmentTarget: ChatAttachmentTarget {
        .init(conversationID: activeID, eraseEpoch: persistenceEpoch)
    }

    func stageDocument(_ document: ChatDocument, at target: ChatAttachmentTarget) throws {
        let id = target.conversationID
        guard target.eraseEpoch == persistenceEpoch, !conversationEraseInProgress,
              id == nil || conversations.contains(where: { $0.id == id }) else { return }
        var documents = id == activeID ? pendingDocuments : stagedDocuments[id] ?? []
        guard documents.count < ChatDocument.maxFiles else { throw ChatDocument.ImportError.tooManyFiles }
        guard documents.reduce(document.text.utf8.count, { $0 + $1.text.utf8.count })
                <= ChatDocument.maxContentBytes else { throw ChatDocument.ImportError.textTooLarge }
        documents.append(document)
        setComposerDocuments(documents, in: id)
        composerChanged(in: id)
    }

    func removePendingDocument(_ id: UUID) {
        pendingDocuments.removeAll { $0.id == id }
        composerChanged(in: activeID)
    }

    private func setComposerDocuments(_ documents: [ChatDocument], in id: UUID?) {
        if id == activeID { pendingDocuments = documents }
        else { stagedDocuments[id] = documents.isEmpty ? nil : documents }
    }

    public var canAttachMoreImages: Bool {
        acceptingNewActions && !conversationEraseInProgress && streaming == nil
            && remainingImageSlots > 0
    }

    var remainingImageSlots: Int { max(0, draftImageLimit(in: activeConversation) - pendingImages.count) }

    var pendingImagesCanSend: Bool {
        pendingImages.isEmpty || pendingImages.count <= currentImageRouteLimit
    }

    private var currentImageRouteLimit: Int {
        if usesHost, let conversation = activeConversation { return hostImageLimit(in: conversation) }
        if let model = unassignedMacModel, nativeWorkspace.generate != nil {
            return min(Self.maxAttachments, max(0, model.imageLimit ?? 0))
        }
        return !isWorkflowDraft && localModelAcceptsImages ? Self.maxAttachments : 0
    }

    private var localModelAcceptsImages: Bool {
        !isOnlineActive && !settings.usesMacLumiForLocalChat
            && activeModel?.variant.engine == .llamaCpp && activeModel?.variant.supportsVisionInput == true
    }

    private func hostImageLimit(in conversation: Conversation) -> Int {
        guard nativeWorkspace.canGenerate(conversation),
              let liveModel = nativeWorkspace.liveModel(for: conversation) else { return 0 }
        return min(Self.maxAttachments, max(0, liveModel.imageLimit ?? 0))
    }

    private func draftImageLimit(in conversation: Conversation?) -> Int {
        if conversation == nil, unassignedMacModel != nil { return max(1, currentImageRouteLimit) }
        if let conversation, conversation.hostModel != nil || conversation.botID != nil {
            return max(1, hostImageLimit(in: conversation))
        }
        return localModelAcceptsImages ? Self.maxAttachments : 1
    }

    /// Stage a picked/pasted image for the next send. Downscales + re-encodes to JPEG BEFORE storing so a
    /// 48 MP photo never rides the prompt or sits in memory at full size. No-op past the cap or when the
    /// bytes aren't a decodable image. Returns whether the image was added (so the UI can toast on reject).
    @discardableResult
    public func attach(imageData: Data) -> Bool {
        guard canAttachMoreImages, let jpeg = ImageAttachment.downscaledJPEG(from: imageData) else { return false }
        return stageImage(jpeg, at: attachmentTarget)
    }

    @discardableResult
    func stageImage(_ jpeg: Data, at target: ChatAttachmentTarget) -> Bool {
        let id = target.conversationID
        let conversation = id.flatMap(conversation(id:))
        guard target.eraseEpoch == persistenceEpoch, acceptingNewActions, !conversationEraseInProgress,
              id == nil || conversation != nil else { return false }
        let images = id == activeID ? pendingImages : stagedAttachments[id] ?? []
        guard images.count < draftImageLimit(in: conversation) else { return false }
        setComposerImages(images + [PendingImage(data: jpeg)], in: id)
        return true
    }

    private func setComposerImages(_ images: [PendingImage], in id: UUID?) {
        if id == activeID { pendingImages = images }
        else { stagedAttachments[id] = images.isEmpty ? nil : images }
    }

    public func removePendingImage(_ id: UUID) {
        pendingImages.removeAll { $0.id == id }
    }

    public func clearPendingImages() {
        pendingImages.removeAll()
    }

    /// Load a persisted attachment's bytes (for thumbnail rendering in a committed user turn).
    public func attachmentData(_ ref: ImageRef) async -> Data? {
        if let data = imagesBeingSaved[ref.id] { return data }
        return await store.attachmentData(ref.id)
    }

    // MARK: - Conversation lifecycle

    func botConversations(botID: String, workspaceID: String) -> [Conversation] {
        conversations.filter { $0.botID == botID && $0.hostWorkspaceID == workspaceID }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func isCommittedBotReply(_ message: Message) -> Bool {
        message.role == .assistant && message.id != streamingMessageID
            && !message.answer.isEmpty
    }

    func isUnread(_ conversation: Conversation) -> Bool {
        guard let workspaceID = conversation.hostWorkspaceID, let botID = conversation.botID else { return false }
        return nativeWorkspace.attention.status(workspaceID: workspaceID, botID: botID)
            .unreadMessages?[conversation.id] != nil
    }

    func setChatVisible(_ visible: Bool, windowID: UUID) {
        if visible {
            visibleChatWindows.insert(windowID)
            readActiveChatIfVisible()
        } else {
            visibleChatWindows.remove(windowID)
            if visibleChatWindows.isEmpty { replySpeech.stop() }
        }
    }

    public func configureBotReplyNotifications() {
        replyNotifications.configure { [weak self] route in
            self?.shouldNotifyBotReply(route) == true
        }
    }

    func canConfigureBotReplies(_ target: NativeBotProfileTarget) -> Bool {
        !conversationEraseInProgress && (target.resolve(in: nativeWorkspace) != nil
            || conversations.contains(where: { target.contains($0) }))
    }

    func replyPreferences(for target: NativeBotProfileTarget) -> NativeBotReplyPreferences {
        nativeWorkspace.attention.status(workspaceID: target.workspaceID, botID: target.botID)
            .replyPreferences ?? .init()
    }

    func updateReplyPreferences(for target: NativeBotProfileTarget, _ update: (inout NativeBotReplyPreferences) -> Void) {
        guard canConfigureBotReplies(target) else { return }
        let previous = replyPreferences(for: target)
        var preferences = previous
        update(&preferences)
        nativeWorkspace.attention.setReplyPreferences(preferences, workspaceID: target.workspaceID, botID: target.botID)
        if previous.autoSpeak && !preferences.autoSpeak && target.contains(activeConversation) { replySpeech.stop() }
    }

    func setBotReplyNotifications(_ enabled: Bool, target: NativeBotProfileTarget) async {
        guard canConfigureBotReplies(target) else { return }
        if enabled {
            let epoch = persistenceEpoch
            do {
                let granted = try await replyNotifications.requestPermission()
                guard persistenceEpoch == epoch, !Task.isCancelled else { return }
                guard granted else {
                    showToast(Toast(interfaceText("请在系统设置中允许 ESPA 通知。"), kind: .warning, autoDismiss: 5))
                    return
                }
            } catch {
                guard persistenceEpoch == epoch, !Task.isCancelled else { return }
                showToast(Toast(interfaceText("无法启用系统通知。"), kind: .error, autoDismiss: 5))
                return
            }
        }
        updateReplyPreferences(for: target) { $0.notifyOnFinish = enabled }
    }

    func toggleReplySpeech(_ message: Message, in conversation: Conversation) {
        guard activeID == conversation.id, isCommittedBotReply(message), !conversationEraseInProgress else { return }
        if replySpeech.messageID == message.id {
            replySpeech.stop()
        } else {
            let voice = NativeBotProfileTarget(conversation).flatMap { replyPreferences(for: $0).voiceID }
            if !replySpeech.speak(message.answer, messageID: message.id, voiceID: voice) {
                showToast(Toast(interfaceText("这条回复没有可朗读的文字。"), kind: .warning, autoDismiss: 4))
            }
        }
    }

    func shouldNotifyBotReply(_ route: BotReplyNotificationRoute) -> Bool {
        guard nativeWorkspace.workspaceID == route.workspaceID,
              activeID != route.location.conversationID || visibleChatWindows.isEmpty,
              validBotReplyNotification(route) else { return false }
        let state = nativeWorkspace.attention.status(workspaceID: route.workspaceID, botID: route.botID)
        return state.replyPreferences?.notifyOnFinish == true && !state.isSnoozed(at: Date())
    }

    private func validBotReplyNotification(_ route: BotReplyNotificationRoute) -> Bool {
        guard !conversationEraseInProgress,
              let conversation = conversation(id: route.location.conversationID),
              conversation.hostWorkspaceID == route.workspaceID, conversation.botID == route.botID else { return false }
        return conversation.messages.contains { $0.id == route.location.messageID && isCommittedBotReply($0) }
    }

    func openBotReplyNotification(_ route: BotReplyNotificationRoute) -> NativeChatMessageLocation? {
        guard validBotReplyNotification(route) else { return nil }
        select(route.location.conversationID)
        return route.location
    }

    private func reportBotReply(_ messageID: UUID, answer: String, in conversation: Conversation) {
        guard let target = NativeBotProfileTarget(conversation) else { return }
        recordUnseenBotReply(messageID, in: conversation)
        let preferences = replyPreferences(for: target)
        if activeID == conversation.id && !visibleChatWindows.isEmpty {
            if preferences.autoSpeak && replySpeech.messageID == nil {
                replySpeech.speak(answer, messageID: messageID, voiceID: preferences.voiceID)
            }
        } else if preferences.notifyOnFinish {
            replyNotifications.post(.init(workspaceID: target.workspaceID, botID: target.botID,
                location: .init(conversationID: conversation.id, messageID: messageID)), botName: target.name)
        }
    }

    func readActiveChatIfVisible() {
        guard !visibleChatWindows.isEmpty, !markedUnreadDuringVisit, let activeConversation else { return }
        readUnreadPosition(in: activeConversation)
    }

    func didRevealUnread(_ visit: NativeUnreadVisit) {
        guard unreadVisit == visit else { return }
        unreadVisit?.reveal = false
    }

    @discardableResult
    func markUnreadFromReply(_ location: NativeChatMessageLocation) -> Bool {
        guard !conversationEraseInProgress, let conversation = activeConversation,
              conversation.id == location.conversationID, let workspaceID = conversation.hostWorkspaceID,
              let botID = conversation.botID, conversation.messages.contains(where: {
                  $0.id == location.messageID && isCommittedBotReply($0)
              }) else { return false }
        nativeWorkspace.attention.markUnread(location, workspaceID: workspaceID, botID: botID)
        markedUnreadDuringVisit = true
        unreadVisit = NativeUnreadVisit(location: location, reveal: false)
        return true
    }

    func setBotUnread(_ unread: Bool, botID: String, workspaceID: String) {
        guard !conversationEraseInProgress, nativeWorkspace.workspaceID == workspaceID else { return }
        let matchesActive = activeConversation?.botID == botID && activeConversation?.hostWorkspaceID == workspaceID
        let thread = matchesActive ? activeConversation : botConversations(botID: botID, workspaceID: workspaceID)
            .first { $0.messages.contains(where: isCommittedBotReply) }
        if unread, let thread, let message = thread.messages.last(where: isCommittedBotReply) {
            let location = NativeChatMessageLocation(conversationID: thread.id, messageID: message.id)
            nativeWorkspace.attention.markUnread(location, workspaceID: workspaceID, botID: botID)
        } else {
            nativeWorkspace.attention.setUnread(unread, workspaceID: workspaceID, botID: botID)
        }
        if matchesActive {
            markedUnreadDuringVisit = unread
            if !unread { unreadVisit = nil }
        }
    }

    private func readUnreadPosition(in conversation: Conversation) {
        guard let workspaceID = conversation.hostWorkspaceID, let botID = conversation.botID else { return }
        let attention = nativeWorkspace.attention
        let state = attention.status(workspaceID: workspaceID, botID: botID)
        let legacyUnread = state.unread && state.unreadMessages == nil
        let boundary = legacyUnread ? conversation.messages.last(where: isCommittedBotReply)?.id
            : state.unreadMessages?[conversation.id]
        if let id = boundary,
           conversation.messages.contains(where: { $0.id == id && isCommittedBotReply($0) }) {
            unreadVisit = NativeUnreadVisit(location: .init(conversationID: conversation.id, messageID: id), reveal: true)
        }
        attention.viewed(workspaceID: workspaceID, botID: botID, conversationID: conversation.id)
    }

    private func clearUnreadAfterWriting(in conversation: Conversation) {
        guard let workspaceID = conversation.hostWorkspaceID, let botID = conversation.botID else { return }
        nativeWorkspace.attention.viewed(workspaceID: workspaceID, botID: botID, conversationID: conversation.id)
        markedUnreadDuringVisit = false
        unreadVisit = nil
    }

    private func recordUnseenBotReply(_ messageID: UUID, in conversation: Conversation) {
        guard activeID != conversation.id || visibleChatWindows.isEmpty,
              let workspaceID = conversation.hostWorkspaceID, let botID = conversation.botID else { return }
        let attention = nativeWorkspace.attention
        if let previous = attention.status(workspaceID: workspaceID, botID: botID).unreadMessages?[conversation.id],
           conversation.messages.contains(where: { $0.id == previous && $0.role == .assistant && !$0.answer.isEmpty }) {
            return
        }
        attention.markUnread(.init(conversationID: conversation.id, messageID: messageID),
                             workspaceID: workspaceID, botID: botID)
    }

    @discardableResult
    func openBot(_ bot: NativeChatBot, workspaceID: String) -> Conversation? {
        guard !conversationEraseInProgress, nativeWorkspace.workspaceID == workspaceID,
              let current = nativeWorkspace.bots.first(where: { $0.id == bot.id && !$0.archived }) else { return nil }
        let history = botConversations(botID: current.id, workspaceID: workspaceID)
        let unread = nativeWorkspace.attention.status(workspaceID: workspaceID, botID: current.id).unreadMessages
        if let thread = history.first(where: { unread?[$0.id] != nil }) {
            select(thread.id)
            return thread
        }
        if let activeConversation, activeConversation.botID == current.id,
           activeConversation.hostWorkspaceID == workspaceID {
            select(activeConversation.id)
            return activeConversation
        }
        if let recent = history.first {
            select(recent.id)
            return recent
        }
        return newConversation(bot: current)
    }

    func isGenerating(for conversation: Conversation) -> Bool {
        guard let streamingMessageID else { return false }
        return conversation.messages.contains { $0.id == streamingMessageID }
    }

    private func openNewConversation(_ id: UUID, bot: NativeChatBot?) {
        let startsFromUnassignedComposer = activeID == nil && bot == nil
        activeID = id
        if let bot, let workspaceID = nativeWorkspace.workspaceID {
            nativeWorkspace.attention.viewed(workspaceID: workspaceID, botID: bot.id, conversationID: id)
        }
        if startsFromUnassignedComposer {
            let text = drafts.removeValue(forKey: nil)
            let documents = stagedDocuments.removeValue(forKey: nil)
            if let text { restoreComposerText(text) }
            if let documents { pendingDocuments = documents }
            if text != nil || documents != nil {
                composerChanged(in: nil)
                composerChanged(in: id)
            }
            pendingImages = stagedAttachments.removeValue(forKey: nil) ?? pendingImages
        }
    }

    /// Create a thread or reuse an empty one for this route. A Mac Chat can open before a preferred
    /// LUMI model is ready. Sending still requires a live model selection.
    @discardableResult
    public func newConversation(bot: NativeChatBot? = nil) -> Conversation? {
        newConversation(bot: bot, apiService: nil)
    }

    private func newConversation(bot: NativeChatBot?, apiService: OnlineService?) -> Conversation? {
        guard !conversationEraseInProgress else { return nil }
        // New Chat is an explicit intent even when it reuses the one empty placeholder and activeID does
        // not change; any historical restore attached to that placeholder is no longer authoritative.
        cancelModelRestore?()
        let mode: ESPAMode = bot == nil ? workspaceMode : .epsa
        let macChat = bot == nil && settings.usesMacLumiForLocalChat
        let explicitAPI = macChat ? apiService : nil
        let currentBot = bot.flatMap { requested in
            nativeWorkspace.bots.first { $0.id == requested.id && !$0.archived }
        }
        let initialHostModel = currentBot.flatMap { nativeWorkspace.initialModel(for: $0) }
            ?? (macChat && explicitAPI == nil ? preferredMacLumiModel : nil)
        let workspace = bot != nil || initialHostModel != nil ? nativeWorkspace.workspaceID : nil
        guard bot == nil || (workspace != nil && currentBot != nil) else { return nil }
        let seed = macChat ? explicitAPI.map(generationModel(for:)) : currentGenerationModel()
        let modelID = seed?.modelID ?? (macChat ? "" : settings.defaultModelID)
        if let existing = conversations.first(where: {
            $0.resolvedMode == mode && $0.messages.isEmpty && $0.botID == bot?.id && $0.hostWorkspaceID == workspace
                && (initialHostModel == nil || $0.hostModel == nil || $0.hostModel?.id == initialHostModel?.id)
                && composerRecord(in: $0.id).isEmpty
        }),
           let i = conversations.firstIndex(where: { $0.id == existing.id }) {
            // Reusing a leftover empty thread must also refresh its model seed — it may have been
            // created under a different model, and a stale seed survives relaunch as a surprise switch.
            if macChat || seed != nil {
                conversations[i].modelID = modelID
                conversations[i].variantID = seed?.variantID ?? ""
            }
            if (bot != nil || macChat) && conversations[i].hostModel == nil {
                conversations[i].hostModel = initialHostModel
            }
            if macChat { explicitAPISelections[existing.id] = explicitAPI }
            persist(conversations[i])
            materializeToolPolicyIfNeeded(at: i)
            openNewConversation(existing.id, bot: bot)
            return conversations[i]
        }
        var convo = Conversation(modelID: modelID,
                                 variantID: seed?.variantID ?? "",
                                 toolPolicy: globalToolTemplate())
        #if os(macOS)
        convo.workspaceMode = mode
        if mode == .work { convo.coding = .init(mode: .plan) }
        #endif
        convo.botID = bot?.id
        convo.botName = currentBot?.name
        convo.hostWorkspaceID = workspace
        convo.hostModel = initialHostModel
        conversations.insert(convo, at: 0)
        if let explicitAPI { explicitAPISelections[convo.id] = explicitAPI }
        openNewConversation(convo.id, bot: bot)
        // Persist immediately so an empty thread remains available in the list after relaunch.
        // Reuse above keeps empty threads with the same route from accumulating.
        persist(convo)
        return convo
    }

    /// The current global tool template copied into a NEW conversation (spec §14: new conversations
    /// copy the template once at creation; later global changes affect new conversations only).
    private func globalToolTemplate() -> ConversationToolPolicy? {
        guard agentRuns != nil else { return nil }
        return currentToolPolicy(materializedFromGlobalTemplate: true)
    }

    /// Builds the current user selection into a conversation tool policy. Shared by the one-time
    /// global template copy and the Chat options menu's explicit per-conversation edits.
    private func currentToolPolicy(materializedFromGlobalTemplate: Bool, preservingPins: [AgentToolLogicalID] = []) -> ConversationToolPolicy? {
        // The policy is the USER's selection (Tools screen), mapped to logical ids; the runtime's
        // selector and catalog decide which of those are adapted and advertised for a pass.
        var allowed = settings.builtInToolConfig.enabled.compactMap { id in
            try? AgentToolLogicalID(providerID: "builtin", name: id.rawValue)
        }
        allowed.append(contentsOf: agentMCPToolLogicalIDs?() ?? [])
        if settings.effectiveSandboxEnabled, let connection = settings.sandboxConnection,
           let tools = try? OpenSandboxTool.descriptors(connection: connection) {
            allowed.append(contentsOf: tools.map(\.id.logicalID))
        }
        let deduped = Array(Set(allowed)).sorted()
        let dedupedPins = Array(Set(preservingPins.filter { deduped.contains($0) })).sorted()
        return try? ConversationToolPolicy(
            masterEnabled: settings.toolsEnabled,
            allowedToolIDs: deduped,
            pinnedToolIDs: dedupedPins,
            selectionPolicyVersion: 1,
            materializedFromGlobalTemplate: materializedFromGlobalTemplate
        )
    }

    /// Explicit per-conversation edit from the Chat options menu: the toggles there are the
    /// conversation-local surface, so they must apply to the NEXT send in THIS thread. Global
    /// Settings changes alone never expand an existing policy (spec §14); a menu toggle is the
    /// explicit edit that does.
    public func applyCurrentToolSelectionToActiveConversation() {
        guard let idx = conversations.firstIndex(where: { $0.id == activeID }),
              let policy = currentToolPolicy(materializedFromGlobalTemplate: false, preservingPins: conversations[idx].toolPolicy?.pinnedToolIDs ?? [])
        else { return }
        conversations[idx].toolPolicy = policy
        persist(conversations[idx])
    }

    public func setToolPinned(_ tool: AgentToolLogicalID, pinned: Bool) {
        guard let index = conversations.firstIndex(where: { $0.id == activeID }),
              let policy = conversations[index].toolPolicy, policy.allowedToolIDs.contains(tool) else { return }
        var pins = Set(policy.pinnedToolIDs)
        if pinned {
            guard pins.contains(tool) || pins.count < 8 else {
                showToast(Toast("You can pin up to eight tools.", kind: .warning))
                return
            }
            pins.insert(tool)
        } else { pins.remove(tool) }
        guard let updated = try? ConversationToolPolicy(
            masterEnabled: policy.masterEnabled, allowedToolIDs: policy.allowedToolIDs, pinnedToolIDs: pins,
            selectionPolicyVersion: policy.selectionPolicyVersion, materializedFromGlobalTemplate: false
        ) else { return }
        conversations[index].toolPolicy = updated
        persist(conversations[index])
    }

    /// One-time materialization for a legacy conversation on its first agent-runtime edit/run
    /// (spec §14). Later global changes never silently expand an existing policy.
    private func materializeToolPolicyIfNeeded(at index: Int) {
        guard agentRuns != nil else { return }
        if conversations[index].toolPolicy == nil,
           let template = globalToolTemplate() {
            conversations[index].toolPolicy = template
            persist(conversations[index])
        }
    }

    /// Set by the app shell: activate the given (modelID, variantID) if installed. Called when the user
    /// opens a conversation whose remembered model differs from the resident one — a thread keeps ITS
    /// model across relaunches instead of silently falling back to the Settings default.
    public var restoreModel: (@MainActor (_ modelID: String, _ variantID: String) -> Void)?
    /// Set by the app shell: logical ids of MCP tools explicitly discovered through the server
    /// setup/refresh flow. They join the built-in selection in every newly materialized policy.
    public var agentMCPToolLogicalIDs: (@MainActor () -> [AgentToolLogicalID])?
    /// Canonicalizes an exact or legacy persisted variant id using the same installed-model resolver that
    /// will perform restoration. Without this, one legacy Explore id appears to match every quant sibling.
    public var resolvePersistedVariantID: (@MainActor (_ modelID: String, _ variantID: String) -> String?)?
    /// Selecting another thread (including one that already matches the current model) invalidates any
    /// older asynchronous restore. AppContainer wires this to its latest-selection-wins restore task.
    public var cancelModelRestore: (@MainActor () -> Void)?

    public func select(_ id: UUID) {
        guard !conversationEraseInProgress else { return }
        guard let conversation = conversations.first(where: { $0.id == id }) else { return }
        // A list-row tap is immediately followed by ChatDetailView.onAppear on compact navigation. The
        // activeID observer cancels only when the row truly changes; the shell-level restore request then
        // makes the pair share one engine load.
        activeID = id
        if pendingMacRun?.pendingMail == true { restorePendingMacChatRun() }
        markedUnreadDuringVisit = false
        readUnreadPosition(in: conversation)
        restoreConversationModelIfNeeded()
    }

    /// Ask the shell to bring back the active conversation's own model and variant when they differ from
    /// the resident selection. Never mid-stream; empty model ids (a modelless placeholder thread) are left
    /// alone, and an empty legacy variant id means "any installed variant of this model".
    public func restoreConversationModelIfNeeded() {
        applyPreferredMacLumiToEmptyChat()
        let activeCloudThread = activeConversation.flatMap {
            OnlineModelIdentity.serviceParts(fromConversationModelID: $0.modelID)
        } != nil
        guard !conversationEraseInProgress, (!settings.usesMacLumiForLocalChat || activeCloudThread), !usesHost,
              let convo = activeConversation, !convo.modelID.isEmpty else { return }
        if streaming != nil {
            deferredLocalModelRestore = settings.requiresConversationModel
            return
        }
        // An online thread remembers the service model id; reopen it by arming the same selection.
        // No local weights are involved, so there is nothing to load or restore.
        if let parts = OnlineModelIdentity.serviceParts(fromConversationModelID: convo.modelID) {
            if settings.unifiedSetup && (!settings.isCloudServiceApproved(parts.serviceID)
                || !settings.onlineServices.contains(where: { $0.id == parts.serviceID })) {
                settings.openAIOnlineEnabled = false
                return
            }
            // Re-arm the exact service the thread used. If the service was deleted, recreate a minimal
            // entry so the thread's model identity stays truthful and sends fail closed on the missing key.
            if settings.onlineServices.contains(where: { $0.id == parts.serviceID }) {
                var existing = settings.onlineServices.first { $0.id == parts.serviceID }!
                existing.modelID = parts.model
                existing.isEnabled = true
                settings.upsertOnlineService(existing)
            } else {
                settings.upsertOnlineService(OnlineService(
                    id: parts.serviceID,
                    name: parts.serviceID,
                    baseURL: settings.openAIBaseURL,
                    modelID: parts.model,
                    isEnabled: true
                ))
            }
            return
        }
        #if os(iOS)
        if settings.unifiedSetup && settings.openAIOnlineEnabled { settings.openAIOnlineEnabled = false }
        #endif
        let modelDiffers = convo.modelID != activeModel?.model.id
        let variantDiffers: Bool
        if !convo.variantID.isEmpty,
           let canonicalID = resolvePersistedVariantID?(convo.modelID, convo.variantID) {
            variantDiffers = activeModel?.variant.id != canonicalID
        } else {
            variantDiffers = !convo.variantID.isEmpty
                && !(activeModel?.variant.matchesPersistedID(convo.variantID) ?? false)
        }
        guard modelDiffers || variantDiffers else { return }
        restoreModel?(convo.modelID, convo.variantID)
    }

    /// Stop generation, invalidate queued saves, and wait for every save that already reached the store.
    /// Call this before deleting conversation files; while it is active, `persist` rejects new snapshots.
    public func quiesceForConversationErase() async {
        conversationEraseReservations += 1
        if conversationEraseReservations == 1 {
            conversationEraseInProgress = true
            persistenceEpoch &+= 1
            cancelModelRestore?()
        }

        let launches = Array(workflowLaunchTasks.values)
        for task in launches { task.cancel() }
        for task in launches { await task.value }
        workflowLaunchTasks.removeAll()
        let generation = genTask
        if streaming != nil { stop() }
        generation?.cancel()
        await generation?.value

        // `commitStream` may have queued its final snapshot while the generation task was unwinding. The
        // erase epoch makes that persist a no-op, but waiting for the current tail also drains any save
        // that had already crossed the epoch check and entered ConversationStore.
        let tail = persistenceTail
        await tail?.value
        await flushComposerDrafts()
        persistenceTail = nil
    }

    /// Finish the coordinated erase. A failed disk erase keeps the visible conversation mirror so the UI
    /// does not claim those chats vanished; a successful one returns every conversation-scoped value to a
    /// fresh state. Full-app erase additionally clears registry/token-derived caches and session toggles.
    public func finishConversationErase(succeeded: Bool, resetSessionState: Bool) {
        genTask?.cancel()
        genTask = nil
        streaming = nil
        streamingMessageID = nil
        imagesBeingSaved.removeAll()
        if succeeded {
            conversations = []
            activeID = nil
            locallyRemovedConversationIDs.removeAll()
            nativeWorkspace.attention.reset(keepingReplyPreferences: !resetSessionState)
            nativeWorkspace.removeWorkspaceTaskRecords()
            replyNotifications.clear()
            settings.lastComposerConversationID = nil
        }
        if succeeded || resetSessionState {
            drafts.removeAll()
            replyTargets.removeAll()
            pendingComposerSends.removeAll()
            composerChanges.removeAll()
            editedComposerScopes.removeAll()
            failedComposerWrites.removeAll()
            composerFailureBannerID = nil
            restoredDraftConversationID = nil
            stagedAttachments.removeAll()
            stagedDocuments.removeAll()
            restoreComposerText("")
            pendingImages.removeAll()
            pendingDocuments.removeAll()
            pendingSaveFailures.removeAll()
            persistFailureBannerID = nil
            cachedRegistry = nil
            cachedRegistrySignature = nil
            bannerDismissTask?.cancel()
            bannerDismissTask = nil
            banner = nil
            bannerAction = nil
        }
        if resetSessionState {
            thinkingEnabled = settings.thinkingDefault
        }
        persistenceTail = nil
        conversationEraseReservations = max(0, conversationEraseReservations - 1)
        conversationEraseInProgress = conversationEraseReservations > 0
    }

    /// Compatibility entry point for tests/embedders that have already erased the store. Production
    /// deletion paths first await `quiesceForConversationErase()` and then call the explicit finisher.
    public func reloadAfterWipe() {
        conversationEraseReservations = max(1, conversationEraseReservations)
        finishConversationErase(succeeded: true, resetSessionState: true)
    }

    public func rename(_ id: UUID, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[i].title = trimmed
        persist(conversations[i])
    }

    /// The project tags assigned to one conversation (spec §20: pure tag grouping, many-to-many).
    public func projectTags(for id: UUID) -> [String] {
        conversations.first(where: { $0.id == id })?.projectTagList ?? []
    }

    /// Replace a conversation's full tag set (normalized: trimmed, deduplicated, sorted).
    public func setProjectTags(_ tags: [String], for id: UUID) {
        guard let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[i].projectTags = Self.normalizedProjectTags(tags.map(canonicalProjectTag))
        persist(conversations[i])
    }

    /// Toggle one tag on/off for a conversation.
    public func toggleProjectTag(_ tag: String, on id: UUID) {
        let canonical = canonicalProjectTag(tag)
        guard !canonical.isEmpty, let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        var tags = conversations[i].projectTagList
        if let index = tags.firstIndex(where: { $0.caseInsensitiveCompare(canonical) == .orderedSame }) {
            tags.remove(at: index)
        } else {
            tags.append(canonical)
        }
        conversations[i].projectTags = Self.normalizedProjectTags(tags)
        persist(conversations[i])
    }

    /// Every project tag in use, sorted — the tag picker and the list filter share this source.
    public var allProjectTags: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for convo in modeConversations {
            for tag in convo.projectTagList where seen.insert(tag.lowercased()).inserted {
                result.append(tag)
            }
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// How many conversations carry a tag (case-insensitive) — shown in the tag picker.
    public func projectTagCount(_ tag: String) -> Int {
        conversations.reduce(into: 0) { count, convo in
            if convo.projectTagList.contains(where: {
                $0.caseInsensitiveCompare(tag) == .orderedSame
            }) {
                count += 1
            }
        }
    }

    /// Rename a project tag across every conversation (case-insensitive match). The new spelling
    /// becomes canonical; if it already exists elsewhere its spelling is reused.
    public func renameProjectTag(_ oldTag: String, to newTag: String) {
        let trimmed = newTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let canonical = allProjectTags.first(where: {
            $0.caseInsensitiveCompare(trimmed) == .orderedSame
        }) ?? trimmed
        for i in conversations.indices {
            let tags = conversations[i].projectTagList
            var changed = false
            let renamed = tags.map { tag -> String in
                if tag.caseInsensitiveCompare(oldTag) == .orderedSame {
                    changed = true
                    return canonical
                }
                return tag
            }
            if changed {
                conversations[i].projectTags = Self.normalizedProjectTags(renamed)
                persist(conversations[i])
            }
        }
    }

    /// Delete a project tag from every conversation (case-insensitive match).
    public func deleteProjectTag(_ tag: String) {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        for i in conversations.indices {
            let tags = conversations[i].projectTagList
            let remaining = tags.filter {
                $0.caseInsensitiveCompare(trimmed) != .orderedSame
            }
            if remaining.count != tags.count {
                conversations[i].projectTags = Self.normalizedProjectTags(remaining)
                persist(conversations[i])
            }
        }
    }

    /// Reuses the spelling of an existing tag (case-insensitive), so "work" and "Work" never appear
    /// as two picker entries — the first-seen spelling wins everywhere.
    private func canonicalProjectTag(_ tag: String) -> String {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        return allProjectTags.first(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame })
            ?? trimmed
    }

    private static func normalizedProjectTags(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        let trimmed = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return trimmed.filter { seen.insert($0.lowercased()).inserted }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public func togglePin(_ id: UUID) {
        guard let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[i].pinned.toggle()
        let convo = conversations[i]
        conversations.sort(by: Self.recency)
        persist(convo)
    }

    /// Soft-delete with an Undo affordance (DESIGN §4 — irreversible loss gets undo, not just confirm).
    /// Rolls the mirror back if the on-disk tombstone write fails (so mirror and disk never diverge), and
    /// schedules a hard-delete once the Undo window lapses so a "deleted" chat doesn't linger on disk.
    public func delete(_ id: UUID) {
        guard !botHistoryMutationIDs.contains(id) else { return }
        if pendingHostAttachmentWrite == id {
            showToast(Toast(interfaceText("正在保存图片，请稍后再删除聊天。"), kind: .warning, autoDismiss: 3))
            return
        }
        guard let removed = conversations.first(where: { $0.id == id }) else { return }
        let previousActive = activeID
        locallyRemovedConversationIDs.insert(id)
        explicitAPISelections.removeValue(forKey: id)
        conversations.removeAll { $0.id == id }
        if activeID == id {
            activeID = modeConversations.first?.id
            restoreConversationModelIfNeeded()
        }
        // Optimistic: offer Undo instantly. The disk write + failure-rollback happen behind it.
        showToast(Toast("Conversation deleted", actionTitle: "Undo", autoDismiss: Self.undoWindow),
                  action: { [weak self] in self?.restore(removed) })
        let epoch = persistenceEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.store.softDelete(id)
                guard self.persistenceEpoch == epoch, !self.conversationEraseInProgress else { return }
                self.scheduleTombstoneSweep([removed])
            } catch {
                guard self.persistenceEpoch == epoch, !self.conversationEraseInProgress else { return }
                // Roll the mirror back — disk still has it live, so the list must too (guarded so a race
                // with a just-tapped Undo can't double-insert it).
                if !self.conversations.contains(where: { $0.id == id }) {
                    self.locallyRemovedConversationIDs.remove(id)
                    self.conversations.append(removed)
                    self.conversations.sort(by: Self.recency)
                    self.activeID = previousActive
                    self.restoreConversationModelIfNeeded()
                }
                self.showToast(Toast("Couldn't delete the conversation.", kind: .error, autoDismiss: 4))
            }
        }
    }

    func botHistoryRemoval(for target: NativeBotProfileTarget) -> BotHistoryRemoval? {
        guard !conversationEraseInProgress, botHistoryMutationIDs.isEmpty else { return nil }
        let history = botConversations(botID: target.botID, workspaceID: target.workspaceID)
        guard !history.isEmpty, !history.contains(where: isGenerating(for:)) else { return nil }
        return BotHistoryRemoval(target: target, chatIDs: Set(history.map(\.id)))
    }

    func exportBotHistory(_ target: NativeBotProfileTarget) async throws -> BotHistoryExport {
        guard !conversationEraseInProgress else { throw ConversationEraseInProgressError() }
        let history = botConversations(botID: target.botID, workspaceID: target.workspaceID)
        guard !history.isEmpty else { throw CocoaError(.fileNoSuchFile) }
        let epoch = persistenceEpoch
        let export = try await BotHistoryExport.write(target: target, conversations: Array(history.reversed()),
            streamingMessageID: streamingMessageID, store: store, pendingImageBytes: imagesBeingSaved)
        guard persistenceEpoch == epoch, !conversationEraseInProgress else { throw CancellationError() }
        return export
    }

    func clearBotHistory(_ removal: BotHistoryRemoval) async {
        guard !conversationEraseInProgress, botHistoryMutationIDs.isEmpty else { return }
        let target = removal.target
        let scope = removal.chatIDs
        let matching = conversations.filter { scope.contains($0.id) && target.contains($0) }
        guard !scope.isEmpty, matching.count == scope.count, !matching.contains(where: isGenerating(for:)) else {
            showToast(Toast(interfaceText("聊天记录已变更，请重新确认。"), kind: .warning))
            return
        }
        botHistoryMutationIDs = scope
        defer { botHistoryMutationIDs.removeAll() }
        let epoch = persistenceEpoch
        await persistenceTail?.value
        await flushComposerDrafts()
        guard persistenceEpoch == epoch, !conversationEraseInProgress else { return }

        do {
            try await store.setTombstones(scope, deleted: true)
        } catch {
            if persistenceEpoch == epoch, !conversationEraseInProgress {
                showToast(Toast(interfaceText("未能清空本机聊天记录。"), kind: .error))
            }
            return
        }
        guard persistenceEpoch == epoch, !conversationEraseInProgress else { return }
        let removed = conversations.filter { scope.contains($0.id) }
        let previousSelection = activeID.flatMap { scope.contains($0) ? $0 : nil }
        locallyRemovedConversationIDs.formUnion(scope)
        for id in scope { explicitAPISelections.removeValue(forKey: id) }
        conversations.removeAll { scope.contains($0.id) }
        if previousSelection != nil { activeID = nil }
        let attention = nativeWorkspace.attention
        let previousUnread = attention.status(workspaceID: target.workspaceID, botID: target.botID)
        attention.discardUnread(conversationIDs: scope, workspaceID: target.workspaceID, botID: target.botID,
                                clearLegacyUnread: !conversations.contains(where: { target.contains($0) }))
        let selectionAfterClear = activeID
        showToast(Toast(interfaceText("已清空 \(removed.count) 个本机聊天"), actionTitle: interfaceText("撤销"), autoDismiss: Self.undoWindow),
                  action: { [weak self] in
            Task {
                await self?.restoreBotHistory(removed, removal: removal, unread: previousUnread,
                                              previousSelection: previousSelection, fallback: selectionAfterClear)
            }
        })
        scheduleTombstoneSweep(removed)
    }

    private func restoreBotHistory(_ removed: [Conversation], removal: BotHistoryRemoval, unread: NativeBotAttention,
                                   previousSelection: UUID?, fallback: UUID?) async {
        guard !conversationEraseInProgress, botHistoryMutationIDs.isEmpty else { return }
        botHistoryMutationIDs = removal.chatIDs
        defer { botHistoryMutationIDs.removeAll() }
        let epoch = persistenceEpoch
        do {
            try await store.setTombstones(removal.chatIDs, deleted: false)
        } catch {
            if persistenceEpoch == epoch, !conversationEraseInProgress {
                showToast(Toast(interfaceText("未能恢复本机聊天记录。"), kind: .error))
            }
            return
        }
        guard persistenceEpoch == epoch, !conversationEraseInProgress else { return }
        locallyRemovedConversationIDs.subtract(removal.chatIDs)
        conversations.append(contentsOf: removed)
        conversations.sort(by: Self.recency)
        let target = removal.target
        nativeWorkspace.attention.restoreUnread(unread, conversationIDs: removal.chatIDs,
                                                workspaceID: target.workspaceID, botID: target.botID)
        if let previousSelection, activeID == fallback { select(previousSelection) }
    }

    private func restore(_ convo: Conversation) {
        let epoch = persistenceEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.store.restore(convo.id)   // only re-add on success, else mirror/disk diverge
                guard self.persistenceEpoch == epoch, !self.conversationEraseInProgress else { return }
                self.locallyRemovedConversationIDs.remove(convo.id)
                self.conversations.append(convo)
                self.conversations.sort(by: Self.recency)
                self.activeID = convo.id
                self.restoreConversationModelIfNeeded()
            } catch {
                guard self.persistenceEpoch == epoch, !self.conversationEraseInProgress else { return }
                self.showToast(Toast("Couldn't restore the conversation.", kind: .error, autoDismiss: 4))
            }
        }
    }

    /// Purge a soft-deleted conversation's file once its in-session Undo window has passed — unless it was
    /// undone (restored back into the mirror). Keeps the tombstone honest without stranding data on disk.
    private func scheduleTombstoneSweep(_ removed: [Conversation]) {
        let scope = removed.map { (id: $0.id, workspaceID: $0.hostWorkspaceID, botID: $0.botID) }
        let epoch = persistenceEpoch
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((Self.undoWindow + 0.5) * 1_000_000_000))
            guard let self, self.persistenceEpoch == epoch, !self.conversationEraseInProgress else { return }
            let live = Set(self.conversations.map(\.id))
            let eligible = Set(scope.map(\.id)).subtracting(live)
            guard let purged = try? await self.store.purgeTombstones(eligible), self.persistenceEpoch == epoch else { return }
            for (id, workspaceID, botID) in scope where purged.contains(id) {
                self.nativeWorkspace.removeWorkspaceTaskRecords(conversationID: id)
                self.replyTargets[id] = nil
                self.drafts[id] = nil
                self.stagedDocuments[id] = nil
                self.stagedAttachments[id] = nil
                self.pendingComposerSends[id] = nil
                self.pendingSaveFailures[id] = nil
                if let workspaceID, let botID {
                    self.nativeWorkspace.attention.discardUnread(conversationID: id, workspaceID: workspaceID, botID: botID)
                }
            }
        }
    }

    private func beginModelTransfer(_ id: UUID, conversationID: UUID, searchedWeb: Bool = false) {
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == id }) else { return }
        var record = ChatTransferRecord(id: id, model: currentGenerationModel()?.displayName)
        record.externalToolActivity = searchedWeb
        if !isOnlineActive, let activeModel {
            record.modelID = activeModel.model.id
            record.modelDisplayLabel = ModelDisplayLabel.local(activeModel.model, variant: activeModel.variant)
        }
        record.sampleLocalProcess()
        // Measurements appear only once an actual local model event confirms execution.
        record.processFootprint = nil
        conversations[ci].messages[mi].transfer = record
    }

    private func browserForTurn(request: String, typed: String?, assistantID: UUID, conversationID: UUID) -> NativeBrowserAgent {
        let capture = WebsiteTrafficCapture { [weak self] traffic in
            self?.recordWebsiteTraffic(traffic, assistantID: assistantID, conversationID: conversationID)
        }
        return NativeBrowserAgent(conversationID: conversationID, request: request, typed: typed, trafficCapture: capture,
                                  searchWeb: searchPublicWebOnDevice)
    }

    private func recordWebsiteTraffic(_ traffic: ChatTransferRecord.WebsiteTraffic, assistantID: UUID, conversationID: UUID) {
        guard streaming?.messageID == assistantID, !traffic.entries.isEmpty else { return }
        updateHostMessage(assistantID, in: conversationID) { message in
            var record = message.transfer ?? ChatTransferRecord(id: assistantID)
            record.websiteTraffic = traffic
            record.externalToolActivity = true
            message.transfer = record
        }
    }

    /// Persist the first receipt, state transitions and periodic progress. The send path must have
    /// finished accepting attachments before invoking this checkpoint.
    private func checkpointTransfer(conversationIndex ci: Int, messageIndex mi: Int) {
        guard let record = conversations[ci].messages[mi].transfer else { return }
        let now = Date()
        if let last = lastTransferCheckpoint, last.id == record.id, last.state == record.state,
           now.timeIntervalSince(last.time) < 5 { return }
        lastTransferCheckpoint = (record.id, now, record.state)
        var snapshot = conversations[ci]
        if let state = streaming, state.messageID == record.id {
            snapshot.messages[mi].answer = state.answer
            if !state.reasoning.isEmpty { snapshot.messages[mi].reasoning = state.reasoning }
        }
        persist(snapshot)
    }

    private func observeAgentTransfer(_ event: AgentEventRecord, messageID: UUID, conversationID: UUID) {
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == messageID }),
              var record = conversations[ci].messages[mi].transfer else { return }
        let time = Date(timeIntervalSince1970: Double(event.timestamp.rawValue) / 1_000)
        switch event.event {
        case .statusChanged(let status) where status.state == .generating:
            record.privacyInspection = event.privacy
        case .modelAttemptOutcome(let outcome):
            let status: String
            switch outcome {
            case .completed:
                status = "已返回"
                if streamingMessageID == messageID, let model = streaming?.generatedBy {
                    record.model = model.displayName
                    record.modelID = model.modelID
                    record.engine = model.engine.rawValue
                    if model.engine != .online { record.executedOn = .current }
                }
            case .interrupted: status = "已中断"
            case .failed: status = "失败"
            }
            guard !record.steps.contains(where: { $0.id == event.eventID.rawValue }) else { return }
            record.steps.append(.init(id: event.eventID.rawValue, name: "模型调用", status: status,
                                      destination: record.executedOn?.name, at: time))
            record.steps[record.steps.count - 1].privacyInspection = event.privacy ?? record.privacyInspection
            record.steps[record.steps.count - 1].masking = event.masking
            record.masking = event.masking
            if event.masking?.destination == .cloud { record.executedOn = .cloud }
            #if os(iOS)
            if case .completed(let completion) = outcome, let frame = agentContextFrames[messageID] {
                record.contextUsage = .init(limit: frame.limit, reserve: frame.reserve,
                                            parts: Self.contextParts(frame, input: Int(clamping: completion.usage.inputTokens)),
                                            estimated: false)
            }
            #endif
        case .toolIntentRecorded(let request):
            let id = request.invocationID?.rawValue ?? event.eventID.rawValue
            if let index = record.steps.firstIndex(where: { $0.id == id }) {
                // A reopened journal replays the intent before the outcome. Rebuild that pair once.
                record.steps[index].privacyInspection = event.privacy
                break
            }
            let network = request.plan.destination?.kind == .networkEndpoint
            let name = request.plan.subjectID.split(separator: ":").last.map(String.init) ?? "工具"
            #if os(iOS)
            let web = AgentMonitorLabels.webTool(name)
            let detail = web == nil ? nil : request.plan.canonicalArguments.flatMap { AgentMonitorLabels.detail(argumentsJSON: $0.string) }
            var step = ChatTransferRecord.Step(id: id, name: AgentMonitorLabels.label(name), status: "running",
                                               destination: network ? "network" : "device", detail: detail, at: time)
            step.callID = id.uuidString
            step.kind = AgentMonitorLabels.kind(name)
            record.steps.append(step)
            #else
            let location: String? = network ? "网络服务" : (request.plan.destination?.kind == .privateDataStore ? "设备数据" : nil)
            record.steps.append(.init(id: id, name: name, status: "已请求", destination: location, at: time))
            #endif
            record.steps[record.steps.count - 1].privacyInspection = event.privacy
        case .toolOutcomeRecorded(let invocation, let outcome):
            guard let index = record.steps.lastIndex(where: { $0.id == invocation.rawValue }) else { return }
            if let inspection = event.privacy {
                record.steps[index].privacyInspection = .combine([record.steps[index].privacyInspection, inspection].compactMap { $0 })
            }
            #if os(iOS)
            if record.steps[index].destination == "network" { record.externalToolActivity = true }
            switch outcome {
            case .completed(let results):
                record.steps[index].status = "done"
                let text = results.compactMap { if case .text(let t) = $0 { t.value } else { nil } }.joined(separator: "\n")
                recordPhoneToolUsage(text, record: &record, index: index, messageID: messageID)
            case .failed: record.steps[index].status = "failed"
            case .uncertain: record.steps[index].status = "结果待确认"
            }
            #else
            switch outcome {
            case .completed:
                record.steps[index].status = "已返回"
                if record.steps[index].destination == "网络服务" { record.externalToolActivity = true }
            case .failed: record.steps[index].status = "失败"
            case .uncertain: record.steps[index].status = "结果待确认"
            }
            #endif
        #if os(iOS)
        case .terminal:
            agentContextFrames[messageID] = nil
            return
        #endif
        default: return
        }
        record.updatedAt = max(record.updatedAt, time)
        conversations[ci].messages[mi].transfer = record
        checkpointTransfer(conversationIndex: ci, messageIndex: mi)
    }

    #if os(iOS)
    /// Context window of each running iPhone agent turn: its size, the reply reserve and the tool-result tokens
    /// fed back so far, for the composer's context ring.
    private struct AgentContextFrame {
        var limit: Int
        var reserve: Int
        /// Estimated tokens of each part the run sends; scaled to the model's real input count per step.
        var system: Int
        var tools: Int
        var messages: Int
        var toolResults = 0
    }
    private var agentContextFrames: [UUID: AgentContextFrame] = [:]

    /// The same parts the Mac reports (system, tools, messages, toolResults), summing to the step's real input.
    private static func contextParts(_ frame: AgentContextFrame, input: Int) -> [ChatTransferRecord.ContextUsage.Part] {
        let estimates = [("system", frame.system), ("tools", frame.tools), ("messages", frame.messages),
                         ("toolResults", frame.toolResults)]
        let known = estimates.reduce(0) { $0 + $1.1 }
        guard known > 0, input > 0 else { return input > 0 ? [.init(key: "input", tokens: input)] : [] }
        var parts = estimates.map { ChatTransferRecord.ContextUsage.Part(key: $0.0, tokens: $0.1 * input / known) }
        // Rounding remainder goes to the conversation, so the parts add up to exactly what the model read.
        let rest = input - parts.reduce(0) { $0 + $1.tokens }
        parts[2] = .init(key: "messages", tokens: parts[2].tokens + rest)
        return parts.filter { $0.tokens > 0 }
    }

    private func recordPhoneToolUsage(_ text: String, record: inout ChatTransferRecord, index: Int, messageID: UUID) {
        if var frame = agentContextFrames[messageID] {
            frame.toolResults += TokenEstimate.tokens(in: text)
            agentContextFrames[messageID] = frame
        }
        // Only the bounded web summary belongs in the persisted monitor, never a private tool's output.
        let step = record.steps[index]
        let web: AgentMonitorLabels.WebTool
        switch step.name {
        case AgentMonitorLabels.label(ESPAWebTools.searchToolName): web = .search
        case AgentMonitorLabels.label(ESPAWebTools.fetchToolName): web = .fetch
        default: return
        }
        for row in AgentMonitorLabels.traffic(text) {
            record.appendWebsiteTraffic(upload: true, site: row.site,
                                        title: (web == .search ? "搜索：" : "读取：") + row.source,
                                        text: step.detail, bytes: row.sent)
            record.appendWebsiteTraffic(upload: false, site: row.site, title: row.source + " · " + row.result,
                                        text: nil, bytes: row.received)
        }
        record.steps[index].output = AgentMonitorLabels.webSummary(web, text: text)
    }

    /// Estimated parts of an iPhone agent turn, refreshed after compaction (see compactIfNeeded).
    private func agentContextFrame(conversationID: UUID, window: Int) -> AgentContextFrame {
        let convo = conversation(id: conversationID)
        let searches = localAgentSearches(convo)
        var system = TokenEstimate.tokens(in: composedSystemPrompt())
        if searches { system += TokenEstimate.tokens(in: ESPAWebTools.instructions) + 16 }
        if let compaction = convo?.compaction { system += TokenEstimate.tokens(in: ConversationCompactor.note(compaction.summary)) }
        let schemas = (searches ? [ESPAWebTools.searchSchema, ESPAWebTools.fetchSchema] : [])
        let tools = schemas.reduce(0) { total, schema in
            total + TokenEstimate.tokens(in: schema.name + schema.description
                + schema.parameters.map { $0.name + $0.description }.joined()) + 24
        } + ((convo?.toolPolicy?.masterEnabled ?? settings.toolsEnabled) ? 160 : 0)
        let live = ConversationCompactor.liveHistory(convo?.messages ?? [], compaction: convo?.compaction)
        let sent = live.last(where: { $0.role == .user }).map { AgentTopicIsolation.history(live, userTurnID: $0.id) } ?? live
        let messages = sent.filter { $0.role != .system && $0.hasVisibleContent }.reduce(0) { $0 + $1.approximateTokens }
        return AgentContextFrame(limit: window, reserve: min(max(conversationMaxTokens, 256), window / 2),
                                 system: system, tools: tools, messages: messages)
    }

    /// OpenCode-style compaction before an iPhone agent turn: past 75% of the window, fold the older turns into a
    /// summary written by the same model (an extractive summary when it cannot run) and save it on the thread.
    func compactIfNeeded(conversationID: UUID, assistantID: UUID) async {
        guard let convo = conversation(id: conversationID) else { return }
        let window = composerContextCapacity
        let reserve = min(max(conversationMaxTokens, 256), window / 2)
        // System prompt + the web instructions and tool descriptions the run adds (about 1K tokens).
        let fixed = TokenEstimate.tokens(in: composedSystemPrompt()) + 1_024
        let messages = convo.messages.filter { $0.id != assistantID }
        // An unrelated new request runs without the earlier turns (topic isolation): nothing to compact.
        if let userTurn = messages.last(where: { $0.role == .user }),
           AgentTopicIsolation.history(ConversationCompactor.liveHistory(messages, compaction: convo.compaction),
                                       userTurnID: userTurn.id).count
            < ConversationCompactor.liveHistory(messages, compaction: convo.compaction).count { return }
        guard let plan = ConversationCompactor.plan(messages: messages, compaction: convo.compaction,
                                                    window: window, reserve: reserve, fixedTokens: fixed) else { return }
        let stepID = UUID()
        updateAgentTransferStep(assistantID, conversationID: conversationID, id: stepID, status: "running")
        streaming?.warmingNote = interfaceText("正在压缩上下文…")
        let previous = convo.compaction?.summary
        let summaryTokens = min(2_048, max(512, window / 8))
        let turns = ConversationCompactor.summaryTurns(older: plan.older, previous: previous, window: window,
                                                       summaryTokens: summaryTokens)
        var summary = ""
        do {
            let params = Sampling(temperature: 0.2, maxTokens: summaryTokens, thinking: false, contextTokenCap: window)
            for try await delta in engine.generate(messages: turns, params: params) {
                if case .answer(let text) = delta { summary += text }
                try Task.checkCancellation()
            }
        } catch {
            summary = ""
        }
        summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelWritten = !summary.isEmpty
        if !modelWritten { summary = ConversationCompactor.extractiveSummary(older: plan.older, previous: previous) }
        streaming?.warmingNote = nil
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        conversations[ci].compaction = ConversationCompaction(summary: summary, throughMessageID: plan.throughMessageID,
                                                              modelWritten: modelWritten)
        persist(conversations[ci])
        agentContextFrames[assistantID] = agentContextFrame(conversationID: conversationID, window: window)
        updateAgentTransferStep(assistantID, conversationID: conversationID, id: stepID, status: "done",
                                output: interfaceText("已把较早的 \(plan.older.count) 条消息压缩成摘要"))
    }

    private func updateAgentTransferStep(_ messageID: UUID, conversationID: UUID, id: UUID, status: String,
                                         output: String? = nil) {
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == messageID }),
              var record = conversations[ci].messages[mi].transfer else { return }
        if let index = record.steps.firstIndex(where: { $0.id == id }) {
            record.steps[index].status = status
            if let output { record.steps[index].output = output }
        } else {
            var step = ChatTransferRecord.Step(id: id, name: interfaceText("上下文压缩"), status: status, destination: "device")
            step.callID = id.uuidString
            step.kind = .other
            record.steps.append(step)
        }
        record.updatedAt = Date()
        conversations[ci].messages[mi].transfer = record
    }
    #endif

    private func observeModelOutput() {
        guard remoteMessageID == nil, let id = streamingMessageID, let ci = conversations.firstIndex(where: { $0.id == activeID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == id }),
              var record = conversations[ci].messages[mi].transfer,
              record.state == .pending || record.state == .generating else { return }
        let now = Date()
        guard record.firstOutputAt == nil || now.timeIntervalSince(record.updatedAt) >= 1 else { return }
        if let model = streaming?.generatedBy {
            record.model = model.displayName
            record.modelID = model.modelID
            record.engine = model.engine.rawValue
            if model.engine != .online {
                record.executedOn = .current
                record.sampleLocalProcess()
            }
        }
        record.firstOutputAt = record.firstOutputAt ?? now
        record.updatedAt = now
        record.state = .generating
        conversations[ci].messages[mi].transfer = record
        checkpointTransfer(conversationIndex: ci, messageIndex: mi)
    }

    // MARK: - Sending

    var usesDailyAppTools: Bool {
        guard nativeWorkspace.online, nativeWorkspace.supportsDailyAppTools, let conversation = activeConversation,
              let model = nativeWorkspace.liveModel(for: conversation) else { return false }
        return model.ordinaryMacChatOnly != true || model.textToolCalls == true
    }

    public func send() {
        if prepareNativeDraft() { return }
        send(draftProposal: nil)
    }

    private var nativeDraftAction: (() -> Void)? {
        guard acceptingNewActions, !conversationEraseInProgress, !isStreaming, !isWorkflowDraft,
              !(activeID.map(botHistoryMutationIDs.contains) ?? false), replyQuote == nil,
              pendingDocuments.isEmpty, pendingImages.isEmpty else { return nil }
        let text = draft
        if let open = nativeWorkspace.openPhoneMessageDraft, let proposal = NativeMessageProposal.directDraft(from: text) {
            return { open(proposal) }
        }
        if let open = nativeWorkspace.openCalendarDraft, activeConversation?.botID == nil,
           NativeAccountTask.recognize(text) == nil,
           let command = NativeCalendarCommand(text: text), command.start != nil, !command.title.isEmpty {
            return { open(text) }
        }
        return nil
    }

    var canPrepareNativeDraft: Bool { nativeDraftAction != nil }

    @discardableResult
    func prepareNativeDraft() -> Bool {
        guard let action = nativeDraftAction else { return false }
        action()
        return true
    }

    var canRequestNativeDraftProposal: Bool {
        activeConversation?.botID != nil && canSend && pendingImages.isEmpty && pendingDocuments.isEmpty
    }

    func requestNativeDraftProposal(_ kind: NativeDraftProposalKind) {
        guard canRequestNativeDraftProposal else { return }
        send(draftProposal: kind)
    }

    private func send(draftProposal: NativeDraftProposalKind?, webContext: String? = nil, isQuoteLookup: Bool = false,
                      webReport: String? = nil, confirmedBrowserRequest: String? = nil,
                      websiteTraffic: ChatTransferRecord.WebsiteTraffic? = nil, filesConfirmed: Bool = false) {
        guard canSend, explicitAPICredentialAllowsSend(), macWebPolicyAllowsSend(draft) else { return }
        let text = activeOrdinaryChatLimits == nil ? draft.trimmingCharacters(in: .whitespacesAndNewlines) : draft
        let usesMac = usesHost
        let documents = pendingDocuments
        let stagedImages = pendingImages
        let images = stagedImages.map(\.data)
        var user = Message(role: .user, answer: text)
        user.nativeDraftProposalKind = draftProposal
        user.replyQuote = replyQuote
        user.documents = documents.isEmpty ? nil : documents
        guard documentFitsModel(user) else { return }
        if !usesMac, isOnlineActive {
            guard images.isEmpty, webContext == nil, confirmedBrowserRequest == nil else {
                showToast(Toast(interfaceText("请确认服务地址，移除图片或改用本机模型。"), kind: .warning))
                return
            }
            guard reviewCloudFiles((activeConversation?.messages ?? []) + [user], confirmed: filesConfirmed,
                                   resume: { $0.send(draftProposal: draftProposal, filesConfirmed: true) }) else { return }
        }
        let browseRequest = webContext == nil && stagedImages.isEmpty
            ? publicSearchRequest(for: user, in: activeConversation, confirmed: confirmedBrowserRequest) : nil
        let title = user.textOrDocumentName.isEmpty && !images.isEmpty ? "图片" : Self.autoTitle(from: user.textOrDocumentName)
        // Deterministic workflow trigger (spec §22): a standalone `/workflow` marker may appear
        // before, inside, or after the goal. URL path components and longer slash commands do not
        // match, so ordinary prose is never silently re-routed to the workflow runtime.
        if workspaceMode == .epsa, !usesMac, let goal = Self.workflowGoal(in: text) {
            guard images.isEmpty else {
                showToast(Toast(interfaceText("工作流暂不支持图片。图片已保留，请改为普通聊天或移除图片。"),
                                kind: .warning, autoDismiss: 5))
                return
            }
            guard !goal.isEmpty else {
                showToast(Toast("Add a goal with /workflow, e.g. /workflow research the topic",
                                kind: .warning, autoDismiss: 5))
                return
            }
            user.answer = goal
            startWorkflow(user: user)
            return
        }

        // Image capability belongs to the exact variant, not merely to the engine family: a text-only GGUF
        // (for example Bonsai 8B) runs on llama.cpp but has no vision projector. Reject before clearing the
        // composer or creating provisional messages, otherwise that path silently sends an all-text prompt
        // and loses the user's staged image. Draft + images remain intact for a retry after switching.
        if !usesMac, !images.isEmpty, !localModelAcceptsImages {
            showToast(Toast("This model can't read images — switch to an image-capable model and try again.",
                            kind: .warning, autoDismiss: 5))
            return
        }

        guard let convo = activeConversation ?? newConversation(),
              let idx = conversations.firstIndex(where: { $0.id == convo.id }),
              let route = ChatTurnRoute(readyForTurn: readyForTurn, usesHost: convo.hostModel != nil || convo.botID != nil,
                                        agentRuns: workspaceMode == .epsa ? agentRuns : nil, browseRequest: browseRequest, hasWebContext: webContext != nil)
        else { return }

        // Reference the attached images by id; the bytes are written to disk (never inlined in the record).
        // Reuse the staged image ids for the durable refs. Besides making the relationship explicit, this
        // lets a failed disk write restore the exact composer payload without manufacturing a second set
        // of identities.
        let refs = stagedImages.map { ImageRef(id: $0.id) }
        let rollback = AttachmentSendRollback(
            conversationID: conversations[idx].id,
            userID: user.id,
            text: text,
            replyQuote: user.replyQuote,
            stagedImages: stagedImages,
            documents: documents,
            originalTitle: conversations[idx].title,
            originalModelID: conversations[idx].modelID,
            originalVariantID: conversations[idx].variantID,
            originalUpdatedAt: conversations[idx].updatedAt
        )
        user.attachments = refs.isEmpty ? nil : refs
        if usesMac {
            if !refs.isEmpty { user.hostImageWorkspaceID = convo.hostWorkspaceID }
            guard hostImagesFit(user, in: convo),
                  hostHistoryFits(convo.messages + [user], in: convo) else { return }
        }
        // Transcript thumbnails can appear before the asynchronous disk write has completed.
        imagesBeingSaved = Dictionary(uniqueKeysWithValues: stagedImages.map { ($0.id, $0.data) })
        consumeComposerDraft(conversationID: convo.id, userMessageID: user.id)
        clearPendingImages()
        conversations[idx].messages.append(user)
        // Auto-title from the first user line (model-summarized titling is TODO(v1.0)).
        if conversations[idx].messages.filter({ $0.role == .user }).count == 1 {
            conversations[idx].title = title
        }
        // Stamp the model that's actually answering on EVERY send — the record tracks the thread's
        // CURRENT model, so reopening the app restores what you were really using, not the first pick.
        if !usesMac, let generation = currentGenerationModel() {
            conversations[idx].modelID = generation.modelID
            conversations[idx].variantID = generation.variantID
        }
        let assistant = Message(role: .assistant, answer: "", parentID: user.id)
        conversations[idx].messages.append(assistant)
        conversations[idx].updatedAt = Date()

        let attachments = zip(refs, images).map { (id: $0.0.id, data: $0.1) }
        let finalRollback = rollback.accepting(
            assistantID: assistant.id,
            conversation: conversations[idx]
        )
        startTurn(route, at: idx, user: user, assistant: assistant, attachments: attachments,
                  attachmentRollback: finalRollback, webContext: webContext, isQuoteLookup: isQuoteLookup,
                  confirmedBrowserRequest: confirmedBrowserRequest, webReport: webReport)
        if let websiteTraffic {
            recordWebsiteTraffic(websiteTraffic, assistantID: assistant.id, conversationID: convo.id)
        }
    }

    private func startTurn(_ route: ChatTurnRoute, at index: Int, user: Message, assistant: Message,
                           attachments: [(id: UUID, data: Data)] = [],
                           attachmentRollback: AttachmentSendRollback? = nil, historyReplacement: HostHistoryReplacement? = nil,
                           webContext: String? = nil, isQuoteLookup: Bool = false,
                           confirmedBrowserRequest: String? = nil, webReport: String? = nil) {
        let conversationID = conversations[index].id
        switch route {
        case .searchOnly(let query):
            startGeneration(assistantID: assistant.id, in: conversationID, browseRequest: query, searchOnly: true)
        case .host:
            startHostGeneration(at: index, assistant: assistant, user: user, attachmentRollback: attachmentRollback,
                                historyReplacement: historyReplacement, webContext: webContext,
                                confirmedBrowserRequest: confirmedBrowserRequest)
        case .agent(let runs):
            materializeToolPolicyIfNeeded(at: index)
            startAgentRun(conversationID: conversationID, user: user, assistant: assistant, attachments: attachments,
                          attachmentRollback: attachmentRollback, agentRuns: runs)
        case .direct(let browseRequest):
            startGeneration(assistantID: assistant.id, in: conversationID, writeAttachments: attachments,
                            attachmentRollback: attachmentRollback, webContext: webContext, isQuoteLookup: isQuoteLookup,
                            browseRequest: browseRequest, webReport: webReport)
        }
    }

    /// Extracts a position-independent workflow marker without treating URL paths or longer command
    /// names as commands. Internal visibility keeps the command grammar directly unit-testable.
    static func workflowGoal(in text: String) -> String? {
        let fullRange = NSRange(text.startIndex ..< text.endIndex, in: text)
        let matches = workflowCommandExpression.matches(in: text, range: fullRange)
        guard !matches.isEmpty else { return nil }

        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            var removal = match.range
            if removal.location > 0 {
                let previous = result.substring(with: NSRange(location: removal.location - 1, length: 1))
                if previous.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
                    removal.location -= 1
                    removal.length += 1
                }
            } else if NSMaxRange(removal) < result.length {
                let next = result.substring(with: NSRange(location: NSMaxRange(removal), length: 1))
                if next.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
                    removal.length += 1
                }
            }
            result.deleteCharacters(in: removal)
        }
        return String(result).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let workflowCommandExpression = try! NSRegularExpression(
        pattern: #"(?i)(?<![\p{L}\p{N}_/])/workflow(?![\p{L}\p{N}_/-])"#
    )

    /// Routes one turn through the durable agent runtime (spec §9.1 send order): attachment bytes
    /// reach disk first, then the run is submitted; the committed answer is projected back into the
    /// conversation record only after the journal terminal event arrives.
    private func startAgentRun(
        conversationID: UUID,
        user: Message,
        assistant: Message,
        attachments: [(id: UUID, data: Data)],
        attachmentRollback: AttachmentSendRollback?,
        agentRuns: AgentRunStore
    ) {
        beginModelTransfer(assistant.id, conversationID: conversationID)
        #if os(iOS)
        let window = composerContextCapacity
        let frame = agentContextFrame(conversationID: conversationID, window: window)
        agentContextFrames[assistant.id] = frame
        // Shown from the start of the turn; the first model step replaces it with the real count.
        if let ci = conversations.firstIndex(where: { $0.id == conversationID }),
           let mi = conversations[ci].messages.firstIndex(where: { $0.id == assistant.id }) {
            conversations[ci].messages[mi].transfer?.contextUsage = .init(
                limit: window, reserve: frame.reserve,
                parts: Self.contextParts(frame, input: frame.system + frame.tools + frame.messages), estimated: true)
        }
        #endif
        let store = self.store
        let imageRefs = user.attachments ?? []
        let expectedLocalModel = submittedLocalModel
        let online = isOnlineActive
        let prepared: PreparedAgentRunStart
        do {
            prepared = try agentRuns.prepareStart(
                conversationID: conversationID,
                userMessageID: user.id,
                assistantMessageID: assistant.id,
                text: user.generationText,
                imageRefs: imageRefs
            )
        } catch {
            agentLastSendError = "agent request preparation failed"
            if !attachments.isEmpty, let attachmentRollback {
                recoverFailedAttachmentSend(attachmentRollback, error: error,
                    message: "无法开始生成，图片和草稿已恢复。")
                return
            }
            finalizeAgentRun(
                conversationID: conversationID,
                assistantMessageID: assistant.id,
                failed: true,
                errorMessage: AgentRunStore.diagnostic(error)
            )
            return
        }
        streamingMessageID = assistant.id
        streaming = StreamingState(messageID: assistant.id)
        genTask = Task { @MainActor [weak self] in
            do {
                do {
                    for attachment in attachments {
                        try await store.writeAttachment(attachment.data, id: attachment.id)
                    }
                } catch {
                    await store.removeAttachments(imageRefs)
                    if let attachmentRollback {
                        self?.recoverFailedAttachmentSend(attachmentRollback, error: error)
                    }
                    return
                }
                self?.imagesBeingSaved.removeAll()
                let preview = await Task.detached(priority: .utility) {
                    let turn = NativeChatTurn(role: "user", content: user.generationText)
                    return PrivacySummary.combine([HostPrivacyPreview.inspect([turn], originals: [user])]
                        + imageRefs.map { _ in .missing(.image) })
                }.value
                try Task.checkCancellation()
                self?.updateHostMessage(assistant.id, in: conversationID) { $0.transfer?.privacyPreview = preview }
                // Online runs need no local weights: the provider is remote and the run ceiling already
                // carries the exact modelProvider destination. Local runs load lazily as before.
                let ready: Bool
                if online {
                    ready = true
                } else {
                    ready = await self?.ensureModelReady?() ?? true
                }
                guard ready, online || self?.activeModel != nil else {
                    self?.agentLastSendError = "model readiness failed before agent send"
                    self?.finalizeAgentRun(
                        conversationID: conversationID,
                        assistantMessageID: assistant.id,
                        failed: true,
                        errorMessage: "The model could not be loaded."
                    )
                    return
                }
                guard self?.matchesSubmittedLocalModel(expectedLocalModel) == true else {
                    self?.agentLastSendError = "selected model changed before agent send"
                    self?.finalizeAgentRun(
                        conversationID: conversationID,
                        assistantMessageID: assistant.id,
                        failed: true,
                        errorMessage: "所选本机模型已变更，请重新选择后重试。"
                    )
                    return
                }
                self?.streaming?.generatedBy = expectedLocalModel ?? self?.currentGenerationModel()
                #if os(iOS)
                await self?.compactIfNeeded(conversationID: conversationID, assistantID: assistant.id)
                try Task.checkCancellation()
                #endif
                _ = try await agentRuns.start(prepared)
            } catch is CancellationError {
                self?.agentLastSendError = "agent send cancelled before start"
                self?.finalizeAgentRun(
                    conversationID: conversationID,
                    assistantMessageID: assistant.id,
                    failed: true,
                    errorMessage: "The run was cancelled before it started."
                )
            } catch {
                self?.agentLastSendError = "agent request failed"
                self?.finalizeAgentRun(
                    conversationID: conversationID,
                    assistantMessageID: assistant.id,
                    failed: true,
                    errorMessage: AgentRunStore.diagnostic(error)
                )
            }
        }
    }

    /// Starts a message-anchored workflow. The app-assembled launcher creates the reserved parent
    /// run, persists the initial running record, and drives the orchestrator; the store's change
    /// callback keeps the message row live until completion. The workflow inherits the exact
    /// per-conversation tool selection; it can complete without web tools when the goal does not
    /// need them and can never widen the user's selection.
    private var workflowLaunchTasks: [UUID: Task<Void, Never>] = [:]

    private func startWorkflow(user: Message) {
        guard workflowLaunch != nil,
              let convo = activeConversation ?? newConversation(),
              let idx = conversations.firstIndex(where: { $0.id == convo.id })
        else { return }
        // Legacy conversations materialize their tool policy once before the launcher's preflight,
        // so the workflow inherits exactly what this conversation allows (spec §14/§33).
        materializeToolPolicyIfNeeded(at: idx)
        let workflowID = UUID()
        consumeComposerDraft(conversationID: convo.id, userMessageID: user.id)
        clearPendingImages()
        if conversations[idx].title == "New Chat" {
            conversations[idx].title = ConversationText.title(user.answer)
        }
        conversations[idx].messages.append(user)
        conversations[idx].updatedAt = Date()
        persist(conversations[idx])
        workflowLaunchTasks[workflowID] = Task { @MainActor in
            defer { workflowLaunchTasks[workflowID] = nil }
            await performWorkflowLaunch(
                goal: user.generationText,
                conversationID: convo.id,
                userMessageID: user.id,
                workflowID: workflowID
            )
        }
    }

    private func performWorkflowLaunch(
        goal: String,
        conversationID: UUID,
        userMessageID: UUID,
        workflowID: UUID
    ) async {
        guard let workflowLaunch else { return }
        do {
            try await workflowLaunch(goal, conversationID, userMessageID, workflowID)
        } catch {
            showToast(Toast(
                "Workflow couldn't start: \(error.localizedDescription)",
                kind: .error,
                autoDismiss: 5
            ))
        }
    }

    /// Attaches the workflow's running record to its initiating message (called by the app launcher).
    public func attachWorkflowRecord(_ record: WorkflowMessageRecord, to messageID: UUID) {
        guard let ci = conversations.firstIndex(where: {
            $0.messages.contains { $0.id == messageID }
        }),
        let mi = conversations[ci].messages.firstIndex(where: { $0.id == messageID })
        else { return }
        guard conversations[ci].messages[mi].workflowRecord != record else { return }
        conversations[ci].messages[mi].workflowRecord = record
        persist(conversations[ci])
    }

    /// The initiating user message of one workflow (spec §23 recovery / §33 gap 3): the launcher
    /// rebuilds the child tool-policy template and the journal tree from this anchor on relaunch.
    public func workflowInitiatingMessageID(
        conversationID: UUID,
        workflowID: UUID
    ) -> UUID? {
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }) else { return nil }
        return conversations[ci].messages.first {
            $0.workflowRecord?.workflowID == workflowID
        }?.id
    }

    /// Live-updates the message-anchored record from the durable workflow summary.
    private func refreshWorkflowRecord(workflowID: UUID) {
        guard let record = workflowStore?.messageRecord(workflowID: workflowID) else { return }
        for ci in conversations.indices {
            guard let mi = conversations[ci].messages.firstIndex(where: {
                $0.workflowRecord?.workflowID == workflowID
            }) else { continue }
            var changed = conversations[ci].messages[mi].workflowRecord != record
            if changed { conversations[ci].messages[mi].workflowRecord = record }
            // Project the workflow's final result into the chat exactly once (spec §20: the record
            // is the live row; the committed answer lands as a normal assistant message).
            if record.status == .completed,
               let answer = record.finalAnswer,
               !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !conversations[ci].messages.contains(where: { $0.workflowResultID == workflowID })
            {
                let assistant = Message(
                    role: .assistant,
                    createdAt: record.endTime ?? Date(),
                    answer: answer,
                    workflowResultID: workflowID
                )
                let index = conversations[ci].messages.firstIndex { $0.createdAt > assistant.createdAt }
                    ?? conversations[ci].messages.endIndex
                conversations[ci].messages.insert(assistant, at: index)
                conversations[ci].updatedAt = max(conversations[ci].updatedAt, assistant.createdAt)
                changed = true
            }
            if changed { persist(conversations[ci]) }
            return
        }
    }

    /// The runtime accepted the run; keep the UI busy state alive until the terminal event lands.
    private func agentRunDidStart(conversationID: UUID, assistantMessageID: UUID) {
        guard streamingMessageID == assistantMessageID else { return }
        if streaming?.phase != .stopping {
            streaming?.phase = .warming
        }
        onAgentRunStarted?(conversationID)
    }

    /// Project the committed journal answer into the conversation record (spec §9.1: journal first,
    /// JSON projection second).
    private func commitAgentAnswer(
        conversationID: UUID,
        assistantMessageID: UUID,
        text: String,
        reasoning: String?,
        steps: [AgentRunStep]
    ) {
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == assistantMessageID })
        else { return }
        pauseReasoningClock()
        var message = conversations[ci].messages[mi]
        message.answer = text
        message.reasoning = reasoning
        if let duration = streaming?.thinkingDuration, duration > 0 {
            message.thinkingSeconds = duration
        }
        let toolRuns = steps.compactMap { step -> ToolRun? in
            guard step.kind == .toolCall else { return nil }
            return ToolRun(
                name: step.title,
                arguments: "",
                result: step.statusText ?? interfaceText("已返回")
            )
        }
        if !toolRuns.isEmpty { message.toolRuns = toolRuns }
        message.generatedBy = streaming?.messageID == assistantMessageID
            ? streaming?.generatedBy : message.generatedBy
        if var record = message.transfer {
            record.state = .completed
            record.updatedAt = Date()
            if record.executedOn == .current { record.sampleLocalProcess() }
            message.transfer = record
        }
        if let run = agentRuns?.presentation(for: conversationID), let usage = run.usage {
            let modelUsage = run.answerModelUsage
            message.stats = Stats(
                promptTokens: Int(clamping: modelUsage?.inputTokens ?? usage.quantities[.inputTokens]),
                genTokens: Int(clamping: modelUsage?.outputTokens ?? usage.quantities[.outputTokens]),
                promptTPS: 0,
                tokensPerSecond: modelUsage?.decodeTokensPerSecond ?? 0,
                peakMemoryBytes: Int64(clamping: usage.quantities[.peakMemoryBytes]),
                stopReason: .eos
            )
        }
        conversations[ci].messages[mi] = message
        conversations[ci].updatedAt = Date()
        persist(conversations[ci])
        if streamingMessageID == assistantMessageID {
            streaming = nil
            streamingMessageID = nil
            genTask = nil
        }
        onAgentRunTerminal?(
            conversationID,
            agentRuns?.presentation(for: conversationID)?.terminalReason ?? .completed
        )
    }

    nonisolated static func foundSourcesAnswer(_ sources: [(title: String, url: String)]) -> String {
        let list = sources.prefix(8).enumerated().map { i, source in
            let title = source.title.replacingOccurrences(of: "]", with: "）").replacingOccurrences(of: "[", with: "（")
            return "\(i + 1). [\(title)](\(source.url))"
        }
        return (["模型没有完成回答。联网搜索已找到这些来源："] + list).joined(separator: "\n")
    }

    private func commitAgentFailure(
        conversationID: UUID,
        assistantMessageID: UUID,
        message: String
    ) {
        finalizeAgentRun(
            conversationID: conversationID,
            assistantMessageID: assistantMessageID,
            failed: true,
            errorMessage: message
        )
    }

    /// A run that ended without an answer (Stop/cancel or failure) must settle the streaming row:
    /// mark the turn Stopped/Failed and release the composer for the next send.
    private func settleAgentRunTerminal(
        conversationID: UUID,
        assistantMessageID: UUID,
        reason: AgentTerminalReason,
        message: String?
    ) {
        pauseReasoningClock()
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == assistantMessageID })
        else {
            if streamingMessageID == assistantMessageID {
                streaming = nil
                streamingMessageID = nil
                genTask = nil
            }
            return
        }
        var turn = conversations[ci].messages[mi]
        if reason == .budgetExceeded, let partial = streaming, partial.messageID == assistantMessageID,
           !partial.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            turn.answer = partial.answer
            turn.reasoning = partial.reasoning.isEmpty ? nil : partial.reasoning
            turn.generatedBy = partial.generatedBy
        }
        turn.transfer?.state = reason == .cancelledByUser ? .cancelled : .failed
        turn.transfer?.updatedAt = Date()
        turn.emptyOutcome = reason == .cancelledByUser ? .stopped : .failed
        turn.failureReason = reason == .cancelledByUser ? nil : message
        // The model did not finish, but its web_search calls found sources: show them, as the earlier phone search
        // did when the model timed out.
        if reason != .cancelledByUser, turn.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let found = agentRuns?.webSources[conversationID], !found.isEmpty {
            turn.answer = Self.foundSourcesAnswer(found)
            turn.emptyOutcome = nil
        }
        conversations[ci].messages[mi] = turn
        conversations[ci].updatedAt = Date()
        persist(conversations[ci])
        if streamingMessageID == assistantMessageID {
            streaming = nil
            streamingMessageID = nil
            genTask = nil
        }
        if let message, reason != .cancelledByUser {
            showToast(Toast(message, kind: .error, autoDismiss: 5))
        }
        onAgentRunTerminal?(conversationID, reason)
    }

    private func finalizeAgentRun(
        conversationID: UUID,
        assistantMessageID: UUID,
        failed: Bool,
        errorMessage: String
    ) {
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == assistantMessageID })
        else { return }
        if failed {
            var message = conversations[ci].messages[mi]
            message.emptyOutcome = .failed
            message.failureReason = errorMessage
            message.transfer?.state = .failed
            message.transfer?.updatedAt = Date()
            conversations[ci].messages[mi] = message
            conversations[ci].updatedAt = Date()
            persist(conversations[ci])
            showToast(Toast(errorMessage, kind: .error, autoDismiss: 5))
        }
        if streamingMessageID == assistantMessageID {
            streaming = nil
            streamingMessageID = nil
            genTask = nil
        }
    }

    /// Reattaches to recoverable runs for the active thread without resuming them (spec §9.4:
    /// recovery is explicit user intent).
    public func recoverAgentRuns() async {
        await agentRuns?.refreshRecoverableRuns()
    }

    /// Reopens a recoverable run when the user opens its thread; the run stays paused until Resume.
    public func reopenAgentRun(_ recoverable: RecoverableAgentRun) async {
        do {
            let assistantMessageID = activeConversation?.messages
                .last(where: { $0.role == .assistant })?.id
            try await agentRuns?.reopen(
                recoverable: recoverable,
                assistantMessageID: assistantMessageID
            )
        } catch {
            showToast(Toast(error.localizedDescription, kind: .error, autoDismiss: 5))
        }
    }

    /// Regenerate an assistant turn: drop it (and anything after) and stream a fresh reply to the
    /// preceding user turn. `parentID` is preserved for the v1.0 branch pager.
    public func regenerate(assistantMessageID: UUID) {
        regenerate(assistantMessageID: assistantMessageID, filesConfirmed: false)
    }

    private func regenerate(assistantMessageID: UUID, filesConfirmed: Bool) {
        guard acceptingNewActions, pendingMacRun == nil,
              !(activeID.map(botHistoryMutationIDs.contains) ?? false),
              streaming == nil, let ci = conversations.firstIndex(where: { $0.id == activeID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == assistantMessageID }),
              conversations[ci].messages[mi].role == .assistant else { return }
        let parentID = conversations[ci].messages[mi].parentID
        guard let ui = conversations[ci].messages.firstIndex(where: { $0.id == parentID }),
              conversations[ci].messages[ui].role == .user, explicitAPICredentialAllowsSend() else { return }
        replaceTurn(at: mi, in: ci, user: conversations[ci].messages[ui], filesConfirmed: filesConfirmed) {
            $0.regenerate(assistantMessageID: assistantMessageID, filesConfirmed: true)
        }
    }

    /// Truncation flows drop whole turns from a LIVE thread — their attachment pixels must leave the disk
    /// with them (the same privacy promise hard-delete keeps), or regenerate/edit quietly leaks orphans.
    private func purgeAttachments(of dropped: [Message]) {
        let refs = dropped.compactMap(\.attachments).flatMap { $0 }
        guard !refs.isEmpty else { return }
        let store = self.store
        Task { await store.removeAttachments(refs) }
    }

    /// True when `id` is the newest assistant turn in `convo` — regenerating it discards nothing after it,
    /// so it can stay one-tap; regenerating an earlier one silently drops later turns and needs a confirm.
    public func isLastAssistantMessage(_ id: UUID, in convo: Conversation) -> Bool {
        convo.messages.last(where: { $0.role == .assistant })?.id == id
    }

    /// How many later turns regenerating the assistant message `id` would drop (everything after it).
    public func discardedTurnCount(regeneratingFrom id: UUID) -> Int {
        guard let convo = activeConversation,
              let mi = convo.messages.firstIndex(where: { $0.id == id }) else { return 0 }
        return convo.messages.count - (mi + 1)
    }

    /// Edit a user turn and resend: truncate from it, replace the text, and regenerate (branch pager
    /// UI is TODO(v1.0); the `parentID` plumbing is in place).
    public func editAndResend(userMessageID: UUID, newText: String) {
        editAndResend(userMessageID: userMessageID, newText: newText, filesConfirmed: false)
    }

    private func editAndResend(userMessageID: UUID, newText: String, filesConfirmed: Bool) {
        let text = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard acceptingNewActions, pendingMacRun == nil,
              !(activeID.map(botHistoryMutationIDs.contains) ?? false),
              !text.isEmpty, streaming == nil,
              let ci = conversations.firstIndex(where: { $0.id == activeID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == userMessageID }),
              conversations[ci].messages[mi].role == .user, explicitAPICredentialAllowsSend() else { return }
        var user = conversations[ci].messages[mi]
        user.answer = activeOrdinaryChatLimits == nil ? text : newText
        replaceTurn(at: mi, in: ci, user: user, filesConfirmed: filesConfirmed) {
            $0.editAndResend(userMessageID: userMessageID, newText: newText, filesConfirmed: true)
        }
    }

    private func replaceTurn(at start: Int, in index: Int, user: Message, filesConfirmed: Bool,
                             resume: @escaping @MainActor (ChatStore) -> Void) {
        let conversation = conversations[index]
        let query = publicSearchRequest(for: user, in: conversation)
        guard let route = ChatTurnRoute(readyForTurn: readyForTurn, usesHost: usesHost,
                                        agentRuns: workspaceMode == .epsa ? agentRuns : nil, browseRequest: query),
              documentFitsModel(user) else { return }

        // An edit keeps the user's attachments. Regeneration starts at the assistant reply.
        let editing = conversation.messages[start].role == .user
        var history = Array(conversation.messages[..<start])
        if editing { history.append(user) }
        if case .host = route {
            guard hostImagesFit(user, in: conversation), hostHistoryFits(history, in: conversation) else { return }
        }
        guard macWebPolicyAllowsSend(user.answer),
              reviewCloudFiles(history, confirmed: filesConfirmed, resume: resume) else { return }

        let removed = Array(conversation.messages[start...])
        let dropFrom = editing ? 1 : 0
        let replacement: HostHistoryReplacement?
        if case .host = route {
            replacement = HostHistoryReplacement(start: start, previousMessages: removed,
                                                 updatedAt: conversation.updatedAt, droppedAttachmentsFrom: dropFrom)
        } else {
            replacement = nil
            purgeAttachments(of: Array(removed.dropFirst(dropFrom)))
        }
        let assistant = Message(role: .assistant, answer: "", parentID: user.id)
        history.append(assistant)
        conversations[index].messages = history
        conversations[index].updatedAt = Date()
        startTurn(route, at: index, user: user, assistant: assistant, historyReplacement: replacement)
    }

    // Model and catalog availability can change between turns. The Mac agent still owns web access
    // while offline so an unavailable model cannot turn an ordinary prompt into a public query.
    private func macAgentOwnsWebSearch(in conversation: Conversation?) -> Bool {
        #if os(macOS)
        return settings.usesMacLumiForLocalChat || conversation?.botID != nil || conversation?.hostModel != nil
        #else
        return conversation?.botID != nil || (usesHost && nativeWorkspace.hostAgentEngineSearches)
        #endif
    }

    #if os(iOS)
    func localAgentSearches(_ conversation: Conversation?) -> Bool {
        guard conversation?.hostModel == nil, conversation?.botID == nil, agentRuns != nil,
              settings.publicWebSearchEnabled else { return false }
        if isOnlineActive {
            guard let id = conversation?.id, explicitlySelectedAPIService(for: id) == nil else { return false }
        }
        return conversation?.toolPolicy?.masterEnabled ?? settings.toolsEnabled
    }
    #else
    private func localAgentSearches(_ conversation: Conversation?) -> Bool { false }
    #endif

    private func publicSearchRequest(for user: Message, in conversation: Conversation?, confirmed: String? = nil) -> String? {
        guard workspaceMode == .epsa, settings.publicWebSearchEnabled, !isOnlineActive, ConversationWebSearch.permits(user),
              !macAgentOwnsWebSearch(in: conversation), !localAgentSearches(conversation) else { return nil }
        if let confirmed { return NativeBrowserIntent.permitsPublicLookup(confirmed) ? confirmed : nil }
        let messages = conversation?.messages ?? []
        let end = messages.firstIndex { $0.id == user.id } ?? messages.endIndex
        return ConversationWebSearch.request(for: user.answer, after: messages[..<end])
    }

    private func startGeneration(assistantID: UUID, in conversationID: UUID,
                                 writeAttachments: [(id: UUID, data: Data)] = [],
                                 attachmentRollback: AttachmentSendRollback? = nil,
                                 webContext: String? = nil, isQuoteLookup: Bool = false,
                                 browseRequest: String? = nil, webReport: String? = nil, searchOnly: Bool = false) {
        guard let convo = conversations.first(where: { $0.id == conversationID }) else { return }
        webSearchGenerationID = webContext != nil || browseRequest != nil ? assistantID : nil
        let typed = convo.messages.first { $0.id == assistantID }?.parentID
            .flatMap { parent in convo.messages.first { $0.id == parent }?.answer }
        let browser = browseRequest.map {
            browserForTurn(request: $0, typed: typed, assistantID: assistantID, conversationID: conversationID)
        }
        let keywordSearch = browser != nil
        if let browser {
            browserAgent = browser
            hostBrowserConversationID = nil
            hostBrowserFrames = []
        }
        beginModelTransfer(assistantID, conversationID: conversationID, searchedWeb: webContext != nil)
        var state = StreamingState(messageID: assistantID)
        state.phase = .warming
        // Only a real network handshake earns the note — local tools connect to nothing, and a lingering
        // "Connecting tools…" over plain prefill reads as a hang. Cleared as soon as the registry is up.
        // A send is an authorization boundary. Capture every per-tool choice synchronously, before the task
        // can suspend for attachment I/O or a cold model load; settings changed while warming apply only to
        // the next turn and can neither grant nor revoke capabilities retroactively.
        let toolsOn = webContext == nil && settings.toolsEnabled
        var turnToolConfig = settings.builtInToolConfig
        if browser == nil {
            turnToolConfig.enabled.subtract(AppSettings.publicWebSearchToolIDs)
        }
        let turnMCPServers = settings.effectiveMCPServers.filter {
            $0.isEnabled && !$0.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let turnMemoryEnabled = turnToolConfig.enabled.contains(.recall)

        if toolsOn, !turnMCPServers.isEmpty {
            state.warmingNote = "Connecting tools…"
        }
        // A turn carrying an image makes the engine bring the vision encoder up — ~940 MB and a few
        // seconds for the FIRST image of a session (it's resident afterwards, so later ones only pay to
        // encode). Either way the pause is real and needs a reason on screen; without one it reads as a
        // hang. The note clears the moment tokens start.
        if convo.messages.last(where: { $0.role == .user })?.attachments?.isEmpty == false,
           activeModel?.variant.supportsVisionInput == true {
            state.warmingNote = "Reading image…"
        }
        streaming = state
        streamingMessageID = assistantID

        let history = convo.messages.filter { $0.id != assistantID }
        // What this turn asks about — the query the memory block is searched with, below.
        let memoryQuery = Self.memoryQuery(history: history)
        let engine = self.engine
        let turnSettings = self.settings
        let requestedContext = convo.contextLength ?? turnSettings.contextLength
        let requestedOutput = convo.sampling?.maxTokens ?? turnSettings.maxTokens
        let store = self.store
        let expectedLocalModel = submittedLocalModel
        let searchTimeout = publicSearchTimeout

        genTask = Task { @MainActor [weak self] in
            #if os(iOS)
            let keepAwake = (webContext != nil || browser != nil) && !UIApplication.shared.isIdleTimerDisabled
            if keepAwake { UIApplication.shared.isIdleTimerDisabled = true }
            defer { if keepAwake { UIApplication.shared.isIdleTimerDisabled = false } }
            #endif
            defer { browser?.finish() }
            let searchDeadline = keywordSearch ? Task { @MainActor [weak self] in
                do { try await Task.sleep(for: searchTimeout) } catch { return }
                guard let self, self.streaming?.messageID == assistantID,
                      self.streaming?.phase != .stopping else { return }
                self.genTask?.cancel()
                if let report = webReport ?? browser?.searchResultReport {
                    self.completeWebReport(report, assistantID: assistantID, conversationID: conversationID)
                } else {
                    self.finalizeIfNeeded(assistantID: assistantID, stopReason: .cancelled, failed: true,
                                          failureReason: "联网查询超时。这次没有取得可核对的来源，请稍后重试。")
                }
            } : nil
            var answerDeadline: Task<Void, Never>?
            var pendingSearchReport: String?
            defer {
                searchDeadline?.cancel()
                answerDeadline?.cancel()
            }
            do {
                // Persist this turn's attachment bytes to disk FIRST, so the reload-from-disk below (and
                // any later follow-up / history replay) sees them. Files, not inline JSON (the privacy +
                // record-size promise).
                do {
                    for attachment in writeAttachments {
                        try await store.writeAttachment(attachment.data, id: attachment.id)
                    }
                } catch {
                    // A multi-image turn may have written one file before a later write failed. Remove
                    // every ref best-effort, roll the in-memory turn back, and restore the composer payload:
                    // no conversation record is ever allowed to point at pixels that did not reach disk.
                    await store.removeAttachments(writeAttachments.map { ImageRef(id: $0.id) })
                    if let attachmentRollback {
                        self?.recoverFailedAttachmentSend(attachmentRollback, error: error)
                    }
                    return
                }
                self?.imagesBeingSaved.removeAll()
                var initialWebEvidence: String?
                if let browser, let browseRequest {
                    try Task.checkCancellation()
                    if let papers = try await browser.dailyPapersAnswer(for: browseRequest) {
                        try Task.checkCancellation()
                        self?.completeWebReport(papers.text, assistantID: assistantID, conversationID: conversationID, failed: papers.failed)
                        return
                    }
                    let structuredAnswer: String?
                    if PhoneWebSearch.nbaScoreDay(browseRequest) != nil {
                        self?.streaming?.warmingNote = "正在查询 NBA 比分…"
                        do {
                            structuredAnswer = try await browser.nbaAnswer(for: browseRequest)
                        } catch {
                            try Task.checkCancellation()
                            self?.finalizeIfNeeded(assistantID: assistantID, stopReason: .cancelled, failed: true,
                                                   failureReason: "暂时无法向 ESPN 核实 NBA 比分。请检查网络后重试。")
                            return
                        }
                    } else if PhoneWebSearch.provinceWeatherRequest(browseRequest) != nil || PhoneWebSearch.localWeatherRequest(browseRequest) != nil {
                        self?.streaming?.warmingNote = "正在核对地点和当地天气…"
                        structuredAnswer = await browser.weatherAnswer(for: browseRequest)
                    } else {
                        structuredAnswer = await browser.marketAnswer(for: browseRequest)
                    }
                    if let report = structuredAnswer {
                        try Task.checkCancellation()
                        self?.completeWebReport(report, assistantID: assistantID, conversationID: conversationID)
                        return
                    }
                    try Task.checkCancellation()
                    initialWebEvidence = await browser.initialEvidence(for: browseRequest)
                    try Task.checkCancellation()
                    if initialWebEvidence == nil {
                        self?.finalizeIfNeeded(assistantID: assistantID, stopReason: .cancelled, failed: true,
                                               failureReason: browser.searchFailure?.errorDescription ??
                                                "这次联网搜索没有取得可核对的来源。请检查网络或换一组关键词重试。")
                        return
                    }
                    searchDeadline?.cancel()
                    if searchOnly || browser.addressOnly || browser.searchLeadsOnly, let report = browser.searchResultReport {
                        self?.completeWebReport(report, assistantID: assistantID, conversationID: conversationID)
                        return
                    }
                    // The answer clock starts once the model is ready: loading a large phone model is
                    // not the model failing to answer.
                    pendingSearchReport = browser.searchResultReport
                    browser.finish()
                    self?.streaming?.warmingNote = "正在准备本机模型…"
                }
                // Cold launch restores only model identity; the first turn loads its weights here. A
                // real engine/load failure is surfaced by AppContainer and must not fall through into
                // `generate` on an empty engine.
                guard await self?.ensureModelReady?() ?? true else {
                    if !Task.isCancelled, let report = webReport ?? browser?.searchResultReport {
                        self?.completeWebReport(report, assistantID: assistantID, conversationID: conversationID)
                    } else {
                        self?.finalizeIfNeeded(assistantID: assistantID, stopReason: .cancelled, failed: true)
                    }
                    return
                }
                try Task.checkCancellation()
                guard let readyModel = self?.activeModel else {
                    self?.finalizeIfNeeded(assistantID: assistantID, stopReason: .cancelled, failed: true)
                    return
                }
                guard self?.matchesSubmittedLocalModel(expectedLocalModel) == true else {
                    self?.showToast(Toast(interfaceText("所选本机模型已变更，请重新选择后重试。"), kind: .error, autoDismiss: 5))
                    self?.finalizeIfNeeded(assistantID: assistantID, stopReason: .cancelled, failed: true)
                    return
                }
                guard self?.streaming?.messageID == assistantID else { return }
                if let report = pendingSearchReport {
                    answerDeadline = self?.searchAnswerDeadline(report, assistantID: assistantID,
                                                                conversationID: conversationID, localWeights: true)
                    self?.streaming?.warmingNote = "正在根据已核实的来源生成回答…"
                }
                self?.streaming?.generatedBy = GenerationModel(readyModel)
                // Read model-dependent state only AFTER readiness: a concurrent explicit switch may have
                // completed while this turn waited for the one engine-mutation lane.
                var params = turnSettings.sampling(
                    thinking: browser == nil && !isQuoteLookup && (self?.thinkingEnabled ?? false) && turnSettings.thinkingDisplay != .hidden,
                    model: readyModel.model, variant: readyModel.variant
                )
                params.contextTokenCap = ContextPolicy.chatWindow(requested: requestedContext,
                    model: readyModel.model, variant: readyModel.variant)
                let typedIndex = history.lastIndex(where: { $0.role == .user })
                let typedQuestion = typedIndex.map { history[$0].answer } ?? ""
                let searchQuestion = browseRequest.map {
                    ConversationWebSearch.researchQuestion(request: $0, typed: typedQuestion,
                                                           after: history[..<(typedIndex ?? history.endIndex)])
                }
                let detailedSearch = searchQuestion.map(PhoneWebSearch.needsDetailedAnswer) ?? false
                let searchOutputBudget = detailedSearch ? 1_280 : 768
                params.maxTokens = keywordSearch && convo.sampling?.maxTokens == nil
                    ? max(requestedOutput, searchOutputBudget) : requestedOutput
                let dialect = ToolDialect(readyModel.model.architecture.promptTemplate)
                let searchContext = keywordSearch ? initialWebEvidence : nil
                // After switching an image-bearing thread to a text-only model, history degrades to text
                // rather than being rejected by the newly resident engine.
                let imageCapable = readyModel.variant.engine == .llamaCpp
                    && readyModel.variant.supportsVisionInput
                // Re-attach image bytes from disk for every image-bearing turn in THIS thread — the new
                // turn AND earlier ones — so a follow-up question still sees the image context. Loaded only
                // while generating (this local map is released when the task ends) and bounded by the
                // thread's image count, keeping memory honest on the phone.
                let imagesByMessage = imageCapable ? await Self.loadAttachmentImages(for: history, from: store) : [:]
                // Re-read memory before composing, not after: a fact the model saved with `remember` last
                // turn — or one the user just typed on the memory screen — has to be in THIS turn's prompt.
                await self?.memoryBook?.refresh()
                // Base system prompt + the active thread's skill + what's worth remembering for this turn.
                // All three ride the same path into `chatTurns`, so trimming, token accounting, and the
                // model all see exactly what was composed. Composed HERE, not captured at send time, so it
                // sees the memory refreshed just above; if the store is gone there's no one to stream to,
                // so stop rather than generate against an empty prompt.
                guard let systemPrompt = self?.composedSystemPrompt(
                    query: memoryQuery,
                    memoryEnabled: turnMemoryEnabled
                ) else { return }
                var promptHistory = history
                if let webContext, let lastUser = promptHistory.lastIndex(where: { $0.role == .user }) {
                    try Task.checkCancellation()
                    guard self?.matchesSubmittedLocalModel(expectedLocalModel) == true else {
                        throw NativeWebSearchError.selectionChanged
                    }
                    promptHistory[lastUser].answer += webContext
                }
                let canCreateEvent = toolsOn && turnToolConfig.enabled.contains(.createCalendarEvent) && self?.eventStore != nil
                let calendarGuidance = self?.nativeWorkspace.openCalendarDraft != nil && !canCreateEvent &&
                    webContext == nil && NativeCalendarProposal.isRelevant(to: promptHistory)
                    ? "\n\n" + NativeCalendarProposal.chatGuidance : ""
                let turns: [ChatTurn]
                if let searchContext, let searchQuestion {
                    let request = PhoneWebSearch.keywordAnswerGuide(for: searchQuestion, detailed: detailedSearch)
                        + "\n\n" + searchQuestion
                    turns = [ChatTurn(role: .user, content: request + "\n\n" + searchContext)]
                } else {
                    turns = Self.chatTurns(messages: promptHistory, systemPrompt: systemPrompt + calendarGuidance,
                                           cap: Self.historyBudget(window: params.contextTokenCap,
                                                                   maxOutput: params.maxTokens,
                                                                   automatic: requestedContext == 0),
                                           images: { imagesByMessage[$0.id] ?? [] })
                }
                if toolsOn && !keywordSearch {
                    // Agent loop: the model may call the local calculator/clock, a Wikipedia lookup, or any
                    // tool exposed by a configured MCP server before answering.
                    guard let registry = try await self?.toolRegistry(
                        config: turnToolConfig,
                        servers: turnMCPServers
                    ) else { return }
                    self?.streaming?.warmingNote = nil   // handshake done — the rest is plain prefill
                    let loop = ToolLoop(engine: engine, registry: registry, dialect: dialect)
                    initialToolLoop: for try await event in loop.run(messages: turns, params: params) {
                        guard let self, self.streaming?.messageID == assistantID else { return }
                        self.applyLoopEvent(event)
                        if case .done = event { break initialToolLoop }
                    }
                } else {
                    initialGeneration: for try await delta in engine.generate(messages: turns, params: params) {
                        guard let self, self.streaming?.messageID == assistantID else { return }
                        self.apply(delta)
                        if case .done = delta { break initialGeneration }
                    }
                }

                // Some reasoning models occasionally stop after emitting only their hidden reasoning —
                // either at a healthy EOS or because the reasoning consumed the token budget. Give those
                // exact outcomes ONE short, answer-only completion pass: no thinking, no ToolLoop/registry,
                // and no recursion. Cancellation, engine errors, stop sequences, and genuinely empty
                // generations all remain terminal as-is.
                try Task.checkCancellation()
                if let first = self?.streaming,
                   first.messageID == assistantID,
                   let firstStopReason = first.stats?.stopReason,
                   firstStopReason == .eos || firstStopReason == .maxTokens,
                   !first.reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   first.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self?.beginAnswerRecovery()
                    var recoveryParams = params
                    recoveryParams.thinking = false
                    recoveryParams.maxTokens = min(recoveryParams.maxTokens > 0 ? recoveryParams.maxTokens : recoveryParams.contextTokenCap,
                                                   Self.answerRecoveryMaxTokens)
                    let recoveryTurns = Self.answerRecoveryTurns(turns)
                    answerRecovery: for try await delta in engine.generate(
                        messages: recoveryTurns,
                        params: recoveryParams
                    ) {
                        try Task.checkCancellation()
                        guard let self, self.streaming?.messageID == assistantID else { return }
                        switch delta {
                        case .reasoning:
                            // `thinking=false` is the hard request. If a model disobeys it, do not append a
                            // second hidden chain or restart its clock; the original reasoning stays intact.
                            break
                        case .answer, .done:
                            self.apply(delta)
                        }
                        if case .done = delta { break answerRecovery }
                    }
                }
                if keywordSearch, convo.sampling?.maxTokens == nil, let self,
                   self.streaming?.messageID == assistantID, let first = self.streaming?.stats,
                   first.stopReason == .maxTokens, let partial = self.streaming?.answer,
                   !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try Task.checkCancellation()
                    var continuation = params
                    continuation.thinking = false
                    continuation.maxTokens = 384
                    let followUp = turns + [
                        ChatTurn(role: .assistant, content: partial),
                        ChatTurn(role: .user, content: PhoneWebSearch.continuationGuide)
                    ]
                    for try await delta in engine.generate(messages: followUp, params: continuation) {
                        try Task.checkCancellation()
                        guard self.streaming?.messageID == assistantID else { return }
                        if case .answer = delta { self.apply(delta) }
                        if case .done(var final) = delta {
                            let firstTime = first.measuredDecodeRate.map { Double(first.genTokens - 1) / $0 }
                            let nextTime = final.measuredDecodeRate.map { Double(final.genTokens - 1) / $0 }
                            final.genTokens += first.genTokens
                            if let firstTime, let nextTime, firstTime + nextTime > 0 {
                                final.tokensPerSecond = Double(final.genTokens - 2) / (firstTime + nextTime)
                            } else {
                                final.hasDecodeTiming = false
                            }
                            self.apply(.done(final))
                            break
                        }
                    }
                    if self.streaming?.stats?.stopReason == .maxTokens {
                        self.streaming?.answer += "\n\n（回答达到本次生成上限，可能仍有未写完的部分。）"
                    }
                }
                // A cancelled consumer ends the stream by returning nil (not by throwing), so detect
                // Stop here too — the partial is committed, never discarded (DESIGN §2.3).
                if let browseRequest, !Task.isCancelled, let answer = self?.streaming?.answer,
                   PhoneWebSearch.handsSearchBackToUser(answer, question: searchQuestion ?? browseRequest),
                   let report = browser?.searchResultReport {
                    self?.completeWebReport(report, assistantID: assistantID, conversationID: conversationID)
                    return
                }
                if let browser, let searchContext, let self, !Task.isCancelled,
                   let answer = self.streaming?.answer, !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.streaming?.answer = browser.answerWithCitations(answer, evidence: searchContext)
                } else if !Task.isCancelled, self?.streaming?.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true,
                          let report = webReport ?? browser?.searchResultReport {
                    self?.completeWebReport(report, assistantID: assistantID, conversationID: conversationID)
                    return
                }
                let finalStats = self?.streaming?.stats
                self?.finalizeIfNeeded(
                    assistantID: assistantID,
                    stopReason: Task.isCancelled ? .cancelled : (finalStats?.stopReason ?? .eos),
                    stats: finalStats
                )
            } catch is CancellationError {
                self?.finalizeIfNeeded(assistantID: assistantID, stopReason: .cancelled)
            } catch {
                if !Task.isCancelled, let report = webReport ?? browser?.searchResultReport {
                    self?.completeWebReport(report, assistantID: assistantID, conversationID: conversationID)
                    return
                }
                self?.finalizeIfNeeded(assistantID: assistantID, stopReason: .cancelled, failed: true,
                                       failureReason: error.localizedDescription)
                self?.present(error)
            }
        }
    }

    private func searchAnswerDeadline(_ report: String, assistantID: UUID, conversationID: UUID,
                                      model: NativeHostModel? = nil, localWeights: Bool = false) -> Task<Void, Never> {
        // A loaded model can still spend time preparing the source context before its first token: a
        // paged phone model reads ~1-2K tokens of sources at well under 100 tokens/s. The deadline only
        // waits for the first token, so a slow but working model is not replaced by the raw sources.
        let budget = localWeights || model?.hasVerifiedLocalWeights == true
            ? max(publicSearchAnswerTimeout, localSearchAnswerTimeout) : publicSearchAnswerTimeout
        return Task { @MainActor [weak self] in
            do { try await Task.sleep(for: budget) } catch { return }
            guard let self, self.streaming?.messageID == assistantID, self.streaming?.phase != .stopping,
                  self.streaming?.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true else { return }
            self.genTask?.cancel()
            if self.remoteMessageID == assistantID { self.remoteMessageID = nil }
            self.completeWebReport(interfaceText("模型未在等待时间内完成回答。以下是已取得的网页来源。") + "\n\n" + report,
                                   assistantID: assistantID, conversationID: conversationID, failed: true)
        }
    }

    private func completeWebReport(_ report: String, assistantID: UUID, conversationID: UUID, failed: Bool = false) {
        guard streaming?.messageID == assistantID else { return }
        streaming?.answer = report
        streaming?.reasoning = ""
        streaming?.generatedBy = nil
        if let ci = conversations.firstIndex(where: { $0.id == conversationID }),
           let mi = conversations[ci].messages.firstIndex(where: { $0.id == assistantID }) {
            conversations[ci].messages[mi].transfer?.engine = nil
            conversations[ci].messages[mi].transfer?.model = nil
            conversations[ci].messages[mi].transfer?.modelID = nil
            conversations[ci].messages[mi].transfer?.modelDisplayLabel = nil
            conversations[ci].messages[mi].transfer?.executedOn = .current
        }
        finalizeIfNeeded(assistantID: assistantID, stopReason: .eos, failed: failed)
    }

    /// Attachment persistence is part of accepting a send, not an ignorable side effect. If it fails,
    /// remove the provisional user/assistant pair, restore the exact staged images, and put the text back
    /// in the composer. A user may already have started typing the next draft while the write was in
    /// flight, so preserve that text after the restored draft instead of overwriting it.
    private func recoverFailedAttachmentSend(_ rollback: AttachmentSendRollback, error _: Error,
                                             message: String? = "无法保存图片，已恢复草稿。请检查可用空间后重试。") {
        imagesBeingSaved.removeAll()
        var provisionalIDs: Set<UUID> = [rollback.userID]
        if let assistantID = rollback.assistantID { provisionalIDs.insert(assistantID) }
        if let ci = conversations.firstIndex(where: { $0.id == rollback.conversationID }) {
            conversations[ci].messages.removeAll { provisionalIDs.contains($0.id) }
            // Restore only fields that still carry this send's provisional values. A rename, pin, or other
            // main-actor edit made while the disk write was suspended must win over this rollback.
            if let provisionalTitle = rollback.provisionalTitle,
               conversations[ci].title == provisionalTitle {
                conversations[ci].title = rollback.originalTitle
            }
            if let provisionalModelID = rollback.provisionalModelID,
               conversations[ci].modelID == provisionalModelID {
                conversations[ci].modelID = rollback.originalModelID
            }
            if let provisionalVariantID = rollback.provisionalVariantID,
               conversations[ci].variantID == provisionalVariantID {
                conversations[ci].variantID = rollback.originalVariantID
            }
            if let provisionalUpdatedAt = rollback.provisionalUpdatedAt,
               conversations[ci].updatedAt == provisionalUpdatedAt {
                conversations[ci].updatedAt = rollback.originalUpdatedAt
            }
        }

        if conversations.contains(where: { $0.id == rollback.conversationID }) {
            let id = rollback.conversationID
            let active = activeID == id
            var restoredDraft = active ? draft : drafts[id] ?? ""
            if !rollback.text.isEmpty {
                restoredDraft = restoredDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? rollback.text
                    : rollback.text + "\n\n" + restoredDraft
            }
            let restoredIDs = Set(rollback.stagedImages.map(\.id))
            let currentImages = active ? pendingImages : stagedAttachments[id] ?? []
            let restoredImages = rollback.stagedImages + currentImages.filter { !restoredIDs.contains($0.id) }
            if active {
                restoreComposerText(restoredDraft)
                pendingImages = restoredImages
            } else {
                drafts[id] = restoredDraft.isEmpty ? nil : restoredDraft
                stagedAttachments[id] = restoredImages
            }
            if replyTargets[id] == nil { replyTargets[id] = rollback.replyQuote?.messageID }
            // Import may have completed for this composer while the image write was in flight.
            let currentDocuments = active ? pendingDocuments : stagedDocuments[id] ?? []
            let restoredDocumentIDs = Set(rollback.documents.map(\.id))
            setComposerDocuments(rollback.documents + currentDocuments.filter {
                !restoredDocumentIDs.contains($0.id)
            }, in: id)
            pendingComposerSends[id] = nil
            composerChanged(in: id)
        }

        if let assistantID = rollback.assistantID, streaming?.messageID == assistantID {
            streaming = nil
            streamingMessageID = nil
        }
        genTask = nil
        if let message { showToast(Toast(message, kind: .error, autoDismiss: 6)) }
    }

    private var cachedRegistry: ToolRegistry?
    private var cachedRegistrySignature: String?

    /// The tool set for a turn: the persisted built-in tools (assembled from `settings.builtInToolConfig`
    /// plus the injected memory / calendar / location seams), then every enabled MCP server's tools layered
    /// on top. Cached by a signature that covers BOTH the built-in config and the servers, so flipping any
    /// tool — a built-in toggle, a search engine, a muted MCP tool — takes effect on the next send, not the
    /// next launch.
    private func toolRegistry(config: BuiltInToolConfig, servers: [MCPServer]) async throws -> ToolRegistry {
        try Task.checkCancellation()
        let signature = Self.registrySignature(config: config, servers: servers)
        if let cachedRegistry, cachedRegistrySignature == signature { return cachedRegistry }

        // The tools get the DURABLE store, not the book: they run inside the agent loop, off the main
        // actor, and the book is only the screen's (and the injector's) main-actor mirror of it.
        let builtIns = ToolRegistry.assemble(config: config, memoryStore: memoryBook?.store,
                                             eventStore: eventStore, locationProvider: locationProvider)
        #if os(iOS)
        var effectiveBuiltIns = builtIns.tools
        if config.enabled.contains(.webSearch) {
            effectiveBuiltIns.removeAll { $0.schema.name == ToolID.webSearch.rawValue }
            effectiveBuiltIns.append(PhoneWebSearch.SearchTool())
        }
        if config.enabled.contains(.webFetch) {
            effectiveBuiltIns.removeAll { $0.schema.name == ToolID.fetchWebpage.rawValue }
        }
        #else
        let effectiveBuiltIns = builtIns.tools.filter { $0.schema.name != ToolID.webFetch.rawValue }
        #endif
        let registry: ToolRegistry
        if servers.isEmpty {
            registry = ToolRegistry(effectiveBuiltIns)
        } else {
            // `includeStandard: false` yields ONLY the MCP tools, so the assembled built-ins aren't
            // duplicated; the two lists are then concatenated (built-ins advertise first).
            let mcp = try await ToolRegistry.build(mcpServers: servers, includeStandard: false)
            registry = ToolRegistry(effectiveBuiltIns + mcp.tools)
        }
        try Task.checkCancellation()
        cachedRegistry = registry
        cachedRegistrySignature = signature
        return registry
    }

    /// A stable string over everything that changes the assembled tool set — the enabled built-in tools,
    /// the search-engine order, and each enabled server's URL / token / muted tools. Pure + nonisolated so
    /// the cache-invalidation contract is unit-testable off the main actor, without building real registries.
    nonisolated static func registrySignature(config: BuiltInToolConfig, servers: [MCPServer]) -> String {
        let builtins = config.enabled.map(\.rawValue).sorted().joined(separator: "+")
        let engines = config.searchEngines.map(\.rawValue).joined(separator: "+")
        let mcp = servers.map {
            "\($0.url)|\($0.token ?? "")|\($0.disabledTools.sorted().joined(separator: "+"))"
        }.joined(separator: ",")
        return "builtins:[\(builtins)];engines:[\(engines)];mcp:[\(mcp)]"
    }

    /// Map an agent-loop event onto the streaming state — reasoning/answer as usual, plus tool activity.
    private func applyLoopEvent(_ event: ToolLoopEvent) {
        guard streaming != nil else { return }
        switch event {
        case .reasoning(let s): apply(.reasoning(s))
        case .answer(let s): apply(.answer(s))
        case .discardAnswer:
            // Tool-loop text is provisional until that model pass proves it needs no tool. If a call or
            // enforced correction appears later, remove the intermediate prose while keeping reasoning and
            // completed tool rows. This is also the pass boundary when a model emitted reasoning followed
            // directly by call markup, so pause idempotently even when no answer token did it first.
            pauseReasoningClock()
            streaming?.answer = ""
            if streaming?.phase != .stopping {
                let hasReasoning = streaming?.reasoning.isEmpty == false
                streaming?.phase = hasReasoning ? .thinking : .warming
            }
        case .toolCall(let call):
            pauseReasoningClock()
            if streaming?.phase != .stopping {
                // Pre-tool prose is only an intermediate agent-loop step, not the final answer. Restore
                // a live disclosure when there is reasoning to show (otherwise return to warming while
                // the tool runs). The duration remains the accumulated MODEL reasoning only; the tool and
                // its network wait are outside the active clock segment.
                let hasReasoning = streaming?.reasoning.isEmpty == false
                streaming?.phase = hasReasoning ? .thinking : .warming
            }
            streaming?.toolActivity.append(ToolRun(name: call.name, arguments: call.argumentsJSON))
        case .toolResult(_, let result):
            if let n = streaming?.toolActivity.count, n > 0 { streaming?.toolActivity[n - 1].result = result }
        case .done(let stats): apply(.done(stats))
        }
    }

    private func apply(_ delta: EngineDelta) {
        guard streaming != nil else { return }
        observeModelOutput()
        switch delta {
        case .reasoning(let s):
            streaming?.warmingNote = nil
            if streaming?.phase != .stopping { streaming?.phase = .thinking }
            // A later tool-loop pass starts a fresh segment. Time spent executing the tool and prefilling
            // this pass occurred before this delta and therefore never enters the accumulated duration.
            if streaming?.thinkingStartedAt == nil { streaming?.thinkingStartedAt = Date() }
            streaming?.reasoning += s
        case .answer(let s):
            // The first answer token closes only the current reasoning segment. Further answer generation
            // is not reasoning time; a later pass may start and add another segment.
            pauseReasoningClock()
            streaming?.warmingNote = nil
            if streaming?.phase != .stopping { streaming?.phase = .answering }
            streaming?.answer += s
        case .done(let stats):
            pauseReasoningClock()
            streaming?.stats = stats
            #if os(iOS)
            recordEngineContext(stats)
            #endif
        }
    }

    #if os(iOS)
    /// A local turn outside the agent loop: the engine's real prompt count, split like the Mac's ring.
    private func recordEngineContext(_ stats: Stats) {
        guard stats.promptTokens > 0, let id = streaming?.messageID, agentContextFrames[id] == nil, !usesHost,
              let ci = conversations.firstIndex(where: { $0.messages.contains { $0.id == id } }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == id }),
              var record = conversations[ci].messages[mi].transfer else { return }
        let window = composerContextCapacity
        var frame = agentContextFrame(conversationID: conversations[ci].id, window: window)
        frame.tools = (conversations[ci].toolPolicy?.masterEnabled ?? settings.toolsEnabled) ? frame.tools : 0
        record.contextUsage = .init(limit: window, reserve: frame.reserve,
                                    parts: Self.contextParts(frame, input: stats.promptTokens), estimated: false)
        conversations[ci].messages[mi].transfer = record
    }
    #endif

    /// Transition the same live row into its one permitted answer-only completion pass. The original
    /// reasoning and its frozen duration remain untouched; clearing first-pass stats prevents a clean
    /// second stream that omits `.done` from accidentally inheriting the first pass's terminal marker.
    private func beginAnswerRecovery() {
        pauseReasoningClock()
        guard streaming != nil else { return }
        streaming?.answer = ""
        streaming?.stats = nil
        streaming?.phase = .warming
        streaming?.warmingNote = "Finishing answer…"
    }

    /// Close the active reasoning segment and add it to the turn's accumulated reasoning-only duration.
    /// Calling this repeatedly at answer/tool/done boundaries is idempotent because the segment start is
    /// cleared after the first close.
    private func pauseReasoningClock(at now: Date = Date()) {
        guard let started = streaming?.thinkingStartedAt else { return }
        let elapsed = max(0, now.timeIntervalSince(started))
        // Read before opening the observed property's `_modify` accessor. Combining the read and write in
        // one optional-chain assignment overlaps Swift's dynamic exclusivity accesses and crashes when a
        // stream is cancelled while this boundary is being applied.
        let accumulated = streaming?.thinkingDuration ?? 0
        streaming?.thinkingDuration = accumulated + elapsed
        streaming?.thinkingStartedAt = nil
    }

    /// Commit the streamed reasoning/answer into the assistant message + autosave. Called on `.done`,
    /// on clean stream end, and on Stop/cancel (which always commits the partial — never discards).
    private func finalizeIfNeeded(assistantID: UUID, stopReason: StopReason,
                                  stats: Stats? = nil, failed: Bool = false,
                                  failureReason: String? = nil) {
        // Only finalize OUR stream: a just-cancelled generation task can reach here AFTER a new send has
        // started a fresh stream, and an unguarded commit would stamp this task's stop reason onto the new
        // turn (a real race the coverage work surfaced). The messageID gate makes finalize idempotent
        // per-turn — the winning `.done`/stop already niled `streaming`, so a late loser no-ops.
        guard streaming?.messageID == assistantID else { return }
        commit(stopReason: stopReason, stats: stats, failed: failed, failureReason: failureReason)
    }

    private func commit(stopReason: StopReason, stats: Stats?, failed: Bool = false,
                        failureReason: String? = nil, webCitations: [NativeWebCitation]? = nil) {
        pauseReasoningClock()
        guard let state = streaming,
              let ci = conversations.firstIndex(where: { $0.messages.contains { $0.id == state.messageID } }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == state.messageID }) else {
            streaming = nil
            streamingMessageID = nil
            return
        }
        let visibleAnswer = state.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ""
            : state.answer
        conversations[ci].messages[mi].pendingMacChatRun = nil
        conversations[ci].messages[mi].pendingMacWebEnabled = nil
        conversations[ci].messages[mi].pendingMacApprovalMode = nil
        conversations[ci].messages[mi].pendingMacChatOperations = nil
        conversations[ci].messages[mi].pendingMacTaskScope = nil
        conversations[ci].messages[mi].pendingMacMailBinding = nil
        conversations[ci].messages[mi].pendingMacParallelSearch = nil
        conversations[ci].messages[mi].pendingMacMultiSourceSearch = nil
        revokingDetachedRuns.remove(state.messageID)
        conversations[ci].messages[mi].answer = visibleAnswer
        if let webCitations, conversations[ci].resolvedMode == .chat {
            let message = conversations[ci].messages[mi]
            conversations[ci].messages[mi].webCitations = NativeWebCitation.validated(webCitations, for: message)
        }
        conversations[ci].messages[mi].reasoning = state.reasoning.isEmpty ? nil : state.reasoning
        // Persist model reasoning time only. Tool/MCP/network waits and non-reasoning generation are paused
        // at their boundaries, so "Thought for Xs" does not really mean "the whole tool turn took Xs".
        conversations[ci].messages[mi].thinkingSeconds =
            state.reasoning.isEmpty ? nil : state.thinkingDuration
        conversations[ci].messages[mi].toolRuns = state.toolActivity.isEmpty ? nil : state.toolActivity
        conversations[ci].messages[mi].generatedBy = state.generatedBy
        if remoteMessageID != state.messageID, var record = conversations[ci].messages[mi].transfer {
            record.state = failed ? .failed : stopReason == .cancelled ? .cancelled : .completed
            record.updatedAt = Date()
            if record.executedOn == .current { record.sampleLocalProcess() }
            conversations[ci].messages[mi].transfer = record
        }
        if visibleAnswer.isEmpty {
            // Nothing was generated — do NOT fake a "0 tok · stop:…" stats line (the ghost reply). Mark
            // the outcome so the row renders a compact Stopped / Failed — Retry instead.
            // Distinguish "you stopped it" from "it ran to EOS with nothing to say" — the second is the
            // model's own outcome and shouldn't read as the user's action.
            conversations[ci].messages[mi].emptyOutcome = failed ? .failed
                : (stopReason == .cancelled ? .stopped : .noReply)
            conversations[ci].messages[mi].failureReason = failed ? failureReason : nil
            conversations[ci].messages[mi].stats = nil
        } else {
            conversations[ci].messages[mi].emptyOutcome = nil
            conversations[ci].messages[mi].failureReason = nil
            let toolOnly = state.generatedBy == nil && webSearchGenerationID == state.messageID
            conversations[ci].messages[mi].stats = stats ?? (remoteMessageID == state.messageID || toolOnly ? nil : Stats(
                promptTokens: 0, genTokens: 0, promptTPS: 0,
                tokensPerSecond: 0, peakMemoryBytes: 0, stopReason: stopReason))
        }
        conversations[ci].updatedAt = Date()
        let convo = conversations[ci]
        streaming = nil
        streamingMessageID = nil
        genTask = nil
        if remoteMessageID == state.messageID {
            remoteMessageID = nil
            cancelCurrentMacRun = nil
        }
        conversations.sort(by: Self.recency)
        persist(convo)
        if !visibleAnswer.isEmpty, stopReason != .cancelled, !failed {
            reportBotReply(state.messageID, answer: visibleAnswer, in: convo)
        }
    }

    /// Cooperative boundary-stop (DESIGN §2.3 critique D1): not instant — lands at the next token
    /// boundary and always commits the partial answer. Always honored — the accidental-double-tap
    /// protection lives on the composer's Stop BUTTON (briefly disabled after send), not here, so an
    /// intentional stop during a long warm-up still works.
    public func stop() {
        if let id = remoteMessageID {
            guard streaming?.phase != .stopping else { return }
            let previousPhase = streaming?.phase
            streaming?.phase = .stopping
            if let cancel = cancelCurrentMacRun {
                macRunStop?.requested = true
                Task {
                    do {
                        guard let confirmed = try await cancel(id) else { return }
                        guard self.remoteMessageID == id, let task = self.genTask else { return }
                        guard confirmed else {
                            self.streaming?.phase = previousPhase ?? .answering
                            return
                        }
                        // A terminal event already buffered by the transport wins over local cleanup.
                        self.drainingCancelledRun = id
                        try await Task.sleep(for: .seconds(2))
                        guard self.drainingCancelledRun == id else { return }
                        task.cancel()
                    } catch {
                        if self.remoteMessageID == id {
                            self.streaming?.phase = previousPhase ?? .answering
                            self.showToast(Toast("未能确认取消。请检查 Mac 服务后再次停止。", kind: .error, autoDismiss: 5))
                        }
                    }
                }
                return
            }
            genTask?.cancel()
            return
        }
        // Agent runtime mode: Stop is a durable cancel command, not a task cancellation.
        if agentRuntimeEnabled, streamingMessageID != webSearchGenerationID,
           let agentRuns,
           let conversationID = activeConversation?.id,
           agentRuns.presentation(for: conversationID) != nil
        {
            pauseReasoningClock()
            streaming?.phase = .stopping
            Task { await agentRuns.cancel(conversationID: conversationID) }
            return
        }
        guard streaming != nil else { return }
        pauseReasoningClock()
        streaming?.phase = .stopping
        genTask?.cancel()
    }

    // MARK: - Skills (per-conversation instruction packs; Skills v1)

    /// The skill activated for the active thread, or nil when none is set OR the referenced skill was
    /// deleted (nil-safe resolution: a dangling `skillID` simply resolves to no skill, and composition
    /// falls back to the base system prompt).
    public var activeSkill: Skill? {
        guard workspaceMode == .epsa, let id = activeConversation?.skillID else { return nil }
        return skillStore?.skill(id: id)
    }

    /// Every skill available to pick from the composer menu (empty when no store is wired).
    public var availableSkills: [Skill] { skillStore?.skills ?? [] }

    /// Persist a per-conversation skill selection (nil clears it). Does NOT bump `updatedAt` — activating a
    /// skill is a config change, not a message, so it must not reorder the conversation list.
    public func setSkill(_ skillID: UUID?, for conversationID: UUID) {
        guard let i = conversations.firstIndex(where: { $0.id == conversationID }),
              conversations[i].resolvedMode == .epsa, conversations[i].skillID != skillID else { return }
        conversations[i].skillID = skillID
        persist(conversations[i])
    }

    /// Set the skill on the ACTIVE thread from the composer, creating an empty thread first if there isn't
    /// one — so the Skill menu works before the first message (mirrors how `send` lazily creates a thread).
    public func setActiveSkill(_ skillID: UUID?) {
        guard let convo = activeConversation ?? newConversation() else { return }
        setSkill(skillID, for: convo.id)
    }

    /// The system prompt for a turn: the base prompt, the active skill's instruction fragment, and the
    /// facts worth remembering for `query` (blank — the default — means the freshest few). Both the
    /// generation path (`startGeneration`) and the context meter (`contextUsage`) route through this, so
    /// every part is charged to the window exactly once and shown honestly.
    func composedSystemPrompt(query: String = "", memoryEnabled: Bool? = nil) -> String {
        Self.systemPrompt(base: settings.systemPrompt, skill: activeSkill,
                          memoryBlock: memoryBlock(for: query, enabled: memoryEnabled))
    }

    /// Pure composition (unit-tested): `base` + `"\n\n## Active skill: <name>\n<instructions>"` when a skill
    /// is active, then the memory block. A blank base (system prompt "off") yields just the fragments, so a
    /// skill — and memory — still work. Nonisolated + pure so the composition contract is unit-testable off
    /// the main actor.
    nonisolated static func systemPrompt(base: String, skill: Skill?, memoryBlock: String? = nil) -> String {
        var parts: [String] = []
        let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBase.isEmpty { parts.append(base) }
        if let skill { parts.append("## Active skill: \(skill.name)\n\(skill.instructions)") }
        if let memoryBlock, !memoryBlock.isEmpty { parts.append(memoryBlock) }
        return parts.joined(separator: "\n\n")
    }

    // MARK: - Memory (auto-recall into the prompt)

    /// The memory block for `query`, or nil when memory is switched off (`AppSettings.memoryEnabled`),
    /// unwired, or empty. Reads the book's main-actor mirror — `startGeneration` refreshes it right before
    /// composing, and the meter shows whatever the last refresh left.
    private func memoryBlock(for query: String, enabled: Bool? = nil) -> String? {
        guard enabled ?? settings.memoryEnabled,
              let facts = memoryBook?.snapshotFacts, !facts.isEmpty else { return nil }
        return Self.memoryBlock(facts, query: query)
    }

    // MARK: - Context meter

    private var activeOrdinaryChatLimits: NativeHostModel.TurnLimits? {
        activeConversation.flatMap { nativeWorkspace.liveModel(for: $0)?.ordinaryChatLimits } ?? unassignedMacModel?.ordinaryChatLimits
    }

    var activeHostContextModel: NativeHostModel? {
        activeConversation.flatMap { nativeWorkspace.liveModel(for: $0) ?? $0.hostModel } ?? unassignedMacModel
    }

    var composerContextCapacity: Int {
        if usesHost {
            #if os(macOS)
            if activeConversation?.botID == nil {
                return activeHostContextModel?.chatContextWindow(requested: localContextRequest) ?? 8_192
            }
            #endif
            return activeHostContextModel?.advertisedContextWindow
                ?? activeHostContextModel?.chatContextWindow(requested: localContextRequest) ?? 8_192
        }
        if isOnlineActive {
            return min(onlineContextRequest, OnlineModelIdentity.maximumContextTokens)
        }
        if let model = activeModel {
            return ContextPolicy.chatWindow(requested: localContextRequest, model: model.model, variant: model.variant)
        }
        return localContextRequest == 0 ? 8192 : localContextRequest
    }

    private var documentContextBudget: Int {
        let cap = composerContextCapacity
        return max(0, cap - min(2048, cap / 2))
    }

    private func documentFitsModel(_ user: Message) -> Bool {
        guard user.hasDocuments else { return true }
        // The runtime budgets the complete protected request, including all retained documents.
        if activeOrdinaryChatLimits != nil || (!usesHost && isOnlineActive) {
            return true
        }
        let prompt = user.generationText
        if TokenEstimate.tokens(in: prompt) + 8 <= documentContextBudget,
           !usesHost || prompt.utf8.count <= Self.hostDocumentRequestBytes { return true }
        showToast(Toast(interfaceText("消息和文档超过当前上下文的长度。请缩短消息或移除部分文档。"),
                        kind: .warning, autoDismiss: 6))
        return false
    }

    /// Tokens currently used by the active thread's context vs the cap (composer meter; DESIGN §4).
    public func contextUsage() -> (used: Int, cap: Int) {
        let cap = composerContextCapacity
        let documentTokens = pendingDocuments.reduce(0) { $0 + TokenEstimate.tokens(in: $1.modelContext) }
        guard let convo = activeConversation else { return (documentTokens, cap) }
        if activeOrdinaryChatLimits != nil {
            let history = Self.hostEligibleMessages(convo.messages).reduce(0) { $0 + $1.approximateTokens }
            let quote = replyQuote.map { TokenEstimate.tokens(in: $0.excerpt) } ?? 0
            let response = streaming.map { TokenEstimate.tokens(in: $0.answer) + TokenEstimate.tokens(in: $0.reasoning) } ?? 0
            return (history + quote + documentTokens + TokenEstimate.tokens(in: draft) + response, cap)
        }
        // CJK-aware throughout (`TokenEstimate`) so a Chinese thread's meter isn't ~3× under. The active
        // skill's instructions AND the memory block ride the composed system prompt, so they're counted
        // here too. Memory is searched with the query the NEXT send would use — draft included — because a
        // meter that warns you after the injection pushed you over the window is no warning at all. (So the
        // count can shift slightly as you type, when the draft brings different facts into range; the
        // block's cap bounds that to a few tokens.)
        let system = composedSystemPrompt(query: Self.memoryQuery(draft: draft, history: convo.messages))
        var used = system.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : TokenEstimate.tokens(in: system)
        for message in convo.messages where message.hasVisibleContent { used += message.approximateTokens }
        if let quote = replyQuote { used += TokenEstimate.tokens(in: quote.excerpt) }
        used += documentTokens
        used += streaming.map { TokenEstimate.tokens(in: $0.answer) + TokenEstimate.tokens(in: $0.reasoning) } ?? 0
        return (used, cap)
    }

    /// The composer's context ring, on the Mac and on iPhone, for every model: the latest step's real numbers
    /// when the last reply reported them (a Mac OpenCode turn or an iPhone agent turn), otherwise an estimate of
    /// what the next send carries with the reply's reserve. A new chat shows the model's empty window; nil only
    /// when there is no window to show.
    ///
    /// A Mac model's prompt is mostly the Mac's own: OpenCode's and ESPA's system prompt and the description of
    /// every tool. The Mac measures those on each request and reports them with the model (`contextBaseline`);
    /// only the conversation is estimated here. Before the Mac has measured a model, the breakdown says the tools
    /// are not measured yet rather than showing the App's own system prompt as if it were the whole prompt.
    public func ringContextUsage() -> ChatTransferRecord.ContextUsage? {
        if let last = activeConversation?.messages.last(where: { $0.role == .assistant }),
           let reported = last.transfer?.contextUsage, activeConversation?.messages.last?.id == last.id,
           draft.isEmpty, pendingDocuments.isEmpty, !usesHost || reported.limit == composerContextCapacity {
            return reported
        }
        let estimate = contextUsage()
        guard estimate.cap > 0 else { return nil }
        // The App's own system prompt: counted inside `estimate` except on the bounded ordinary-chat path.
        let appSystem: Int
        if let convo = activeConversation {
            let prompt = composedSystemPrompt(query: Self.memoryQuery(draft: draft, history: convo.messages))
            appSystem = prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : TokenEstimate.tokens(in: prompt)
        } else {
            appSystem = 0
        }
        let conversation = max(0, estimate.used - (activeOrdinaryChatLimits != nil ? 0 : min(appSystem, estimate.used)))
        let reserve = min(max(conversationMaxTokens, 256), estimate.cap / 2)
        if usesHost {
            if let baseline = activeHostContextModel?.contextBaseline {
                // The Mac's measured system prompt already carries the App's (sent with each turn).
                return .init(limit: estimate.cap, reserve: reserve,
                             parts: [.init(key: "system", tokens: max(baseline.system, appSystem)),
                                     .init(key: "tools", tokens: baseline.tools),
                                     .init(key: "messages", tokens: conversation)].filter { $0.tokens > 0 },
                             estimated: true)
            }
            return .init(limit: estimate.cap, reserve: reserve,
                         parts: [.init(key: "system", tokens: appSystem),
                                 .init(key: "messages", tokens: conversation)].filter { $0.tokens > 0 }
                             + [.init(key: ChatTransferRecord.ContextUsage.unmeasuredKey, tokens: 0)],
                         estimated: true)
        }
        return .init(limit: estimate.cap, reserve: reserve,
                     parts: [.init(key: "system", tokens: min(appSystem, estimate.used)),
                             .init(key: "messages", tokens: conversation)].filter { $0.tokens > 0 },
                     estimated: true)
    }

    // MARK: - Toasts

    public func showToast(_ toast: Toast, action: (@MainActor () -> Void)? = nil) {
        bannerDismissTask?.cancel()
        banner = toast
        bannerAction = action
        if let seconds = toast.autoDismiss {
            let id = toast.id
            bannerDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if self?.banner?.id == id { self?.banner = nil; self?.bannerAction = nil }
            }
        }
    }

    public func runBannerAction() {
        let action = bannerAction
        banner = nil
        bannerAction = nil
        action?()
    }

    public func dismissBanner() { banner = nil; bannerAction = nil }

    /// Map an engine/runtime error to a banner with a forward action (DESIGN §2.5).
    private func present(_ error: Error) {
        if error is CancellationError { return }
        switch error {
        case ThermalError.pausedForHeat:
            showToast(Toast("Paused to let the device cool — it'll resume automatically.",
                            kind: .warning, autoDismiss: 4))
        case let activation as ModelActivationError:
            showToast(Toast(activation.message, kind: .error, actionTitle: activation.forwardTitle,
                            autoDismiss: nil))
        default:
            showToast(Toast(error.localizedDescription, kind: .error, autoDismiss: 4))
        }
    }

    // MARK: - Persistence

    private func persist(_ conversation: Conversation) {
        // The host send persists the latest snapshot once its new image files exist.
        guard !conversationEraseInProgress, pendingHostAttachmentWrite != conversation.id else { return }
        persistenceSequence &+= 1
        let sequence = persistenceSequence
        let epoch = persistenceEpoch
        let predecessor = persistenceTail
        let task = Task { @MainActor [weak self] in
            await predecessor?.value
            guard let self else { return }
            if self.composerSendIsIn(conversation) { await self.flushComposerDrafts() }
            guard self.persistenceEpoch == epoch, !self.conversationEraseInProgress else {
                self.completePersistence(sequence: sequence)
                return
            }
            do {
                if self.composerSendIsIn(conversation), self.failedComposerWrites.contains(conversation.id) {
                    try await self.store.saveDraftChanges([self.draftChange(in: conversation.id)])
                    self.failedComposerWrites.remove(conversation.id)
                }
                try await self.store.save(conversation)
                guard self.persistenceEpoch == epoch, !self.conversationEraseInProgress else {
                    self.completePersistence(sequence: sequence)
                    return
                }
                self.pendingSaveFailures[conversation.id] = nil   // this thread is safe on disk again
                if self.composerSendIsIn(conversation) {
                    self.pendingComposerSends[conversation.id] = nil
                    self.composerChanged(in: conversation.id)
                }
            } catch {
                guard self.persistenceEpoch == epoch, !self.conversationEraseInProgress else {
                    self.completePersistence(sequence: sequence)
                    return
                }
                // Disk full / unwritable: don't lose the turn silently. Remember it for Retry and surface
                // one banner for the burst.
                self.pendingSaveFailures[conversation.id] = conversation
                self.surfacePersistFailure()
            }
            self.completePersistence(sequence: sequence)
        }
        persistenceTail = task
    }

    private func composerSendIsIn(_ conversation: Conversation) -> Bool {
        guard let submitted = pendingComposerSends[conversation.id]?.submittedUserMessageID else { return false }
        return conversation.messages.contains { $0.role == .user && $0.id == submitted }
    }

    private func completePersistence(sequence: UInt64) {
        if persistenceSequence == sequence {
            persistenceTail = nil
        }
    }

    /// One save-failure banner per burst: suppressed while its banner is still on screen, re-shown once
    /// that banner is gone and a later save fails.
    private func surfacePersistFailure() {
        if let id = persistFailureBannerID, banner?.id == id { return }
        let toast = Toast("Couldn't save changes — the device may be out of storage.",
                          kind: .error, actionTitle: "Retry", autoDismiss: nil)
        persistFailureBannerID = toast.id
        showToast(toast, action: { [weak self] in self?.retryPersist() })
    }

    private func retryPersist() {
        let pending = Array(pendingSaveFailures.values)
        pendingSaveFailures.removeAll()
        for convo in pending { persist(convo) }
    }

}

extension ChatStore {
    private func selectableHostModel(id: String, isBot: Bool = false) -> NativeHostModel? {
        guard nativeWorkspace.online,
              let model = nativeWorkspace.models.first(where: { $0.id == id }),
              model.supportsConversation(isBot: isBot) else { return nil }
        if settings.unifiedSetup {
            guard model.hasVerifiedLocalWeights,
                  model.availability == "loaded" || model.availability == "prepared" else { return nil }
        }
        return model
    }

    #if os(macOS)
    public var preferredLocalChatModelID: String? { settings.preferredMacLumiModelID }

    public var macChatModelChoices: [NativeHostModel] {
        guard settings.usesMacLumiForLocalChat else { return [] }
        let isBot = activeConversation?.botID != nil
        var choices = nativeWorkspace.models.filter {
            $0.hasVerifiedLocalWeights && $0.supportsConversation(isBot: isBot)
        }
        // A historical selection remains visible even when its live route disappears.
        if let current = composerHostModel, current.hasVerifiedLocalWeights,
           !choices.contains(where: { $0.id == current.id }) {
            choices.append(current)
        }
        return choices
    }

    public var macChatAPIChoices: [OnlineService] {
        guard activeConversation?.botID == nil else { return [] }
        return settings.onlineServices.filter(canSelectAPIService)
    }

    public var modelSelectionBlocker: String? {
        if !nativeWorkspace.online { return interfaceText("模型服务未连接，请等待重新连接。") }
        if isStreaming { return interfaceText("当前对话正在生成，请先停止或等待生成结束。") }
        if pendingMacRun != nil { return interfaceText("当前对话有待处理的请求，请先取消或等待完成。") }
        return nil
    }

    public func selectModelFromLibrary(_ model: NativeHostModel, allowNewOrdinaryChat: Bool = true) throws {
        if let reason = modelSelectionBlocker { throw SelectionFailure(reason: reason) }
        let requireOrdinaryChat = allowNewOrdinaryChat && model.ordinaryMacChatOnly == true
        guard canSelectHostModel(model, inOrdinaryChat: requireOrdinaryChat) else {
            throw SelectionFailure(reason: interfaceText("模型可用状态已变化，请刷新后重新选择。"))
        }
        if requireOrdinaryChat, activeConversation?.botID != nil, newConversation() == nil {
            throw SelectionFailure(reason: interfaceText("暂时无法创建普通聊天，请稍后再试。"))
        }
        guard selectHostModel(model) else {
            throw SelectionFailure(reason: interfaceText("当前会话未能切换模型，请检查连接并刷新模型目录。"))
        }
    }

    private struct SelectionFailure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }
    #endif

    public func canSelectHostModel(_ model: NativeHostModel, inOrdinaryChat: Bool = false) -> Bool {
        selectableHostModel(id: model.id, isBot: !inOrdinaryChat && activeConversation?.botID != nil) != nil
    }

    var suggestedImageHostModel: NativeHostModel? {
        let conversation = activeConversation
        guard !pendingImagesCanSend, usesHost || !isWorkflowDraft,
              let workspaceID = nativeWorkspace.workspaceID, nativeWorkspace.generate != nil,
              conversation?.hostWorkspaceID == nil || conversation?.hostWorkspaceID == workspaceID,
              conversation?.botID == nil || conversation.flatMap({ nativeWorkspace.bot(for: $0) })?.archived == false
        else { return nil }
        let candidates = nativeWorkspace.models.filter { model in
            model.hasVerifiedLocalWeights && (model.imageLimit ?? 0) >= pendingImages.count
                && (model.availability == "loaded" || model.availability == "prepared")
                && canSelectHostModel(model)
        }
        return candidates.first { $0.availability == "loaded" } ?? candidates.first
    }

    @discardableResult
    func useSuggestedImageHostModel() -> Bool {
        guard acceptingNewActions, !conversationEraseInProgress, let model = suggestedImageHostModel else { return false }
        return selectHostModel(model, rememberForNewChats: false)
    }

    private var preferredMacLumiModel: NativeHostModel? {
        guard let id = settings.preferredMacLumiModelID else { return nil }
        return selectableHostModel(id: id, isBot: false)
    }

    public func applyPreferredMacLumiToEmptyChat() {
        guard settings.usesMacLumiForLocalChat, !isStreaming, !conversationEraseInProgress,
              let workspaceID = nativeWorkspace.workspaceID, let model = preferredMacLumiModel,
              let index = conversations.firstIndex(where: { $0.id == activeID }),
              conversations[index].messages.isEmpty, conversations[index].modelID.isEmpty,
              conversations[index].botID == nil, conversations[index].hostModel == nil,
              conversations[index].hostWorkspaceID == nil else { return }
        conversations[index].hostWorkspaceID = workspaceID
        conversations[index].hostModel = model
        persist(conversations[index])
    }

    @discardableResult
    public func selectHostModel(_ model: NativeHostModel) -> Bool {
        selectHostModel(model, rememberForNewChats: true)
    }

    private func selectHostModel(_ model: NativeHostModel, rememberForNewChats: Bool) -> Bool {
        guard !isStreaming, pendingMacRun == nil, let workspaceID = nativeWorkspace.workspaceID,
              let live = selectableHostModel(id: model.id, isBot: activeConversation?.botID != nil) else { return false }
        if activeID == nil { newConversation() }
        guard let index = conversations.firstIndex(where: { $0.id == activeID }),
              conversations[index].botID == nil || conversations[index].hostWorkspaceID == workspaceID else { return false }
        if conversations[index].hostModel?.id != live.id || conversations[index].hostWorkspaceID != workspaceID {
            webSearchRevision &+= 1
        }
        cancelModelRestore?()
        conversations[index].hostWorkspaceID = workspaceID
        conversations[index].hostModel = live
        explicitAPISelections.removeValue(forKey: conversations[index].id)
        if rememberForNewChats, settings.usesMacLumiForLocalChat, conversations[index].botID == nil {
            settings.preferredMacLumiModelID = live.id
        }
        persist(conversations[index])
        return true
    }

    func selectLocalModel(_ model: LLMModel, variant: LLMVariant, conversationID: UUID) {
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }),
              !conversations[index].messages.contains(where: { $0.pendingMacChatRun == true }) else { return }
        if conversationID == activeID,
           conversations[index].hostModel != nil || conversations[index].modelID != model.id
               || conversations[index].variantID != variant.id {
            webSearchRevision &+= 1
        }
        conversations[index].hostModel = nil
        conversations[index].hostWorkspaceID = nil
        conversations[index].modelID = model.id
        conversations[index].variantID = variant.id
        persist(conversations[index])
    }

    // The paired host caps the JSON body at 1 MiB. Allow for JSON escaping and request metadata.
    private static let hostDocumentRequestBytes = 160_000
    private static let hostTextRequestBytes = 640_000
    nonisolated private static let hostHistoryWireBudget = 900_000
    // Four 112 KB JPEGs take at most 598 KB in base64, leaving space for a 48 KB text budget
    // even if text characters expand into six-byte JSON escapes.
    private static let hostImageTextBytes = 48_000

    private func hostImagesFit(_ user: Message, in conversation: Conversation) -> Bool {
        guard let refs = user.attachments, !refs.isEmpty else { return true }
        if nativeWorkspace.liveModel(for: conversation)?.ordinaryChatLimits != nil {
            showToast(Toast(interfaceText("所选模型只支持文字。请移除图片或切换模型。"), kind: .warning, autoDismiss: 5))
        } else if user.hostImageWorkspaceID != conversation.hostWorkspaceID {
            showToast(Toast(interfaceText("请重新添加图片，再发送给此 Mac。"), kind: .warning, autoDismiss: 5))
        } else if refs.count > hostImageLimit(in: conversation) {
            showToast(Toast(interfaceText("所选 Mac 模型无法读取这么多图片。请减少图片数量，或切换模型。"),
                            kind: .warning, autoDismiss: 5))
        } else if user.generationText.utf8.count > Self.hostImageTextBytes {
            showToast(Toast(interfaceText("这条带图片的消息太长，请缩短消息或减少文档。"), kind: .warning, autoDismiss: 5))
        } else { return true }
        return false
    }

    private static func hostEligibleMessages(_ messages: [Message], excluding assistantID: UUID? = nil) -> [Message] {
        let unanswered = Set(messages.compactMap { message -> UUID? in
            guard message.role == .assistant, message.id != assistantID, message.answer.isEmpty,
                  message.emptyOutcome != nil else { return nil }
            return message.parentID
        })
        return messages.filter { $0.role != .system && $0.hasVisibleContent && !unanswered.contains($0.id) }
    }

    private static func hostTextTurns(_ messages: [Message]) -> [NativeChatTurn] {
        messages.map {
            let text = $0.generationText
            return .init(role: $0.role.rawValue, content: text.isEmpty ? "[Image from an earlier message]" : text)
        }
    }

    private enum HostTurnLimit: Error, LocalizedError {
        case messages(Int), bytes(Int)

        var errorDescription: String? {
            switch self {
            case .messages(let count): "此模型每次最多接收 \(count) 条消息。请开始新聊天或切换模型。"
            case .bytes(let count): "发送的文字超过此模型每次 \(count) 字节的上限。请缩短草稿、开始新聊天或切换模型。"
            }
        }
    }

    private static func checkHostTurnLimits(_ limits: NativeHostModel.TurnLimits, turns: [NativeChatTurn]) throws {
        guard turns.count <= limits.maxMessages else { throw HostTurnLimit.messages(limits.maxMessages) }
        var remaining = limits.maxInputBytes
        for turn in turns {
            remaining -= turn.content.utf8.count
            guard remaining >= 0 else { throw HostTurnLimit.bytes(limits.maxInputBytes) }
        }
    }

    private func hostHistoryFits(_ messages: [Message], in conversation: Conversation) -> Bool {
        let latest = Self.hostTextTurns(Array(Self.hostEligibleMessages(messages).suffix(1)))
        do {
            if let limits = nativeWorkspace.liveModel(for: conversation)?.ordinaryChatLimits {
                try Self.checkHostTurnLimits(limits, turns: latest)
            } else if let text = latest.first?.content, text.utf8.count > Self.hostTextRequestBytes
                        || ((try? JSONEncoder().encode(latest).count) ?? 0) > Self.hostHistoryWireBudget {
                throw HostTurnLimit.bytes(Self.hostTextRequestBytes)
            }
            return true
        } catch {
            showToast(Toast(error.localizedDescription, kind: .warning, autoDismiss: 6))
            return false
        }
    }

    /// Keep the current request intact and pack complete recent exchanges backwards.
    /// For an oversized prior answer, keep its opening alongside the question it answered.
    nonisolated static func boundedHostHistory(_ turns: [NativeChatTurn], maxMessages: Int, maxBytes: Int) -> [NativeChatTurn] {
        guard let latest = turns.last else { return [] }
        var reversed = [latest]
        var remaining = maxBytes - latest.content.utf8.count
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        func wireSize(_ items: ArraySlice<NativeChatTurn>) -> Int {
            items.reduce(0) { total, turn in
                total + ((try? encoder.encode(turn).count) ?? Self.hostHistoryWireBudget) + 1
            }
        }
        var wireRemaining = Self.hostHistoryWireBudget - wireSize(turns.suffix(1))
        var older = turns.dropLast()
        while let start = older.lastIndex(where: { $0.role == "user" }) {
            let exchange = older[start...]
            guard reversed.count + exchange.count <= maxMessages else { break }
            let bytes = exchange.reduce(0) { $0 + $1.content.utf8.count }
            let wireBytes = wireSize(exchange)
            if bytes <= remaining, wireBytes <= wireRemaining {
                reversed.append(contentsOf: exchange.reversed())
                remaining -= bytes
                wireRemaining -= wireBytes
            } else if exchange.count == 2, let answer = exchange.last, answer.role == "assistant",
                      exchange.first?.jpegImages?.isEmpty != false,
                      remaining - older[start].content.utf8.count >= 128 {
                let available = remaining - older[start].content.utf8.count
                let excerpt = String(decoding: answer.content.utf8.prefix(available - 4), as: UTF8.self)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FFFD}"))
                let cut = PrivacyDetector.scan(answer.content, source: .history).prefixEnd(excerpt.utf16.count)
                let safe = String(decoding: excerpt.utf16.prefix(cut), as: UTF16.self)
                let shortened: [NativeChatTurn] = [older[start], .init(role: "assistant", content: safe + "…")]
                if wireSize(shortened[...]) <= wireRemaining {
                    reversed.append(contentsOf: shortened.reversed())
                }
                break
            } else {
                break
            }
            older = older[..<start]
        }
        return Array(reversed.reversed())
    }

    private func hostTurns(_ messages: [Message], images: [UUID: [Data]]) -> [NativeChatTurn] {
        guard messages.contains(where: { $0.hasDocuments || !($0.attachments?.isEmpty ?? true) }) else {
            return messages.map { NativeChatTurn(role: $0.role.rawValue, content: $0.generationText) }
        }
        var turns: [NativeChatTurn] = []
        var tokens = documentContextBudget
        var bytes = images.isEmpty ? Self.hostDocumentRequestBytes : Self.hostImageTextBytes
        for message in messages.reversed() {
            let jpeg = images[message.id] ?? []
            let text = message.generationText
            let content = jpeg.isEmpty && text.isEmpty ? "[Image from an earlier message]" : text
            tokens -= TokenEstimate.tokens(in: content) + 8
            bytes -= content.utf8.count
            if !turns.isEmpty && (tokens < 0 || bytes < 0) { break }
            turns.append(.init(role: message.role.rawValue, content: content, jpegImages: jpeg))
        }
        return Array(turns.reversed())
    }

    private var canResearchOnThisMac: Bool {
        #if os(macOS)
        return workspaceMode == .epsa && nativeWorkspace.offersNativePublicResearch && settings.publicWebSearchEnabled
        #else
        return false
        #endif
    }

    private func isMacKeywordRequest(_ text: String, confirmed: Bool = false) -> Bool {
        guard !text.contains("://"), !NativeBrowserIntent.refersToCurrentPage(text),
              text.range(of: #"(?i)打开.{0,18}(?:网页|网站|页面|浏览器|链接)|(?:登录|下载|上传|发送).{0,12}(?:网站|网页|文件)|\b(?:open|navigate to)\s+(?:the\s+)?(?:browser|website|page|link)\b|hugging\s*face.{0,35}(?:papers?|论文)|(?:每日|daily)\s*(?:papers|论文)"#,
                         options: .regularExpression) == nil else { return false }
        return NativeBrowserIntent.isPublicSearchRequest(confirmed ? "联网搜索 " + text : text)
    }

    var pendingMacRun: Message? {
        activeConversation?.messages.last(where: { $0.pendingMacChatRun == true })
    }

    var offersMacRunWebControl: Bool {
        #if os(macOS)
        guard nativeWorkspace.online, usesHost, activeConversation?.botID == nil,
              conversationCoding == nil, pendingImages.isEmpty else { return false }
        return Self.hostEligibleMessages(activeConversation?.messages ?? []).allSatisfy { $0.attachments?.isEmpty != false }
        #else
        return false
        #endif
    }

    var supportsMacRunWeb: Bool {
        nativeWorkspace.supportsMacChatRuns && nativeWorkspace.supportsMacChatWebPolicy
    }

    public func cancelMailLogin() {
        mailLoginEpoch &+= 1
        nativeWorkspace.cancelMailHandoff?()
        guard let login = nativeWorkspace.mailAccounts?.login,
              let manage = nativeWorkspace.manageMailAccounts else { return }
        Task { _ = try? await manage(.cancel(login.id)) }
    }

    public func updateMailAccounts(_ snapshot: NativeMailAccounts?) {
        if let snapshot, snapshot.smtpVerificationID == nil, let workspace = nativeWorkspace.workspaceID,
           nativeWorkspace.chatMailAccountsVersion == 1, snapshot.matches(workspace: workspace) {
            nativeWorkspace.mailAccounts = snapshot
        } else {
            nativeWorkspace.mailAccounts = nil
        }
        nativeWorkspace.preferSMTPIfUnconfigured()
        retireMailCards(selectionChanged: false)
    }

    // Do not withdraw search, project or Bot grants when just the mailbox changes.
    private func retireMailCards(selectionChanged: Bool) {
        if selectionChanged, activeWebScope?.task != nil { macRunWebAccess?.changedMailChoice = true }
        if let mail = activeWebScope?.mail ?? macRunWebAccess?.clarifiedMail,
           selectionChanged || !nativeWorkspace.supportsMail(mail) {
            macRunWebAccess?.revoke(mailAccountChanged: mail.binding != nil)
        } else if let task = activeWebScope?.task, macRunWebAccess?.reviewingMail == true,
                  selectionChanged || !nativeWorkspace.supportsTask(task) {
            macRunWebAccess?.revoke(mailAccountChanged: true)
        }
        for index in conversations.indices where conversations[index].hostWorkspaceID == nativeWorkspace.workspaceID {
            guard let message = conversations[index].messages.lastIndex(where: { $0.pendingMacChatRun == true }),
                  conversations[index].messages[message].pendingMail,
                  conversations[index].messages[message].pendingMacWebEnabled == true else { continue }
            let binding = conversations[index].messages[message].pendingMacMailBinding
            if (selectionChanged && conversations[index].id == activeID) ||
                (binding != nil ? binding?.current(in: nativeWorkspace.activeMailAccounts) == nil
                                : nativeWorkspace.smtpSelected || nativeWorkspace.chatMailAccountsVersion != nil) {
                revokePendingWeb(conversation: index, message: message)
            }
        }
    }

    private func chatMail(_ text: String) -> NativeChatMail? {
        guard !nativeWorkspace.smtpSelected else { return nil }
        if nativeWorkspace.chatMailAccountsVersion == nil, mailAccountID == nil { return NativeChatMail(text) }
        guard nativeWorkspace.chatMailAccountsVersion == 1, let accounts = nativeWorkspace.mailAccounts,
              accounts.workspaceId == nativeWorkspace.workspaceID else { return nil }
        return NativeChatMail(text, accounts: accounts, selectedID: mailAccountID)
    }

    private func macWebPolicyAllowsSend(_ text: String) -> Bool {
        if usesHost, let version = nativeWorkspace.privacyMaskingVersion, version != 1 {
            showToast(Toast(interfaceText("请更新 Mac 服务以保护隐私。"), kind: .warning))
            return false
        }
        let project = selectedCoding(in: activeConversation) != nil
        if usesHost, project, !nativeWorkspace.supportsCoding || !nativeWorkspace.supportsApprovalModes ||
            nativeWorkspace.projectApprovalVersion != 1 {
            showToast(Toast(interfaceText("当前 Mac 服务不支持项目审批。请更新服务或退出项目模式后再发送。"), kind: .warning))
            return false
        }
        if usesHost, !project, settings.agentApprovalMode == "ask",
           !nativeWorkspace.supportsApprovalModes || nativeWorkspace.chatApprovalVersion != 1 {
            showToast(Toast(interfaceText("当前 Mac 服务不支持每步确认。请更新服务后再发送。"), kind: .warning))
            return false
        }
        #if os(macOS)
        if workspaceMode == .work { return true }
        if workspaceMode == .chat {
            if chatWebEnabled && (!supportsMacRunWeb || !offersMacRunWebControl) {
                showToast(Toast(interfaceText("当前会话暂时无法联网。请检查本机服务或关闭联网搜索。"), kind: .warning))
                return false
            }
            return true
        }
        let plans = nativeWorkspace.supportsTaskPlanning && composerHostModel?.hasVerifiedLocalWeights == true &&
            settings.macRunWebEnabled && offersMacRunWebControl && pendingDocuments.isEmpty && replyQuote == nil &&
            nativeWorkspace.activeMailAccounts?.workspaceId == nativeWorkspace.workspaceID && nativeWorkspace.activeMailAccounts != nil
        if usesHost, !project, activeConversation?.botID == nil, !plans, NativeChatMail.requestsSend(text) {
            let reason: String?
            if nativeWorkspace.smtpSelected {
                reason = interfaceText("请使用本机模型和普通文字聊天，开启联网并在“账号与服务”核验 SMTP。已保留输入，不会改用网页邮箱。")
            } else if composerHostModel?.hasVerifiedLocalWeights != true || !supportsMacRunWeb ||
                !nativeWorkspace.supportsApprovalModes || nativeWorkspace.chatApprovalVersion != 1 ||
                !nativeWorkspace.chatOperations.contains("mail_send") || nativeWorkspace.privacyMaskingVersion != 1 {
                reason = interfaceText("当前 Mac 服务不支持普通聊天发送邮件，草稿已保留。请更新服务或自行处理。")
            } else if !settings.macRunWebEnabled {
                reason = interfaceText("发送网页邮件需要开启本轮联网。草稿已保留。")
            } else if !offersMacRunWebControl || !pendingDocuments.isEmpty || replyQuote != nil {
                reason = interfaceText("网页邮件仅支持普通文字聊天，请移除附件和引用后再试。草稿已保留。")
            } else if text.range(of: #"(?i)密码|口令|授权码|验证码|\b(?:password|passwd|pwd)\b"#, options: .regularExpression) != nil ||
                !PrivacyMasker.isBusinessText(text, source: .draft) {
                reason = BusinessFieldReview.warning
            } else if chatMail(text) == nil {
                if nativeWorkspace.chatMailAccountsVersion != nil || mailAccountID != nil {
                    reason = NativeChatMail.hasRecipient(text)
                        ? interfaceText("请在发件账号中选择或重新登录指定邮箱，或设置可用的默认邮箱。输入已保留。")
                        : interfaceText("请写明一个完整的收件人地址。输入已保留。")
                } else {
                    reason = interfaceText("请指定一个发件邮箱（126.com、163.com 或 yeah.net）和一个收件人。其他邮箱请自行处理。")
                }
            } else {
                reason = nil
            }
            if let reason {
                showToast(Toast(reason, kind: .warning, autoDismiss: 6))
                return false
            }
        }
        #endif
        guard offersMacRunWebControl, settings.macRunWebEnabled, !supportsMacRunWeb else { return true }
        showToast(Toast(interfaceText("当前 Mac 服务不支持跟随 Mac 网络。请更新服务或关闭联网后发送。"), kind: .warning))
        return false
    }

    var canRevokeMacRunWeb: Bool {
        if let id = remoteMessageID, macRunWebAccess != nil,
           activeConversation?.messages.last?.id == id { return streaming?.phase != .stopping }
        guard let pendingMacRun, pendingMacRun.pendingMacWebEnabled == true else { return false }
        return pendingMacRun.id != streamingMessageID || (macRunWebAccess != nil && streaming?.phase != .stopping)
    }

    func revokeMacRunWeb() {
        guard canRevokeMacRunWeb else { return }
        withdrawMacWeb(allPending: false)
    }

    private func withdrawMacWeb(allPending: Bool) {
        let withdrawingSMTP = activeWebScope?.task?.smtpVerificationID != nil
        let selected = pendingMacRun?.id ?? remoteMessageID
        // Invalidating SMTP synchronously reports an account change. Record the user's reason first.
        if allPending || selected == streamingMessageID {
            macRunWebAccess?.revoke(smtpWithdrawn: withdrawingSMTP)
            macRunWebAccess = nil
        } else {
            showToast(Toast(interfaceText("已记录撤权请求，等待重新连接 Mac 服务。"), kind: .warning))
        }
        if allPending || withdrawingSMTP { nativeWorkspace.invalidateSMTP() }
        if allPending {
            restoreWebAtLaunch = false
            cancelMailLogin()
        }
        // A disconnected run may still be executing when the setting is switched back on.
        for index in conversations.indices {
            guard let message = conversations[index].messages.lastIndex(where: { $0.pendingMacChatRun == true }),
                  allPending || conversations[index].messages[message].id == selected else { continue }
            revokePendingWeb(conversation: index, message: message)
        }
    }

    public func stopProjectTurn() {
        if activeProjectConversation != nil { stop() }
    }

    /// A live catalog can narrow the grant of a detached run before its next subscription.
    public func restrictMacWebAccess(workspaceID: String, runs: Bool, parallel: Bool, multiSource: Bool = false, bots: Bool,
                                     chatOperations: Set<String> = [], taskPlanning: Bool = false) {
        let mail = nativeWorkspace.smtpSelected ? taskPlanning : chatOperations.contains("mail_send")
        if chatWebEnabled && nativeWorkspace.workspaceID == workspaceID &&
            (!runs || (!multiSource && chatMultiSourceConsent) || (!parallel && chatParallelConsent)) {
            chatWebEnabled = false
        }
        // A Chat grant is per mode. EPSA preferences cannot renew a detached Chat run (or vice versa).
        func lostGrant(_ mode: ESPAMode, multi: Bool, concurrent: Bool) -> Bool {
            if !runs || (multi && !multiSource) || (concurrent && !parallel) { return true }
            if mode == .chat {
                return !chatWebEnabled || (multi && !chatMultiSourceConsent) || (concurrent && !chatParallelConsent)
            }
            if multi && !settings.macMultiSourceSearchAllowed { return true }
            return concurrent && (!settings.macParallelSearchAllowed || multi != settings.macMultiSourceSearchAllowed)
        }
        if let scope = activeWebScope, scope.workspace == workspaceID,
           (scope.run && (lostGrant(scope.mode, multi: scope.multiSource, concurrent: scope.parallel) || (!mail && scope.mail != nil) ||
            (!taskPlanning && scope.task != nil))) || (!bots && scope.botPolicy) {
            macRunWebAccess?.revoke()
            macRunWebAccess = nil
        }
        for index in conversations.indices where conversations[index].hostWorkspaceID == workspaceID {
            guard let message = conversations[index].messages.lastIndex(where: { $0.pendingMacChatRun == true }),
                  conversations[index].messages[message].pendingMacWebEnabled == true,
                  lostGrant(conversations[index].resolvedMode,
                            multi: conversations[index].messages[message].pendingMacMultiSourceSearch == true,
                            concurrent: conversations[index].messages[message].pendingMacParallelSearch == true)
                  || (!mail && conversations[index].messages[message].pendingMail)
                  || (!taskPlanning && conversations[index].messages[message].pendingMacTaskScope != nil)
            else { continue }
            revokePendingWeb(conversation: index, message: message)
        }
    }

    private func revokePendingWeb(conversation index: Int, message: Int) {
        // The host can withdraw the run's web access, but cannot rewrite an existing parallel run.
        conversations[index].messages[message].pendingMacWebEnabled = false
        conversations[index].messages[message].pendingMacParallelSearch = false
        persist(conversations[index])
        revokeDetachedRun(conversations[index])
    }

    private func revokeDetachedRun(_ conversation: Conversation) {
        guard conversation.botID == nil, let workspace = conversation.hostWorkspaceID,
              nativeWorkspace.online, nativeWorkspace.workspaceID == workspace,
              let interrupt = nativeWorkspace.interruptPendingMacRun,
              let pending = conversation.messages.last(where: { $0.pendingMacChatRun == true }),
              pending.id != streamingMessageID, pending.pendingMacWebEnabled == false,
              revokingDetachedRuns.insert(pending.id).inserted else { return }
        Task {
            do { _ = try await interrupt(workspace, conversation.id, pending.id, .revokeWeb) }
            catch { revokingDetachedRuns.remove(pending.id) }
        }
    }

    public func restorePendingMacChatRun() {
        guard nativeWorkspace.supportsMacChatRuns, nativeWorkspace.online,
              let workspaceID = nativeWorkspace.workspaceID, !conversationEraseInProgress else { return }
        restrictMacWebAccess(workspaceID: workspaceID, runs: nativeWorkspace.supportsMacChatWebPolicy,
                             parallel: nativeWorkspace.supportsMacParallelSearch,
                             multiSource: nativeWorkspace.supportsMacMultiSourceSearch,
                             bots: nativeWorkspace.supportsBotWebPolicy, chatOperations: nativeWorkspace.chatOperations,
                             taskPlanning: nativeWorkspace.supportsTaskPlanning)
        // Reconnecting one run must not delay outstanding revocations in other conversations.
        defer { for conversation in conversations { revokeDetachedRun(conversation) } }
        guard streaming == nil else { return }
        for (index, conversation) in conversations.enumerated()
            where conversation.botID == nil && conversation.hostWorkspaceID == nativeWorkspace.workspaceID {
            guard let assistant = conversation.messages.last(where: { $0.pendingMacChatRun == true }),
                  let parent = assistant.parentID, let user = conversation.messages.first(where: { $0.id == parent }),
                  assistant.transfer?.modelID == conversation.hostModel?.id,
                  !assistant.pendingMail || conversation.id == activeID ||
                    assistant.pendingMacWebEnabled == false else { continue }
            startHostGeneration(at: index, assistant: assistant, user: user, restoringRun: true)
            return
        }
    }

    private func restoreInputIfEmpty(in id: UUID, user: Message, newImages: [PendingImage],
                                     mail: NativeChatMail? = nil, task: NativeChatTask? = nil) {
        if composerRecord(in: id).isEmpty,
           (activeID == id ? pendingImages
                : stagedAttachments[id] ?? []).isEmpty,
           conversation(id: id) != nil {
            if activeID == id {
                restoreComposerText(user.answer)
                if mailAccountID == nil, !nativeWorkspace.smtpSelected,
                   (mail?.binding?.workspaceId ?? task?.scope.workspaceID) == nativeWorkspace.workspaceID,
                   mail?.binding?.smtpVerificationID == nil,
                   task?.scope.smtpVerificationID == nil {
                    nativeWorkspace.selectedWebmailID = mail?.binding?.id ?? task?.scope.selectedID
                }
            } else { drafts[id] = user.answer }
            replyTargets[id] = user.replyQuote?.messageID
            setComposerDocuments(user.documents ?? [], in: id)
            // The failed history row still owns its image files. Retrying gets fresh refs.
            setComposerImages(newImages.map { PendingImage(data: $0.data) }, in: id)
            composerChanged(in: id)
        }
    }

    private func startHostGeneration(at index: Int, assistant: Message, user: Message,
                                     attachmentRollback: AttachmentSendRollback? = nil,
                                     historyReplacement: HostHistoryReplacement? = nil,
                                     webContext: String? = nil, confirmedBrowserRequest: String? = nil,
                                     restoringRun: Bool = false) {
        let conversation = conversations[index]
        // Replay uses the stored identity and never requires the checkpoint to still be installed.
        @MainActor func requestModel(in workspace: NativeChatWorkspace) -> NativeHostModel? {
            guard restoringRun else { return workspace.liveModel(for: conversation) }
            guard workspace.online, workspace.workspaceID == conversation.hostWorkspaceID else { return nil }
            return conversation.hostModel
        }
        guard let workspaceID = conversation.hostWorkspaceID,
              let model = requestModel(in: nativeWorkspace), let generate = nativeWorkspace.generate else { return }
        let imageLimit = hostImageLimit(in: conversation)
        let submittedWindow = model.chatContextWindow(requested: conversation.contextLength ?? settings.contextLength) ?? 0
        let submitHistory = restoringRun && conversation.messages.contains(where: { $0.id == assistant.id })
            ? Array(conversation.messages.prefix { $0.id != assistant.id }) : conversation.messages
        let eligible = Self.hostEligibleMessages(submitHistory, excluding: assistant.id)
        let newImages = attachmentRollback?.stagedImages ?? []
        // Host capabilities and the next turn's settings can change while this send is preparing.
        let coding = restoringRun ? nil : selectedCoding(in: conversation)
        if coding != nil, conversation.botID != nil, conversation.botProjectSelected != true {
            conversations[index].botProjectSelected = true
            persist(conversations[index])
        }
        let projectVersion = coding == nil ? nil : nativeWorkspace.projectApprovalVersion
        let approvalMode = restoringRun ? assistant.pendingMacApprovalMode
            : nativeWorkspace.supportsApprovalModes ? (conversation.resolvedMode == .work ? workApprovalMode : settings.agentApprovalMode) : nil
        let usesRun = restoringRun || (nativeWorkspace.supportsMacChatRuns && conversation.botID == nil && coding == nil
            && webContext == nil && confirmedBrowserRequest == nil && eligible.allSatisfy { $0.attachments?.isEmpty != false })
        if restoringRun, let interrupt = nativeWorkspace.interruptPendingMacRun {
            cancelCurrentMacRun = { id in try await interrupt(workspaceID, conversation.id, id, .cancel) }
        } else {
            cancelCurrentMacRun = usesRun ? nativeWorkspace.cancelMacChatRun : nil
        }
        let temperature = conversation.sampling?.temperature ?? settings.temperature
        let topP = conversation.sampling?.topP ?? settings.topP
        let thinking = composerThinkingEnabled
        // An image can switch an ordinary turn to a stream without changing the web grant.
        let ordinary = conversation.botID == nil && coding == nil
        let mode = conversation.resolvedMode
        let searchEnabled = switch mode {
        case .chat: chatWebEnabled && usesRun && supportsMacRunWeb
        case .work: false
        case .epsa: ordinary || coding != nil ? settings.macRunWebEnabled : settings.publicWebSearchEnabled
        }
        let multiSource = usesRun && !restoringRun && searchEnabled && nativeWorkspace.supportsMacMultiSourceSearch &&
            (mode == .chat ? chatMultiSourceConsent : settings.macMultiSourceSearchAllowed)
        let parallelSearch = usesRun && !restoringRun && searchEnabled && nativeWorkspace.supportsMacParallelSearch &&
            (mode == .chat ? multiSource && chatParallelConsent :
                settings.macParallelSearchAllowed && (!settings.macMultiSourceSearchAllowed || multiSource))
        let chatStream = !usesRun && webContext == nil
        let webGranted = searchEnabled && (!restoringRun || assistant.pendingMacWebEnabled == true)
        // Replay must use the original operation even when today's catalog has added another one.
        #if os(macOS)
        let task: NativeChatTask?
        if mode != .epsa {
            task = nil
        } else if restoringRun {
            task = assistant.pendingMacTaskScope.map {
                NativeChatTask(restoring: user.answer, scope: $0, binding: assistant.pendingMacMailBinding,
                               accounts: nativeWorkspace.activeMailAccounts)
            }
        } else if usesRun, ordinary, webGranted, model.hasVerifiedLocalWeights, nativeWorkspace.supportsTaskPlanning,
                  !user.hasDocuments, user.replyQuote == nil, user.nativeDraftProposalKind == nil,
                  let accounts = nativeWorkspace.activeMailAccounts, accounts.workspaceId == workspaceID {
            task = NativeChatTask(user.answer, accounts: accounts, selectedID: nativeWorkspace.smtpSelected ? nil : mailAccountID,
                                  sourcesVersion: nativeWorkspace.chatTaskSourcesVersion)
            if task != nil { nativeWorkspace.selectedWebmailID = nil }
        } else {
            task = nil
        }
        let mailRequested = mode == .epsa && task == nil && (restoringRun ? assistant.pendingMacChatOperations == ["mail_send"]
            : ordinary && NativeChatMail.requestsSend(user.answer))
        let mail: NativeChatMail?
        if let task {
            mail = task.mail
        } else if restoringRun, let binding = assistant.pendingMacMailBinding, mailRequested {
            mail = NativeChatMail(restoring: user.answer, binding: binding, accounts: nativeWorkspace.activeMailAccounts)
        } else if restoringRun {
            mail = mailRequested ? NativeChatMail(user.answer) : nil
        } else {
            mail = mailRequested ? chatMail(user.answer) : nil
            if mail != nil { nativeWorkspace.selectedWebmailID = nil }
        }
        #else
        let mail: NativeChatMail? = nil
        let task: NativeChatTask? = nil
        #endif
        let restoredMultiSource = restoringRun && assistant.pendingMacMultiSourceSearch == true && webGranted &&
            nativeWorkspace.supportsMacMultiSourceSearch && (mode == .chat ? chatMultiSourceConsent : settings.macMultiSourceSearchAllowed)
        let restoredParallel = restoringRun ? assistant.pendingMacParallelSearch.map {
            $0 && webGranted && nativeWorkspace.supportsMacParallelSearch &&
                (mode == .chat ? restoredMultiSource && chatParallelConsent :
                    settings.macParallelSearchAllowed && restoredMultiSource == settings.macMultiSourceSearchAllowed)
        } : nil
        let runAccess = (usesRun || chatStream) && webGranted ? MacRunWebAccess() : nil
        if chatStream {
            // Streaming turns have no durable run. Disconnect only this turn, including its approvals.
            runAccess?.onRevoke = { [weak self, id = assistant.id] in
                guard let self, self.remoteMessageID == id else { return }
                self.stop()
            }
        }
        drainingCancelledRun = nil
        let runStop = usesRun ? MacRunStop() : nil
        macRunStop = runStop
        macRunWebAccess = runAccess
        activeProjectConversation = coding == nil ? nil : conversation.id
        activeWebScope = (workspaceID, mode, usesRun, parallelSearch || restoredParallel == true, multiSource || restoredMultiSource,
                          conversation.botID != nil && nativeWorkspace.supportsBotWebPolicy, mail, task?.scope)
        let researchRequest = webContext == nil && !usesRun
            ? publicSearchRequest(for: user, in: conversation, confirmed: confirmedBrowserRequest) : nil
        let researchBrowser = researchRequest.map {
            browserForTurn(request: $0, typed: user.answer, assistantID: assistant.id, conversationID: conversation.id)
        }
        let searchTimeout = publicSearchTimeout
        webSearchGenerationID = researchBrowser == nil ? nil : assistant.id
        browserAgent = researchBrowser
        hostBrowserConversationID = conversation.id
        hostBrowserFrames = []
        if !newImages.isEmpty { pendingHostAttachmentWrite = conversation.id }
        streaming = StreamingState(messageID: assistant.id)
        #if os(macOS)
        if researchBrowser == nil && conversation.botID == nil && coding == nil {
            streaming?.modelProgress = ModelRuntimeProgress(api: 1, phase: nativeWorkspace.supportsModelRuntimeProgress
                ? "checking" : "unavailable")
        }
        #endif
        streamingMessageID = assistant.id
        remoteMessageID = assistant.id
        genTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let deadline = researchBrowser.map { browser in
                Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: searchTimeout) } catch { return }
                    guard let self, self.remoteMessageID == assistant.id, self.streaming?.phase != .stopping else { return }
                    self.genTask?.cancel()
                    self.remoteMessageID = nil
                    if let report = browser.searchResultReport {
                        self.completeWebReport(report, assistantID: assistant.id, conversationID: conversation.id)
                    } else {
                        self.finalizeIfNeeded(assistantID: assistant.id, stopReason: .cancelled, failed: true,
                                              failureReason: "联网查询超时，暂未取得可核实的结果。")
                    }
                }
            }
            var answerDeadline: Task<Void, Never>?
            defer {
                deadline?.cancel()
                answerDeadline?.cancel()
                researchBrowser?.finish()
                if self.drainingCancelledRun == assistant.id { self.drainingCancelledRun = nil }
            }
            var committedForSending = false
            var mailRecovery = MailDraftRecovery()
            if restoringRun, let prior = assistant.transfer { mailRecovery.observe(prior) }
            do {
                if !newImages.isEmpty, let attachmentRollback {
                    do {
                        for image in newImages { try await self.store.writeAttachment(image.data, id: image.id) }
                    } catch {
                        await self.store.removeAttachments(user.attachments ?? [])
                        self.pendingHostAttachmentWrite = nil
                        self.remoteMessageID = nil
                        self.recoverFailedAttachmentSend(attachmentRollback, error: error)
                        if let current = self.conversation(id: conversation.id) { self.persist(current) }
                        return
                    }
                    self.pendingHostAttachmentWrite = nil
                    self.imagesBeingSaved.removeAll()
                }
                try Task.checkCancellation()
                let imageData = researchBrowser == nil ? try await self.hostImages(for: eligible, workspaceID: workspaceID,
                    limit: user.generationText.utf8.count <= Self.hostImageTextBytes ? imageLimit : 0) : [:]
                try Task.checkCancellation()
                guard researchBrowser != nil || requestModel(in: self.nativeWorkspace) != nil,
                      self.conversation(id: conversation.id) != nil else {
                    throw URLError(.networkConnectionLost)
                }
                if (user.attachments?.count ?? 0) != (imageData[user.id]?.count ?? 0) {
                    throw CocoaError(.fileReadCorruptFile)
                }
                #if os(macOS)
                if task != nil || mailRequested, !restoringRun {
                    let supported = task.map { self.nativeWorkspace.supportsTask($0.scope) }
                        ?? mail.map { self.nativeWorkspace.supportsMail($0) } ?? false
                    guard usesRun, runAccess?.revoked == false, supported,
                          user.answer.utf8.elementsEqual(user.generationText.utf8) else {
                        throw SelectionFailure(reason: interfaceText("当前 Mac 服务不支持普通聊天发送邮件，草稿已保留。请更新服务或自行处理。"))
                    }
                }
                #endif
                var researchContext: String?
                if let researchBrowser, let researchRequest {
                    committedForSending = true
                    self.clearUnreadAfterWriting(in: conversation)
                    if let historyReplacement {
                        self.purgeAttachments(of: Array(historyReplacement.previousMessages.dropFirst(historyReplacement.droppedAttachmentsFrom)))
                    }
                    self.beginModelTransfer(assistant.id, conversationID: conversation.id)
                    self.streaming?.warmingNote = "正在联网核实来源…"
                    if let papers = try await researchBrowser.dailyPapersAnswer(for: researchRequest) {
                        try Task.checkCancellation()
                        self.remoteMessageID = nil
                        self.completeWebReport(papers.text, assistantID: assistant.id, conversationID: conversation.id, failed: papers.failed)
                        return
                    }
                    let structured: String?
                    if PhoneWebSearch.nbaScoreDay(researchRequest) != nil {
                        structured = try? await researchBrowser.nbaAnswer(for: researchRequest)
                    } else if PhoneWebSearch.marketOverview(researchRequest) {
                        structured = await researchBrowser.marketAnswer(for: researchRequest)
                    } else {
                        structured = await researchBrowser.weatherAnswer(for: researchRequest)
                    }
                    try Task.checkCancellation()
                    if let structured {
                        self.remoteMessageID = nil
                        self.completeWebReport(structured, assistantID: assistant.id, conversationID: conversation.id)
                        return
                    }
                    researchContext = await researchBrowser.initialEvidence(for: researchRequest)
                    try Task.checkCancellation()
                    guard researchContext != nil else {
                        self.remoteMessageID = nil
                        self.finalizeIfNeeded(assistantID: assistant.id, stopReason: .cancelled, failed: true,
                            failureReason: researchBrowser.searchFailure?.errorDescription ?? NativeWebSearchError.noSources.errorDescription)
                        return
                    }
                    deadline?.cancel()
                    if researchBrowser.addressOnly || researchBrowser.searchLeadsOnly, let report = researchBrowser.searchResultReport {
                        self.remoteMessageID = nil
                        self.completeWebReport(report, assistantID: assistant.id, conversationID: conversation.id)
                        return
                    }
                    if let report = researchBrowser.searchResultReport {
                        answerDeadline = self.searchAnswerDeadline(report, assistantID: assistant.id,
                                                                   conversationID: conversation.id, model: model)
                    }
                    self.streaming?.warmingNote = "正在根据已核实的来源生成回答…"
                    researchBrowser.finish()
                }
                var preparedTurns = model.ordinaryChatLimits != nil
                    ? Self.hostTextTurns(eligible) : self.hostTurns(eligible, images: imageData)
                if let researchContext, let researchRequest {
                    let question = confirmedBrowserRequest == nil
                        ? ConversationWebSearch.researchQuestion(
                            request: researchRequest, typed: user.answer,
                            after: conversation.messages[..<(conversation.messages.firstIndex { $0.id == user.id }
                                                             ?? conversation.messages.endIndex)])
                        : user.answer
                    let guide = PhoneWebSearch.keywordAnswerGuide(for: question,
                                                                  detailed: PhoneWebSearch.needsDetailedAnswer(question))
                        + " Use the supplied evidence to answer directly without calling any tools."
                    preparedTurns = [.init(role: "user", content: guide + "\n\n" + question + "\n\n" + researchContext)]
                }
                let draftProposal = user.nativeDraftProposalKind ?? (user.requestsNativeCalendarProposal == true ? .calendar : nil)
                let calendarGuidance = webContext == nil && draftProposal == nil &&
                    self.nativeWorkspace.openCalendarDraft != nil && !self.usesDailyAppTools &&
                    NativeCalendarProposal.isRelevant(to: eligible)
                    ? NativeCalendarProposal.chatGuidance : nil
                let supplement = webContext ?? draftProposal.map { "\n\n" + $0.hostGuidance }
                if let supplement, let latest = preparedTurns.last, latest.role == Message.Role.user.rawValue {
                    preparedTurns[preparedTurns.count - 1] = .init(role: latest.role,
                        content: latest.content + supplement,
                        jpegImages: latest.jpegImages ?? [])
                }
                let limits = model.ordinaryChatLimits
                let maxMessages = limits?.maxMessages ?? 512
                let maxBytes = limits?.maxInputBytes ?? Self.hostTextRequestBytes
                let (turns, privacy) = await Task.detached(priority: .utility) { [preparedTurns] in
                    let turns = Self.boundedHostHistory(preparedTurns, maxMessages: maxMessages, maxBytes: maxBytes)
                    let selected = Array(eligible.suffix(turns.count))
                    return (turns, HostPrivacyPreview.inspect(turns, originals: selected))
                }.value
                try Task.checkCancellation()
                guard self.nativeWorkspace.generate != nil, self.conversation(id: conversation.id) != nil,
                      let currentModel = requestModel(in: self.nativeWorkspace),
                      currentModel.ordinaryMacChatOnly == model.ordinaryMacChatOnly else {
                    throw URLError(.networkConnectionLost)
                }
                if let limits = currentModel.ordinaryChatLimits { try Self.checkHostTurnLimits(limits, turns: turns) }
                if !committedForSending {
                    committedForSending = true
                    self.clearUnreadAfterWriting(in: conversation)
                    if let historyReplacement {
                        self.purgeAttachments(of: Array(historyReplacement.previousMessages.dropFirst(historyReplacement.droppedAttachmentsFrom)))
                    }
                }
                if usesRun, let ci = self.conversations.firstIndex(where: { $0.id == conversation.id }) {
                    var workspaces = self.conversations[ci].macRunWorkspaces ?? []
                    workspaces.insert(workspaceID)
                    self.conversations[ci].macRunWorkspaces = workspaces
                }
                self.updateHostMessage(assistant.id, in: conversation.id) {
                    var transfer = ChatTransferRecord(id: assistant.id, model: model.name)
                    transfer.modelID = model.id
                    if restoringRun { transfer.keepReplayEvidence(from: $0.transfer) }
                    else { transfer.privacyPreview = privacy }
                    $0.pendingMacChatRun = usesRun ? true : nil
                    $0.pendingMacWebEnabled = usesRun ? runAccess?.revoked == false : nil
                    $0.pendingMacApprovalMode = usesRun ? approvalMode : nil
                    $0.pendingMacChatOperations = task == nil && mail != nil ? ["mail_send"] : nil
                    $0.pendingMacTaskScope = task?.scope
                    if !restoringRun { $0.pendingMacMailBinding = mail?.binding }
                    $0.pendingMacParallelSearch = usesRun ? (restoringRun ? restoredParallel : parallelSearch) : nil
                    $0.pendingMacMultiSourceSearch = usesRun && (multiSource || restoredMultiSource) ? true : nil
                    if !restoringRun { transfer.websiteTraffic = $0.transfer?.websiteTraffic }
                    transfer.externalToolActivity = transfer.externalToolActivity || researchContext != nil || transfer.websiteTraffic != nil
                    $0.transfer = transfer
                }
                if usesRun, let anchor = self.conversation(id: conversation.id) {
                    self.persist(anchor)
                    await self.persistenceTail?.value
                    guard self.pendingSaveFailures[conversation.id] == nil else { throw CocoaError(.fileWriteUnknown) }
                    try Task.checkCancellation()
                }
                let explicitBudget = conversation.sampling?.maxTokens
                let requestedBudget = explicitBudget ?? self.settings.maxTokens
                let searchBudget = researchRequest.map(PhoneWebSearch.needsDetailedAnswer) == true ? 1_280 : 768
                let hostOptions = NativeChatGenerationOptions(
                    temperature: temperature,
                    topP: topP,
                    topK: self.settings.topK,
                    repetitionPenalty: self.settings.repetitionPenalty,
                    maxTokens: researchContext != nil && explicitBudget == nil ? max(requestedBudget, searchBudget) : requestedBudget,
                    contextLength: submittedWindow,
                    thinkingEnabled: researchContext == nil && thinking,
                    systemPrompt: [self.settings.systemPrompt, calendarGuidance].compactMap { $0 }
                        .filter { !$0.isEmpty }.joined(separator: "\n\n")
                )
                var passTurns = turns
                var passOptions = hostOptions
                var streamedChunks = 0
                // Token counts and decode rate come only from the Mac runtime's own measurement (summed over
                // both passes). Streamed chunks are not tokens, and the host also streams sources and notices.
                var measuredTokens = 0, measuredSteps = 0, measuredSeconds = 0.0
                var everyPassMeasured = true, everyPassTimed = true
                for pass in 0..<2 {
                    if !restoringRun, runAccess?.revoked == true { throw CancellationError() }
                    if !restoringRun, runStop?.requested == true { throw CancellationError() }
                    let currentTurns = passTurns
                    let preview = pass == 0 ? privacy : await Task.detached(priority: .utility) {
                        HostPrivacyPreview.inspect(currentTurns)
                    }.value
                    try Task.checkCancellation()
                    let request = NativeChatRequest(id: pass == 0 ? assistant.id : UUID(), conversationID: conversation.id,
                        workspaceID: workspaceID, botID: conversation.botID, modelID: model.id,
                        messages: passTurns, privacy: restoringRun ? nil : preview, options: passOptions,
                        // The Mac's agent browses itself (and hands logins to the user) unless the app already researched.
                        publicWebSearchEnabled: researchContext == nil && (usesRun || chatStream ? runAccess?.revoked == false : searchEnabled),
                        webParallelSearch: parallelSearch, restoredParallelSearch: restoredParallel,
                        webMultiSourceSearch: multiSource, restoredMultiSourceSearch: restoredMultiSource,
                        allowsLocalActions: researchContext == nil, mail: task == nil ? mail : nil, task: task,
                        coding: coding, approvalMode: approvalMode, projectApprovalVersion: projectVersion,
                        usesMacChatRun: usesRun, restoresMacChatRun: restoringRun, macRunWebAccess: runAccess,
                        macRunStop: runStop, savedMacRunAnswer: restoringRun ? assistant.answer : nil,
                        workspaceMode: conversation.requestMode)
                    var needsContinuation = false
                    var interruptedDelivery = false
                    var heldOutput: (answer: String, reasoning: String)?
                    for try await event in generate(request) {
                        try Task.checkCancellation()
                        if chatStream, runAccess?.revoked == true { throw CancellationError() }
                        guard self.remoteMessageID == assistant.id else { return }
                        // The transport can finish before the client consumes its buffered web frames.
                        let withdrawn = usesRun && runAccess?.revoked == true
                        if withdrawn {
                            heldOutput = nil
                            switch event {
                            case .progress, .finished: break
                            case .mailDraftRetained where runAccess?.mailAccountChanged == true,
                                 .taskDraftRetained where runAccess?.mailAccountChanged == true: break
                            default: continue
                            }
                        }
                        // The event stream and the cancellation reply can arrive in either order.
                        // Until the host decides, show progress but hold text for a winning completion.
                        var holding = usesRun && !withdrawn && self.streaming?.phase == .stopping
                        if holding, let state = self.streaming {
                            if heldOutput == nil { heldOutput = (state.answer, state.reasoning) }
                            switch event {
                            case .answer(let text): heldOutput?.answer += text; continue
                            case .replaceAnswer(let text): heldOutput?.answer = text; continue
                            case .reasoning(let text): heldOutput?.reasoning += text; continue
                            case .finished: holding = false
                            case .progress: break
                            default: continue
                            }
                        }
                        if !holding, let output = heldOutput {
                            self.streaming?.answer = output.answer
                            self.streaming?.reasoning = output.reasoning
                            heldOutput = nil
                        }
                        switch event {
                        case .modelProgress(let progress):
                            guard self.streaming?.phase != .stopping else { continue }
                            self.streaming?.modelProgress = progress
                        case .mailDraftRetained:
                            mailRecovery.retained = mail != nil
                        case .taskDraftRetained:
                            mailRecovery.retained = task != nil
                        case .browserPage(let frame):
                            self.hostBrowserConversationID = conversation.id
                            self.hostBrowserFrames.append(frame)
                            self.hostBrowserFrames = Array(self.hostBrowserFrames.suffix(12))
                        case .answer(let text):
                            if !text.isEmpty {
                                streamedChunks += 1
                                if self.streaming?.modelProgress?.phase != "generating" {
                                    self.streaming?.modelProgress = ModelRuntimeProgress(api: 1, phase: "generating")
                                }
                            }
                            self.apply(.answer(text))
                        case .replaceAnswer(let text):
                            if !text.isEmpty { streamedChunks += 1 }
                            self.streaming?.answer = ""
                            self.apply(.answer(text))
                        case .reasoning(let text):
                            if !text.isEmpty { streamedChunks += 1 }
                            if pass == 0 { self.apply(.reasoning(text)) }
                        case .progress(var record):
                            if pass != 0 {
                                guard record.id == request.id else { continue }
                                self.updateHostMessage(assistant.id, in: conversation.id) {
                                    $0.transfer?.privacyPreview = record.privacyPreview ?? preview
                                    $0.transfer?.privacyInspection = record.privacyInspection
                                    $0.transfer?.masking = record.masking
                                }
                                continue
                            }
                            guard !request.usesHostWebProgress || record.id == assistant.id else { throw URLError(.cannotParseResponse) }
                            interruptedDelivery = usesRun && record.state == .interrupted
                            if mail != nil || task != nil { mailRecovery.observe(record) }
                            if !restoringRun, record.privacyPreview == nil { record.privacyPreview = preview }
                            record.externalToolActivity = record.externalToolActivity || researchContext != nil
                            self.updateHostMessage(assistant.id, in: conversation.id) {
                                if restoringRun { record.keepReplayEvidence(from: assistant.transfer) }
                                if withdrawn { record.keepVisibleWebProgress(from: $0.transfer) }
                                record.websiteTraffic = record.websiteTraffic ?? $0.transfer?.websiteTraffic
                                record.externalToolActivity = record.externalToolActivity || record.websiteTraffic != nil
                                $0.transfer = record
                            }
                        case let .finished(actualID, actualName, engine, reachedOutputLimit, generation, citations):
                            guard actualID == model.id else { throw URLError(.cannotParseResponse) }
                            let restoreMail = (mail != nil || task != nil) && mailRecovery.mayRestore(runAccess)
                            if restoreMail {
                                self.restoreInputIfEmpty(in: conversation.id, user: user, newImages: newImages, mail: mail, task: task)
                            }
                            if withdrawn {
                                let visible = self.streaming?.answer ?? ""
                                let saved = visible.isEmpty ? assistant.answer : visible
                                let notice: String
                                if runAccess?.mailAccountChanged == true {
                                    notice = restoreMail
                                        ? interfaceText("发件账号已变更或失效，邮件未提交。请重新核对发件账号。")
                                        : interfaceText("发件账号已变更或失效，请核对原邮箱，勿重复发送。")
                                } else {
                                    notice = interfaceText("已撤销联网权限")
                                }
                                self.streaming?.answer = saved.hasSuffix(notice) ? saved
                                    : [saved, notice].filter { !$0.isEmpty }.joined(separator: "\n\n")
                                self.commit(stopReason: .eos, stats: nil)
                                return
                            }
                            if interruptedDelivery {
                                // An interrupted run can deliver verified text without a finished model response.
                                self.commit(stopReason: .eos, stats: nil, failed: true)
                                return
                            }
                            if let generation {
                                measuredTokens += generation.outputTokens
                                if generation.outputTokens > 1 {
                                    if let rate = generation.decodeTokensPerSecond {
                                        measuredSteps += generation.outputTokens - 1
                                        measuredSeconds += Double(generation.outputTokens - 1) / rate
                                    } else {
                                        everyPassTimed = false
                                    }
                                }
                            } else {
                                everyPassMeasured = false
                            }
                            let knownEngine = EngineKind(rawValue: engine) ?? (engine == "llama.cpp" ? .llamaCpp : nil)
                            if let knownEngine {
                                self.streaming?.generatedBy = GenerationModel(modelID: actualID, variantID: actualID,
                                    displayName: actualName, engine: knownEngine)
                            }
                            if let researchContext, let answer = self.streaming?.answer {
                                if (answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    || PhoneWebSearch.handsSearchBackToUser(answer, question: user.answer)),
                                   let report = researchBrowser?.searchResultReport {
                                    self.remoteMessageID = nil
                                    self.completeWebReport(report, assistantID: assistant.id, conversationID: conversation.id)
                                    return
                                }
                                if reachedOutputLimit, pass == 0, explicitBudget == nil {
                                    let candidate = turns + [
                                        NativeChatTurn(role: "assistant", content: answer),
                                        NativeChatTurn(role: "user", content: PhoneWebSearch.continuationGuide)
                                    ]
                                    if limits.map({ (try? Self.checkHostTurnLimits($0, turns: candidate)) != nil }) != false {
                                        passTurns = candidate
                                        passOptions = .init(temperature: hostOptions.temperature, topP: hostOptions.topP,
                                            topK: hostOptions.topK, repetitionPenalty: hostOptions.repetitionPenalty,
                                            maxTokens: 384, contextLength: hostOptions.contextLength,
                                            thinkingEnabled: false, systemPrompt: hostOptions.systemPrompt)
                                        needsContinuation = true
                                        break
                                    }
                                }
                                let text = reachedOutputLimit ? answer + "\n\n（回答达到本次生成上限，可能仍有未写完的部分。）" : answer
                                self.streaming?.answer = researchBrowser?.answerWithCitations(text, evidence: researchContext) ?? text
                            }
                            let stopReason: StopReason = reachedOutputLimit ? .maxTokens : .eos
                            let measured = everyPassMeasured && measuredTokens > 0
                            let timed = measured && everyPassTimed && measuredSteps > 0 && measuredSeconds > 0
                            var stats: Stats? = streamedChunks > 0 ? Stats(
                                promptTokens: 0,
                                genTokens: measured ? measuredTokens : 0,
                                promptTPS: 0,
                                tokensPerSecond: timed ? Double(measuredSteps) / measuredSeconds : 0,
                                peakMemoryBytes: 0,
                                stopReason: stopReason
                            ) : nil
                            // Without the runtime's timing there is no decode rate to show.
                            stats?.hasDecodeTiming = timed
                            self.commit(stopReason: stopReason, stats: stats,
                                        webCitations: usesRun && request.publicWebSearchEnabled ? citations : nil)
                            return
                        }
                        if needsContinuation { break }
                    }
                    guard needsContinuation else { throw URLError(.networkConnectionLost) }
                }
            } catch {
                guard self.remoteMessageID == assistant.id else { return }
                let cancelled = Task.isCancelled || error is CancellationError || self.drainingCancelledRun == assistant.id
                let unconfirmed = error is MacRunWebAccess.UnconfirmedRevocation
                let disconnected = (error as? URLError).map {
                    [.timedOut, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet].contains($0.code)
                } == true
                if usesRun, !cancelled, unconfirmed || disconnected,
                   self.conversation(id: conversation.id)?.messages.first(where: { $0.id == assistant.id })?.pendingMacChatRun == true {
                    self.updateHostMessage(assistant.id, in: conversation.id) { message in
                        if let answer = self.streaming?.answer, !answer.isEmpty { message.answer = answer }
                        if let reasoning = self.streaming?.reasoning, !reasoning.isEmpty { message.reasoning = reasoning }
                        message.transfer?.state = .interrupted
                        message.transfer?.statusDetail = unconfirmed || runAccess?.revoked == true
                            ? "撤权尚未确认，等待重新连接 Mac 服务" : "等待重新连接 Mac 服务"
                    }
                    self.streaming = nil
                    self.streamingMessageID = nil
                    self.remoteMessageID = nil
                    self.cancelCurrentMacRun = nil
                    self.genTask = nil
                    if let pending = self.conversation(id: conversation.id) { self.persist(pending) }
                    return
                }
                if !cancelled, self.streaming?.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true,
                   let report = researchBrowser?.searchResultReport {
                    self.remoteMessageID = nil
                    let heading = if error as? NativeHostHTTPFailure == .incompatibleRequest {
                        interfaceText("网页来源已取得，但 Mac 后台服务拒绝了这次模型请求。请检查 ESPA 与后台服务的版本。")
                    } else {
                        interfaceText("模型未完成回答。以下是已取得的网页来源。")
                    }
                    self.completeWebReport(heading + "\n\n" + report,
                                           assistantID: assistant.id, conversationID: conversation.id, failed: true)
                    return
                }
                if !committedForSending, let attachmentRollback {
                    await self.store.removeAttachments(user.attachments ?? [])
                    guard self.remoteMessageID == assistant.id else { return }
                    self.remoteMessageID = nil
                    self.recoverFailedAttachmentSend(attachmentRollback, error: error,
                        message: cancelled ? nil : error.localizedDescription)
                    if let current = self.conversation(id: conversation.id) { self.persist(current) }
                    return
                }
                if !committedForSending, let historyReplacement,
                   let index = self.conversations.firstIndex(where: { $0.id == conversation.id }),
                   self.conversations[index].messages.last?.id == assistant.id {
                    self.conversations[index].messages.replaceSubrange(historyReplacement.start...,
                                                                     with: historyReplacement.previousMessages)
                    if self.conversations[index].updatedAt == conversation.updatedAt {
                        self.conversations[index].updatedAt = historyReplacement.updatedAt
                    }
                    self.streaming = nil
                    self.streamingMessageID = nil
                    self.remoteMessageID = nil
                    self.genTask = nil
                    self.persist(self.conversations[index])
                    if !cancelled { self.present(error) }
                    return
                }
                self.updateHostMessage(assistant.id, in: conversation.id) {
                    guard var record = $0.transfer else { return }
                    if cancelled {
                        record.state = .cancelled
                        if usesRun { record.statusDetail = nil }
                    } else if usesRun, let failure = (error as? MacRunFailure) ?? (error as? NativeHostHTTPFailure).map(MacRunFailure.init) {
                        record.state = failure.state
                        record.statusDetail = failure.errorDescription
                    } else if record.state != .failed { record.state = .interrupted }
                    if cancelled {
                        for index in record.steps.indices where record.steps[index].status == "等待确认" {
                            record.steps[index].status = "已停止"
                        }
                    }
                    record.updatedAt = Date()
                    $0.transfer = record
                }
                if !cancelled {
                    if (mail == nil && task == nil) || !committedForSending || mailRecovery.mayRestore(runAccess) {
                        self.restoreInputIfEmpty(in: conversation.id, user: user, newImages: newImages, mail: mail, task: task)
                    }
                    self.showToast(Toast(error.localizedDescription, kind: .error, autoDismiss: 5))
                }
                if restoringRun, self.streaming?.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                    self.streaming?.answer = assistant.answer
                }
                self.commit(stopReason: .cancelled, stats: nil, failed: !cancelled,
                            failureReason: cancelled ? nil : error.localizedDescription)
            }
        }
    }

    private func hostImages(for messages: [Message], workspaceID: String, limit: Int) async throws -> [UUID: [Data]] {
        guard limit > 0 else { return [:] }
        var remaining = limit
        var loaded: [UUID: [Data]] = [:]
        for message in messages.reversed() where message.hostImageWorkspaceID == workspaceID {
            for ref in message.attachments ?? [] {
                try Task.checkCancellation()
                guard let bytes = await store.attachmentData(ref.id),
                      let jpeg = await Task.detached(priority: .userInitiated,
                            operation: { ImageAttachment.hostJPEG(bytes) }).value else { continue }
                loaded[message.id, default: []].append(jpeg)
                remaining -= 1
                if remaining == 0 { return loaded }
            }
        }
        return loaded
    }

    private func updateHostMessage(_ id: UUID, in conversationID: UUID, update: (inout Message) -> Void) {
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == id }) else { return }
        update(&conversations[ci].messages[mi])
        checkpointTransfer(conversationIndex: ci, messageIndex: mi)
    }
}

#if os(macOS)
extension ChatStore {
    func applyHistory(_ preview: HistoryImport) async throws -> Int {
        guard !conversationEraseInProgress else { throw ConversationEraseInProgressError() }
        let epoch = persistenceEpoch
        let imported = try await store.importHistory(preview)
        guard epoch == persistenceEpoch, !conversationEraseInProgress else { throw ConversationEraseInProgressError() }
        let existing = Set(conversations.map(\.id))
        conversations += imported.filter { !existing.contains($0.id) }
        conversations.sort(by: Self.recency)
        return imported.count
    }

    func undoHistory(_ batch: UUID) async throws {
        let rows = conversations.filter { $0.historyOrigin?.batch == batch }
        let ids = Set(rows.map(\.id))
        guard !conversationEraseInProgress, botHistoryMutationIDs.isEmpty, !ids.isEmpty,
              !ids.contains(where: { $0 == pendingHostAttachmentWrite }),
              !rows.contains(where: isGenerating(for:)) else { throw CocoaError(.fileWriteNoPermission) }
        botHistoryMutationIDs = ids
        defer { botHistoryMutationIDs.removeAll() }
        let epoch = persistenceEpoch
        await persistenceTail?.value
        await flushComposerDrafts()
        guard epoch == persistenceEpoch, !conversationEraseInProgress else { throw ConversationEraseInProgressError() }
        for row in rows {
            guard composerRecord(in: row.id).isEmpty, let origin = row.historyOrigin,
                  try row.historyDigest() == origin.digest,
                  conversations.first(where: { $0.id == row.id }) == row else { throw CocoaError(.fileWriteNoPermission) }
        }
        try await store.undoHistory(batch, ids: ids)
        guard epoch == persistenceEpoch else { return }
        locallyRemovedConversationIDs.formUnion(ids)
        for id in ids { explicitAPISelections.removeValue(forKey: id) }
        conversations.removeAll { ids.contains($0.id) }
        if let activeID, ids.contains(activeID) { self.activeID = nil }
    }
}
#endif
