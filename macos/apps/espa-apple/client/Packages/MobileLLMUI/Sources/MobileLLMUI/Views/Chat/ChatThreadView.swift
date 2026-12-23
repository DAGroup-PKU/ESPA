// SPDX-License-Identifier: MIT

import SwiftUI
import AppUI
import LLMCore
#if canImport(UIKit)
import UIKit
#endif

/// The message list + streaming surface (DESIGN §4). User turns are right-aligned bubbles; assistant
/// turns are full-width document text. History ALWAYS renders (a suspended/absent model never hides the
/// thread); a distinct loading state owns a cold-start load; sticky-bottom autoscroll with a "⌄ new"
/// pill when scrolled away.
struct ChatThreadView: View {
    #if os(macOS)
    @AppStorage("espa2.workspace.v3") private var modern = true
    #endif
    let chat: ChatStore
    let displayMode: ThinkingDisplayMode
    /// A model is loading (cold start / switch) — shown as its own state, never as "no model".
    var isLoadingModel: Bool = false
    /// Best-effort name of the model being loaded (for the loading state).
    var loadingModelName: String = "your model"
    var onOpenModels: () -> Void
    /// Open the quick model switcher (the empty state's title is the picker).
    var onSwitchModel: () -> Void = {}
    var onOpenBotProfile: () -> Void = {}
    /// The durable agent runtime projection surface; nil in legacy/preview layouts.
    var agentRuns: AgentRunStore? = nil
    var messageJump: NativeChatMessageLocation?
    var threadFind: NativeThreadFindPresentation?
    var onJumpHandled: (NativeChatMessageLocation) -> Void = { _ in }
    var onInspectTransfer: ((UUID) -> Void)?
    var onQuote: (NativeChatMessageLocation) -> Void = { _ in }
    var onOpenQuote: (UUID) -> Void = { _ in }
    var showsWorkspaceReceipts = true
    var onReopenWorkspaceTask: (ChatTransferRecord) -> Void = { _ in }

    @Environment(\.interfaceScale) private var interfaceScale
    @State private var atBottom = true
    @State private var readingHistoryID: UUID?
    @State private var historyHeadID: UUID?
    @State private var historyTailID: UUID?
    @State private var historyTopMessageID: UUID?
    @State private var historyAnchor: UnitPoint = .top
    @State private var historyJumpToken: UUID?
    @State private var bottomID = UUID()
    @State private var explicitFollowID: UUID?
    @State private var userScrollingID: UUID?
    @State private var latestJumpID: UUID?
    @State private var highlightedMessage: NativeChatMessageLocation?
    @State private var editing: Message?
    @State private var documentPreview: ChatDocument?
    @State private var editText = ""
    private let transcriptPageSize = 32
    /// A mid-history regenerate awaiting confirmation (nil = none pending).
    @State private var regenTarget: Message?
    private var conversation: Conversation? { chat.activeConversation }
    /// Stable across tokens (only flips at generation start/stop), so reading it here never makes the
    /// whole thread re-diff mid-stream — the live row observes `streaming` on its own.
    private var isBusy: Bool { chat.streamingMessageID != nil }

    var body: some View {
        let tasks = conversation.map(workspaceReceipts) ?? []
        Group {
            if let convo = conversation, !convo.messages.isEmpty || !tasks.isEmpty {
                thread(convo, tasks: tasks).id(convo.id)
            } else {
                emptyThread
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: conversation?.id) { previous, _ in
            if readingHistoryID == previous {
                readingHistoryID = nil
                historyHeadID = nil
                historyTailID = nil
                historyTopMessageID = nil
            }
            if explicitFollowID == previous { explicitFollowID = nil }
            if userScrollingID == previous { userScrollingID = nil }
        }
        .contentShape(Rectangle())
        // A simultaneous tap dismisses the keyboard without intercepting row buttons.
        .simultaneousGesture(TapGesture().onEnded { Self.dismissKeyboard() })
        .sheet(item: $editing) { message in editSheet(message) }
        .sheet(item: $documentPreview) { ChatDocumentPreview(document: $0) }
        .alert("Regenerate this reply?",
               isPresented: Binding(get: { regenTarget != nil }, set: { if !$0 { regenTarget = nil } }),
               presenting: regenTarget) { message in
            let n = chat.discardedTurnCount(regeneratingFrom: message.id)
            Button("Discard \(n) later turn\(n == 1 ? "" : "s")", role: .destructive) {
                chat.regenerate(assistantMessageID: message.id)
                regenTarget = nil
            }
            Button("Cancel", role: .cancel) { regenTarget = nil }
        } message: { _ in
            Text("Regenerating an earlier reply removes every turn after it.")
        }
    }

    @ViewBuilder private var emptyThread: some View {
        if let conversation, let botID = conversation.botID {
            let bot = chat.nativeWorkspace.bot(for: conversation)
            centeredOrScrolling {
                VStack(spacing: Theme.Space.sm) {
                    Button(action: onOpenBotProfile) {
                        VStack(spacing: Theme.Space.sm) {
                            NativeBotAvatar(id: botID, bot: bot, size: 72)
                            Text(bot?.name ?? conversation.botName ?? "Bot").scaledFont(.title2, weight: .semibold)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(interfaceText("打开 Bot 资料与聊天记录"))
                    .accessibilityIdentifier("chat.bot-welcome.profile")
                    if let description = bot?.description, !description.isEmpty {
                        Text(description).scaledFont(.subheadline).foregroundStyle(Theme.textSecondary)
                            .multilineTextAlignment(.center).lineLimit(5)
                    }
                }
                .padding(Theme.Space.lg)
                .frame(maxWidth: Theme.Layout.readingColumn)
            }
        } else if chat.workspaceMode == .work {
            centeredOrScrolling {
                VStack(spacing: 10) {
                    Image(systemName: "folder").font(.largeTitle).foregroundStyle(Theme.accent)
                    Text("开始一项工作").font(.title2.weight(.semibold))
                    Text("选择项目分析代码，或打开文件编辑文本。")
                        .foregroundStyle(.secondary)
                }
            }
        } else if chat.usesHost {
            centeredOrScrolling { Text(interfaceText("有什么可以帮你？")).scaledFont(.title2, weight: .semibold) }
        } else if isLoadingModel {
            centeredOrScrolling { ModelLoadingState(modelName: loadingModelName) }
        } else if !chat.hasModel {
            centeredOrScrolling { NoModelState(onOpenModels: onOpenModels) }
        } else if chat.nativeChatPresentation {
            centeredOrScrolling { Text(interfaceText("有什么可以帮你？")).scaledFont(.title2, weight: .semibold) }
        } else {
            centeredOrScrolling {
                EmptyChatState(modelName: chat.onlineModelID.map(OnlineModelIdentity.displayLabel)
                               ?? chat.activeModel?.subtitle ?? "your model",
                               onExample: { prompt in
                                   chat.draft = prompt
                                   chat.send()
                               },
                               onSwitchModel: onSwitchModel,
                               activeSkill: chat.activeSkill,
                               isOnline: chat.isOnlineActive)
            }
        }
    }

    private func workspaceReceipts(in conversation: Conversation) -> [ChatTransferRecord] {
        guard showsWorkspaceReceipts else { return [] }
        return chat.nativeWorkspace.workspaceTaskRecords(conversationID: conversation.id).filter { record in
            record.workspaceOperation?.serviceTitle != nil ||
                (record.workspaceOperation == nil && (record.workspaceTaskBotID != nil || record.hasWorkspaceRun))
        }.reversed()
    }

    /// Center a placeholder (empty / loading / no-model) in the available height, but SCROLL instead of
    /// overflowing when that height is tight. With the keyboard up, the composer's safe-area inset shrinks
    /// this area by the keyboard's height; a plain centered VStack that's taller than what's left overflows
    /// symmetrically, and the top half draws OVER the nav bar — the reported "empty-state header on top of
    /// the model name". Pinning the content to at least the viewport height keeps it centered when there's
    /// room and lets it scroll (below the bar, never over it) when there isn't. Dragging also dismisses the
    /// keyboard, so the prompts a lifted keyboard covers are one swipe away.
    @ViewBuilder private func centeredOrScrolling<Content: View>(
        @ViewBuilder _ content: @escaping () -> Content) -> some View {
        GeometryReader { geo in
            ScrollView {
                content().frame(minWidth: geo.size.width, maxWidth: .infinity, minHeight: geo.size.height, alignment: .center)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.immediately)
        }
    }

    // MARK: Thread

    private func thread(_ convo: Conversation, tasks: [ChatTransferRecord]) -> some View {
        GeometryReader { outer in
            ScrollViewReader { proxy in
                let jump = messageJump?.conversationID == convo.id ? messageJump : nil
                let find = threadFind?.conversationID == convo.id ? threadFind : nil
                let visit = chat.unreadVisit?.location.conversationID == convo.id ? chat.unreadVisit : nil
                let unreadToReveal = visit?.reveal == true ? visit : nil
                let messages = visibleMessages(in: convo)
                let containsNewMessages = messages.last?.id != convo.messages.last?.id
                anchoredTranscript(ScrollView {
                    transcriptStack {
                        if messages.startIndex > convo.messages.startIndex {
                            Button(interfaceText("较早的消息"), systemImage: "chevron.up") {
                                let previous = convo.messages[messages.startIndex - 1]
                                Task {
                                    _ = await scrollToHistoryMessage(previous.id, in: convo, anchor: .top, proxy: proxy)
                                }
                            }
                            .buttonStyle(.borderless)
                            .scaledFont(.caption, weight: .semibold)
                            .frame(maxWidth: .infinity)
                            .accessibilityIdentifier("chat.earlier-messages")
                        }
                        ForEach(messages) { message in
                            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                                if message.id == visit?.location.messageID { unreadDivider }
                                #if os(macOS)
                                if modern, let record = message.transfer, message.role == .assistant {
                                    MacExecutionTimeline(record: record, compactChat: convo.resolvedMode == .chat,
                                                         chatStats: message.stats)
                                }
                                #endif
                                if let record = message.transfer, message.role == .assistant,
                                   record.steps.contains(where: \.isCodingStep) || record.codeChanges != nil {
                                    CodingActivityView(record: record, revert: chat.offersCoding ? {
                                        try await chat.revertCodingTurn(messageID: message.id)
                                    } : nil)
                                } else if let record = message.transfer, message.role == .assistant {
                                    #if os(macOS)
                                    if !modern { ToolActivityDisclosure(steps: record.steps) }
                                    #else
                                    ToolActivityDisclosure(steps: record.steps)
                                    #endif
                                }
                                messageRow(message, in: convo, findMarks: find?.marks(for: message.id))
                                    .background(
                                        highlightedMessage?.conversationID == convo.id
                                            && highlightedMessage?.messageID == message.id ? Theme.accentSoft : Color.clear,
                                        in: RoundedRectangle(cornerRadius: Theme.Radius.field)
                                    )
                            }
                            .id(message.id)
                        }
                        if !containsNewMessages, let agentRuns,
                           let run = agentRuns.presentation(for: convo.id),
                           run.needsPanel
                        {
                            AgentRunPanel(store: agentRuns, conversationID: convo.id)
                                .id("agent-run-\(run.runID.description)")
                        }
                        if !containsNewMessages {
                            ForEach(tasks) { record in
                                workspaceReceipt(record, in: convo)
                                    .id(record.id)
                            }
                        }
                        bottomMarker(viewportHeight: outer.size.height)
                    }
                    .scrollTargetLayout()
                    .padding([.horizontal, .top], Theme.Space.lg)
                    .frame(maxWidth: Theme.Layout.readingColumn * max(1, interfaceScale), alignment: .leading)
                    .frame(maxWidth: .infinity)
                }, conversation: convo)
                .scrollDismissesKeyboard(.interactively)   // drag the thread down to dismiss the keyboard
                .coordinateSpace(name: "thread")
                .background(Theme.bg)
                .overlay(alignment: .bottom) {
                    if !atBottom || containsNewMessages { scrollPill(conversationID: convo.id) }
                }
                .task(id: latestJumpID) {
                    guard latestJumpID != nil, explicitFollowID == convo.id else { return }
                    // Restore the current transcript before asking the lazy layout for its end.
                    do { try await Task.sleep(for: .milliseconds(45)) } catch { return }
                    guard chat.activeID == convo.id, explicitFollowID == convo.id,
                          readingHistoryID != convo.id else { return }
                    withoutScrollAnimation { proxy.scrollTo(bottomID, anchor: .bottom) }
                    explicitFollowID = nil
                }
                .onChange(of: chat.streamingMessageID) { previous, current in
                    if let current, convo.messages.last?.id == current {
                        followReply(current, in: convo.id, whileStreaming: true, proxy: proxy)
                    } else if current == nil, let previous, convo.messages.last?.id == previous {
                        if readingHistoryID == convo.id, historyTailID == nil {
                            historyTailID = previous
                        } else {
                            followReply(previous, in: convo.id, whileStreaming: false, proxy: proxy)
                        }
                    }
                }
                .task(id: jump) {
                    guard let jump else { return }
                    await Task.yield()
                    guard !Task.isCancelled, chat.activeID == jump.conversationID else { return }
                    guard await scrollToHistoryMessage(jump.messageID, in: convo, anchor: .center, proxy: proxy) else { return }
                    withoutScrollAnimation { highlightedMessage = jump }
                    onJumpHandled(jump)
                }
                .task(id: unreadToReveal?.location) {
                    guard let unreadToReveal else { return }
                    if jump == nil, find?.jumpID == nil {
                        await Task.yield()
                        guard !Task.isCancelled, chat.activeID == convo.id,
                              chat.unreadVisit == unreadToReveal else { return }
                        guard await scrollToHistoryMessage(unreadToReveal.location.messageID, in: convo, anchor: .top, proxy: proxy) else { return }
                    }
                    chat.didRevealUnread(unreadToReveal)
                }
                .task(id: find?.jumpID) {
                    guard find?.jumpID != nil, let hit = find?.selected,
                          chat.activeID == convo.id else { return }
                    let block = hit.blockAnchor
                    guard await scrollToHistoryMessage(hit.messageID, in: convo, anchor: block == nil ? .center : .top, proxy: proxy) else { return }
                    highlightedMessage = nil
                    // A distant message must first materialize in the lazy stack before its block
                    // can accept a scroll request. Give SwiftUI one layout interval and keep this
                    // follow-up tied to the explicit user action, never to a token or resize.
                    guard let block else { return }
                    do { try await Task.sleep(for: .milliseconds(45)) } catch { return }
                    guard chat.activeID == convo.id else { return }
                    withoutScrollAnimation { proxy.scrollTo(block, anchor: .center) }
                }
            }
        }
    }

    private func workspaceReceipt(_ record: ChatTransferRecord, in conversation: Conversation) -> some View {
        let workspace = chat.nativeWorkspace
        let preview = workspace.taskPreview(record.id)
        let canReopen = record.workspaceOperation == nil && record.hasWorkspaceRun
        let taskTitle = preview?.request.flatMap(NativeAccountTask.recognize)?.title
            ?? record.workspaceOperation?.serviceTitle ?? interfaceText("工作区任务")
        let execution = [record.modelDisplayLabel ?? record.model, record.executionEnvironment]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack(alignment: .firstTextBaseline) {
                Label(taskTitle, systemImage: "checklist")
                    .scaledFont(.subheadline, weight: .semibold)
                Spacer()
                Text(record.startedAt, style: .time)
                    .scaledFont(.caption, monospacedDigit: true)
                    .foregroundStyle(Theme.textSecondary)
            }
            SensitiveChatText.plain(record.statusDetail ?? record.state.title)
                .scaledFont(.subheadline)
                .accessibilityIdentifier("chat.workspace-receipt.status")
            if !execution.isEmpty {
                SensitiveChatText.plain(execution).scaledFont(.caption).foregroundStyle(Theme.textSecondary)
            }
            if let request = preview?.request, !request.isEmpty {
                DisclosureGroup(interfaceText("任务请求")) {
                    SensitiveChatText.plain(request).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let output = preview?.response, !output.isEmpty {
                DisclosureGroup(interfaceText("任务结果")) {
                    SensitiveChatText.plain(output).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("chat.workspace-receipt.output")
                }
            }
            if canReopen, let workspaceID = record.workspaceTaskOriginID ?? conversation.hostWorkspaceID,
               let botID = record.workspaceTaskBotID ?? conversation.botID {
                Button(interfaceText("查看任务详情"), action: { onReopenWorkspaceTask(record) })
                    .buttonStyle(.borderless)
                    .disabled(!workspace.canOpenWorkbench(botID: botID, workspaceID: workspaceID))
                    .accessibilityIdentifier("chat.workspace-receipt.open")
            }
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.field))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.workspace-receipt")
    }

    @ViewBuilder private func transcriptStack<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if #available(iOS 18, macOS 15, *) {
            // Eagerly measure a bounded page. An estimated layout can lose its offset when
            // changing from a short streaming row to several screens of committed text.
            VStack(alignment: .leading, spacing: Theme.Space.lg, content: content)
        } else {
            LazyVStack(alignment: .leading, spacing: Theme.Space.lg, content: content)
        }
    }

    private func visibleMessages(in conversation: Conversation) -> ArraySlice<Message> {
        let messages = conversation.messages
        if readingHistoryID == conversation.id {
            let start = historyHeadID.flatMap { id in messages.firstIndex { $0.id == id } } ?? messages.startIndex
            let last = historyTailID.flatMap { id in messages.firstIndex { $0.id == id } }
            let end = last.map { $0 + 1 } ?? messages.endIndex
            if start < end { return messages[start..<end] }
        }
        if #available(iOS 18, macOS 15, *) {
            return messages.suffix(transcriptPageSize)
        }
        return messages[...]
    }

    private func scrollToHistoryMessage(_ messageID: UUID, in conversation: Conversation, anchor: UnitPoint, proxy: ScrollViewProxy) async -> Bool {
        guard let targetIndex = conversation.messages.firstIndex(where: { $0.id == messageID }) else { return false }
        let token = UUID()
        defer { if historyJumpToken == token { historyJumpToken = nil } }
        withoutScrollAnimation {
            historyJumpToken = token
            holdHistory(in: conversation)
            historyAnchor = anchor
            historyTopMessageID = messageID
            if #available(iOS 18, macOS 15, *) {
                let start = max(0, targetIndex - transcriptPageSize / 2)
                let end = min(conversation.messages.count - 1, start + transcriptPageSize - 1)
                historyHeadID = conversation.messages[start].id
                historyTailID = conversation.messages[end].id
            }
        }
        // Let the scroll view adopt the history anchor and lay out any newly visible rows.
        do { try await Task.sleep(for: .milliseconds(45)) } catch { return false }
        guard !Task.isCancelled, historyJumpToken == token, chat.activeID == conversation.id, historyTopMessageID == messageID else { return false }
        withoutScrollAnimation { proxy.scrollTo(messageID, anchor: anchor) }
        return true
    }

    private var unreadDivider: some View {
        HStack(spacing: Theme.Space.sm) {
            Rectangle().frame(height: 1).opacity(0.32).accessibilityHidden(true)
            Text(interfaceText("新消息")).scaledFont(.caption, weight: .semibold).fixedSize()
            Rectangle().frame(height: 1).opacity(0.32).accessibilityHidden(true)
        }
        .foregroundStyle(Theme.accent)
        .accessibilityIdentifier("chat.unread-divider")
    }

    @ViewBuilder private func anchoredTranscript<Content: View>(_ scroll: Content, conversation: Conversation) -> some View {
        let conversationID = conversation.id
        let followsLatest = readingHistoryID != conversationID
        let anchor = Binding<UUID?>(get: {
            if followsLatest {
                // Never force scrollPosition(id:) to bottomID on every body re-evaluation;
                // doing so fights mouse-wheel / scrollbar / touch scrolling and yanks the user
                // back to the bottom whenever any state (such as `atBottom` or a token) updates.
                return nil
            }
            return historyTopMessageID
        }, set: { id in
            guard readingHistoryID == conversationID, historyJumpToken == nil, let id else { return }
            if #available(iOS 18, macOS 15, *), userScrollingID != conversationID { return }
            historyTopMessageID = id
        })
        let positioned = scroll.scrollPosition(id: anchor, anchor: followsLatest ? .bottom : historyAnchor)
        if #available(iOS 18, macOS 15, *) {
            positioned
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.bottom, for: .alignment)
                .defaultScrollAnchor(followsLatest && atBottom ? .bottom : nil, for: .sizeChanges)
                .transaction { transaction in
                    if !followsLatest, historyJumpToken == nil {
                        transaction.scrollContentOffsetAdjustmentBehavior = .disabled
                    }
                }
                .onScrollGeometryChange(for: ScrollSpot.self, of: ScrollSpot.init) { old, new in
                    atBottom = new.distance <= Self.nearBottomDistance
                    // Any upward move by the user pauses following at once, however small: mouse-wheel
                    // ticks and scrollbar drags on macOS move the offset without entering `.interacting`,
                    // and a move of less than the pill's 40-point band used to be pulled back down by the
                    // next token. Only an upward move with the same viewport and no shrinking content is
                    // the user's: a smaller composer or a replaced reply row also lowers the offset.
                    let userMovedUp = new.offset < old.offset - 0.5 && abs(new.viewport - old.viewport) < 0.5
                        && new.content >= old.content - 0.5
                    if userMovedUp && new.distance > Self.atBottomDistance && readingHistoryID != conversationID
                        && explicitFollowID != conversationID && historyJumpToken == nil {
                        holdHistory(in: conversation)
                        historyTopMessageID = nil
                        historyAnchor = .top
                    }
                    // Scrolled (wheel or scrollbar) all the way back down: follow the latest again.
                    let userMovedDown = new.offset > old.offset + 0.5 && abs(new.viewport - old.viewport) < 0.5
                    if userMovedDown && new.distance <= Self.atBottomDistance && readingHistoryID == conversationID
                        && userScrollingID != conversationID && historyJumpToken == nil
                        && (historyTailID == nil || historyTailID == conversation.messages.last?.id) {
                        resumeFollowing(in: conversationID)
                    }
                }
                .onScrollPhaseChange { _, current, context in
                    // Only a deliberate scroll or navigation command changes follow mode.
                    // Typing, showing an attachment, and new tokens can all resize the content.
                    if (current == .interacting || (current == .decelerating && !Self.isNearBottom(context.geometry))),
                       userScrollingID != conversationID {
                        if readingHistoryID != conversationID { holdHistory(in: conversation) }
                        historyTopMessageID = nil
                        historyAnchor = .top
                        userScrollingID = conversationID
                    } else if current == .idle, userScrollingID == conversationID {
                        userScrollingID = nil
                        // Resume only at the very bottom: stopping a few lines up keeps the reader there.
                        if Self.isAtBottom(context.geometry) {
                            if let tail = historyTailID,
                               let index = conversation.messages.firstIndex(where: { $0.id == tail }),
                               index < conversation.messages.count - 1 {
                                let next = min(index + transcriptPageSize / 2, conversation.messages.count - 1)
                                let start = max(0, next - transcriptPageSize + 1)
                                historyHeadID = conversation.messages[start].id
                                historyTailID = conversation.messages[next].id
                            } else {
                                resumeFollowing(in: conversationID)
                            }
                        }
                    }
                }
        } else {
            positioned.defaultScrollAnchor(followsLatest && atBottom ? .bottom : nil)
        }
    }

    /// Within this distance of the end the "Latest" pill is hidden.
    private nonisolated static let nearBottomDistance: CGFloat = 40
    /// Following the latest reply resumes only this close to the end.
    private nonisolated static let atBottomDistance: CGFloat = 4

    @available(iOS 18, macOS 15, *)
    private nonisolated static func isNearBottom(_ geometry: ScrollGeometry) -> Bool {
        geometry.contentSize.height - geometry.visibleRect.maxY <= nearBottomDistance
    }

    @available(iOS 18, macOS 15, *)
    private nonisolated static func isAtBottom(_ geometry: ScrollGeometry) -> Bool {
        geometry.contentSize.height - geometry.visibleRect.maxY <= atBottomDistance
    }

    /// What the follow logic needs from the scroll view: where it is, how much there is, how much shows.
    struct ScrollSpot: Equatable {
        var offset: CGFloat = 0, content: CGFloat = 0, viewport: CGFloat = 0, distance: CGFloat = 0
        @available(iOS 18, macOS 15, *)
        init(_ geometry: ScrollGeometry) {
            offset = geometry.contentOffset.y
            content = geometry.contentSize.height
            viewport = geometry.visibleRect.height
            distance = geometry.contentSize.height - geometry.visibleRect.maxY
        }
    }

    @ViewBuilder private func bottomMarker(viewportHeight: CGFloat) -> some View {
        let marker = Color.clear.frame(height: 1).id(bottomID)
        if #available(iOS 18, macOS 15, *) {
            marker
        } else {
            marker.onGeometryChange(for: Bool.self) { geometry in
                geometry.frame(in: .named("thread")).maxY <= viewportHeight + 40
            } action: { nearBottom in
                atBottom = nearBottom
            }
        }
    }

    private func withoutScrollAnimation(_ perform: () -> Void) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, perform)
    }

    @ViewBuilder private func messageRow(_ message: Message, in conversation: Conversation, findMarks: NativeFindMarks?) -> some View {
        if message.role == .assistant, let botID = conversation.botID {
            HStack(alignment: .top, spacing: Theme.Space.sm) {
                NativeConversationBotAvatar(id: botID, bot: chat.nativeWorkspace.bot(for: conversation), chat: chat,
                                            size: 24, working: message.id == chat.streamingMessageID, idleMotion: false)
                row(message, in: conversation, findMarks: findMarks)
            }
        } else {
            row(message, in: conversation, findMarks: findMarks)
        }
    }

    @ViewBuilder private func row(_ message: Message, in conversation: Conversation, findMarks: NativeFindMarks?) -> some View {
        let quoteAction: (() -> Void)? = message.role == .system || message.answer.isEmpty ? nil : {
            onQuote(.init(conversationID: conversation.id, messageID: message.id))
        }
        if message.role == .user {
            VStack(alignment: .trailing, spacing: Theme.Space.xs) {
                if let quote = message.replyQuote {
                    ChatReplyQuoteView(quote: quote, author: chat.replyAuthor(quote, in: conversation),
                                       onJump: { onOpenQuote(quote.messageID) })
                        .frame(maxWidth: 330)
                }
                if let documents = message.documents {
                    ForEach(documents) { document in
                        ChatDocumentBadge(document: document) { documentPreview = document }
                            .frame(maxWidth: 330, alignment: .trailing)
                    }
                }
                if !message.answer.isEmpty || !(message.attachments?.isEmpty ?? true) || !message.hasDocuments {
                    UserBubble(message: message,
                               onEdit: isBusy ? nil : { beginEdit(message) },
                               onCopy: { Clipboard.copy(message.answer); chat.showToast(Toast("Copied")) },
                               onQuote: quoteAction,
                               attachmentLoader: { await chat.attachmentData($0) },
                               findMarks: findMarks)
                }
                if let workflow = message.workflowRecord {
                    NavigationLink {
                        WorkflowSummaryPage(
                            store: chat.workflowStore,
                            conversationID: workflow.conversationID ?? chat.activeID
                        )
                    } label: {
                        WorkflowMessageRow(record: workflow)
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: 360, alignment: .trailing)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else if message.id == chat.streamingMessageID {
            StreamingRow(chat: chat, displayMode: displayMode,
                         modelName: chat.activeModel?.subtitle ?? "Model")
        } else {
            #if os(macOS)
            let compactChat = modern && message.transfer != nil && conversation.resolvedMode == .chat
            #else
            let compactChat = false
            #endif
            let draftMessage = conversation.botID != nil && !message.answer.isEmpty
                ? chat.nativeWorkspace.openPhoneMessageDraft : nil
            let draftCalendar = !message.answer.isEmpty
                ? chat.nativeWorkspace.openCalendarDraft : nil
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                AssistantView(
                    reasoning: message.reasoning ?? "",
                    answer: message.answer,
                    disclosurePhase: .answered(seconds: completedThinkSeconds(message)),
                    displayMode: displayMode,
                    isStreaming: false,
                    stats: compactChat ? nil : message.stats,
                    modelName: message.transfer?.model ?? message.generatedBy?.displayName ?? "Model",
                    toolRuns: message.toolRuns ?? [],
                    emptyOutcome: message.emptyOutcome,
                    failureReason: message.failureReason,
                    onCopy: { Clipboard.copy(message.answer); chat.showToast(Toast("Copied")) },
                    onDraftMessage: draftMessage.map { action in { action(message.answer) } },
                    onDraftCalendar: draftCalendar.map { action in { action(message.answer) } },
                    onRegenerate: isBusy ? nil : { requestRegenerate(message) },
                    onInspectTransfer: message.transfer == nil ? nil : { onInspectTransfer?(message.id) },
                    onQuote: quoteAction,
                    onMarkUnread: conversation.botID != nil && chat.isCommittedBotReply(message) ? {
                        chat.markUnreadFromReply(.init(conversationID: conversation.id, messageID: message.id))
                    } : nil,
                    onReadAloud: message.answer.isEmpty ? nil : { chat.toggleReplySpeech(message, in: conversation) },
                    readingAloud: chat.replySpeech.messageID == message.id,
                    messageID: findMarks == nil ? nil : message.id, findMarks: findMarks,
                    webCitations: conversation.resolvedMode == .chat ? message.visibleWebCitations : [])
                #if os(iOS)
                if let review = message.phoneReview {
                    PhoneTaskReviewControl(review: review, conversation: conversation.id, message: message.id, chat: chat)
                }
                #endif
                if let draftCalendar, message.transfer == nil || message.transfer?.state == .completed,
                   NativeCalendarProposal(reply: message.answer) != nil {
                    Button(interfaceText("打开日历草稿"), systemImage: "calendar.badge.plus") { draftCalendar(message.answer) }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("assistant.open-calendar-proposal")
                }
                if let draftMessage, message.transfer?.state == .completed,
                   NativeMessageProposal(reply: message.answer) != nil {
                    Button(interfaceText("打开消息草稿"), systemImage: "message") { draftMessage(message.answer) }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("assistant.open-message-proposal")
                }
            }
        }
    }

    /// One-tap regenerate for the newest assistant turn; confirm first when regenerating an earlier one
    /// (it silently drops every turn after it — DESIGN §4, no unrecoverable surprise).
    private func requestRegenerate(_ message: Message) {
        guard let convo = conversation else { return }
        if chat.isLastAssistantMessage(message.id, in: convo) {
            chat.regenerate(assistantMessageID: message.id)
        } else {
            regenTarget = message
        }
    }

    /// A completed turn's thinking time — the persisted wall-clock when we have it, else estimated from
    /// stats (older records that predate `thinkingSeconds`).
    private func completedThinkSeconds(_ message: Message) -> Double? {
        if let s = message.thinkingSeconds, s > 0 { return s }
        guard let reasoning = message.reasoning, !reasoning.isEmpty,
              let tps = message.stats?.measuredDecodeRate else { return nil }
        return Double(max(1, reasoning.count / 4)) / tps
    }

    // MARK: Scroll-to-bottom pill

    private func holdHistory(in conversation: Conversation) {
        historyHeadID = visibleMessages(in: conversation).first?.id
        readingHistoryID = conversation.id
        // Keep the same rows laid out while the user is reading. A reply appended later can
        // stream and persist without changing the scroll view's content size.
        historyTailID = chat.isGenerating(for: conversation) ? nil : conversation.messages.last?.id
        explicitFollowID = nil
        userScrollingID = nil
    }

    private func resumeFollowing(in conversationID: UUID) {
        readingHistoryID = nil
        historyHeadID = nil
        historyTailID = nil
        historyTopMessageID = nil
        userScrollingID = nil
        explicitFollowID = conversationID
        latestJumpID = UUID()
    }

    private func scrollPill(conversationID: UUID) -> some View {
        Button {
            highlightedMessage = nil
            resumeFollowing(in: conversationID)
        } label: {
            Label(isBusy ? "New" : "Latest", systemImage: "chevron.down")
                .scaledFont(.caption, weight: .semibold)
                .foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, Theme.Space.md).padding(.vertical, Theme.Space.xs)
                .background(Theme.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline))
                .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .padding(.bottom, Theme.Space.md)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityLabel("Scroll to latest")
    }

    /// Resign whatever is first responder (the composer field) — SwiftUI has no global "dismiss keyboard",
    /// and threading a FocusState binding up from the composer for one tap isn't worth the coupling.
    static func dismissKeyboard() {
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    private func followReply(_ messageID: UUID, in conversationID: UUID, whileStreaming: Bool, proxy: ScrollViewProxy) {
        guard #available(iOS 18, macOS 15, *), readingHistoryID != conversationID, atBottom else { return }
        // Sending can resize the composer. At completion, the stored reply also replaces
        // the streaming row and can have a different height from the lazy stack's estimate.
        Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            let expectedStream = whileStreaming ? messageID : nil
            guard chat.activeID == conversationID, chat.streamingMessageID == expectedStream,
                  chat.activeConversation?.messages.last?.id == messageID,
                  readingHistoryID != conversationID, atBottom else { return }
            withoutScrollAnimation { proxy.scrollTo(bottomID, anchor: .bottom) }
        }
    }

    // MARK: Edit & resend

    private func beginEdit(_ message: Message) {
        editText = message.answer
        editing = message
    }

    private func editSheet(_ message: Message) -> some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Editing your message resends it and regenerates the reply.")
                    .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                TextEditor(text: $editText)
                    .scaledFont(.body)
                    .foregroundStyle(Theme.textPrimary)
                    .frame(minHeight: 140)
                    .padding(Theme.Space.sm)
                    .background(Theme.surface2, in: RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous))
                Spacer()
            }
            .padding(Theme.Space.lg)
            .background(Theme.bg)
            .navigationTitle("Edit message")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { editing = nil } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Resend") {
                        chat.editAndResend(userMessageID: message.id, newText: editText)
                        editing = nil
                    }
                    .disabled(editText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 280)
        #endif
    }
}

private struct ToolActivityDisclosure: View {
    let steps: [ChatTransferRecord.Step]
    @State private var expanded = false

    var body: some View {
        if let last = steps.last {
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(steps) { step in
                    LabeledContent(ChatTransferRecord.Step.stepName(step.name), value: step.statusLabel)
                    WebStepDetails(step: step)
                }
            } label: {
                Label(ChatTransferRecord.Step.stepName(last.name) + " · " + last.statusLabel,
                      systemImage: "wrench.and.screwdriver")
                    #if os(macOS)
                    .contentShape(Rectangle())
                    .onTapGesture { expanded.toggle() }
                    #endif
            }
            .scaledFont(.caption)
            .foregroundStyle(Theme.textSecondary)
            #if os(macOS)
            // Keep the disclosure triangle's accessibility frame inside the transcript.
            .padding(.leading, Theme.Space.md)
            #endif
            .accessibilityIdentifier("chat.tool-activity")
        }
    }
}

/// The single live assistant row — the ONLY view that observes the per-token `streaming` state, so the
/// rest of the thread stays put while it types. Reasoning is throttled to the same ~50 ms gate the
/// answer uses.
private struct StreamingRow: View {
    @ViewBuilder private func runtimeStatus(_ state: StreamingState) -> some View {
        if state.phase == .stopping || state.modelProgress != nil {
            let stopping = state.phase == .stopping
            let stage = stopping ? "stopping" : state.modelProgress?.phase ?? ""
            let label = stopping ? "正在取消本次请求" : state.modelProgress?.title ?? ""
            let fraction = stopping ? nil : state.modelProgress?.fraction
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if fraction == nil {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                    } else {
                        Image(systemName: "checkmark.shield").foregroundStyle(Theme.accent)
                    }
                    Text(label)
                    if let fraction {
                        Spacer()
                        Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                    }
                }
                if let fraction {
                    ProgressView(value: fraction).tint(Theme.accent).accessibilityHidden(true)
                }
            }
            .scaledFont(.callout)
            .foregroundStyle(Theme.textSecondary)
            .frame(maxWidth: 370, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("chat.runtime." + stage)
        }
    }

    let chat: ChatStore
    let displayMode: ThinkingDisplayMode
    let modelName: String

    @State private var shownReasoning = ""
    @State private var lastReasoningAt = Date.distantPast

    var body: some View {
        Group {
            if let s = chat.streaming {
                if s.phase == .warming && !s.hasAnyContent {
                    VStack(alignment: .leading, spacing: Theme.Space.xs) {
                        if s.modelProgress == nil { WarmingShimmer() }
                        else { runtimeStatus(s) }
                        if let note = s.warmingNote {
                            Text(note).scaledFont(.caption).foregroundStyle(Theme.textTertiary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(alignment: .leading, spacing: Theme.Space.xs) {
                        runtimeStatus(s)
                        AssistantView(
                            reasoning: displayedReasoning(s),
                            answer: s.answer,
                            disclosurePhase: s.phase == .thinking ? .thinking
                                : .answered(seconds: s.thinkingDuration),
                            displayMode: displayMode,
                            isStreaming: true,
                            stats: nil,
                            modelName: s.generatedBy?.displayName ?? modelName,
                            toolRuns: s.toolActivity)
                        if let note = s.warmingNote {
                            HStack(spacing: Theme.Space.xs) {
                                ProgressView().controlSize(.small)
                                Text(note)
                            }
                            .scaledFont(.caption)
                            .foregroundStyle(Theme.textTertiary)
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            }
        }
        .onAppear { shownReasoning = chat.streaming?.reasoning ?? "" }
        .onChange(of: chat.streaming?.reasoning ?? "") { _, new in
            let now = Date()
            if now.timeIntervalSince(lastReasoningAt) >= 0.05 || new.count - shownReasoning.count > 24 {
                shownReasoning = new
                lastReasoningAt = now
            }
        }
    }

    /// Throttled while thinking; the full text once thinking ends, so the frozen block is exact.
    private func displayedReasoning(_ s: StreamingState) -> String {
        s.phase == .thinking ? shownReasoning : s.reasoning
    }
}
