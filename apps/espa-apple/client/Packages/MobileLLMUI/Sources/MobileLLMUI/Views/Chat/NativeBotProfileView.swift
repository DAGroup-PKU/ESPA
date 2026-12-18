// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import SwiftUI
import AppUI
import UniformTypeIdentifiers

struct NativeBotProfileTarget: Identifiable, Sendable {
    let botID: String
    let workspaceID: String
    let name: String

    var id: [String] { [workspaceID, botID] }

    init(botID: String, workspaceID: String, name: String) {
        self.botID = botID
        self.workspaceID = workspaceID
        self.name = name
    }

    init?(_ conversation: Conversation?) {
        guard let conversation, let botID = conversation.botID, let workspaceID = conversation.hostWorkspaceID else { return nil }
        self.init(botID: botID, workspaceID: workspaceID, name: conversation.botName ?? "Bot")
    }

    func contains(_ conversation: Conversation?) -> Bool {
        conversation?.botID == botID && conversation?.hostWorkspaceID == workspaceID
    }

    @MainActor func resolve(in workspace: NativeChatWorkspace) -> NativeChatBot? {
        guard workspace.workspaceID == workspaceID else { return nil }
        return workspace.bots.first { $0.id == botID }
    }

    @MainActor func selectModel(_ model: NativeHostModel, conversationID: UUID, in chat: ChatStore) {
        guard chat.activeID == conversationID, contains(chat.activeConversation),
              resolve(in: chat.nativeWorkspace)?.archived == false else { return }
        chat.selectHostModel(model)
    }
}

struct NativeBotProfileView: View {
    let chat: ChatStore
    let target: NativeBotProfileTarget
    let onClose: () -> Void
    let onSelect: (UUID) -> Void
    var workbenchContent: ((NativeBotWorkbenchRequest) -> AnyView)?
    var onOpenWorkbench: ((NativeBotWorkbenchRequest) -> Void)?
    var onOpenWorkspaceTask: ((NativeBotWorkbenchRequest) -> Void)?
    @State private var tab: Tab = .history
    @State private var workspacePanel: NativeBotWorkbenchRequest?
    @State private var botEditor: NativeBotEditorTarget?
    @State private var requestingNotifications = false
    @State private var historyRemoval: BotHistoryRemoval?
    @State private var exportTask: Task<Void, Never>?
    @State private var historyExport: BotHistoryExport?
    @State private var showingHistorySave = false
    @State private var pickingWorkspaceLink = false
    @State private var workspaceLinkCandidates: [NativeWorkbenchLinkCandidate]?
    @State private var workspaceLinkCandidatesError: String?
    @State private var workspaceLinkChoice: WorkspaceLinkChoice?
    @State private var activatingWorkspace = false
    @State private var workspaceActivationError: String?

    private enum Tab: String, CaseIterable {
        case history = "聊天记录"
        case computer = "电脑"
        case routines = "例程"
        case advanced = "高级"

        var title: String {
            switch self {
            case .history: interfaceText("聊天记录")
            case .computer: interfaceText("电脑")
            case .routines: interfaceText("例程")
            case .advanced: interfaceText("高级")
            }
        }
    }

    private enum WorkspaceLinkChoice {
        case new
        case existing(NativeWorkbenchLinkCandidate)

        var candidateID: String? {
            if case .existing(let candidate) = self { return candidate.id }
            return nil
        }
    }

    private var workspace: NativeChatWorkspace { chat.nativeWorkspace }
    private var bot: NativeChatBot? { target.resolve(in: workspace) }
    private var online: Bool { bot != nil && workspace.online }
    private var canActivateWorkspace: Bool {
        workbenchContent != nil && online && workspace.activateWorkbench != nil &&
            bot?.archived == false && bot?.workbenchLinked == false
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(interfaceText("Bot 工作区")).scaledFont(.subheadline, weight: .semibold)
                Spacer()
                if let bot, !bot.archived { profileActions }
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .frame(width: 40, height: 44)
                        .contentShape(Rectangle())
                }
                    .buttonStyle(.plain)
                    .accessibilityLabel(interfaceText("关闭 Bot 工作区"))
                    .accessibilityIdentifier("chat.bot-profile.close")
            }
            .padding(.horizontal, Theme.Space.md)
            .frame(height: 44)
            Divider()
            profileHeader
            Picker(interfaceText("Bot 工作区"), selection: $tab) {
                ForEach(Tab.allCases.filter { workbenchContent != nil || $0 != .routines }, id: \.self) {
                    item in Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("chat.bot-profile.tabs")
            .padding([.horizontal, .bottom], Theme.Space.md)
            Divider()
            switch tab {
            case .history: historyTab
            case .computer: computerTab
            case .routines: linkedPanel(.routines)
            case .advanced: advancedTab
            }
        }
        .background(Theme.surface)
        .confirmBotHistoryRemoval($historyRemoval, chat: chat)
        .fileExporter(isPresented: $showingHistorySave, document: historyExport.map(BotHistoryDocument.init), contentTypes: [.json],
                      defaultFilename: historyExport?.filename) { result in
            historyExport = nil
            switch result {
            case .success:
                chat.showToast(Toast(interfaceText("本机聊天记录已导出"), kind: .success))
            case .failure:
                chat.showToast(Toast(interfaceText("未能保存聊天记录。"), kind: .error))
            }
        } onCancellation: {
            historyExport = nil
        }
        .onDisappear { exportTask?.cancel() }
        .sheet(item: $workspacePanel) { request in
            if let workbenchContent { workbenchContent(request) }
        }
        .sheet(item: $botEditor) { target in
            NativeBotEditor(workspace: workspace, target: target)
        }
        .sheet(isPresented: $pickingWorkspaceLink) { workspaceLinkPicker }
    }

    private var profileActions: some View {
        Menu {
            Button(interfaceText("新建 Bot 聊天"), systemImage: "square.and.pencil", action: startNewChat)
            NativeBotAttentionActions(chat: chat, target: target)
            if canEdit { Button(interfaceText("编辑 Bot"), systemImage: "pencil", action: editBot) }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        #if os(macOS)
        .menuIndicator(.hidden).fixedSize()
        #endif
        .accessibilityLabel(interfaceText("Bot 操作"))
        .accessibilityIdentifier("chat.bot-profile.actions")
    }

    private var profileHeader: some View {
        VStack(spacing: Theme.Space.xs) {
            if canEdit {
                Button(action: editBot) { profileAvatar }
                    .buttonStyle(.plain)
                    .help(interfaceText("编辑 Bot 头像"))
                    .accessibilityLabel(interfaceText("编辑 Bot 头像"))
                    .accessibilityIdentifier("chat.bot-profile.avatar")
            } else {
                profileAvatar
            }
            HStack(spacing: Theme.Space.xs) {
                Text(bot?.name ?? target.name).scaledFont(.title3, weight: .semibold).lineLimit(2)
                if bot?.pinned == true, bot?.archived == false {
                    Image(systemName: "pin.fill")
                        .scaledFont(.caption)
                        .foregroundStyle(Theme.accent)
                        .accessibilityLabel(interfaceText("已置顶"))
                }
            }
            Text(bot?.archived == true ? interfaceText("已归档") : bot == nil ? interfaceText("当前工作区未连接此 Bot") : online ? interfaceText("Mac 在线") : interfaceText("Mac 离线"))
                .scaledFont(.caption).foregroundStyle(.secondary)
            if canActivateWorkspace || activatingWorkspace {
                Button {
                    pickingWorkspaceLink = true
                } label: {
                    if activatingWorkspace { ProgressView().controlSize(.small) }
                    else { Label(interfaceText("关联工作区"), systemImage: "link") }
                }
                .buttonStyle(.bordered)
                .disabled(activatingWorkspace)
                .accessibilityLabel(activatingWorkspace ? interfaceText("正在关联工作区") : interfaceText("关联工作区"))
                .accessibilityIdentifier("chat.bot-profile.activate-workspace")
            }
        }
        .multilineTextAlignment(.center)
        .padding(Theme.Space.md)
    }

    private var profileAvatar: some View {
        NativeConversationBotAvatar(id: target.botID, bot: bot, chat: chat, size: 68,
                                    working: chat.streamingMessageID != nil &&
                                        chat.conversations.contains { target.contains($0) && chat.isGenerating(for: $0) })
    }

    private var historyTab: some View {
        let history = chat.botConversations(botID: target.botID, workspaceID: target.workspaceID)
        return List {
            if let bot, !bot.archived {
                Button(interfaceText("新建 Bot 聊天"), systemImage: "square.and.pencil", action: startNewChat)
                    .accessibilityIdentifier("chat.bot-profile.new-chat")
            }
            Section(interfaceText("本机聊天记录")) {
                if history.isEmpty { Text(interfaceText("还没有本机聊天记录")).foregroundStyle(.secondary) }
                ForEach(history) { item in
                    let unread = chat.isUnread(item)
                    Button {
                        chat.select(item.id)
                        onSelect(item.id)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                SensitiveChatText.plain(item.displayTitle == "New Chat" ? interfaceText("新聊天") : item.displayTitle).lineLimit(2)
                                Text(Format.relative(item.updatedAt)).scaledFont(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if unread {
                                Circle().fill(Theme.accent).frame(width: 7, height: 7).accessibilityHidden(true)
                            }
                            if item.id == chat.activeID { Image(systemName: "checkmark") }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(unread ? interfaceText("未读") : "")
                    .accessibilityAddTraits(item.id == chat.activeID ? [.isSelected] : [])
                    .accessibilityIdentifier("chat.bot-profile.history." + item.id.uuidString)
                }
            }
            if !history.isEmpty { historyActions }
        }
        .listStyle(.plain)
    }

    private func startNewChat() {
        guard let bot = target.resolve(in: workspace), !bot.archived,
              let conversation = chat.newConversation(bot: bot) else { return }
        onSelect(conversation.id)
    }

    private var computerTab: some View {
        let active = chat.activeConversation
        let viewingConversation = target.contains(active)
        let selectedModel = viewingConversation ? active?.hostModel : nil
        let availableModels = workspace.botModels
        let unavailableModels = workspace.unavailableModels.filter { $0.supportsConversation(isBot: true) }
        let labels = ModelDisplayLabel.pickerLabels((availableModels + unavailableModels).map {
            (id: $0.id, label: $0.displayLabel)
        })
        return List {
            if workbenchContent != nil, bot?.workbenchLinked == true, bot?.archived == false {
                Section(interfaceText("工作环境")) {
                    if onOpenWorkspaceTask != nil { workbenchRow(.workspaceTask) }
                    workbenchRow(.computer)
                    workbenchRow(.files)
                }
            }
            Section(interfaceText("运行位置")) {
                LabeledContent(interfaceText("推理设备"), value: online ? interfaceText("Mac 在线") : interfaceText("Mac 未连接"))
                if let bot, workspace.supportsBotDefaultModel || bot.defaultModelId != nil {
                    LabeledContent(interfaceText("Bot 默认模型"), value: defaultModelLabel(bot, pickerLabels: labels))
                        .accessibilityIdentifier("chat.bot-profile.default-model")
                }
                if let selectedModel {
                    LabeledContent(interfaceText("当前对话模型"), value: labels[selectedModel.id] ?? selectedModel.displayLabel)
                }
            }
            Section(interfaceText("本地推理 · Mac")) {
                if !online {
                    Text(interfaceText("连接此 Bot 所属的 Mac 后，可查看可用模型。")).foregroundStyle(.secondary)
                } else if availableModels.isEmpty {
                    Text(interfaceText("此 Mac 尚未提供可用模型。")).foregroundStyle(.secondary)
                } else {
                    Text(viewingConversation ? interfaceText("选择模型只影响当前对话。") : interfaceText("打开此 Bot 的聊天记录后，可以为该对话选择模型。"))
                        .scaledFont(.caption).foregroundStyle(.secondary)
                    ForEach(availableModels) { model in
                        Button {
                            if let id = active?.id { target.selectModel(model, conversationID: id, in: chat) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(labels[model.id] ?? model.displayLabel)
                                    Text(model.catalogDetail).scaledFont(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                if model.id == selectedModel?.id { Image(systemName: "checkmark") }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityAddTraits(model.id == selectedModel?.id ? [.isSelected] : [])
                        .accessibilityIdentifier("chat.bot-profile.model." + model.id)
                        .disabled(!viewingConversation || chat.streamingMessageID != nil || bot?.archived != false)
                    }
                }
                ForEach(unavailableModels) { model in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(labels[model.id] ?? model.displayLabel)
                        Text(model.catalogDetail).scaledFont(.caption)
                    }
                    .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.plain)
    }

    private var advancedTab: some View {
        List {
            if chat.canConfigureBotReplies(target) { replyFeedback }
            if workbenchContent != nil && bot?.workbenchLinked == true && bot?.archived == false {
                Section(interfaceText("Bot 工作区")) {
                    workbenchRow(.openWork)
                    workbenchRow(.memory)
                    if !canOpenLinkedPanel {
                        Text(interfaceText("连接此 Bot 所属的 Mac 后即可打开。")).scaledFont(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section(interfaceText("资料")) {
                if let description = bot?.description, !description.isEmpty {
                    Text(description).textSelection(.enabled)
                } else {
                    Text(interfaceText("暂无简介")).foregroundStyle(.secondary)
                }
                if canEdit {
                    Button(interfaceText("编辑资料、头像与指令"), systemImage: "pencil", action: editBot)
                        .accessibilityIdentifier("chat.bot-profile.edit")
                }
                #if os(iOS)
                if !canEdit && online && bot?.archived == false {
                    Text(interfaceText("可在 Mac 的 DAPA Pairing 中允许这台设备编辑。"))
                        .scaledFont(.caption).foregroundStyle(.secondary)
                }
                #endif
            }
            Section(interfaceText("Bot 工具")) {
                if let bot, !bot.tools.isEmpty {
                    ForEach(bot.tools) { tool in
                        LabeledContent(tool.name, value: tool.requires == "workbench" ? interfaceText("需要工作区服务")
                            : !online ? interfaceText("Mac 离线") : tool.available ? interfaceText("可用") : interfaceText("不可用"))
                    }
                } else {
                    Text(interfaceText("暂无工具信息")).foregroundStyle(.secondary)
                }
            }
            if !chat.botConversations(botID: target.botID, workspaceID: target.workspaceID).isEmpty {
                historyActions
            }
        }
        .listStyle(.plain)
    }

    private var historyActions: some View {
        Section(interfaceText("管理本机记录")) {
            Button(action: prepareHistoryExport) {
                Label(interfaceText("导出聊天记录（JSON）"), systemImage: "square.and.arrow.down")
            }
            .accessibilityIdentifier("chat.bot-history.export")
            .disabled(exportTask != nil || showingHistorySave)
            Button(interfaceText("清空本机聊天"), systemImage: "trash", role: .destructive) {
                historyRemoval = chat.botHistoryRemoval(for: target)
            }
            .accessibilityIdentifier("chat.bot-history.clear")
            .disabled(exportTask != nil || chat.botHistoryRemoval(for: target) == nil)
        }
    }

    private func prepareHistoryExport() {
        guard exportTask == nil else { return }
        exportTask = Task { @MainActor in
            defer { exportTask = nil }
            do {
                let file = try await chat.exportBotHistory(target)
                try Task.checkCancellation()
                historyExport = file
                showingHistorySave = true
            } catch is CancellationError {
                return
            } catch {
                chat.showToast(Toast(interfaceText("未能准备聊天记录导出文件。"), kind: .error))
            }
        }
    }

    private var replyFeedback: some View {
        let preferences = chat.replyPreferences(for: target)
        return Section {
            Toggle(interfaceText("回复完成提醒"), isOn: Binding(get: { chat.replyPreferences(for: target).notifyOnFinish }, set: { enabled in
                requestingNotifications = true
                Task { @MainActor in
                    defer { requestingNotifications = false }
                    await chat.setBotReplyNotifications(enabled, target: target)
                }
            }))
            .disabled(requestingNotifications)
            .accessibilityIdentifier("chat.bot-profile.notify")
            Toggle(interfaceText("自动朗读回复"), isOn: Binding(get: { chat.replyPreferences(for: target).autoSpeak }, set: { enabled in
                chat.updateReplyPreferences(for: target) { $0.autoSpeak = enabled }
            }))
            .accessibilityIdentifier("chat.bot-profile.auto-speak")
            if preferences.autoSpeak {
                let voices = BotReplySpeech.voices
                Picker(interfaceText("声音"), selection: Binding(get: {
                    let selected = chat.replyPreferences(for: target).voiceID
                    return voices.first { $0.identifier == selected }?.identifier
                }, set: { voice in
                    chat.updateReplyPreferences(for: target) { $0.voiceID = voice }
                })) {
                    Text(interfaceText("系统自动")).tag(String?.none)
                    ForEach(voices, id: \.identifier) { voice in
                        let language = Locale.current.localizedString(forIdentifier: voice.language) ?? voice.language
                        Text("\(voice.name) · \(language)").tag(Optional(voice.identifier))
                    }
                }
                .accessibilityIdentifier("chat.bot-profile.voice")
            }
        } header: {
            Text(interfaceText("回复反馈"))
        } footer: {
            Text(interfaceText("设置保存在此设备。离开聊天时提醒，查看聊天时可自动朗读。"))
        }
    }

    private var canOpenLinkedPanel: Bool {
        workspace.canOpenWorkbench(botID: target.botID, workspaceID: target.workspaceID)
    }

    private func workbenchRow(_ panel: NativeBotWorkbenchRequest.Panel) -> some View {
        Button {
            openLinkedPanel(panel)
        } label: {
            HStack {
                Label(panel.title, systemImage: panel.icon)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canOpenLinkedPanel)
        .accessibilityIdentifier("chat.bot-profile.workspace." + panel.rawValue)
    }

    private func openLinkedPanel(_ panel: NativeBotWorkbenchRequest.Panel) {
        guard canOpenLinkedPanel else { return }
        let conversationID = (panel == .workspaceTask || panel == .files) && target.contains(chat.activeConversation)
            ? chat.activeID : nil
        let request = NativeBotWorkbenchRequest(workspaceID: target.workspaceID, botID: target.botID,
                                                panel: panel, conversationID: conversationID)
        if panel == .workspaceTask { onOpenWorkspaceTask?(request) }
        else if let onOpenWorkbench { onOpenWorkbench(request) }
        else { workspacePanel = request }
    }

    private func defaultModelLabel(_ bot: NativeChatBot, pickerLabels: [String: String]) -> String {
        guard let id = bot.defaultModelId, !id.isEmpty else { return interfaceText("跟随工作区默认") }
        if let model = workspace.botModels.first(where: { $0.id == id }) { return pickerLabels[id] ?? model.displayLabel }
        return online ? interfaceText("\(id)（不可用）") : id
    }

    private func linkedPanel(_ panel: NativeBotWorkbenchRequest.Panel) -> some View {
        let title = panel.title
        let available = canOpenLinkedPanel
        return ContentUnavailableView {
            Label(title, systemImage: panel.icon)
        } description: {
            if available {
                Text(interfaceText("查看和管理此 Bot 的\(title)。"))
            } else if bot?.workbenchLinked == true && bot?.archived != true {
                Text(interfaceText("连接此 Bot 所属的 Mac 后即可打开。"))
            } else if canActivateWorkspace {
                Text(interfaceText("先选择「关联工作区」。"))
            } else {
                Text(interfaceText("在所属的 Mac 上为此 Bot 启用工作区后即可打开\(title)。"))
            }
        } actions: {
            if available {
                Button(interfaceText("打开\(title)")) { openLinkedPanel(panel) }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("chat.bot-profile.workspace." + panel.rawValue)
            }
        }
    }

    private var canEdit: Bool { online && bot?.archived == false && workspace.manageBot != nil }

    private var workspaceLinkPicker: some View {
        NavigationStack {
            Form {
                Section(interfaceText("建立关联")) {
                    Button(interfaceText("创建新的工作区数据"), systemImage: "plus") { workspaceLinkChoice = .new }
                        .disabled(!canActivateWorkspace || activatingWorkspace)
                        .accessibilityIdentifier("chat.bot-profile.create-workspace")
                }
                if workspace.workbenchLinkCandidates != nil {
                    Section(interfaceText("使用现有工作区数据")) {
                        if let items = workspaceLinkCandidates {
                            if items.isEmpty { Text(interfaceText("当前没有可关联的 Bot。")).foregroundStyle(.secondary) }
                            ForEach(items) { candidate in
                                Button(candidate.name, systemImage: "link") { workspaceLinkChoice = .existing(candidate) }
                                    .disabled(!canActivateWorkspace || activatingWorkspace)
                            }
                        } else if let error = workspaceLinkCandidatesError {
                            Text(error).scaledFont(.caption).foregroundStyle(.secondary)
                            Button(interfaceText("重试")) { Task { await loadWorkspaceLinkCandidates() } }
                        } else { ProgressView() }
                    }
                }
                if activatingWorkspace { ProgressView() }
                if let workspaceActivationError {
                    Text(workspaceActivationError).scaledFont(.caption).foregroundStyle(Theme.danger)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(interfaceText("为 \(bot?.name ?? target.name) 关联工作区"))
            .toolbar { Button(interfaceText("取消")) { pickingWorkspaceLink = false }.disabled(activatingWorkspace) }
            .task { await loadWorkspaceLinkCandidates() }
            .confirmationDialog(interfaceText("确认关联工作区？"), isPresented: Binding(get: { workspaceLinkChoice != nil },
                                set: { if !$0 { workspaceLinkChoice = nil } }), titleVisibility: .visible,
                                presenting: workspaceLinkChoice) { choice in
                Button(choice.candidateID == nil ? interfaceText("创建") : interfaceText("关联")) { Task { await activateWorkspace(choice) } }
            } message: { choice in
                switch choice {
                case .new: Text(interfaceText("将在当前工作区为此 Bot 建立工作区数据。"))
                case .existing(let candidate): Text(interfaceText("此 Bot 将使用「\(candidate.name)」的记忆、例程和文件。"))
                }
            }
        }
        .interactiveDismissDisabled(activatingWorkspace)
        #if os(macOS)
        .frame(minWidth: 450, minHeight: 360)
        #endif
    }

    private func loadWorkspaceLinkCandidates() async {
        guard let load = workspace.workbenchLinkCandidates, canActivateWorkspace else { return }
        workspaceLinkCandidatesError = nil
        do {
            workspaceLinkCandidates = try await load(target.workspaceID, target.botID)
        } catch is CancellationError {} catch {
            workspaceLinkCandidatesError = error.localizedDescription
        }
    }

    private func activateWorkspace(_ choice: WorkspaceLinkChoice) async {
        guard canActivateWorkspace, !activatingWorkspace, let activate = workspace.activateWorkbench else { return }
        activatingWorkspace = true
        workspaceActivationError = nil
        defer { activatingWorkspace = false }
        do {
            try await activate(target.workspaceID, target.botID, choice.candidateID)
            pickingWorkspaceLink = false
        } catch {
            workspaceActivationError = error.localizedDescription
        }
    }

    private func editBot() {
        guard canEdit else { return }
        botEditor = NativeBotEditorTarget(workspaceID: target.workspaceID, botID: target.botID)
    }
}

private struct BotHistoryDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let export: BotHistoryExport

    init(export: BotHistoryExport) { self.export = export }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.featureUnsupported) }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try FileWrapper(url: export.url)
    }
}
