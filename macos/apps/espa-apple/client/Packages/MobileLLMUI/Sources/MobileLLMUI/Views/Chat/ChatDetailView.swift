// SPDX-License-Identifier: MIT

import SwiftUI
import AppUI
import LLMCore

/// One conversation surface: the message thread + the composer, with a header that surfaces the
/// active model as a tap-target to the quick switcher (DESIGN §4).
struct ChatDetailView: View {
    private struct TaskRefresh: Equatable {
        let conversationID: UUID
        let recordID: UUID
        let host: String?
    }

    private struct TaskPreviewRefresh: Equatable {
        let conversationID: UUID
        let recordIDs: [UUID]
        let host: String?
    }

    let container: AppContainer
    var onOpenModels: () -> Void
    var onOpenBotProfile: (NativeBotProfileTarget) -> Void
    var onOpenWorkspaceTask: ((NativeWorkbenchComposerDraft?) -> Void)? = nil
    var onReopenWorkspaceTask: (ChatTransferRecord) -> Void = { _ in }
    var workspacePanelPresented = false
    var macWorkspaceAccessory: AnyView? = nil
    var inlineWorkspaceTask: AnyView? = nil
    var macWorkspaceIdealWidth: CGFloat = 306
    var onToggleBotProfile: ((NativeBotProfileTarget) -> Void)? = nil
    var botProfileExpanded = false
    var onOpenSearch: () -> Void
    var onOpenCommands: () -> Void = {}
    var onOpenBrowser: (() -> Void)? = nil
    var canMoveHistory: (NativeChatNavigationDirection) -> Bool
    var onMoveHistory: (NativeChatNavigationDirection) -> Bool
    var onOpenBotShortcut: (NativeChatKeyboardShortcut.BotSelection) -> Bool
    var onToggleSidebar: () -> Void
    var messageJump: NativeChatMessageLocation?
    var onJumpHandled: (NativeChatMessageLocation) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var showTransfer = false
    @State private var transferMessageID: UUID?
    #if os(macOS)
    @Environment(\.macChatViews) private var macChatViews
    #else
    @State private var showSwitcher = false
    #endif
    @State private var showTools = false
    @State private var showConversationSettings = false
    @State private var showRename = false
    @State private var renameText = ""
    @State private var showDeleteConfirm = false
    @State private var showProjectTags = false
    @State private var showWorkflow = false
    @State private var showBackgroundTasks = false
    @State private var showFiles = false
    @State private var showTerminal = false
    @State private var showFind = false
    @State private var findFocusRequest = 0
    @State private var threadFind: NativeThreadFindPresentation?
    @State private var replyJump: NativeChatMessageLocation?
    @State private var replyFocusRequest = 0
    /// Net keyboard lift from UIKit's keyboardLayoutGuide (see KeyboardHeight.swift): 0 when hidden,
    /// keyboard height minus the home-indicator inset when up. Automatic avoidance is disabled below.
    @State private var keyboardOverlap: CGFloat = 0

    private var chat: ChatStore { container.chat }

    private func openModelSwitcher() {
        #if os(macOS)
        container.switcherRequested = true
        #else
        showSwitcher = true
        #endif
    }

    /// Best-effort name of the model currently loading — the active model if we have it, else the default
    /// (the cold-start case the loading state exists for).
    private var loadingModelName: String {
        chat.activeModel?.subtitle
            ?? LLMCatalog.model(id: container.settings.defaultModelID)?.displayName
            ?? "your model"
    }

    var body: some View {
        conversationSurface
        .background(Theme.bg)
        #if os(macOS)
        .background { macChatViews?.chatShortcuts(perform: performShortcut) }
        .sheet(isPresented: $showTransfer) {
            transferDetails(close: { showTransfer = false })
                .frame(minWidth: 400, minHeight: 420)
        }
        #endif
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .principal) { chatHeading() }
            ToolbarItemGroup(placement: .primaryAction) {
                if chat.workspaceMode == .epsa {
                    browserButton
                    NativeCommandMenuButton(action: onOpenCommands)
                }
                conversationMenu()
            }
        }
        .sheet(isPresented: $showTransfer) {
            transferDetails(close: { showTransfer = false })
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        #endif
        .onChange(of: chat.activeID) { _, _ in
            transferMessageID = nil
            replyJump = nil
            closeFind()
        }
        .onChange(of: messageJump) { _, location in
            if location != nil { closeFind() }
        }
        .alert("Rename chat", isPresented: $showRename) {
            TextField("Title", text: $renameText)
            Button("Cancel", role: .cancel) { showRename = false }
            Button("Save") {
                if let id = chat.activeID { chat.rename(id, to: renameText) }
                showRename = false
            }
        }
        .confirmationDialog(
            "Delete this conversation?",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                showDeleteConfirm = false
                if let id = chat.activeID { chat.delete(id) }
            }
            Button("Cancel", role: .cancel) { showDeleteConfirm = false }
        } message: {
            Text("The conversation and its attachments will be deleted. You can undo from the toast.")
        }
        .sheet(isPresented: $showProjectTags) {
            if let id = chat.activeID {
                ProjectTagsSheet(chat: container.chat, conversationID: id)
            }
        }
        .navigationDestination(isPresented: $showWorkflow) {
            WorkflowSummaryPage(store: container.workflowStore, conversationID: chat.activeID)
        }
        .navigationDestination(isPresented: $showBackgroundTasks) {
            BackgroundTasksPage(chat: container.chat, store: container.agentRuns)
        }
        .navigationDestination(isPresented: $showFiles) { FilesPage() }
        .navigationDestination(isPresented: $showTerminal) { TerminalPage() }
        #if !os(macOS)
        .sheet(isPresented: $showSwitcher) {
            ModelSwitcherSheet(container: container, onOpenModels: onOpenModels)
        }
        #endif
        .sheet(isPresented: $showTools) {
            NavigationStack {
                ToolsView(settings: container.settings,
                          eventStore: container.toolEventStore,
                          locationProvider: container.toolLocationProvider)
            }
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 560)
            #endif
        }
        .sheet(isPresented: $showConversationSettings) {
            ConversationSettingsView(container: container)
        }
        .onAppear { chat.restoreConversationModelIfNeeded() }
        .task {
            await chat.recoverAgentRuns()
            guard let recoverable = chat.agentRuns?.recoverableRuns.first(where: {
                $0.conversationID == chat.activeID
            }) else { return }
            await chat.reopenAgentRun(recoverable)
        }
        .task(id: taskRefresh) {
            guard let taskRefresh, let refresh = chat.nativeWorkspace.refreshWorkspaceTaskTransfer else { return }
            while !Task.isCancelled {
                guard let interval = await refresh(taskRefresh.conversationID, taskRefresh.recordID) else { return }
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
        .task(id: taskPreviewRefresh) {
            let workspace = chat.nativeWorkspace
            guard let taskPreviewRefresh, let refresh = workspace.refreshWorkspaceTaskTransfer else { return }
            // Completed task text stays in memory. Recover it from the paired, verified run when revisiting the chat.
            for recordID in taskPreviewRefresh.recordIDs {
                guard !Task.isCancelled else { return }
                if workspace.taskPreview(recordID)?.response == nil,
                   await refresh(taskPreviewRefresh.conversationID, recordID) != nil { return }
            }
        }
        .onDisappear { container.suspendModel() }
    }

    private var taskRefresh: TaskRefresh? {
        let workspace = chat.nativeWorkspace
        guard scenePhase == .active, inlineWorkspaceTask == nil, workspace.online,
              let conversation = chat.activeConversation, let workspaceID = workspace.workspaceID,
              let record = workspace.workspaceTaskRecords(conversationID: conversation.id).first(where: { record in
                  record.workspaceOperation == nil && record.hasWorkspaceRun &&
                      (record.workspaceTaskOriginID ?? conversation.hostWorkspaceID) == workspaceID &&
                      record.workspaceStatusFinal != true && (record.isActive || record.state == .interrupted)
              }) else { return nil }
        return TaskRefresh(conversationID: conversation.id, recordID: record.id, host: workspace.resourceHostID)
    }

    private var taskPreviewRefresh: TaskPreviewRefresh? {
        let workspace = chat.nativeWorkspace
        guard scenePhase == .active, inlineWorkspaceTask == nil, workspace.online,
              let conversation = chat.activeConversation else { return nil }
        let ids = workspace.finalizedWorkspaceRunIDs(conversationID: conversation.id,
                                                   fallbackWorkspaceID: conversation.hostWorkspaceID)
        guard !ids.isEmpty else { return nil }
        return TaskPreviewRefresh(conversationID: conversation.id, recordIDs: ids, host: workspace.resourceHostID)
    }

    @ViewBuilder private var conversationSurface: some View {
        #if os(macOS)
        GeometryReader { geometry in
            let width = geometry.size.width
            let monitorWidth = chat.workspaceMode == .epsa && width >= 720 ? min(440, max(250, width / 3)) : 0
            let chatWidth = width - monitorWidth
            let workspaceFitsBesideChat = chatWidth >= 610
            HStack(spacing: 0) {
                let accessoryWidth = workspaceFitsBesideChat && macWorkspaceAccessory != nil
                    ? min(macWorkspaceIdealWidth, chatWidth - 300) : 0
                macThreadAndComposer(compact: chatWidth - accessoryWidth < 410,
                                     transferInSheet: monitorWidth == 0,
                                     accessoryOverlay: workspaceFitsBesideChat ? nil : macWorkspaceAccessory,
                                     accessoryWidth: min(macWorkspaceIdealWidth, max(175, chatWidth - 10)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if workspaceFitsBesideChat, let macWorkspaceAccessory {
                    Divider()
                    macWorkspaceAccessory.frame(width: accessoryWidth)
                }
                if monitorWidth > 0 {
                    Divider()
                    transferDetails(close: nil).frame(width: monitorWidth)
                }
            }
        }
        #else
        threadAndComposer(transferInSheet: true)
        #endif
    }

    private func transferDetails(close: (() -> Void)?) -> some View {
        ChatTransferDetails(conversation: chat.activeConversation, messageID: transferMessageID,
                            usesHost: chat.usesHost, workspace: chat.nativeWorkspace,
                            composerHostModel: chat.composerHostModel,
                            localModelName: chat.activeModel.map { ModelDisplayLabel.local($0.model, variant: $0.variant) },
                            close: close, resetScope: { transferMessageID = nil }, onShowMessage: openQuotedMessage)
    }

    #if os(macOS)
    private func macThreadAndComposer(compact: Bool, transferInSheet: Bool,
                                      accessoryOverlay: AnyView?, accessoryWidth: CGFloat) -> some View {
        // Keep live transfer status in the content tree. Varying its size in the window toolbar
        // can reenter AppKit's constraints pass while streaming or clearing composer focus.
        VStack(spacing: 0) {
            HStack(spacing: compact ? Theme.Space.sm : Theme.Space.md) {
                if chat.workspaceMode == .chat {
                    Text(chat.activeConversation?.messages.isEmpty == false ? chat.activeConversation?.displayTitle ?? "聊天" : "新聊天")
                        .font(.headline).lineLimit(1)
                } else if chat.workspaceMode == .work {
                    Label(chat.conversationCoding?.folderName ?? "工作区", systemImage: "folder")
                        .font(.headline).lineLimit(1)
                } else {
                    chatHeading(transferInSheet: transferInSheet)
                }
                Spacer(minLength: 0)
                if !compact {
                    HStack(spacing: Theme.Space.sm) {
                        historyButton(.back)
                        historyButton(.forward)
                    }
                    .buttonStyle(.borderless)
                    .labelStyle(.iconOnly)
                    Button(interfaceText("在此聊天中查找"), systemImage: "text.magnifyingglass", action: openFind)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(!canFind)
                        .help(interfaceText("在此聊天中查找（⌘F）"))
                        .accessibilityIdentifier("chat.find.open")
                    Button(interfaceText("搜索"), systemImage: "magnifyingglass", action: onOpenSearch)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .keyboardShortcut("f", modifiers: [.command, .shift])
                        .accessibilityIdentifier("chat.open-history-search")
                }
                if chat.workspaceMode == .epsa {
                    browserButton.buttonStyle(.borderless)
                    NativeCommandMenuButton(action: onOpenCommands)
                }
                conversationMenu(compact: compact).menuStyle(.borderlessButton)
            }
            .padding(.horizontal, compact ? Theme.Space.sm : Theme.Space.lg)
            .frame(height: 46)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat.mac-header")
            Divider()
            threadAndComposer(transferInSheet: transferInSheet)
                .overlay(alignment: .trailing) {
                    if let accessoryOverlay {
                        accessoryOverlay
                            .frame(width: accessoryWidth)
                            .frame(maxHeight: .infinity)
                            .background(Theme.bg)
                            .overlay(alignment: .leading) { Divider() }
                    }
                }
        }
    }
    #endif

    @ViewBuilder private var browserButton: some View {
        if let onOpenBrowser {
            Button(interfaceText("浏览器"), systemImage: "globe", action: onOpenBrowser)
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("chat.browser.open")
        }
    }

    private func threadAndComposer(transferInSheet: Bool) -> some View {
        // The composer's lift above the keyboard is OURS to compute, from the same primitive FlowDown
        // constrains against: UIKit's keyboardLayoutGuide. The reader reports the NET lift (0 at rest,
        // keyboard height minus the home-indicator inset when up), measured entirely in UIKit — SwiftUI's
        // own safeAreaInsets absorbs the keyboard into its bottom value while its avoidance does nothing,
        // which is both why this tree needed manual handling and why the subtraction must not use it.
        // Automatic avoidance stays OFF so nothing ever double-lifts.
        GeometryReader { geometry in
            // Give the task form room to scroll while keeping the conversation in the same column.
            let threadHeight = inlineWorkspaceTask.map { _ in
                if chat.activeConversation?.messages.isEmpty == false, geometry.size.height >= 430 {
                    return min(geometry.size.height * 0.23, 150)
                }
                return CGFloat.zero
            }
            VStack(spacing: 0) {
                chatTranscript(transferInSheet: transferInSheet)
                    .frame(height: threadHeight)
                    .clipped()
                    .accessibilityHidden(threadHeight == 0)
                if let inlineWorkspaceTask {
                    Divider()
                    inlineWorkspaceTask
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("chat.inline-workspace-task")
                }
            }
        }
            .safeAreaInset(edge: .bottom, spacing: 0) { composerArea }
            #if os(iOS)
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .background { KeyboardGuideReader(overlap: $keyboardOverlap) }
            #endif
    }

    private func chatTranscript(transferInSheet: Bool) -> some View {
        ChatThreadView(chat: container.chat,
                       displayMode: container.settings.thinkingDisplay,
                       isLoadingModel: container.models.switching,
                       loadingModelName: loadingModelName,
                       onOpenModels: onOpenModels,
                       onSwitchModel: openModelSwitcher,
                       onOpenBotProfile: openCurrentBotProfile,
                       agentRuns: container.agentRuns,
                       messageJump: messageJump ?? replyJump,
                       threadFind: threadFind,
                       onJumpHandled: { target in
                           if replyJump == target { replyJump = nil }
                           if messageJump == target { onJumpHandled(target) }
                       },
                       onInspectTransfer: { id in
                           transferMessageID = id
                           if transferInSheet { showTransfer = true }
                       },
                       onQuote: { location in
                           if chat.stageReply(to: location) {
                               closeFind()
                               replyFocusRequest += 1
                           }
                       },
                       onOpenQuote: openQuotedMessage,
                       showsWorkspaceReceipts: inlineWorkspaceTask == nil,
                       onReopenWorkspaceTask: onReopenWorkspaceTask)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                if showFind, let conversation = chat.activeConversation {
                    NativeChatFindBar(conversation: conversation, liveMessageID: chat.streamingMessageID,
                                      focusRequest: findFocusRequest,
                                      onUpdate: { threadFind = $0 }, onClose: closeFind)
                        .id(conversation.id)
                        .padding(Theme.Space.sm)
                }
            }
    }

    private var composerArea: some View {
        VStack(spacing: 0) {
            // The approval/question bar docks ABOVE the settings row: when it appears, the
            // effort/approval row and composer stay anchored to the bottom instead of being
            // pushed upward by the card.
            if let agentRuns = container.agentRuns,
               let activeID = container.chat.activeID
            {
                AgentDockedBar(store: agentRuns, conversationID: activeID)
            }
            if !chat.usesHost, !container.settings.unifiedSetup {
                ConversationModeBar(chat: container.chat)
            }
            Composer(chat: container.chat, models: container.models,
                     settings: container.settings,
                     // Online reasoning is per-conversation (the composer toggle persists a thread
                     // override, defaulting to the global Thinking default), so the control is
                     // available for both local and online models.
                     thinkingCapable: chat.isOnlineActive
                        || (chat.activeModel?.model.architecture.thinkingCapable ?? true),
                     isLoadingModel: container.models.switching,
                     onOpenModels: onOpenModels,
                     onSwitchModel: openModelSwitcher,
                     onRetryAgentRuntime: { Task { await container.retryAgentRuntime() } },
                     toolEventStore: container.toolEventStore,
                     toolLocationProvider: container.toolLocationProvider,
                     onOpenToolSettings: { showTools = true },
                     onOpenWorkspaceDraft: onOpenWorkspaceTask.map { open in
                         { draft in
                             showTransfer = false
                             open(draft)
                         }
                     },
                     focusRequest: replyFocusRequest,
                     panelPresented: workspacePanelPresented || showTransfer,
                     onOpenQuote: openQuotedMessage)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let browser = chat.browserAgent, browser.conversationID == chat.activeID {
                NativeBrowserActivity(browser: browser)
            } else if chat.hostBrowserConversationID == chat.activeID, !chat.hostBrowserFrames.isEmpty {
                NativeHostBrowserActivity(frames: chat.hostBrowserFrames, finished: !chat.isStreamingHere, onOpenBrowser: onOpenBrowser)
            }
        }
        .padding(.bottom, keyboardOverlap)
    }

    private func chatHeading(transferInSheet: Bool = true) -> some View {
                HStack(spacing: 8) {
                    if let conversation = chat.activeConversation, let botID = conversation.botID {
                        let bot = chat.nativeWorkspace.bot(for: conversation)
                        Button(action: toggleCurrentBotProfile) {
                            HStack(spacing: 5) {
                                NativeConversationBotAvatar(id: botID, bot: bot, chat: chat, size: 23, working: chat.isStreamingHere)
                                Text(bot?.name ?? conversation.botName ?? "Bot")
                                    .scaledFont(.subheadline, weight: .semibold).lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(botProfileExpanded ? interfaceText("已展开") : interfaceText("已折叠"))
                        .accessibilityHint(botProfileExpanded ? interfaceText("收起 Bot 资料与聊天记录") : interfaceText("打开 Bot 资料与聊天记录"))
                        .accessibilityIdentifier("chat.current-bot")
                    }
                    ChatTransferSummary(conversation: chat.activeConversation, workspace: chat.nativeWorkspace,
                                        open: {
                                            transferMessageID = nil
                                            if transferInSheet { showTransfer = true }
                                        })
                        .layoutPriority(1)
                }
    }

    private func conversationMenu(compact: Bool = false) -> some View {
                // The conversation overflow menu (spec §20): conversation actions, workspace pages,
                // and Settings, each opening its own page.
                Menu {
                    #if os(iOS)
                    Button(interfaceText("Monitor · 传输监测"), systemImage: "waveform.path.ecg") {
                        transferMessageID = nil
                        showTransfer = true
                    }
                    .accessibilityIdentifier("chat.monitor.open")
                    Button(interfaceText("在此聊天中查找"), systemImage: "text.magnifyingglass", action: openFind)
                        .disabled(!canFind)
                        .keyboardShortcut("f", modifiers: .command)
                        .accessibilityIdentifier("chat.find.open")
                    Button(chat.workspaceMode == .epsa ? interfaceText("搜索 Bot、聊天和消息") : interfaceText("搜索聊天和消息"), systemImage: "magnifyingglass", action: onOpenSearch)
                        .accessibilityIdentifier("chat.open-history-search")
                    Section {
                        historyButton(.back)
                        historyButton(.forward)
                    }
                    #endif
                    #if os(macOS)
                    if chat.workspaceMode != .epsa {
                        Button("传输监测", systemImage: "waveform.path.ecg") {
                            transferMessageID = nil
                            showTransfer = true
                        }
                    }
                    if compact {
                        Button(interfaceText("在此聊天中查找"), systemImage: "text.magnifyingglass", action: openFind)
                            .disabled(!canFind)
                        Button(chat.workspaceMode == .epsa ? interfaceText("搜索 Bot、聊天和消息") : interfaceText("搜索聊天和消息"), systemImage: "magnifyingglass", action: onOpenSearch)
                            .keyboardShortcut("f", modifiers: [.command, .shift])
                        Section {
                            historyButton(.back)
                            historyButton(.forward)
                        }
                    }
                    #endif
                    if chat.workspaceMode == .epsa, let onOpenWorkspaceTask,
                       chat.activeConversation?.botID != nil || chat.nativeWorkspace.supportsLocalTaskEngine {
                        Button(interfaceText("工作区任务"), systemImage: "play.circle") {
                            showTransfer = false
                            onOpenWorkspaceTask(nil)
                        }
                            .accessibilityIdentifier("chat.workspace-task")
                    }
                    if chat.activeConversation?.botID != nil {
                        Button(interfaceText("Bot 资料与聊天记录"), systemImage: "person.crop.circle", action: openCurrentBotProfile)
                    }
                    Section(interfaceText("对话")) {
                        Button {
                            renameText = chat.activeConversation?.displayTitle ?? ""
                            showRename = true
                        } label: {
                            Label(interfaceText("重命名"), systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            showDeleteConfirm = true
                        } label: {
                            Label(interfaceText("删除"), systemImage: "trash")
                        }
                        Button {
                            showProjectTags = true
                        } label: {
                            Label(interfaceText("添加项目标签"), systemImage: "tag")
                        }
                    }
                    if chat.workspaceMode == .epsa {
                        Section(interfaceText("工作区")) {
                            Button {
                                showWorkflow = true
                            } label: {
                                Label(interfaceText("工作流"), systemImage: "point.3.connected.trianglepath.dotted")
                            }
                            Button {
                                showBackgroundTasks = true
                            } label: {
                                Label(interfaceText("后台任务"), systemImage: "timer")
                            }
                            Button {
                                showFiles = true
                            } label: {
                                Label(interfaceText("文件"), systemImage: "folder")
                            }
                            Button {
                                showTerminal = true
                            } label: {
                                Label(interfaceText("终端"), systemImage: "terminal")
                            }
                        }
                    }
                    Section {
                        Button {
                            showConversationSettings = true
                        } label: {
                            Label(interfaceText("对话设置"), systemImage: "gearshape")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Conversation menu")
                .accessibilityIdentifier("chat.conversation-menu")
                    .keyboardShortcut(",", modifiers: .command)
    }

    private func openCurrentBotProfile() {
        if let target = NativeBotProfileTarget(chat.activeConversation) { onOpenBotProfile(target) }
    }

    private func toggleCurrentBotProfile() {
        if let target = NativeBotProfileTarget(chat.activeConversation) { (onToggleBotProfile ?? onOpenBotProfile)(target) }
    }

    private func openQuotedMessage(_ id: UUID) {
        guard let conversation = chat.activeConversation,
              conversation.messages.contains(where: { $0.id == id && $0.role != .system }) else {
            chat.showToast(Toast(interfaceText("原消息已不可用。")))
            return
        }
        closeFind()
        replyJump = .init(conversationID: conversation.id, messageID: id)
    }

    private func historyButton(_ direction: NativeChatNavigationDirection) -> some View {
        let goesBack = direction == .back
        let title = goesBack ? interfaceText("返回上一段聊天") : interfaceText("前往下一段聊天")
        let identifier = goesBack ? "chat.history.back" : "chat.history.forward"
        let button = Button(title, systemImage: goesBack ? "chevron.backward" : "chevron.forward") {
            _ = onMoveHistory(direction)
        }
        .disabled(!canMoveHistory(direction))
        #if os(macOS)
        return button.accessibilityIdentifier(identifier)
            .help(goesBack ? interfaceText("返回上一段聊天（⌘[）") : interfaceText("前往下一段聊天（⌘]）"))
        #else
        let shortcut: KeyEquivalent = goesBack ? "[" : "]"
        return button.keyboardShortcut(shortcut, modifiers: .command).accessibilityIdentifier(identifier)
        #endif
    }

    #if os(macOS)
    private func performShortcut(_ shortcut: NativeChatKeyboardShortcut) -> Bool {
        guard !container.isErasingData else { return false }
        switch shortcut {
        case .find:
            guard canFind else { return false }
            openFind()
            return true
        case .toggleSidebar:
            onToggleSidebar()
            return true
        case let .history(direction):
            return onMoveHistory(direction)
        case let .bot(selection):
            return onOpenBotShortcut(selection)
        }
    }
    #endif

    private var canFind: Bool { chat.activeConversation?.messages.isEmpty == false }

    private func openFind() {
        guard canFind else { return }
        showFind = true
        findFocusRequest += 1
    }

    private func closeFind() {
        showFind = false
        threadFind = nil
    }
}
