// SPDX-License-Identifier: MIT

import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import AppUI
import AgentContracts
import LLMCore

public struct SharedWebAccessControl: View {
    @Bindable private var settings: AppSettings
    private let macRun: Bool
    private let supportsParallel: Bool
    private let supportsMultiSource: Bool
    private let requiresExplicitConsent: Bool

    public init(settings: AppSettings, macRun: Bool = false, supportsParallel: Bool = false, supportsMultiSource: Bool = false, requiresExplicitConsent: Bool = false) {
        self.requiresExplicitConsent = requiresExplicitConsent
        self.supportsParallel = supportsParallel
        self.supportsMultiSource = supportsMultiSource
        self.settings = settings
        self.macRun = macRun
    }

    public var body: some View {
        Toggle(isOn: Binding(get: { macRun || requiresExplicitConsent ? settings.macRunWebEnabled : settings.publicWebSearchEnabled },
                             set: { enabled in
                                 if macRun { settings.setMacRunWebEnabled(enabled, supportsParallel: supportsParallel, supportsMultiSource: supportsMultiSource) }
                                 else { settings.publicWebSearchEnabled = enabled }
                             })) {
            Text(interfaceText(macRun ? "允许 EPSA 联网" : "允许联网（本设备聊天和工作区共用）"))
                .scaledFont(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .accessibilityIdentifier("espa.shared-web-access")
    }
}

struct WebSearchDisclosure: View {
    var body: some View {
        Text(interfaceText("搜索词按需依次发送给 Tavily、Exa、Parallel、Firecrawl。读取原文会访问对应网站。"))
            .scaledFont(.caption)
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("chat.web-providers")
    }
}

struct BotWebAccessControl: View {
    let settings: AppSettings
    let supportsWebPolicy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SharedWebAccessControl(settings: settings)
            if supportsWebPolicy { WebSearchDisclosure() }
        }
    }
}

/// The chat composer (DESIGN §4): multiline auto-grow field, one morphing Send↔Stop button (no
/// reflow), an inline 🧠 thinking toggle, a mic for dictation, an optional photo attach (vision models),
/// and a live context meter. When no model is loaded the input is replaced by a compact hint that routes
/// to the model picker — so a model-less thread is browsable but sending is clearly gated.
struct Composer: View {
    #if os(macOS)
    @Environment(\.macChatViews) private var macChatViews
    #endif
    @Bindable var chat: ChatStore
    let models: ModelManager
    /// The tool picker writes the same persisted selection used by Settings and the live registry.
    @Bindable var settings: AppSettings
    var thinkingCapable: Bool
    /// True while a model is loading (cold start / switch) — shows a loading hint instead of the picker CTA.
    var isLoadingModel: Bool = false
    /// Route to the Models screen (the no-model CTA).
    var onOpenModels: () -> Void = {}
    var onSwitchModel: () -> Void = {}
    var onRetryAgentRuntime: () -> Void = {}
    /// Privacy-gated tool seams. Selecting one here asks for its system permission immediately, at the
    /// user's decision point, just like the full Tool Settings screen.
    var toolEventStore: (any EventStoring)? = nil
    var toolLocationProvider: (any LocationProviding)? = nil
    /// Opens the full screen for descriptions, search-engine priority, MCP per-tool mute, and permissions.
    var onOpenToolSettings: () -> Void = {}
    var onOpenWorkspaceDraft: ((NativeWorkbenchComposerDraft) -> Void)? = nil
    var focusRequest = 0
    var panelPresented = false
    var onOpenQuote: (UUID) -> Void = { _ in }

    #if os(iOS)
    @State private var showPhoneControl = false
    @State private var planRequest: NativeWorkbenchComposerDraft?
    #endif
    @State private var focused = false
    @State private var editorActions = SensitiveComposerActions()
    @State private var inspection: PrivacyPreview?
    @State private var nextHit = 0
    @State private var dictation = DictationService()
    /// The draft text captured when dictation started, so live partial results replace (not duplicate).
    @State private var dictationBase = ""
    /// Photo-library picks (loaded async into `chat.pendingImages`), and the flag that presents the picker.
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var showPhotoPicker = false
    @State private var showFilePicker = false
    @State private var pickingImageFiles = false
    @State private var pickerTarget: ChatAttachmentTarget?
    @State private var loadingAttachmentsFor: ChatAttachmentTarget?
    @State private var draggingFiles = false
    @State private var documentPreview: ChatDocument?
    @State private var imagePreview: PendingImage?
    @State private var showCamera = false
    /// Stop stays disarmed for a beat after send so the tail of a double-tap can't cancel the turn.
    @State private var stopArmed = false
    /// Presents the skill management sheet (composer's "Manage Skills…").
    @State private var showSkills = false
    @State private var lastContextUsage = ContextUsage(used: 0, capacity: 0)
    @State private var lastRingUsage: ChatTransferRecord.ContextUsage?
    /// Composer controls scale with Dynamic Type instead of a hard 44pt.
    @ScaledMetric(relativeTo: .body) private var controlSize: CGFloat = 44

    private var loadingCurrentAttachments: Bool { loadingAttachmentsFor == chat.attachmentTarget }
    private var canSend: Bool {
        #if os(iOS)
        if planRequest != nil { return false }
        #endif
        guard !loadingCurrentAttachments else { return false }
        if accountTask != nil { return true }
        return (chat.canSend && chat.pendingImagesCanSend) || chat.canPrepareNativeDraft
    }

    private var accountTask: NativeAccountTask? {
        guard chat.acceptingNewActions, !chat.isStreaming,
              !chat.isWorkflowDraft, chat.replyQuote == nil,
              chat.pendingDocuments.isEmpty, chat.pendingImages.isEmpty else { return nil }
        #if os(macOS)
        // With ESPA's agent engine on the Mac, mail, meeting and app requests are ordinary chat turns: the agent does
        // them itself. Routing them to the old workbench task screen left the chat stuck there. This holds before a
        // model is chosen too (the send button then asks for one), and whenever there is no workbench to route to.
        if chat.nativeWorkspace.supportsApprovalModes || onOpenWorkspaceDraft == nil { return nil }
        #endif
        let task = NativeAccountTask.recognize(chat.draft)
        #if os(iOS)
        if task == .mailSend || task == .meeting { return task }
        #endif
        if chat.usesDailyAppTools, task == .mailSend, !NativeAccountTask.isScheduledMail(in: chat.draft) { return nil }
        return task
    }
    private var canDropAttachments: Bool {
        chat.workspaceMode != .chat && loadingAttachmentsFor == nil && (chat.canAttachMoreDocuments || chat.canAttachMoreImages)
    }

    var body: some View {
        VStack(spacing: Theme.Space.xs) {
            if chat.isWorkflowDraft {
                HStack {
                    Image(systemName: "person.3").accessibilityHidden(true)
                    Text("Work with agents").scaledFont(.callout, weight: .medium)
                        .accessibilityIdentifier("composer.workflow.mode")
                    Spacer()
                    Button("Use regular chat", systemImage: "xmark.circle.fill") { chat.useRegularChatDraft() }
                        .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                        .accessibilityIdentifier("composer.workflow.cancel")
                }
                .foregroundStyle(Theme.accent).padding(.horizontal, Theme.Space.md)
                .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: Theme.Radius.field))
            }
            HStack(spacing: 6) {
                Button(action: onSwitchModel) {
                    HStack(spacing: 5) {
                        Text(chat.composerModelLabel)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Image(systemName: "chevron.down").scaledFont(.caption2)
                    }
                }
                .buttonStyle(.borderless)
                .scaledFont(.subheadline, weight: .medium)
                .accessibilityIdentifier("chat.composer-model")
                .disabled(chat.isStreaming || chat.pendingMacRun != nil)
                if !chat.usesHost, !chat.isOnlineActive, let variant = chat.activeModel?.variant,
                   let detail = ModelDisplayLabel.expertDetail(variant) {
                    Text(detail).scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                #if os(macOS)
                if settings.unifiedSetup { contextRing }
                #else
                contextRing
                #endif
                if chat.usesHost && !chat.hostRouteAvailable {
                    let archived = chat.activeConversation.flatMap { chat.nativeWorkspace.bot(for: $0) }?.archived == true
                    Text(archived ? interfaceText("Bot 已归档") : chat.nativeWorkspace.online ? interfaceText("模型不可用") : interfaceText("Mac 离线")).scaledFont(.caption)
                }

            }
            #if os(macOS)
            if !settings.unifiedSetup { contextMeter }
            #endif
            if let skill = chat.activeSkill { activeSkillChip(skill) }
            if !chat.pendingImages.isEmpty { pendingImageChips }
            if !chat.pendingImagesCanSend { imageModelNotice }
            if !chat.pendingDocuments.isEmpty { pendingDocumentChips }
            #if os(iOS)
            if planRequest != nil { ProgressView(interfaceText("正在理解需求并准备工具…")).scaledFont(.caption) }
            #endif
            if let accountTask {
                Label(accountTask.title, systemImage: accountTask.usesWorkbenchModel ? "airplane" : "bolt.circle")
                    .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                    .accessibilityIdentifier("composer.account-task")
            }
            if let quote = chat.replyQuote, let conversation = chat.activeConversation {
                ChatReplyQuoteView(quote: quote, author: chat.replyAuthor(quote, in: conversation),
                                   onJump: { onOpenQuote(quote.messageID) }, onClear: chat.clearReplyQuote)
            }
            privacyNotice
            if !chat.usesHost {
                if chat.isPreparingAgentRuntime {
                    HStack(spacing: Theme.Space.sm) {
                        ProgressView().controlSize(.small)
                        Text(interfaceText("正在准备聊天")).scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                    }
                } else if chat.agentRuntimeUnavailableReason != nil {
                    runtimeUnavailableBar
                }
            }
            #if os(macOS)
            switch chat.workspaceMode {
            case .chat: ChatControls(chat: chat)
            case .work: WorkControls(chat: chat)
            case .epsa: AssistantControls(chat: chat, settings: settings)
            }
            #elseif os(iOS)
            if chat.nativeChatPresentation && chat.activeConversation?.botID == nil {
                SharedWebAccessControl(settings: settings)
            }
            if chat.offersCoding && chat.conversationCoding != nil {
                SharedWebAccessControl(settings: settings, requiresExplicitConsent: true)
            } else if chat.activeConversation?.botID != nil &&
                (chat.canRevokeMacRunWeb || !chat.nativeWorkspace.supportsCoding || chat.conversationCoding == nil) {
                BotWebAccessControl(settings: settings, supportsWebPolicy: chat.nativeWorkspace.supportsBotWebPolicy &&
                                    (!chat.nativeWorkspace.supportsCoding || chat.conversationCoding == nil))
            }
            #endif
            if (chat.workspaceMode == .epsa && (chat.offersCoding || (chat.usesHost && chat.nativeWorkspace.supportsApprovalModes))) || chat.canRevokeMacRunWeb {
                HStack {
                    #if os(macOS)
                    if chat.workspaceMode == .epsa && chat.offersCoding && chat.activeConversation?.botID != nil {
                        macChatViews?.codingControls(
                            coding: Binding(get: { chat.conversationCoding ?? .init() },
                                            set: { chat.conversationCoding = $0 }),
                            isStreaming: chat.isStreaming,
                            exitProject: chat.conversationCoding == nil ? nil : { chat.conversationCoding = nil }
                        ) { AnyView(CodingChangesSheet(chat: chat)) }
                    }
                    if chat.workspaceMode == .epsa && chat.usesHost && chat.nativeWorkspace.supportsApprovalModes {
                        macChatViews?.approvalModePicker(selection: $settings.agentApprovalMode)
                    }
                    #endif
                    Spacer(minLength: 0)
                    if chat.canRevokeMacRunWeb {
                        Button(interfaceText("撤销联网并停止本轮")) { chat.revokeMacRunWeb() }
                            .controlSize(.small)
                            .accessibilityIdentifier("chat.revoke-run-web")
                    }
                }
            }
            if chat.nativeChatPresentation || chat.hasModel || chat.usesHost || settings.publicWebSearchEnabled {
                HStack(alignment: .bottom, spacing: Theme.Space.sm) {
                    if chat.workspaceMode == .epsa {
                        if chat.usesHost { hostAttachmentControl } else { plusMenu }
                    } else if chat.workspaceMode == .work {
                        Menu { documentAction } label: { Image(systemName: "paperclip") }
                            .fixedSize().accessibilityLabel("附加文件作为上下文")
                    }
                    field
                    micButton
                    if let onOpenWorkspaceDraft, let conversation = chat.activeConversation,
                       let id = conversation.botID, let workspace = conversation.hostWorkspaceID,
                       chat.nativeWorkspace.canOpenWorkbench(botID: id, workspaceID: workspace) {
                        workspaceDraftButton(action: onOpenWorkspaceDraft)
                    }
                    sendOrStop
                }
            } else {
                noModelBar
            }
        }
        .padding(Theme.Space.md)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) { Divider().background(Theme.hairline) }
        .overlay {
            if draggingFiles, canDropAttachments {
                RoundedRectangle(cornerRadius: Theme.Radius.field)
                    .strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self, action: dropFiles) { draggingFiles = $0 }
        .photosPicker(isPresented: $showPhotoPicker, selection: $pickerItems,
                      maxSelectionCount: max(1, chat.remainingImageSlots), matching: .images)
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: pickingImageFiles ? [.image] : ChatDocument.pickerTypes,
                      allowsMultipleSelection: true, onCompletion: importPickedFiles)
        #if os(iOS)
        .task(id: planRequest?.id) {
            guard let draft = planRequest else { return }
            let owner = draft.accountTask == nil ? nil : chat.beginPhoneRequest(draft)
            if owner != nil { chat.clearSubmittedAccountDraft(draft) }
            let planner = models.active?.model.displayName
            let plan = try? await PhoneAccountPlan.interpret(NativeAccountTask.removingLoginSecrets(from: draft.text), models: models) { name in
                if let owner { chat.recordPhoneEvent(conversation: owner, message: draft.id, status: "模型正在准备工具参数 · " + name) }
            }
            guard !Task.isCancelled, planRequest?.id == draft.id else {
                if let owner { chat.recordPhoneEvent(conversation: owner, message: draft.id, status: "准备已中断，未调用工具。") }
                return
            }
            planRequest = nil
            let action = plan?.tools == [.bookMeeting, .sendMail] ? NativeAccountTask.meeting : (draft.accountTask ?? plan?.action)
            if let action, let id = owner ?? chat.beginPhoneRequest(draft) {
                let review = PhoneTaskReview(text: NativeAccountTask.removingLoginSecrets(from: draft.originalText), action: action.rawValue,
                                            preparedAt: .now, plan: plan)
                chat.recordPhonePlan(review, conversation: id, message: draft.id, model: plan?.action == nil ? nil : planner)
                chat.clearSubmittedAccountDraft(draft)
            } else if chat.activeID == draft.sourceConversationID, chat.draft == draft.originalText { chat.send() }
        }
        #endif
        #if os(iOS)
        .sheet(isPresented: $showPhoneControl) { PhoneControlView(models: models, chat: chat, initialTask: chat.draft) }
        #endif
        .sheet(item: $chat.cloudFileReview) { review in
            VStack(alignment: .leading, spacing: 12) {
                Text(interfaceText("本次允许发送附件文字？")).scaledFont(.headline)
                Text(verbatim: review.destination)
                Text(interfaceText("草稿与历史共含 \(review.documentCount) 份文档。仅发送处理后的文件名和可读文字，不上传原文件。"))
                if review.unchecked > 0 {
                    Text(interfaceText("有 \(review.unchecked) 页没有可读取的文字，未检查。"))
                }
                HStack {
                    Button(interfaceText("取消"), role: .cancel) { chat.cloudFileReview = nil }
                    Spacer()
                    Button(interfaceText("仅本次允许")) { chat.confirmCloudFiles(review.id) }
                        .accessibilityIdentifier("composer.privacy.files.allow")
                }
            }
            .padding(20)
            .frame(idealWidth: 420)
            .task(id: review.id) {
                do { try await Task.sleep(until: review.expires, clock: .continuous) } catch { return }
                if chat.cloudFileReview?.id == review.id { chat.cloudFileReview = nil }
            }
        }
        .sheet(item: $documentPreview) { ChatDocumentPreview(document: $0) }
        .sheet(item: $imagePreview) {
            if let decoded = Image(attachmentData: $0.data) { ChatImagePreview(image: decoded) }
        }
        .sheet(isPresented: $showSkills) {
            if let store = chat.skillStore {
                NavigationStack { SkillsView(store: store) }
                #if os(macOS)
                    .frame(minWidth: 520, minHeight: 560)
                #endif
            }
        }
        .onChange(of: pickerItems) { _, items in loadPickedImages(items) }
        .onChange(of: focusRequest) { _, _ in focused = true }
        #if os(iOS)
        .onChange(of: panelPresented) { _, presented in
            if presented { focused = false }
        }
        #endif
        // Belt and suspenders for EVERY attach path (incl. the field's own paste menu): a staged chip
        // appearing under an open keyboard grows the composer down behind it — drop focus so the next
        // tap re-measures the taller composer correctly.
        .onChange(of: chat.pendingImages.count) { old, new in
            if new > old { focused = false }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { data in
                showCamera = false
                if let data, let target = pickerTarget {
                    loadAttachments(at: target) { await addImage(data, to: target) }
                }
            }
            .ignoresSafeArea()
        }
        #endif
        .onChange(of: dictation.transcript) { _, transcript in
            guard dictation.isRecording else { return }
            chat.draft = merge(base: dictationBase, dictated: transcript)
        }
        .onChange(of: dictation.state) { _, state in
            switch state {
            case .denied:
                chat.showToast(Toast("Allow microphone and speech access in Settings to dictate.",
                                     kind: .warning, autoDismiss: 4))
            case .unavailable:
                chat.showToast(Toast("Dictation isn't available for this language.",
                                     kind: .warning, autoDismiss: 4))
            case .idle, .recording:
                break
            }
        }
        .onDisappear { dictation.stop() }   // never leave the audio session running behind us
    }

    private var runtimeUnavailableBar: some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.danger)
            VStack(alignment: .leading, spacing: 2) {
                Text(interfaceText("聊天启动失败"))
                    .scaledFont(.callout, weight: .semibold)
                Text(interfaceText("可以重试，草稿会保留。"))
                    .scaledFont(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
            Button(interfaceText("重试"), action: onRetryAgentRuntime)
                .buttonStyle(.bordered)
        }
        .padding(.horizontal, Theme.Space.md)
        .frame(minHeight: max(44, controlSize))
        .background(
            Theme.surface2,
            in: RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous)
                .strokeBorder(Theme.hairline)
        )
    }

    private func merge(base: String, dictated: String) -> String {
        if base.isEmpty { return dictated }
        if dictated.isEmpty { return base }
        return base + " " + dictated
    }

    // MARK: No-model hint

    private var noModelBar: some View {
        HStack(spacing: Theme.Space.sm) {
            if isLoadingModel {
                ProgressView().controlSize(.small)
                Text("Loading model…")
                    .scaledFont(.subheadline).foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 0)
            } else {
                Image(systemName: "cpu").foregroundStyle(Theme.accent)
                Text("Add a model to start chatting.")
                    .scaledFont(.subheadline).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Theme.Space.sm)
                Button("Choose a model") { onOpenModels() }
                    .buttonStyle(StudioButtonStyle(.primary))
            }
        }
        .padding(.horizontal, Theme.Space.md).padding(.vertical, Theme.Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous).strokeBorder(Theme.hairline))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(isLoadingModel ? "Loading model" : "No model loaded")
        .accessibilityHint(isLoadingModel ? "" : "Choose a model to start chatting")
    }

    // MARK: Context meter

    private struct ContextUsage: Equatable {
        let used: Int
        let capacity: Int

        var color: Color {
            let ratio = capacity > 0 ? Double(used) / Double(capacity) : 0
            if ratio >= 0.98 { return Theme.danger }
            if ratio >= 0.85 { return Theme.fitAmber }
            return Theme.textTertiary
        }
    }

    /// The context ring (Mac composer row, iPhone model row): tap it for what filled the window and the room kept
    /// for the reply. Held while a reply streams, like the meter, so token deltas do not rescan the history.
    @ViewBuilder private var contextRing: some View {
        // While streaming, the running turn's own reported numbers (cheap) or the last value shown.
        let live = chat.isStreaming ? chat.activeConversation?.messages.last?.transfer?.contextUsage : nil
        let usage = live ?? (chat.isStreaming ? lastRingUsage : chat.ringContextUsage())
        if let usage {
            ContextRing(usage: usage)
                .onChange(of: usage, initial: true) { _, value in lastRingUsage = value }
        }
    }

    private var contextMeter: some View {
        // The next-turn estimate scans history. Hold it during a reply so neither token
        // deltas nor Mac transfer receipts repeatedly trigger that work on the main actor.
        let usage: ContextUsage
        if chat.isStreaming {
            usage = lastContextUsage
        } else {
            let estimate = chat.contextUsage()
            usage = ContextUsage(used: estimate.used, capacity: estimate.cap)
        }
        return HStack(spacing: Theme.Space.xs) {
            Spacer()
            if usage.used > 0 {
                Image(systemName: "gauge.with.dots.needle.33percent")
                    .scaledFont(.caption2).foregroundStyle(usage.color)
                Text(Format.context(usage.used, usage.capacity))
                    .scaledFont(.caption2, monospacedDigit: true)
                    .foregroundStyle(usage.color)
                    .accessibilityLabel("Context used")
                    .accessibilityValue("\(usage.used) of \(usage.capacity) tokens")
            }
        }
        .frame(height: 14)
        .onChange(of: usage, initial: true) { _, value in
            if !chat.isStreaming { lastContextUsage = value }
        }
    }

    private var privacyInput: PrivacyPreviewInput {
        PrivacyPreviewInput(draft: chat.draft, quote: chat.replyQuote?.excerpt, documents: chat.pendingDocuments,
                            images: chat.pendingImages.count, owner: chat.attachmentTarget)
    }

    private var privacyNotice: some View {
        let input = privacyInput
        let unsupported = chat.usesHost && chat.nativeWorkspace.privacyMaskingVersion.map { $0 != 1 } == true
        return DraftTransmissionNotice(cloud: chat.cloudDestination, needsUpgrade: unsupported,
                                       inspection: inspection?.input == input ? inspection : nil, locate: locateHit)
        .task(id: input) {
            inspection = nil
            nextHit = 0
            if let current = await input.debounced(), !Task.isCancelled { inspection = current }
        }
    }

    private func locateHit(in inspection: PrivacyPreview) {
        guard inspection.input == privacyInput else { return }
        var index = nextHit % inspection.summary.count
        nextHit = index + 1
        for scan in inspection.scans {
            guard index < scan.hits.count else { index -= scan.hits.count; continue }
            switch scan.source {
            case .draft:
                editorActions.select(scan.hits[index], in: chat.draft)
            case .quote:
                if let quote = chat.replyQuote { onOpenQuote(quote.messageID) }
            case .attachmentName, .attachmentText:
                let id = inspection.input.fields[scan.field].documentID
                documentPreview = chat.pendingDocuments.first { $0.id == id }
            default: break
            }
            return
        }
    }

    // MARK: Field

    private var field: some View {
        let conversationID = chat.activeID
        let draft = Binding(get: { chat.draft }, set: { value in
            if chat.activeID == conversationID { chat.draft = value }
        })
        let highlights = inspection?.input == privacyInput ? inspection?.scans.first(where: { $0.source == .draft }) : nil
        return SensitiveComposerField(text: draft, focused: $focused, placeholder: placeholder, actions: editorActions,
                                      hits: highlights?.hits ?? []) {
            submitDraft()
        }
            .id(conversationID)
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .background(Theme.surface2, in: RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous).strokeBorder(Theme.hairline))
    }

    private var placeholder: String {
        if chat.workspaceMode == .work { return "描述要分析的代码或要修改的文本…" }
        if chat.workspaceMode == .chat { return "输入消息…" }
        let name: String?
        if chat.usesHost { name = chat.composerHostModel?.selectionLabel }
        else { name = chat.onlineModelID.map(OnlineModelIdentity.displayLabel) ?? chat.activeModel?.subtitle }
        if chat.nativeChatPresentation {
            return name.map { interfaceText("给 \($0) 发消息…") } ?? interfaceText("输入消息…")
        }
        return "Message " + (name ?? "the model") + "…"
    }

    // MARK: Dictation

    /// Dictation language choices: one `SFSpeechRecognizer` = one language, so a code-switching user
    /// picks explicitly. `nil` follows the system locale.
    private static let dictationLanguages: [(id: String?, label: String)] = [
        (nil, "System language"),
        ("zh-CN", "中文（普通话）"),
        ("en-US", "English"),
    ]

    private var micButton: some View {
        Button {
            if dictation.isRecording {
                dictation.stop()
            } else {
                chat.replySpeech.stop()
                dictationBase = chat.draft
                dictation.localeIdentifier = chat.dictationLocale
                dictation.start()
            }
        } label: {
            Image(systemName: dictation.isRecording ? "mic.fill" : "mic")
                .scaledFont(.body)
                .foregroundStyle(dictation.isRecording ? Theme.accent : Theme.textTertiary)
                .frame(width: controlSize, height: controlSize)
                .background(dictation.isRecording ? Theme.accentSoft : Theme.surface2,
                            in: RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous))
                .overlay(alignment: .topTrailing) { if dictation.isRecording { RecordingDot() } }
        }
        .buttonStyle(.plain)
        // Long-press: pick the recognition language (persisted; applies from the next recording).
        .contextMenu {
            ForEach(Self.dictationLanguages, id: \.label) { lang in
                Button {
                    chat.dictationLocale = lang.id
                } label: {
                    if chat.dictationLocale == lang.id {
                        Label(lang.label, systemImage: "checkmark")
                    } else {
                        Text(lang.label)
                    }
                }
            }
        }
        .accessibilityLabel("Dictate")
        .accessibilityValue(dictation.isRecording ? "Recording" : "Off")
        .accessibilityHint("Long-press to choose the dictation language")
        .accessibilityAddTraits(dictation.isRecording ? [.isSelected] : [])
    }

    // MARK: Photo attach

    /// Thumbnail chips for staged (not-yet-sent) images, each with a remove control.
    private var pendingImageChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) {
                ForEach(chat.pendingImages) { image in
                    pendingChip(image)
                }
            }
            .padding(.horizontal, 2).padding(.vertical, 2)
        }
        .frame(height: 64)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pendingChip(_ image: PendingImage) -> some View {
        ZStack(alignment: .topTrailing) {
            Button {
                focused = false
                imagePreview = image
            } label: {
                if let thumb = Image(attachmentData: image.data) {
                    thumb.resizable().scaledToFill()
                } else {
                    Rectangle().fill(Theme.surface2)
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous).strokeBorder(Theme.hairline))
            .buttonStyle(.plain)
            .accessibilityLabel(interfaceText("查看待发送图片"))
            .accessibilityIdentifier("composer.image.preview")

            Button {
                chat.removePendingImage(image.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .scaledFont(.body)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Theme.onAccent, Theme.textSecondary)
                    .background(Circle().fill(Theme.surface))
            }
            .buttonStyle(.plain)
            .padding(2)
            .accessibilityLabel("Remove attached image")
        }
    }

    private func loadPickedImages(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty, let target = pickerTarget else { return }
        pickerItems = []
        loadAttachments(at: target) {
            var warning: String?
            for item in items {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    warning = await addImage(data, to: target) ?? warning
                } else {
                    warning = interfaceText("无法读取选中的图片。")
                }
            }
            return warning
        }
    }

    private func addImage(_ data: Data, to target: ChatAttachmentTarget) async -> String? {
        let jpeg = await Task.detached(priority: .userInitiated) {
            ImageAttachment.downscaledJPEG(from: data)
        }.value
        guard let jpeg else { return interfaceText("无法读取选中的图片。") }
        guard chat.stageImage(jpeg, at: target) else { return interfaceText("已达到草稿的图片数量上限。") }
        return nil
    }

    private var imageModelNotice: some View {
        let suggested = chat.suggestedImageHostModel
        return VStack(alignment: .leading, spacing: Theme.Space.xs) {
            if let suggested {
                Text(interfaceText("图片已添加。发送时，图片和用于本次回复的聊天内容会交给 Mac 处理。"))
                Button(interfaceText("使用 \(suggested.displayLabel) · Mac 读图"), systemImage: "photo") {
                    chat.useSuggestedImageHostModel()
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Theme.accent)
                .accessibilityIdentifier("composer.image.use-mac")
            } else if chat.isWorkflowDraft && !chat.usesHost {
                Text(interfaceText("工作流暂不支持图片。请改为普通聊天或移除图片。"))
            } else {
                Text(interfaceText("图片已保留。请选择能读取这些图片的模型；如果使用配对的 Mac，请确认 Mac 在线。"))
                Button(interfaceText("更换模型"), action: onSwitchModel)
                    .buttonStyle(.borderless)
                    .foregroundStyle(Theme.accent)
                    .accessibilityIdentifier("composer.image.change-model")
            }
        }
        .scaledFont(.caption)
        .foregroundStyle(Theme.textSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(chat.isStreaming)
    }

    private var pendingDocumentChips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Theme.Space.xs) {
                ForEach(chat.pendingDocuments) { document in
                    ChatDocumentBadge(document: document, onRemove: { chat.removePendingDocument(document.id) }) {
                        focused = false
                        documentPreview = document
                    }
                    .frame(maxWidth: 240)
                }
            }
        }
        .scrollIndicators(.hidden)
        .frame(height: 44)
    }

    @ViewBuilder private var accountActions: some View {
        if chat.acceptingNewActions, !chat.isStreaming, !chat.isWorkflowDraft {
            #if os(iOS)
            if !chat.usesHost && !chat.isOnlineActive {
                Button(interfaceText("操作此 iPhone"), systemImage: "hand.tap") {
                    focused = false
                    showPhoneControl = true
                }
            }
            Button(interfaceText("订腾讯会议"), systemImage: "video") { openPhoneTask(.meeting) }
            Button(interfaceText("发邮件"), systemImage: "envelope") { openPhoneTask(.mailSend) }
            if let open = onOpenWorkspaceDraft {
                Button(interfaceText("Mac 定时邮件列表"), systemImage: "clock") {
                    open(.init(text: NativeAccountTask.mailQueue.title, documents: [], images: [], accountTask: .mailQueue,
                               sourceConversationID: chat.activeID, fromShortcut: true))
                }
            }
            #else
            Menu(interfaceText("会议与邮件"), systemImage: "calendar.badge.clock") {
                if let open = onOpenWorkspaceDraft {
                    Section(interfaceText("配对 Mac")) {
                        ForEach([NativeAccountTask.meeting, .mailSend, .mailQueue], id: \.self) { task in
                            Button(task.title) {
                                dictation.stop()
                                editorActions.commitMarkedText()
                                focused = false
                                open(.init(text: task.title, documents: [], images: [], accountTask: task,
                                           sourceConversationID: chat.activeID, fromShortcut: true))
                            }
                        }
                    }
                }
            }
            #endif
        }
    }

    #if os(iOS)
    private func openPhoneTask(_ action: NativeAccountTask) {
        dictation.stop()
        editorActions.commitMarkedText()
        focused = false
        let text = NativeAccountTask.recognize(chat.draft) == action ? chat.draft : action.title
        let request = NativeWorkbenchComposerDraft(text: text, documents: [], images: [], accountTask: action,
                                                   sourceConversationID: chat.activeID, fromShortcut: text == action.title)
        if text != action.title { planRequest = request; return }
        if let owner = chat.beginPhoneRequest(request) {
            chat.recordPhonePlan(.init(text: text, action: action.rawValue, preparedAt: .now, plan: nil),
                                 conversation: owner, message: request.id, model: nil)
        }
    }
    #endif

    private var hostAttachmentControl: some View {
        let openMessageDraft = chat.nativeWorkspace.openPhoneMessageDraft
        let openCalendarDraft = chat.nativeWorkspace.openCalendarDraft
        return Menu {
            imageActions
            documentAction
            if let openMessageDraft {
                if chat.activeConversation?.botID != nil {
                    Button(interfaceText("让 Bot 整理消息草稿"), systemImage: "sparkles") { requestNativeDraft(.message) }
                        .disabled(!chat.canRequestNativeDraftProposal || loadingCurrentAttachments)
                        .accessibilityIdentifier("composer.message-proposal")
                }
                Button(interfaceText("发消息草稿"), systemImage: "message") {
                    dictation.stop()
                    editorActions.commitMarkedText()
                    focused = false
                    openMessageDraft(chat.draft)
                }
                .accessibilityIdentifier("composer.phone-message-draft")
            }
            if openCalendarDraft != nil, chat.activeConversation?.botID != nil {
                Button(interfaceText("让 Bot 整理日历草稿"), systemImage: "sparkles") { requestNativeDraft(.calendar) }
                    .disabled(!chat.canRequestNativeDraftProposal || loadingCurrentAttachments)
                    .accessibilityIdentifier("composer.calendar-proposal")
            }
            calendarDraftAction
            accountActions
        } label: {
            attachmentControlIcon("paperclip", tint: Theme.textTertiary)
                .frame(width: controlSize, height: controlSize)
                .background(Theme.surface2, in: RoundedRectangle(cornerRadius: Theme.Radius.field))
        }
        .menuIndicator(.hidden)
        .accessibilityLabel(openMessageDraft == nil && openCalendarDraft == nil ? interfaceText("添加附件") : interfaceText("附件与本机草稿"))
        .accessibilityIdentifier("composer.attachment.menu")
    }

    private func requestNativeDraft(_ kind: NativeDraftProposalKind) {
        dictation.stop()
        editorActions.commitMarkedText()
        focused = false
        guard !loadingCurrentAttachments else { return }
        chat.requestNativeDraftProposal(kind)
    }

    @ViewBuilder private var calendarDraftAction: some View {
        if let open = chat.nativeWorkspace.openCalendarDraft {
            Button(interfaceText("新建日历草稿"), systemImage: "calendar.badge.plus") { openLocalCalendarDraft(open) }
                .accessibilityIdentifier("composer.calendar-draft")
                .disabled(!chat.acceptingNewActions || chat.isStreaming)
        }
    }

    private func openLocalCalendarDraft(_ open: (String) -> Void) {
        dictation.stop()
        editorActions.commitMarkedText()
        focused = false
        open(chat.draft)
    }

    private var documentAction: some View {
        Button(interfaceText("添加文档"), systemImage: "paperclip") { chooseFiles(images: false) }
            .accessibilityIdentifier("composer.document.add")
            .disabled(loadingAttachmentsFor != nil || !chat.canAttachMoreDocuments)
    }

    private func chooseFiles(images: Bool) {
        editorActions.commitMarkedText()
        focused = false
        pickerTarget = chat.attachmentTarget
        pickingImageFiles = images
        showFilePicker = true
    }

    private func dropFiles(_ urls: [URL], _: CGPoint) -> Bool {
        guard canDropAttachments, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
        let target = chat.attachmentTarget
        let allowImages = chat.canAttachMoreImages
        loadAttachments(at: target) { await addFiles(urls, to: target, allowImages: allowImages) }
        return true
    }

    private func importPickedFiles(_ result: Result<[URL], Error>) {
        guard let target = pickerTarget else { return }
        let allowImages = pickingImageFiles
        loadAttachments(at: target) {
            switch result {
            case .success(let urls):
                return await addFiles(urls, to: target, allowImages: allowImages, imageSelection: allowImages)
            case .failure(let error as CocoaError) where error.code == .userCancelled:
                return nil
            case .failure:
                return interfaceText("无法打开选中的文件。")
            }
        }
    }

    private func loadAttachments(at target: ChatAttachmentTarget, load: @escaping @MainActor () async -> String?) {
        guard loadingAttachmentsFor == nil else { return }
        editorActions.commitMarkedText()
        focused = false
        loadingAttachmentsFor = target
        Task { @MainActor in
            defer { loadingAttachmentsFor = nil }
            let warning = await load()
            guard target == chat.attachmentTarget else { return }
            if let warning {
                chat.showToast(Toast(warning, kind: .warning, autoDismiss: 6))
            }
        }
    }

    private func addFiles(_ urls: [URL], to target: ChatAttachmentTarget, allowImages: Bool,
                          imageSelection: Bool = false) async -> String? {
        let maxFiles = ChatDocument.maxFiles + (allowImages ? ChatStore.maxAttachments : 0)
        var warning = urls.count > maxFiles ? interfaceText("附件数量超过上限。") : nil
        for url in urls.prefix(maxFiles) {
            do {
                if imageSelection || UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true {
                    guard allowImages else {
                        warning = interfaceText("已达到草稿的图片数量上限。")
                        continue
                    }
                    let jpeg = try await Task.detached(priority: .utility) { try ImageAttachment.readFile(url) }.value
                    if !chat.stageImage(jpeg, at: target) { warning = interfaceText("已达到草稿的图片数量上限。") }
                } else {
                    let document = try await Task.detached(priority: .utility) { try ChatDocument.read(url) }.value
                    try chat.stageDocument(document, at: target)
                }
            } catch {
                warning = (error as? ChatDocument.ImportError)?.localizedDescription ?? interfaceText("无法读取选中的文件。")
            }
        }
        return warning
    }

    private func attachmentControlIcon(_ symbol: String, tint: Color) -> some View {
        Group {
            if loadingCurrentAttachments { ProgressView().controlSize(.small).accessibilityLabel(interfaceText("正在读取附件")) }
            else { Image(systemName: symbol).scaledFont(.body, weight: .medium).foregroundStyle(tint) }
        }
    }

    /// Attach an image from the clipboard, or tell the user there isn't one.
    private func pasteImage() {
        guard let data = Clipboard.imageData() else {
            chat.showToast(Toast(interfaceText("剪贴板里没有图片。"), kind: .warning, autoDismiss: 3))
            return
        }
        let target = chat.attachmentTarget
        loadAttachments(at: target) { await addImage(data, to: target) }
    }

    private var imageActions: some View {
        Group {
            #if os(iOS)
            Button(interfaceText("添加图片"), systemImage: "photo.on.rectangle", action: choosePhotos)
                .accessibilityIdentifier("composer.image.add")
            Button(interfaceText("选择图片文件"), systemImage: "photo") { chooseFiles(images: true) }
                .accessibilityIdentifier("composer.image.file")
            #else
            Button(interfaceText("添加图片"), systemImage: "photo") { chooseFiles(images: true) }
                .accessibilityIdentifier("composer.image.add")
            Button(interfaceText("相册"), systemImage: "photo.on.rectangle", action: choosePhotos)
            #endif
            #if os(iOS)
            if CameraPicker.isAvailable {
                Button(interfaceText("拍照"), systemImage: "camera") {
                    editorActions.commitMarkedText()
                    focused = false
                    pickerTarget = chat.attachmentTarget
                    showCamera = true
                }
            }
            #endif
            Button(interfaceText("粘贴图片"), systemImage: "doc.on.clipboard", action: pasteImage)
        }
        .disabled(loadingAttachmentsFor != nil || !chat.canAttachMoreImages)
    }

    private func choosePhotos() {
        editorActions.commitMarkedText()
        focused = false
        pickerTarget = chat.attachmentTarget
        showPhotoPicker = true
    }

    // MARK: Thinking toggle

    /// One [+] gathers every secondary control (thinking, tools, image sources) — four separate 44pt
    /// buttons squeezed the text field to a sliver on iPhone. Tools get their own submenu so the user can
    /// see and change the exact capabilities exposed to the model without leaving the conversation.
    private var plusMenu: some View {
        Menu {
            imageActions
            documentAction
            calendarDraftAction
            accountActions
            Divider()
            Button("Work with agents", systemImage: "person.3") {
                chat.prepareWorkflowDraft()
                focused = true
            }
            .accessibilityIdentifier("composer.workflow.start")
            Divider()
            if thinkingCapable {
                Toggle(isOn: Binding(get: { chat.composerThinkingEnabled },
                                     set: { chat.composerThinkingEnabled = $0 })) {
                    Label("Thinking", systemImage: "brain")
                }
                .accessibilityIdentifier("composer.thinking")
                .accessibilityValue(chat.composerThinkingEnabled ? interfaceText("开启") : interfaceText("关闭"))
            }
            toolMenu
            if chat.skillStore != nil { skillMenu }
        } label: {
            let active = chat.toolsEnabled
                || (thinkingCapable && chat.composerThinkingEnabled)
                || chat.activeSkill != nil
            attachmentControlIcon("paperclip", tint: active ? Theme.accent : Theme.textTertiary)
                .frame(width: controlSize, height: controlSize)
                .background(active ? Theme.accentSoft : Theme.surface2,
                            in: RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous))
        }
        .menuIndicator(.hidden)
        .accessibilityLabel(interfaceText("附件与工具"))
        .accessibilityHint("Agent tasks, thinking, tools and attachments")
        .accessibilityIdentifier("composer.attachment.menu")
    }

    // MARK: Tool selection

    /// Compact, conversation-local access to the persisted tool selection. The master switch authorizes
    /// the selected set; each checkmark controls one user-facing capability. The model never receives a
    /// schema for an unchecked tool, so it cannot decide to call that tool on the next send.
    private var toolMenu: some View {
        Menu {
            Toggle(isOn: Binding(get: { chat.toolsEnabled },
                                 set: { newValue in
                                     chat.toolsEnabled = newValue
                                     chat.applyCurrentToolSelectionToActiveConversation()
                                     chat.showToast(Toast(newValue
                                         ? "Selected tools are now available to the model."
                                         : "Tools off.", autoDismiss: 3))
                                 })) {
                Label("Allow selected tools", systemImage: "hammer")
            }

            if !settings.localOnly {
                Section("Network") {
                    ForEach(Self.networkToolRows) { toolToggle($0) }
                }
            }
            Section("On device") {
                ForEach(Self.onDeviceToolRows) { toolToggle($0) }
            }
            Section("Personal data") {
                ForEach(Self.personalToolRows.filter { !settings.localOnly || Set($0.toolIDs).isSubset(of: AppSettings.localToolIDs) }) { toolToggle($0) }
            }

            if !settings.effectiveMCPServers.isEmpty {
                Section("MCP servers") {
                    ForEach(settings.mcpServers) { server in
                        Toggle(isOn: mcpServerBinding(server.id)) {
                            Label(server.name, systemImage: "server.rack")
                        }
                    }
                }
            }

            if let policy = chat.activeConversation?.toolPolicy, !policy.allowedToolIDs.isEmpty {
                Menu {
                    Text("Pinned tools get priority each turn.")
                    ForEach(policy.allowedToolIDs, id: \.self) { tool in
                        Toggle(pinTitle(tool), isOn: Binding(
                            get: { chat.activeConversation?.toolPolicy?.pinnedToolIDs.contains(tool) == true },
                            set: { chat.setToolPinned(tool, pinned: $0) }
                        ))
                    }
                } label: { Label("Pinned tools", systemImage: "pin") }
            }

            Divider()
            Button {
                focused = false
                onOpenToolSettings()
            } label: {
                Label("Tool Settings…", systemImage: "gearshape")
            }
        } label: {
            Label("Tools", systemImage: "wrench.and.screwdriver")
        }
    }

    private func pinTitle(_ tool: AgentToolLogicalID) -> String {
        if tool.providerID == "builtin" {
            if tool.name == "remember" { return "Save memory" }
            if tool.name == "recall" { return "Recall memory" }
            return BuiltInToolRow.all.first { $0.toolIDs.contains { $0.rawValue == tool.name } }?.title ?? tool.name
        }
        let server = settings.mcpServers.first { "mcp." + $0.id.lowercased() == tool.providerID }
        return server.map { tool.name + " · " + $0.name } ?? tool.name
    }

    private static let networkToolRows =
        BuiltInToolRow.all.filter { ["web_search", "fetch_webpage", "wikipedia"].contains($0.id) }
    private static let onDeviceToolRows =
        BuiltInToolRow.all.filter { ["calculator", "clock", "memory"].contains($0.id) }
    private static let personalToolRows =
        BuiltInToolRow.all.filter { ["calendar", "reminders", "location"].contains($0.id) }

    private func toolToggle(_ row: BuiltInToolRow) -> some View {
        Toggle(isOn: Binding(
            get: { row.isOn(in: settings) },
            set: { enabled in
                var disabled = settings.disabledBuiltInTools
                for id in row.toolIDs {
                    if enabled { disabled.remove(id.rawValue) } else { disabled.insert(id.rawValue) }
                }
                settings.disabledBuiltInTools = disabled
                chat.applyCurrentToolSelectionToActiveConversation()
                if enabled, row.privacy {
                    Task { @MainActor in
                        if await row.requestPermission(eventStore: toolEventStore,
                                                       locationProvider: toolLocationProvider) == .denied {
                            chat.showToast(Toast(
                                "\(row.title) is selected, but access is off in system Settings.",
                                kind: .warning, autoDismiss: 5
                            ))
                        }
                    }
                }
            }
        )) {
            Label(row.title, systemImage: row.icon)
        }
    }

    /// Server-level switches stay compact here; the full screen exposes every discovered MCP tool so it
    /// can be muted individually.
    private func mcpServerBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { settings.mcpServers.first(where: { $0.id == id })?.isEnabled ?? false },
            set: { enabled in
                var servers = settings.mcpServers
                guard let index = servers.firstIndex(where: { $0.id == id }) else { return }
                servers[index].isEnabled = enabled
                settings.mcpServers = servers
                chat.applyCurrentToolSelectionToActiveConversation()
            }
        )
    }

    // MARK: Skill

    /// The Skill submenu inside the [+] menu: None + every skill (checkmark on the active one) + a route
    /// into the management sheet. Explicit per-conversation selection (Skills v1 — no auto-routing).
    private var skillMenu: some View {
        Menu {
            Button { chat.setActiveSkill(nil) } label: {
                if chat.activeSkill == nil { Label("None", systemImage: "checkmark") } else { Text("None") }
            }
            if !chat.availableSkills.isEmpty { Divider() }
            ForEach(chat.availableSkills) { skill in
                Button { chat.setActiveSkill(skill.id) } label: {
                    if chat.activeSkill?.id == skill.id {
                        Label("\(skill.emoji)  \(skill.name)", systemImage: "checkmark")
                    } else {
                        Text("\(skill.emoji)  \(skill.name)")
                    }
                }
            }
            Divider()
            Button {
                focused = false
                showSkills = true
            } label: { Label("Manage Skills…", systemImage: "slider.horizontal.3") }
        } label: {
            Label("Skill", systemImage: "sparkles")
        }
    }

    /// The active-skill chip above the input — same visual family as the pending-image chips, with an x to
    /// deactivate the skill for this thread.
    private func activeSkillChip(_ skill: Skill) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: Theme.Space.xs) {
                Text(skill.emoji).scaledFont(.caption).accessibilityHidden(true)
                Text(skill.name)
                    .scaledFont(.caption, weight: .medium).foregroundStyle(Theme.accent)
                    .lineLimit(1)
                Button { chat.setActiveSkill(nil) } label: {
                    Image(systemName: "xmark.circle.fill")
                        .scaledFont(.caption)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Theme.accent, Theme.accentSoft)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Deactivate skill")
            }
            .padding(.leading, Theme.Space.sm).padding(.trailing, Theme.Space.xs)
            .padding(.vertical, Theme.Space.xs)
            .background(Theme.accentSoft, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.25)))
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Active skill: \(skill.name)")
    }

    // MARK: Send / Stop

    private func workspaceDraftButton(action: @escaping (NativeWorkbenchComposerDraft) -> Void) -> some View {
        Button {
            guard canOpenWorkspaceDraft else { return }
            dictation.stop()
            editorActions.commitMarkedText()
            guard canOpenWorkspaceDraft else { return }
            action(NativeWorkbenchComposerDraft(text: chat.draft, documents: chat.pendingDocuments, images: chat.pendingImages))
            focused = false
        } label: {
            Image(systemName: "desktopcomputer")
                .scaledFont(.body, weight: .medium)
                .frame(width: controlSize, height: controlSize)
                .background(Theme.surface2, in: RoundedRectangle(cornerRadius: Theme.Radius.field))
        }
        .buttonStyle(.plain)
        .disabled(!canOpenWorkspaceDraft)
        .accessibilityLabel(interfaceText("用工作区电脑处理草稿"))
        .accessibilityIdentifier("composer.workspace-computer")
        .help(interfaceText("用工作区电脑处理草稿"))
    }

    private var canOpenWorkspaceDraft: Bool {
        chat.acceptingNewActions && !chat.isStreamingHere && !loadingCurrentAttachments
            && !chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var sendOrStop: some View {
        Button {
            if chat.isStreamingHere {
                chat.stop()
            } else {
                submitDraft()
            }
        } label: {
            Image(systemName: chat.isStreamingHere ? "stop.fill" : "arrow.up")
                .scaledFont(.body, weight: .semibold)
                .foregroundStyle(Theme.onAccent)
                .frame(width: controlSize, height: controlSize)
                .background(sendBackground, in: RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous))
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
        // The button morphs Send→Stop under the finger while the keyboard collapse shifts the layout —
        // the tail of a double-tap on Send used to land on Stop and kill the turn instantly ("Stopped ·
        // Retry" on device). Arm Stop only after a short beat; ⌘. and deliberate stops still work.
        .disabled(chat.isStreamingHere ? !stopArmed : !canSend)
        .task(id: chat.isStreamingHere) { @MainActor in
            stopArmed = false
            guard chat.isStreamingHere else { return }
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, chat.isStreamingHere else { return }
            stopArmed = true
        }
        .accessibilityLabel(chat.isStreamingHere ? "Stop" : "Send")
    }

    private func submitDraft() {
        dictation.stop()
        editorActions.commitMarkedText()
        guard canSend else { return }
        focused = false
        if chat.prepareNativeDraft() { return }
        if let accountTask {
            #if os(iOS)
            if accountTask == .mailSend || accountTask == .meeting {
                planRequest = .init(text: chat.draft, documents: [], images: [], accountTask: accountTask, sourceConversationID: chat.activeID)
                return
            }
            #endif
            if let onOpenWorkspaceDraft {
                onOpenWorkspaceDraft(.init(text: chat.draft, documents: [], images: [], accountTask: accountTask,
                                           sourceConversationID: chat.activeID))
            } else {
                chat.showToast(Toast(interfaceText("请先打开已连接工作台的 Bot。"), kind: .warning, autoDismiss: 6))
            }
            return
        }
        #if os(iOS)
        if !chat.searchesCurrentDraft, chat.acceptingNewActions, !chat.isStreaming, !chat.isWorkflowDraft, chat.replyQuote == nil,
           chat.pendingDocuments.isEmpty, chat.pendingImages.isEmpty, models.active != nil,
           chat.draft.range(of: #"(?i)腾讯会议|会议|邮件|邮箱|@|\b(?:meeting|email|gmail)\b"#, options: .regularExpression) != nil {
            planRequest = .init(text: chat.draft, documents: [], images: [], sourceConversationID: chat.activeID)
            return
        }
        #endif
        chat.send()
    }

    private var sendBackground: Color {
        if chat.isStreamingHere { return Theme.danger }
        return canSend ? Theme.accent : Theme.fitGray
    }
}

/// The pulsing cinnabar seal dot that marks an active recording.
private struct RecordingDot: View {
    @State private var pulsing = false
    var body: some View {
        Circle()
            .fill(Theme.accent)
            .frame(width: 8, height: 8)
            .opacity(pulsing ? 1 : 0.3)
            .padding(4)
            .onAppear {
                guard !Motion.reduce else { pulsing = true; return }
                withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { pulsing = true }
            }
            .accessibilityHidden(true)
    }
}
