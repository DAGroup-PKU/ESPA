// SPDX-License-Identifier: MIT

import SwiftUI
import AppUI

extension AppearanceMode {
    /// The SwiftUI scheme to force (nil = follow the system).
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

/// Native conversation navigation shared by the compact drawer and the desktop sidebar.
public struct RootView: View {
    @Bindable var container: AppContainer
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var inheritedLinkAction
    @State private var chatWindowID = UUID()
    @State private var section: AppSection
    @State private var drawerPresented = false
    @State private var botPanel: NativeBotProfileTarget?
    @State private var messageJump: NativeChatMessageLocation?
    @State private var chatHistory = NativeChatNavigationHistory()
    @State private var searchFocusRequest = 0
    @State private var commandsPresented = false
    @State private var selectedCommand: NativeCommandDestination?
    @State private var commandBotEditor: NativeBotEditorTarget?
    @State private var commandWorkbench: NativeBotWorkbenchRequest?
    @State private var chatWorkbench: NativeBotWorkbenchRequest?
    @State private var skillsPresented = false
    #if os(macOS)
    @AppStorage("espa2.workspace.v3") private var modern = true
    @State private var didOpenModelSetup = false
    @State private var historyPresented = false
    @State private var agentPresented = false
    @State private var agentPage: MacAgentPanel.Page = .overview
    #endif
    private let workspaceControls: AnyView?
    #if os(macOS)
    @Environment(\.macModelViews) private var macModelViews
    @Environment(\.macChatViews) private var macChatViews
    #endif
    private let botWorkbenchContent: ((NativeBotWorkbenchRequest, (() -> Void)?) -> AnyView)?
    private let onOpenWorkbench: (() -> Void)?
    private let onOpenBrowser: (() -> Void)?
    private let chatLinkAction: OpenURLAction?
    private let chatObscured: Bool
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSize
    @State private var pendingBotPanel: NativeBotProfileTarget?
    @State private var pendingProfileTask: NativeBotWorkbenchRequest?
    #endif

    public init(container: AppContainer, initialSection: AppSection = .chat, workspaceControls: AnyView? = nil,
                botWorkbenchContent: ((NativeBotWorkbenchRequest, (() -> Void)?) -> AnyView)? = nil,
                onOpenWorkbench: (() -> Void)? = nil, onOpenBrowser: (() -> Void)? = nil,
                chatLinkAction: OpenURLAction? = nil, chatObscured: Bool = false) {
        self.container = container
        self.workspaceControls = workspaceControls
        self.botWorkbenchContent = botWorkbenchContent
        self.onOpenWorkbench = onOpenWorkbench
        self.onOpenBrowser = onOpenBrowser
        self.chatLinkAction = chatLinkAction
        self.chatObscured = chatObscured
        _section = State(initialValue: initialSection)
    }

    @ViewBuilder public var body: some View {
        #if DEBUG && !os(macOS)
        if ProcessInfo.processInfo.environment["MOBILELLM_APPROVAL_ACCESSIBILITY_FIXTURE"] == "1" {
            ApprovalAccessibilityFixtureView()
        } else { shell }
        #else
        shell
        #endif
    }

    private var shell: some View {
        adaptiveShell
            .disabled(container.isErasingData)
            .tint(Theme.accent)
            .background(Theme.bg)
            #if os(macOS)
            .environment(\.interfaceScale, CGFloat(container.settings.interfaceScale))
            .font(.system(size: max(8, (13 * CGFloat(container.settings.interfaceScale)).rounded())))
            .background { macChatViews?.zoomShortcuts(perform: performZoom) }
            #endif
            .preferredColorScheme(container.settings.appearance.colorScheme)
            .bannerHost(container.chat)
            .task {
                await container.bootstrap()
                await container.chat.recoverAgentRuns()
            }
            .task(id: container.chat.replyNotifications.openRequest) {
                guard let route = container.chat.replyNotifications.openRequest else { return }
                await container.bootstrap()
                guard !Task.isCancelled, container.chat.replyNotifications.takeOpenRequest(route),
                      let location = container.chat.openBotReplyNotification(route) else { return }
                botPanel = nil
                commandWorkbench = nil
                chatWorkbench = nil
                #if os(iOS)
                pendingBotPanel = nil
                pendingProfileTask = nil
                #endif
                openSelectedChat(jump: location)
            }
            .onChange(of: container.navigationRequest) { _, request in
                guard let request else { return }
                open(request)
                container.navigationRequest = nil
            }
            .onChange(of: container.chat.activeID, initial: true) { _, id in
                if let chatWorkbench, chatWorkbench.conversationID != id { self.chatWorkbench = nil }
                if let id { chatHistory.record(id) }
                if chatVisible { container.chat.readActiveChatIfVisible() }
            }
            .onChange(of: chatVisible, initial: true) { _, visible in
                container.chat.setChatVisible(visible, windowID: chatWindowID)
            }
            .onDisappear { container.chat.setChatVisible(false, windowID: chatWindowID) }
            .sheet(isPresented: $container.switcherRequested) {
                #if os(macOS)
                if let macModelViews, container.settings.unifiedSetup {
                    macModelViews.switcher(onOpenModels: { open(.models) })
                } else {
                    Text(interfaceText("当前环境不支持 Mac 模型管理。")).padding()
                }
                #else
                ModelSwitcherSheet(container: container, onOpenModels: { open(.models) })
                #endif
            }
            .sheet(isPresented: $commandsPresented, onDismiss: performCommand) {
                NativeCommandMenu(chat: container.chat, scope: .commands(appearance: container.settings.appearance,
                    allowsWorkbench: onOpenWorkbench != nil, allowsBotWorkbench: botWorkbenchContent != nil)) { command in
                    selectedCommand = command
                    commandsPresented = false
                }
            }
            .sheet(item: $commandBotEditor) { target in
                NativeBotEditor(workspace: container.nativeWorkspace, target: target) { bot in
                    if let workspaceID = target.workspaceID,
                       container.chat.openBot(bot, workspaceID: workspaceID) != nil {
                        openSelectedChat()
                    }
                }
            }
            #if os(macOS)
            .onChange(of: container.nativeWorkspace.modelSetupRequired, initial: true) { _, required in
                guard required, !didOpenModelSetup else { return }
                didOpenModelSetup = true
                open(.models)
            }
            .onChange(of: container.chat.workspaceMode) { _, _ in
                commandWorkbench = nil
                chatWorkbench = nil
                botPanel = nil
                commandsPresented = false
                agentPresented = false
                chatHistory = NativeChatNavigationHistory()
                if let id = container.chat.activeID { chatHistory.record(id) }
            }
            .onChange(of: container.nativeWorkspace.agentReviewRunID) { _, id in
                if id != nil, container.chat.workspaceMode == .epsa {
                    agentPage = .activity
                    agentPresented = true
                }
            }
            .sheet(isPresented: $historyPresented) { MacHistoryImport(chat: container.chat) }
            .sheet(isPresented: $agentPresented, onDismiss: { agentPage = .overview }) {
                MacAgentPanel(chat: container.chat, settings: container.settings, page: agentPage)
            }
            #endif
            .sheet(isPresented: $skillsPresented) {
                NavigationStack { SkillsView(store: container.skills) }
                #if os(macOS)
                .frame(minWidth: 520, minHeight: 560)
                #endif
            }
            #if os(iOS)
            .sheet(item: $commandWorkbench) { request in
                if let botWorkbenchContent { botWorkbenchContent(request, nil) }
            }
            .sheet(item: $botPanel, onDismiss: {
                guard let request = pendingProfileTask else { return }
                pendingProfileTask = nil
                showBotWorkbench(request)
            }) { target in
                NativeBotProfileView(chat: container.chat, target: target, onClose: { botPanel = nil },
                                     onSelect: { _ in
                                         botPanel = nil
                                         openSelectedChat()
                                     }, workbenchContent: profileWorkbenchContent,
                                     onOpenWorkspaceTask: { request in
                                         pendingProfileTask = request
                                         botPanel = nil
                                     })
                    .bannerHost(container.chat)
            }
            #endif
    }

    private var chatVisible: Bool {
        #if os(macOS)
        if agentPresented { return false }
        #endif
        guard scenePhase == .active, section == .chat, !chatObscured,
              !drawerPresented, !commandsPresented, !container.switcherRequested,
              commandBotEditor == nil, !skillsPresented else { return false }
        #if os(iOS)
        return botPanel == nil && commandWorkbench == nil
        #else
        return true
        #endif
    }

    @ViewBuilder private var adaptiveShell: some View {
        #if os(iOS)
        if horizontalSize == .compact {
            NavigationStack {
                detail
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button(interfaceText("侧栏"), systemImage: "sidebar.left") { drawerPresented = true }
                                .accessibilityIdentifier("chat.sidebar")
                        }
                    }
            }
            .sheet(isPresented: $drawerPresented, onDismiss: {
                searchFocusRequest = 0
                if let pendingBotPanel {
                    botPanel = pendingBotPanel
                    self.pendingBotPanel = nil
                }
            }) {
                NavigationStack {
                    sidebar
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Image("ESPAWordmark", bundle: .main)
                                    .renderingMode(.original)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 82, height: 34)
                                    .accessibilityLabel("ESPA")
                                    .accessibilityAddTraits(.isHeader)
                                    .accessibilityIdentifier("chat.sidebar.wordmark")
                            }
                            ToolbarItem(placement: .confirmationAction) { Button(interfaceText("完成")) { drawerPresented = false } }
                        }
                }
                .bannerHost(container.chat)
                .presentationDragIndicator(.visible)
            }
        } else { splitShell }
        #else
        splitShell
        #endif
    }

    private var splitShell: some View {
        NavigationSplitView(columnVisibility: splitColumns) {
            sidebar.navigationSplitViewColumnWidth(min: 230, ideal: 265, max: 380)
        } detail: {
            HStack(spacing: 0) {
                if container.settings.botSidebarMinimized {
                    avatarSidebar
                    Divider()
                }
                NavigationStack { detail }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var macWorkspaceAccessory: AnyView? {
        #if os(macOS)
        if let request = commandWorkbench, let botWorkbenchContent {
            return AnyView(botWorkbenchContent(request, { commandWorkbench = nil }).id(request.id))
        }
        if let botPanel {
            return AnyView(NativeBotProfileView(chat: container.chat, target: botPanel, onClose: { self.botPanel = nil },
                onSelect: { _ in openSelectedChat() }, workbenchContent: profileWorkbenchContent,
                onOpenWorkbench: showBotWorkbench, onOpenWorkspaceTask: showBotWorkbench).id(botPanel.id))
        }
        #endif
        return nil
    }

    private var inlineWorkspaceTask: AnyView? {
        guard let request = chatWorkbench, request.conversationID == container.chat.activeID,
              let botWorkbenchContent else { return nil }
        return AnyView(botWorkbenchContent(request, { chatWorkbench = nil }).id(request.id))
    }

    private var profileWorkbenchContent: ((NativeBotWorkbenchRequest) -> AnyView)? {
        botWorkbenchContent.map { content in { content($0, nil) } }
    }

    private var splitColumns: Binding<NavigationSplitViewVisibility> {
        Binding {
            container.settings.botSidebarMinimized ? .detailOnly : .all
        } set: { visibility in
            guard visibility == .detailOnly || visibility == .all else { return }
            let minimized = visibility == .detailOnly
            if container.settings.botSidebarMinimized != minimized {
                container.settings.botSidebarMinimized = minimized
            }
        }
    }

    private func open(_ next: AppSection) {
        drawerPresented = false
        if next != .chat {
            botPanel = nil
            commandWorkbench = nil
            chatWorkbench = nil
            messageJump = nil
        }
        section = next
    }

    private func openBotPanel(_ target: NativeBotProfileTarget) {
        commandWorkbench = nil
        #if os(iOS)
        if drawerPresented {
            pendingBotPanel = target
            drawerPresented = false
            return
        }
        #endif
        botPanel = target
    }

    private func toggleBotPanel(_ target: NativeBotProfileTarget) {
        if commandWorkbench != nil { openBotPanel(target) }
        else if botPanel?.id == target.id { botPanel = nil }
        else { openBotPanel(target) }
    }

    private func openSelectedChat(jump: NativeChatMessageLocation? = nil) {
        if let id = container.chat.activeID { chatHistory.record(id) }
        messageJump = jump
        if let request = commandWorkbench {
            let selected = container.chat.activeConversation
            if (selected?.hostWorkspaceID != request.workspaceID || selected?.botID != request.botID)
                || (request.conversationID != nil && selected?.id != request.conversationID) {
                commandWorkbench = nil
            }
        }
        #if os(macOS)
        if botPanel != nil { botPanel = NativeBotProfileTarget(container.chat.activeConversation) }
        #endif
        open(.chat)
    }

    private func showBotWorkbench(_ request: NativeBotWorkbenchRequest) {
        guard botWorkbenchContent != nil,
              container.nativeWorkspace.canOpenWorkbench(botID: request.botID, workspaceID: request.workspaceID) else {
            container.chat.showToast(Toast(interfaceText("这个 Bot 的工作区当前不可用。")))
            return
        }
        guard request.panel == .workspaceTask else {
            commandWorkbench = request
            return
        }
        let chat = container.chat
        let conversationID: UUID
        if let requestedID = request.conversationID {
            guard chat.activeID == requestedID else { return }
            conversationID = requestedID
        } else {
            guard let bot = container.nativeWorkspace.bots.first(where: { $0.id == request.botID }),
                  let conversation = chat.openBot(bot, workspaceID: request.workspaceID) else { return }
            conversationID = conversation.id
        }
        botPanel = nil
        commandWorkbench = nil
        openSelectedChat()
        chatWorkbench = NativeBotWorkbenchRequest(workspaceID: request.workspaceID, botID: request.botID,
            panel: .workspaceTask, conversationID: conversationID, composerDraft: request.composerDraft,
            recoverAccountRoute: request.recoverAccountRoute, taskRecordID: request.taskRecordID)
    }

    private func reopenWorkspaceTask(_ record: ChatTransferRecord) {
        guard let conversation = container.chat.activeConversation,
              let workspaceID = record.workspaceTaskOriginID ?? conversation.hostWorkspaceID,
              let botID = record.workspaceTaskBotID ?? conversation.botID,
              container.nativeWorkspace.workspaceTaskRecords(conversationID: conversation.id).contains(where: { $0.id == record.id })
        else { return }
        showBotWorkbench(.init(workspaceID: workspaceID, botID: botID, panel: .workspaceTask,
                              conversationID: conversation.id, recoverAccountRoute: record.workspaceTaskBotID != nil,
                              taskRecordID: record.id))
    }

    private var openWorkspaceTask: ((NativeWorkbenchComposerDraft?) -> Void)? {
        let workspace = container.nativeWorkspace
        guard botWorkbenchContent != nil, let workspaceID = workspace.workspaceID else { return nil }
        let selected = container.chat.activeConversation
        let linked = workspace.bots.filter { workspace.canOpenWorkbench(botID: $0.id, workspaceID: workspaceID) }
        let selectedBot = linked.first { $0.id == selected?.botID && selected?.hostWorkspaceID == workspaceID }
        guard selected?.botID == nil || selectedBot != nil else { return nil }
        guard let bot = selectedBot ?? linked.first(where: \.pinned) ?? linked.first else { return nil }
        return { draft in
            guard container.chat.activeID == selected?.id,
                  selectedBot != nil || draft?.accountTask != nil || workspace.supportsLocalTaskEngine,
                  let conversation = selected ?? container.chat.newConversation() else { return }
            showBotWorkbench(NativeBotWorkbenchRequest(workspaceID: workspaceID, botID: bot.id,
                                                       panel: .workspaceTask, conversationID: conversation.id,
                                                       composerDraft: draft))
        }
    }

    private func conversationExists(_ id: UUID) -> Bool { container.chat.conversation(id: id)?.resolvedMode == container.chat.workspaceMode }

    private func canMoveHistory(_ direction: NativeChatNavigationDirection) -> Bool {
        chatHistory.canMove(direction, from: container.chat.activeID, available: conversationExists)
    }

    @discardableResult
    private func moveHistory(_ direction: NativeChatNavigationDirection) -> Bool {
        let chat = container.chat
        var updatedHistory = chatHistory
        guard !container.isErasingData,
              let id = updatedHistory.move(direction, from: chat.activeID, available: conversationExists) else {
            return false
        }
        chat.select(id)
        guard chat.activeID == id else { return false }
        chatHistory = updatedHistory
        openSelectedChat()
        return true
    }

    #if os(macOS)
    private func performZoom(_ action: MacInterfaceZoomAction) {
        let changed: Bool
        switch action {
        case .zoomIn: changed = container.settings.zoomIn()
        case .zoomOut: changed = container.settings.zoomOut()
        case .reset: changed = container.settings.resetZoom()
        }
        if changed {
            container.chat.showToast(Toast(interfaceText("界面缩放 \(container.settings.interfaceScalePercent)%"), autoDismiss: 1.5))
        }
    }
    #endif

    private func openBotShortcut(_ shortcut: NativeChatKeyboardShortcut.BotSelection) -> Bool {
        guard container.chat.workspaceMode == .epsa else { return false }
        let chat = container.chat
        let workspace = container.nativeWorkspace
        guard !container.isErasingData, let workspaceID = workspace.workspaceID else { return false }
        let roster = workspace.visibleBotGroups(at: Date()).flatMap(\.bots)
        guard !roster.isEmpty else { return false }
        let index: Int
        switch shortcut {
        case let .index(requested):
            index = requested
        case let .cycle(direction):
            let current = chat.activeConversation.flatMap(workspace.bot(for:))
            if let position = roster.firstIndex(where: { $0.id == current?.id }) {
                index = (position + direction.rawValue + roster.count) % roster.count
            } else {
                index = direction == .forward ? 0 : roster.count - 1
            }
        }
        guard roster.indices.contains(index), chat.openBot(roster[index], workspaceID: workspaceID) != nil else {
            return false
        }
        openSelectedChat()
        return true
    }

    private func openSearch() {
        container.settings.botSidebarActivity = false
        searchFocusRequest += 1
        #if os(iOS)
        if horizontalSize == .compact {
            drawerPresented = true
            return
        }
        #endif
        container.settings.botSidebarMinimized = false
    }

    private func toggleBotSidebar() {
        container.settings.botSidebarMinimized.toggle()
    }

    private func performCommand() {
        guard container.chat.workspaceMode == .epsa, let command = selectedCommand else { return }
        selectedCommand = nil
        let chat = container.chat
        let workspace = container.nativeWorkspace
        switch command {
        case let .bot(workspaceID, id):
            if workspace.workspaceID == workspaceID,
               let bot = workspace.bots.first(where: { $0.id == id }),
               chat.openBot(bot, workspaceID: workspaceID) != nil {
                openSelectedChat()
            } else { chat.showToast(Toast(interfaceText("这个 Bot 已不可用。"))) }
        case let .chat(id):
            chat.select(id)
            if chat.activeID == id { openSelectedChat() }
        case .newChat:
            if chat.newConversation() != nil { openSelectedChat() }
        case let .newBot(workspaceID):
            if workspace.workspaceID == workspaceID, workspace.manageBot != nil {
                commandBotEditor = .init(workspaceID: workspaceID)
            } else { chat.showToast(Toast(interfaceText("当前工作区无法新建 Bot。"))) }
        case .historySearch:
            openSearch()
        case .models:
            open(.models)
        case .settings:
            open(.settings)
        case .skills:
            #if os(macOS)
            if container.nativeWorkspace.manageAgent != nil {
                agentPage = .skills
                agentPresented = true
                return
            }
            #endif
            skillsPresented = true
        case .workbench:
            onOpenWorkbench?()
        case let .botWorkbench(request):
            showBotWorkbench(request)
        case let .appearance(mode):
            container.settings.appearance = mode
        }
    }

    private func openCommands() { if container.chat.workspaceMode == .epsa { commandsPresented = true } }

    private func openSearchMessage(_ target: NativeChatMessageLocation) {
        let chat = container.chat
        guard chat.conversation(id: target.conversationID)?.messages.contains(where: {
            $0.id == target.messageID && $0.role != .system
        }) == true else {
            chat.showToast(Toast(interfaceText("这条消息已不可用。")))
            return
        }
        chat.select(target.conversationID)
        guard chat.activeID == target.conversationID else { return }
        openSelectedChat(jump: target)
    }

    private func showActivity() {
        container.settings.botSidebarActivity = true
        container.settings.botSidebarMinimized = false
    }

    private func openActivity(_ row: NativeChatActivity.Row) {
        let chat = container.chat
        guard let conversation = chat.conversation(id: row.conversationID) else {
            chat.showToast(Toast(interfaceText("这段聊天已不可用。")))
            return
        }
        let jump = row.messageID.flatMap { id -> NativeChatMessageLocation? in
            guard conversation.messages.contains(where: { $0.id == id && $0.role != .system }) else { return nil }
            return NativeChatMessageLocation(conversationID: conversation.id, messageID: id)
        }
        chat.select(conversation.id)
        guard chat.activeID == conversation.id else { return }
        openSelectedChat(jump: jump)
        if let runID = row.recoverableRunID,
           let recoverable = container.agentRuns?.recoverableRuns.first(where: {
               $0.conversationID == conversation.id && $0.runID == runID
           }) {
            Task { @MainActor in
                guard chat.activeID == conversation.id else { return }
                await chat.reopenAgentRun(recoverable)
            }
        }
    }

    private func selectMode(_ mode: ESPAMode) {
        container.chat.switchMode(mode)
        guard container.chat.workspaceMode == mode else { return }
        container.settings.botSidebarMinimized = false
        container.settings.botSidebarActivity = false
        openSelectedChat()
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            #if os(macOS)
            if modern {
                WorkspaceNavigation(store: container.chat, selectMode: selectMode, modelsSelected: section == .models,
                    chat: { open(.chat) }, models: { open(.models) }, agent: { agentPresented = true },
                    history: { historyPresented = true }, useClassic: { modern = false })
            } else {
                WorkspaceModePicker(store: container.chat, select: selectMode).padding(.horizontal).padding(.top, 10)
                Button(interfaceText("启用新版布局"), systemImage: "sidebar.left") { modern = true }
                    .buttonStyle(.borderless).padding(.horizontal).padding(.top, 10)
            }
            #endif
            if container.chat.workspaceMode == .epsa && container.settings.botSidebarActivity {
                NativeChatActivityView(chat: container.chat, agentRuns: container.agentRuns,
                    onClose: { container.settings.botSidebarActivity = false }, onOpen: openActivity)
            } else {
                ConversationListView(chat: container.chat, showsActiveSelection: section == .chat,
                    onSelect: { _ in openSelectedChat() }, onOpenBotProfile: openBotPanel, onOpenMessage: openSearchMessage,
                    onOpenActivity: container.chat.workspaceMode == .epsa ? showActivity : nil, searchFocusRequest: searchFocusRequest, agentRuns: container.agentRuns)
            }
            Divider()
            HStack {
                Button { open(.settings) } label: { Label(interfaceText("设置"), systemImage: "gearshape") }
                    .accessibilityIdentifier("sidebar-navigation-settings")
                Spacer()
                if container.chat.workspaceMode == .epsa { workspaceControls }
            }
            .buttonStyle(.borderless)
            .padding()
        }
    }

    private var avatarSidebar: some View {
        VStack(spacing: Theme.Space.xs) {
            #if os(macOS)
            WorkspaceModePicker(store: container.chat, select: selectMode, compact: true)
            #endif
            railButton(interfaceText("展开侧栏"), icon: "sidebar.left", id: "expand", action: toggleBotSidebar)
            railButton(interfaceText("新聊天"), icon: "square.and.pencil", id: "new") {
                if container.chat.newConversation() != nil { openSelectedChat() }
            }
            railButton(container.chat.workspaceMode == .epsa ? interfaceText("搜索 Bot、聊天和消息") : interfaceText("搜索聊天和消息"), icon: "magnifyingglass", id: "search", action: openSearch)
            if container.chat.workspaceMode == .epsa { NativeChatActivityButton(action: showActivity) }
            #if os(macOS)
            if modern {
                railButton(interfaceText("模型中心"), icon: "cpu", id: "models") { open(.models) }
                if container.chat.workspaceMode == .epsa {
                    railButton("Agent", icon: "shield.lefthalf.filled", id: "agent") { agentPresented = true }
                }
            }
            #endif
            Divider().padding(.horizontal, Theme.Space.sm)
            ConversationListView(chat: container.chat, showsActiveSelection: section == .chat,
                onSelect: { _ in openSelectedChat() }, onOpenBotProfile: openBotPanel,
                onOpenMessage: openSearchMessage, avatarOnly: true)
            Divider().padding(.horizontal, Theme.Space.sm)
            railButton(interfaceText("设置"), icon: "gearshape", id: "settings") { open(.settings) }
        }
        .padding(.vertical, Theme.Space.xs)
        .frame(width: 62)
        .frame(maxHeight: .infinity)
        .background(Theme.bg)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(interfaceText("Bot 头像栏"))
    }

    private func railButton(_ title: String, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 46, height: 38)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(title)
        .accessibilityIdentifier("chat.avatar-rail." + id)
    }

    @ViewBuilder private var detail: some View {
        switch section {
        case .chat:
            ChatDetailView(container: container, onOpenModels: { open(.models) }, onOpenBotProfile: openBotPanel,
                           onOpenWorkspaceTask: openWorkspaceTask, onReopenWorkspaceTask: reopenWorkspaceTask,
                           workspacePanelPresented: commandWorkbench != nil || botPanel != nil || chatWorkbench != nil,
                           macWorkspaceAccessory: macWorkspaceAccessory,
                           inlineWorkspaceTask: inlineWorkspaceTask,
                           macWorkspaceIdealWidth: commandWorkbench == nil ? 306 : 424,
                           onToggleBotProfile: toggleBotPanel, botProfileExpanded: botPanel?.contains(container.chat.activeConversation) == true,
                           onOpenSearch: openSearch, onOpenCommands: openCommands, onOpenBrowser: container.chat.workspaceMode == .epsa ? onOpenBrowser : nil,
                           canMoveHistory: canMoveHistory,
                           onMoveHistory: moveHistory, onOpenBotShortcut: openBotShortcut,
                           onToggleSidebar: toggleBotSidebar, messageJump: messageJump,
                           onJumpHandled: { target in
                               if messageJump == target { messageJump = nil }
                           })
                .environment(\.openURL, chatLinkAction ?? inheritedLinkAction)
        case .models:
            Group {
                #if os(macOS)
                if let macModelViews, container.settings.unifiedSetup {
                    macModelViews.management()
                } else {
                    Text(interfaceText("当前环境不支持 Mac 模型管理。"))
                }
                #else
                ModelManagementView(container: container)
                #endif
            }
            .navigationTitle(interfaceText("模型管理"))
            .toolbar { workspaceToolbar }
        case .settings:
            SettingsView(container: container).navigationTitle(interfaceText("设置"))
                .toolbar { workspaceToolbar }
        }
    }

    @ToolbarContentBuilder private var workspaceToolbar: some ToolbarContent {
        ToolbarItemGroup {
            if container.chat.workspaceMode == .epsa { NativeCommandMenuButton(action: openCommands) }
            Button(interfaceText("返回聊天")) { open(.chat) }
        }
    }
}

#if DEBUG
#Preview("Root") { RootView(container: AppContainer.preview()) }
#endif
