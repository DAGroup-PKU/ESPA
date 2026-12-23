// SPDX-License-Identifier: MIT

import SwiftUI
import AppUI
#if os(macOS)
import UniformTypeIdentifiers

private struct NativeBotDragItem: Codable, Transferable {
    let session: UUID
    let workspaceID: String
    let botID: String

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "app.espa2.dev.robotics-bot", conformingTo: .data))
            .visibility(.ownProcess)
    }
}

private struct NativeBotDropHighlight: ViewModifier {
    let accept: ([NativeBotDragItem]) -> Bool
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .background(targeted ? Theme.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .dropDestination(for: NativeBotDragItem.self) { items, _ in accept(items) } isTargeted: { targeted = $0 }
    }
}
#endif

/// The conversation list (DESIGN §4): recency-grouped (Pinned / Today / …), searchable, with pin +
/// swipe-delete-with-undo. Selecting a row activates it; `onSelect` lets iOS push the thread.
struct ConversationListView: View {
    @Bindable var chat: ChatStore
    var showsActiveSelection = true
    var onSelect: (UUID) -> Void = { _ in }
    var onOpenBotProfile: (NativeBotProfileTarget) -> Void
    var onOpenMessage: (NativeChatMessageLocation) -> Void
    var onOpenActivity: (() -> Void)? = nil
    var searchFocusRequest = 0
    /// Durable agent runs for list badges (spec §20: a neutral launch exposes pending runs through
    /// conversation badges without navigating to them).
    var agentRuns: AgentRunStore? = nil
    var avatarOnly = false

    @AppStorage("dapa.robotics.expanded") private var botsExpanded = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var collapsedBotGroups: Set<String> = []
    @State private var attentionNow = Date()
    @State private var snoozedBotsExpanded = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @State private var searchOutput: (SearchRequest, NativeChatSearchResults)?
    @State private var renaming: Conversation?
    @State private var renameText = ""
    @State private var botPickerPresented = false
    @State private var pickedBotCommand: NativeCommandDestination?
    @State private var botEditor: NativeBotEditorTarget?
    @State private var createdBotConversationID: UUID?
    @State private var historyRemoval: BotHistoryRemoval?
    @State private var archivedBotsExpanded = false
    @State private var changingBot = false
    #if os(macOS)
    @AppStorage("espa2.workspace.v3") private var modern = true
    @State private var scope: ConversationScope = .all
    @State private var tagging: Conversation?
    @State private var botActionError: String?
    @State private var pendingDuplicate: NativeBotProfileRequest?
    @State private var sectionEdit: SectionEdit?
    @State private var sectionRemoval: NativeBotSectionRequest?
    @State private var sectionName = ""
    @State private var botDragSession = UUID()

    private struct SectionEdit {
        let action: NativeBotSectionRequest.Action
        let workspaceID: String
        let sectionID: String
        var botID: String?
    }
    #endif
    /// Active project-tag filter (nil = all conversations), spec §20: Project is pure tag grouping.
    @State private var projectFilter: String?

    private struct SearchRequest: Equatable, Sendable {
        let term: String
        let project: String?
        let history: [ConversationIndexEntry]
        let liveMessageID: UUID?
    }

    private var searchTerm: String { NativeChatSearchResults.term(from: query) }

    private var groups: [(Format.RecencyGroup, [Conversation])] {
        let filtered = filteredConversations()
        return Format.RecencyGroup.allCases.compactMap { group in
            let items = filtered.filter { Format.group(for: $0.indexEntry) == group }
            return items.isEmpty ? nil : (group, items)
        }
    }

    var body: some View {
        let request: SearchRequest? = searchTerm.isEmpty ? nil : SearchRequest(
            term: searchTerm, project: projectFilter, history: chat.modeConversations.map(\.indexEntry),
            liveMessageID: chat.streamingMessageID
        )
        Group {
            if avatarOnly {
                if chat.workspaceMode == .epsa { avatarRoster } else { Spacer() }
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        searchField
                        if let onOpenActivity {
                            NativeChatActivityButton(action: onOpenActivity)
                                .padding(.trailing, Theme.Space.xs)
                        }
                    }
                    #if os(macOS)
                    if modern, request == nil { filters }
                    #endif
                    if !chat.allProjectTags.isEmpty { projectChips }
                    // EPSA inserts an entire Bot section. Replacing the list avoids re-entering AppKit's row delegate.
                    list(request: request).id(chat.workspaceMode)
                }
            }
        }
        .onChange(of: chat.workspaceMode) { _, _ in
            query = ""
            #if os(macOS)
            scope = .all
            #endif
            projectFilter = nil
            searchOutput = nil
        }
        .task(id: request) {
            guard let request else {
                searchOutput = nil
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(150))
                let conversations = chat.modeConversations
                let work = Task.detached(priority: .userInitiated) {
                    NativeChatSearchResults.find(in: conversations, term: request.term,
                                                 project: request.project, liveMessageID: request.liveMessageID)
                }
                let results = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                searchOutput = (request, results)
            } catch {}
        }
        .task(id: searchFocusRequest) {
            guard searchFocusRequest != 0 else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            searchFocused = true
        }
        .confirmBotHistoryRemoval($historyRemoval, chat: chat)
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { attentionNow = Date() }
        }
        .task(id: nextBotWake) {
            guard let wake = nextBotWake else { return }
            do {
                var delay = wake.timeIntervalSinceNow
                while delay > 0 {
                    try await Task.sleep(for: .seconds(delay))
                    delay = wake.timeIntervalSinceNow
                }
                try Task.checkCancellation()
                attentionNow = Date()
            } catch { return }
        }
        .alert(interfaceText("重命名会话"), isPresented: Binding(get: { renaming != nil },
                                                   set: { if !$0 { renaming = nil } })) {
            TextField(interfaceText("标题"), text: $renameText)
            Button(interfaceText("取消"), role: .cancel) { renaming = nil }
            Button(interfaceText("保存")) {
                if let renaming { chat.rename(renaming.id, to: renameText) }
                renaming = nil
            }
        }
        #if os(macOS)
        .sheet(item: $tagging) { conversation in
            ProjectTagsSheet(chat: chat, conversationID: conversation.id)
                .frame(minWidth: 360, minHeight: 330)
        }
        .onChange(of: chat.allProjectTags) { _, tags in
            if let projectFilter, !tags.contains(projectFilter) { self.projectFilter = nil }
        }
        .onChange(of: modern) { _, _ in scope = .all }
        .alert(interfaceText("未能完成 Bot 操作"), isPresented: Binding(get: { botActionError != nil },
                                                         set: { if !$0 { botActionError = nil } })) {
            Button(interfaceText("好"), role: .cancel) { botActionError = nil }
        } message: {
            Text(botActionError ?? "")
        }
        .alert(sectionEdit?.action == .rename ? interfaceText("重命名分组") : interfaceText("新建分组"), isPresented: Binding(
            get: { sectionEdit != nil }, set: { if !$0 { sectionEdit = nil } }
        )) {
            TextField(interfaceText("分组名称"), text: $sectionName)
            Button(interfaceText("取消"), role: .cancel) { sectionEdit = nil }
            Button(interfaceText("保存")) {
                if let edit = sectionEdit {
                    changeSection(.init(action: edit.action, workspaceId: edit.workspaceID, sectionId: edit.sectionID,
                                        botId: edit.botID, name: sectionName))
                }
                sectionEdit = nil
            }
            .disabled(sectionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sectionName.utf16.count > 60)
        }
        .alert(interfaceText("移除分组？"), isPresented: Binding(get: { sectionRemoval != nil },
                                                 set: { if !$0 { sectionRemoval = nil } })) {
            Button(interfaceText("取消"), role: .cancel) { sectionRemoval = nil }
            Button(interfaceText("移除"), role: .destructive) {
                if let removal = sectionRemoval { changeSection(removal) }
                sectionRemoval = nil
            }
        } message: {
            Text(interfaceText("分组内的 Bot 会回到「未分组」，聊天和草稿不会删除。"))
        }
        #endif
        .sheet(isPresented: $botPickerPresented, onDismiss: openPickedBot) {
            NativeCommandMenu(chat: chat, scope: .bots) { command in
                pickedBotCommand = command
                botPickerPresented = false
            }
        }
        .sheet(item: $botEditor, onDismiss: {
            if let id = createdBotConversationID {
                createdBotConversationID = nil
                onSelect(id)
            }
        }) { target in
            NativeBotEditor(workspace: chat.nativeWorkspace, target: target) { bot in
                guard target.botID == nil, let workspaceID = target.workspaceID else { return }
                botsExpanded = true
                createdBotConversationID = chat.openBot(bot, workspaceID: workspaceID)?.id
            }
        }
    }

    /// The app's warm search field (replaces the system `.searchable` chrome so search matches the
    /// ink-wash surface instead of a stark platform bar).
    private var searchField: some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: "magnifyingglass").scaledFont(.subheadline).foregroundStyle(Theme.textTertiary)
            TextField(chat.workspaceMode == .epsa ? interfaceText("搜索 Bot、聊天和消息") : interfaceText("搜索聊天和消息"), text: $query)
                .textFieldStyle(.plain)
                .scaledFont(.subheadline)
                .foregroundStyle(Theme.textPrimary)
                .focused($searchFocused)
                .accessibilityLabel(chat.workspaceMode == .epsa ? interfaceText("搜索 Bot、聊天和消息") : interfaceText("搜索聊天和消息"))
                .accessibilityIdentifier("chat.history-search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(interfaceText("清除搜索"))
            }
        }
        .padding(.horizontal, Theme.Space.md).padding(.vertical, Theme.Space.sm)
        .background(Theme.surface2, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline))
        .padding(.leading, Theme.Space.lg)
        .padding(.trailing, onOpenActivity == nil ? Theme.Space.lg : Theme.Space.xs)
        .padding(.top, Theme.Space.sm).padding(.bottom, Theme.Space.xs)
    }

    /// Horizontal tag chips: "All" plus every project tag in use. Selecting one filters the list.
    private var projectChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.xs) {
                chip(title: interfaceText("全部标签"), tag: nil)
                ForEach(chat.allProjectTags, id: \.self) { tag in
                    chip(title: tag, tag: tag)
                }
            }
            .padding(.horizontal, Theme.Space.lg)
            .padding(.bottom, Theme.Space.xs)
        }
    }

    private func chip(title: String, tag: String?) -> some View {
        let selected = projectFilter == tag
        return Button {
            projectFilter = tag
        } label: {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Theme.onAccent : Theme.textSecondary)
                .padding(.horizontal, Theme.Space.sm)
                .padding(.vertical, 5)
                .background(selected ? Theme.accent : Theme.surface2,
                            in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(interfaceText("按标签筛选") + " " + title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    #if os(macOS)
    private enum ConversationScope: String, CaseIterable {
        case all, pinned, unread, active

        var label: String {
            switch self {
            case .all: interfaceText("全部")
            case .pinned: interfaceText("置顶")
            case .unread: interfaceText("未读")
            case .active: interfaceText("进行中")
            }
        }
    }

    private var filters: some View {
        HStack(spacing: 2) {
            ForEach(ConversationScope.allCases, id: \.self) { item in
                Button {
                    scope = item
                } label: {
                    Text(item.label)
                        .font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                        .foregroundStyle(scope == item ? Theme.textPrimary : Theme.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .background(scope == item ? Theme.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityAddTraits(scope == item ? .isSelected : [])
                .accessibilityIdentifier("espa.filter." + item.rawValue)
            }
        }.padding(.horizontal, 12).padding(.vertical, 3)
    }
    #endif

    private func list(request: SearchRequest?) -> some View {
        List {
            Button {
                searchFocused = false
                startNew()
            } label: {
                Label(chat.workspaceMode == .work ? "新建工作会话" : interfaceText("新聊天"), systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("chat.new")
            #if os(macOS)
            .font(.body.weight(.semibold))
            .foregroundStyle(modern ? Theme.accent : Theme.textPrimary)
            .padding(.vertical, modern ? 4 : 0)
            #endif
            if chat.workspaceMode == .epsa {
                Section {
                    HStack {
                        Button {
                            withAnimation { botsExpanded.toggle() }
                        } label: {
                            HStack {
                                #if os(macOS)
                                Text(modern ? interfaceText("助手与机器人") : "Robotics").fontWeight(.semibold)
                                #else
                                Text("Robotics").fontWeight(.semibold)
                                #endif
                                Spacer()
                                Image(systemName: botsExpanded ? "chevron.up" : "chevron.down")
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("chat.robotics.toggle")
                        .accessibilityValue(botsExpanded ? interfaceText("已展开") : interfaceText("已折叠"))
                        #if os(macOS)
                        if let workspaceID = chat.nativeWorkspace.workspaceID, chat.nativeWorkspace.manageBotSections != nil {
                            Button {
                                editSection(workspaceID: workspaceID)
                            } label: {
                                Image(systemName: "folder.badge.plus").frame(width: 22, height: 24)
                            }
                            .buttonStyle(.borderless)
                            .disabled(changingBot)
                            .accessibilityLabel(interfaceText("新建分组"))
                            .accessibilityIdentifier("chat.robotics.create-section")
                            .help(interfaceText("新建分组"))
                        }
                        #endif
                        botPickerButton
                    }
                    if let workspaceID = chat.nativeWorkspace.workspaceID {
                        let bots = matchingBots.filter { bot in
                            !bot.archived && (request != nil || !botAttention(bot.id, workspaceID: workspaceID).isSnoozed(at: attentionNow))
                        }
                        let botGroups = NativeBotSidebarGroup.expanded(bots: bots, sections: chat.nativeWorkspace.sections,
                                                                      searching: request != nil)
                        if botsExpanded || request != nil {
                            ForEach(botGroups) { group in
                                botGroup(group, workspaceID: workspaceID)
                            }
                        } else {
                            ForEach(botGroups.flatMap(\.bots).prefix(3)) { bot in
                                botRow(bot, workspaceID: workspaceID)
                            }
                        }
                        if request == nil { snoozedBots(workspaceID: workspaceID) }
                        archivedBots(workspaceID: workspaceID)
                    }
                    if !chat.nativeWorkspace.online {
                        Label(interfaceText("Mac 离线"), systemImage: "desktopcomputer.trianglebadge.exclamationmark")
                            .scaledFont(.caption).foregroundStyle(.secondary)
                    } else if chat.nativeWorkspace.bots.isEmpty && showBotHint {
                        Text(interfaceText("暂无 Bot · 可在 Mac 上从工作台导入"))
                            .scaledFont(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if let request {
                searchSections(request)
            } else {
                let sections = groups
                #if os(macOS)
                if modern && sections.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(interfaceText("没有匹配的会话")).font(.callout).foregroundStyle(.secondary)
                        if scope != .all || projectFilter != nil {
                            Button(interfaceText("清除筛选")) { scope = .all; projectFilter = nil }
                                .buttonStyle(.borderless).accessibilityIdentifier("espa.filter.clear")
                        }
                    }.padding(.vertical, 8)
                }
                #endif
                ForEach(sections, id: \.0) { group, items in
                    Section {
                        ForEach(items) { convo in
                            row(convo)
                        }
                    } header: {
                        Text(group.title)
                            .scaledFont(.caption2, weight: .semibold)
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.sidebar)
        #endif
        .scrollDismissesKeyboard(.immediately)
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
    }

    @ViewBuilder private func searchSections(_ request: SearchRequest) -> some View {
        if let (completed, results) = searchOutput, completed == request {
            if !results.conversationIDs.isEmpty {
                Section(interfaceText("聊天")) {
                    ForEach(results.conversationIDs, id: \.self) { id in
                        if let conversation = chat.modeConversations.first(where: { $0.id == id }) { row(conversation) }
                    }
                }
            }
            if !results.messages.isEmpty {
                Section(interfaceText("消息")) {
                    ForEach(results.messages) { hit in
                        Button {
                            query = ""
                            searchFocused = false
                            onOpenMessage(hit.location)
                        } label: {
                            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                                SensitiveChatText.plain(hit.snippet).scaledFont(.subheadline).foregroundStyle(Theme.textPrimary).lineLimit(3)
                                SensitiveChatText.plain(hit.title + " · " + (hit.role == .user ? interfaceText("你") : interfaceText("助手")))
                                    .scaledFont(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("chat.search.message." + hit.id.uuidString)
                        .accessibilityHint(interfaceText("打开聊天并定位到这条消息"))
                    }
                }
            }
            if results.conversationIDs.isEmpty && results.messages.isEmpty && matchingBots.isEmpty {
                Text(interfaceText("找不到匹配的 Bot、聊天或消息。")).scaledFont(.subheadline).foregroundStyle(Theme.textSecondary)
            }
        } else {
            ProgressView(interfaceText("正在搜索本机消息…")).controlSize(.small)
        }
    }

    private var matchingBots: [NativeChatBot] {
        guard chat.workspaceMode == .epsa else { return [] }
        let term = searchTerm
        return chat.nativeWorkspace.bots.filter { bot in
            term.isEmpty || bot.name.localizedStandardContains(term) || bot.description?.localizedStandardContains(term) == true
        }
    }

    private func botAttention(_ botID: String, workspaceID: String) -> NativeBotAttention {
        chat.nativeWorkspace.attention.status(workspaceID: workspaceID, botID: botID)
    }

    private var nextBotWake: Date? {
        guard let workspaceID = chat.nativeWorkspace.workspaceID else { return nil }
        let botIDs = Set(chat.nativeWorkspace.bots.filter { !$0.archived }.map(\.id))
        return chat.nativeWorkspace.attention.nextWake(workspaceID: workspaceID, botIDs: botIDs, after: attentionNow)
    }

    private var avatarRoster: some View {
        VStack(spacing: Theme.Space.xs) {
            botPickerButton
            ScrollView {
                if let workspaceID = chat.nativeWorkspace.workspaceID {
                    let groups = chat.nativeWorkspace.visibleBotGroups(at: attentionNow)
                    LazyVStack(spacing: Theme.Space.xs) {
                        ForEach(groups) { group in
                            if group.id != groups.first?.id {
                                Divider().padding(.horizontal, Theme.Space.sm)
                            }
                            ForEach(group.bots) { bot in
                                botButton(bot, workspaceID: workspaceID)
                            }
                        }
                    }
                    .padding(.vertical, Theme.Space.xs)
                }
            }
            .scrollIndicators(.hidden)
            .frame(maxHeight: .infinity)
        }
    }

    private var botPickerButton: some View {
        Button {
            botPickerPresented = true
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(interfaceText("选择或新建 Bot"))
        .accessibilityIdentifier("chat.bot-picker.open")
        .help(interfaceText("选择或新建 Bot"))
    }

    private func openPickedBot() {
        guard let command = pickedBotCommand else { return }
        pickedBotCommand = nil
        let workspace = chat.nativeWorkspace
        switch command {
        case let .bot(workspaceID, id):
            guard workspace.workspaceID == workspaceID,
                  let bot = workspace.bots.first(where: { $0.id == id }),
                  let conversation = chat.openBot(bot, workspaceID: workspaceID) else {
                chat.showToast(Toast(interfaceText("这个 Bot 已不可用。")))
                return
            }
            onSelect(conversation.id)
        case let .newBot(workspaceID):
            guard workspace.workspaceID == workspaceID, workspace.manageBot != nil else {
                chat.showToast(Toast(interfaceText("当前工作区无法新建 Bot。")))
                return
            }
            botEditor = NativeBotEditorTarget(workspaceID: workspaceID)
        default:
            break
        }
    }

    @ViewBuilder
    private func snoozedBots(workspaceID: String) -> some View {
        let hidden = chat.nativeWorkspace.bots.filter { !$0.archived && botAttention($0.id, workspaceID: workspaceID).isSnoozed(at: attentionNow) }
        if !hidden.isEmpty {
            DisclosureGroup(isExpanded: $snoozedBotsExpanded) {
                ForEach(hidden) { bot in botButton(bot, workspaceID: workspaceID) }
            } label: {
                Label(interfaceText("暂藏的 Bot（\(hidden.count)）"), systemImage: "clock").scaledFont(.subheadline)
            }
            .accessibilityIdentifier("chat.robotics.snoozed")
        }
    }

    @ViewBuilder
    private func archivedBots(workspaceID: String) -> some View {
        let archived = matchingBots.filter(\.archived)
        if !archived.isEmpty {
            let expanded = archivedBotsExpanded || !searchTerm.isEmpty
            Button {
                archivedBotsExpanded.toggle()
            } label: {
                HStack {
                    Label(interfaceText("已归档 Bot（\(archived.count)）"), systemImage: "archivebox")
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .scaledFont(.caption, weight: .medium)
                        .accessibilityHidden(true)
                }
                .scaledFont(.subheadline)
                .frame(minHeight: 38)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!searchTerm.isEmpty)
            .accessibilityValue(expanded ? interfaceText("已展开") : interfaceText("已折叠"))
            .accessibilityIdentifier("chat.robotics.archived")

            if expanded {
                ForEach(archived) { bot in
                    HStack(spacing: Theme.Space.sm) {
                        Button {
                            onOpenBotProfile(.init(botID: bot.id, workspaceID: workspaceID, name: bot.name))
                        } label: {
                            HStack(spacing: Theme.Space.sm) {
                                NativeBotAvatar(id: bot.id, bot: bot, size: 28, idleMotion: false)
                                Text(bot.name).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("chat.robotics.archived.bot." + bot.id)
                        .accessibilityHint(interfaceText("查看 Bot 资料和已有聊天记录"))
                        #if os(macOS)
                        if chat.nativeWorkspace.supportsBotLifecycle {
                            Button(interfaceText("恢复"), systemImage: "arrow.uturn.backward") {
                                changeBot(.restore, bot: bot, workspaceID: workspaceID)
                            }
                            .buttonStyle(.borderless)
                            .disabled(!canChangeBot)
                            .accessibilityIdentifier("chat.bot.restore." + bot.id)
                        }
                        #endif
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func botGroup(_ group: NativeBotSidebarGroup, workspaceID: String) -> some View {
        if let title = group.title {
            let key = workspaceID + ":" + group.id
            DisclosureGroup(isExpanded: Binding(get: { !searchTerm.isEmpty || !collapsedBotGroups.contains(key) }, set: { open in
                if open { collapsedBotGroups.remove(key) } else { collapsedBotGroups.insert(key) }
            })) {
                ForEach(group.bots) { bot in botRow(bot, workspaceID: workspaceID) }
            } label: {
                botGroupTitle(title, group: group, workspaceID: workspaceID)
                #if os(macOS)
                    .contextMenu {
                        if let section = group.section, chat.nativeWorkspace.manageBotSections != nil {
                            Button(interfaceText("重命名分组"), systemImage: "pencil") { editSection(workspaceID: workspaceID, section: section) }
                                .disabled(changingBot)
                            Button(interfaceText("移除分组"), systemImage: "trash", role: .destructive) {
                                sectionRemoval = .init(action: .remove, workspaceId: workspaceID, sectionId: section.id)
                            }
                            .disabled(changingBot)
                        }
                    }
                #endif
            }
            .accessibilityIdentifier("chat.robotics.group." + group.id)
        } else {
            ForEach(group.bots) { bot in botRow(bot, workspaceID: workspaceID) }
        }
    }

    @ViewBuilder
    private func botGroupTitle(_ title: String, group: NativeBotSidebarGroup, workspaceID: String) -> some View {
        let label = Text(title).scaledFont(.subheadline, weight: .medium)
        #if os(macOS)
        if canReorderBots && group.id != "pinned" {
            label.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                .modifier(NativeBotDropHighlight { items in
                    guard let source = droppedBot(items, workspaceID: workspaceID),
                          let action = NativeBotSidebarDrop.into(group.section?.id, from: source) else { return false }
                    applyDrop(action, sourceID: source.id, workspaceID: workspaceID)
                    return true
                })
        } else { label }
        #else
        label
        #endif
    }

    #if os(macOS)
    private var canReorderBots: Bool {
        chat.nativeWorkspace.supportsBotReordering && chat.nativeWorkspace.manageBotSections != nil && !changingBot
    }

    private func droppedBot(_ items: [NativeBotDragItem], workspaceID: String) -> NativeChatBot? {
        guard canReorderBots, items.count == 1, let item = items.first, item.session == botDragSession,
              item.workspaceID == workspaceID, chat.nativeWorkspace.workspaceID == workspaceID else { return nil }
        return chat.nativeWorkspace.bots.first { $0.id == item.botID && !$0.archived }
    }

    private func applyDrop(_ action: NativeBotSidebarDrop, sourceID: String, targetID: String? = nil, workspaceID: String) {
        switch action {
        case .move(let sectionID):
            changeSection(.init(action: .move, workspaceId: workspaceID, sectionId: sectionID, botId: sourceID))
        case .reorder(let placement):
            changeSection(.init(action: .reorder, workspaceId: workspaceID, sectionId: nil, botId: sourceID,
                                targetBotId: targetID, placement: placement))
        }
    }

    private func neighboringBot(_ bot: NativeChatBot, offset: Int) -> NativeChatBot? {
        guard let workspaceID = chat.nativeWorkspace.workspaceID else { return nil }
        let siblings = chat.nativeWorkspace.bots.filter {
            !$0.archived && $0.pinned == bot.pinned && (bot.pinned || $0.sectionId == bot.sectionId)
                && !botAttention($0.id, workspaceID: workspaceID).isSnoozed(at: attentionNow)
        }
        guard let index = siblings.firstIndex(where: { $0.id == bot.id }), siblings.indices.contains(index + offset) else { return nil }
        return siblings[index + offset]
    }

    private func editSection(workspaceID: String, section: NativeBotSection? = nil, botID: String? = nil) {
        sectionName = section?.name ?? ""
        sectionEdit = .init(action: section == nil ? .create : .rename, workspaceID: workspaceID,
                            sectionID: section?.id ?? "native-" + UUID().uuidString.lowercased(), botID: botID)
    }

    private func changeSection(_ input: NativeBotSectionRequest) {
        guard !changingBot, chat.nativeWorkspace.workspaceID == input.workspaceId,
              let manage = chat.nativeWorkspace.manageBotSections else { return }
        changingBot = true
        Task { @MainActor in
            defer { changingBot = false }
            do {
                try await manage(input)
                botsExpanded = true
                if let id = input.sectionId { collapsedBotGroups.remove(input.workspaceId + ":section:" + id) }
            } catch { botActionError = error.localizedDescription }
        }
    }

    private var canChangeBot: Bool {
        chat.nativeWorkspace.supportsBotLifecycle && chat.nativeWorkspace.manageBot != nil && !changingBot
    }

    private func changeBot(_ action: NativeBotProfileRequest.Action, bot: NativeChatBot, workspaceID: String) {
        guard canChangeBot, chat.nativeWorkspace.workspaceID == workspaceID,
              let manage = chat.nativeWorkspace.manageBot else { return }
        let request: NativeBotProfileRequest
        if action == .duplicate {
            if let pendingDuplicate, pendingDuplicate.sourceBotId == bot.id, pendingDuplicate.workspaceId == workspaceID {
                request = pendingDuplicate
            } else {
                request = NativeBotProfileRequest(action: action, workspaceId: workspaceID,
                                                  botId: "native-" + UUID().uuidString.lowercased(), sourceBotId: bot.id)
                pendingDuplicate = request
            }
        } else {
            request = NativeBotProfileRequest(action: action, workspaceId: workspaceID, botId: bot.id)
        }
        changingBot = true
        Task { @MainActor in
            defer { changingBot = false }
            do {
                let receipt = try await manage(request)
                if action == .duplicate {
                    pendingDuplicate = nil
                    query = ""
                    botsExpanded = true
                    if let conversation = chat.openBot(receipt.bot, workspaceID: workspaceID) { onSelect(conversation.id) }
                }
            } catch {
                botActionError = error.localizedDescription
            }
        }
    }
    #endif

    @ViewBuilder
    private func botRow(_ bot: NativeChatBot, workspaceID: String) -> some View {
        let row = botButton(bot, workspaceID: workspaceID)
        #if os(macOS)
        if canReorderBots {
            row.draggable(NativeBotDragItem(session: botDragSession, workspaceID: workspaceID, botID: bot.id)) {
                Label(bot.name, systemImage: "arrow.up.arrow.down").padding(8)
            }
            .modifier(NativeBotDropHighlight { items in
                guard let source = droppedBot(items, workspaceID: workspaceID),
                      let action = NativeBotSidebarDrop.between(source, bot, in: chat.nativeWorkspace.bots) else { return false }
                applyDrop(action, sourceID: source.id, targetID: bot.id, workspaceID: workspaceID)
                return true
            })
        } else { row }
        #else
        row
        #endif
    }

    @ViewBuilder private func botButton(_ bot: NativeChatBot, workspaceID: String) -> some View {
        let active = chat.activeConversation
        let selected = showsActiveSelection && active?.botID == bot.id && active?.hostWorkspaceID == workspaceID
        let online = chat.nativeWorkspace.online
        let attention = botAttention(bot.id, workspaceID: workspaceID)
        let snoozed = attention.isSnoozed(at: attentionNow)
        let woken = attention.hasWoken(at: attentionNow)
        let history = chat.botConversations(botID: bot.id, workspaceID: workspaceID)
        let working = history.contains(where: chat.isGenerating(for:))
        let lastMessage = history.lazy.compactMap { thread in
            thread.messages.last {
                $0.id != chat.streamingMessageID && $0.role != .system && $0.hasVisibleContent
            }
        }.max { $0.createdAt < $1.createdAt }
        let preview = lastMessage.map { message in
            message.textOrDocumentName.isEmpty ? "图片"
                : message.textOrDocumentName.prefix(180).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let updated = lastMessage.map { Format.relative($0.createdAt) }
        let subtitle = working ? interfaceText("生成中") : snoozed ? interfaceText("暂藏中") : woken ? interfaceText("暂藏已到期")
            : preview ?? (!online ? interfaceText("Mac 离线") : nil)
        let status = [attention.unread ? interfaceText("未读") : nil, subtitle, updated,
                      online || subtitle == interfaceText("Mac 离线") ? nil : interfaceText("Mac 离线")].compactMap { $0 }
        let profile = NativeBotProfileTarget(botID: bot.id, workspaceID: workspaceID, name: bot.name)
        let row = Button {
            if let conversation = chat.openBot(bot, workspaceID: workspaceID) { onSelect(conversation.id) }
        } label: {
            if avatarOnly {
                railBotLabel(bot, selected: selected, working: working, unread: attention.unread)
            } else {
                expandedBotLabel(bot, subtitle: subtitle, updated: updated, working: working, unread: attention.unread)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(bot.name)
        .accessibilityValue(status.joined(separator: "，"))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityIdentifier((avatarOnly ? "chat.avatar-rail.bot." : "chat.bot.") + bot.id)
        .accessibilityAction(named: Text(interfaceText("Bot 资料与聊天记录"))) {
            onOpenBotProfile(profile)
        }
        .contextMenu {
            botActions(bot, profile: profile)
        }
        if avatarOnly {
            row.help(([bot.name] + status).joined(separator: "\n"))
        } else {
            HStack(spacing: Theme.Space.xs) {
                row
                Menu {
                    botActions(bot, profile: profile)
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 34, height: 36)
                        .contentShape(Rectangle())
                        .foregroundStyle(Theme.textSecondary)
                }
                .menuStyle(.borderlessButton)
                #if os(macOS)
                .menuIndicator(.hidden)
                .fixedSize()
                #endif
                .accessibilityLabel(interfaceText("\(bot.name) 操作"))
                .accessibilityIdentifier("chat.robotics.actions." + bot.id)
            }
            .listRowBackground(selected ? Theme.accentSoft : Color.clear)
        }
    }

    private func railBotLabel(_ bot: NativeChatBot, selected: Bool, working: Bool, unread: Bool) -> some View {
        NativeConversationBotAvatar(id: bot.id, bot: bot, chat: chat, size: 36, working: working)
            .overlay(alignment: .topTrailing) {
                if unread {
                    Circle().fill(Theme.accent).frame(width: 8, height: 8)
                        .padding(2)
                        .background(Theme.bg, in: Circle())
                        .offset(x: 3, y: -3)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 46, height: 46)
            .background(selected ? Theme.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
    }

    private func expandedBotLabel(_ bot: NativeChatBot, subtitle: String?, updated: String?,
                                  working: Bool, unread: Bool) -> some View {
        HStack(spacing: Theme.Space.sm) {
            NativeConversationBotAvatar(id: bot.id, bot: bot, chat: chat, working: working)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Theme.Space.xs) {
                    Text(bot.name).font(.subheadline.weight(unread ? .semibold : .medium))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer(minLength: 0)
                    if let updated {
                        Text(updated).scaledFont(.caption2).foregroundStyle(Theme.textTertiary).fixedSize()
                    }
                }
                if let subtitle {
                    Text(subtitle).scaledFont(.caption2).foregroundStyle(Theme.textSecondary)
                }
            }
            Spacer(minLength: 0)
            if bot.pinned {
                Image(systemName: "pin.fill").scaledFont(.caption2).foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
            }
            if unread {
                Circle().fill(Theme.accent).frame(width: 7, height: 7).accessibilityHidden(true)
            }
        }
        .lineLimit(1)
        .frame(minHeight: 36)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func botActions(_ bot: NativeChatBot, profile: NativeBotProfileTarget) -> some View {
        let workspaceID = profile.workspaceID
        Button(interfaceText("打开 Bot 工作区"), systemImage: "sidebar.right") { onOpenBotProfile(profile) }
        Button(interfaceText("与 \(bot.name) 开始新聊天"), systemImage: "square.and.pencil") {
            guard chat.nativeWorkspace.workspaceID == workspaceID else { return }
            if let conversation = chat.newConversation(bot: bot) { onSelect(conversation.id) }
        }
        NativeBotAttentionActions(chat: chat, target: profile, now: attentionNow,
            onSnoozeChanged: { attentionNow = Date() }, onPinned: {
                botsExpanded = true
                collapsedBotGroups.remove(workspaceID + ":pinned")
            }, pinDisabled: changingBot)
        if chat.nativeWorkspace.manageBot != nil {
            Button(interfaceText("编辑 Bot"), systemImage: "pencil") {
                botEditor = NativeBotEditorTarget(workspaceID: workspaceID, botID: bot.id)
            }
        }
        if let removal = chat.botHistoryRemoval(for: profile) {
            Button(interfaceText("清空本机聊天"), systemImage: "trash", role: .destructive) {
                historyRemoval = removal
            }
            .accessibilityIdentifier("chat.bot-history.clear")
        }
        #if os(macOS)
        if canReorderBots {
            if let previous = neighboringBot(bot, offset: -1) {
                Button(interfaceText("上移"), systemImage: "arrow.up") {
                    applyDrop(.reorder(.before), sourceID: bot.id, targetID: previous.id, workspaceID: workspaceID)
                }
            }
            if let next = neighboringBot(bot, offset: 1) {
                Button(interfaceText("下移"), systemImage: "arrow.down") {
                    applyDrop(.reorder(.after), sourceID: bot.id, targetID: next.id, workspaceID: workspaceID)
                }
            }
        }
        if chat.nativeWorkspace.manageBotSections != nil {
            Menu(interfaceText("移到分组"), systemImage: "folder") {
                ForEach(chat.nativeWorkspace.sections) { section in
                    Button {
                        changeSection(.init(action: .move, workspaceId: workspaceID, sectionId: section.id, botId: bot.id))
                    } label: {
                        if bot.sectionId == section.id { Label(section.name, systemImage: "checkmark") }
                        else { Text(section.name) }
                    }
                    .disabled(bot.sectionId == section.id)
                }
                Button(interfaceText("未分组")) {
                    changeSection(.init(action: .move, workspaceId: workspaceID, sectionId: nil, botId: bot.id))
                }
                .disabled(bot.sectionId == nil)
                Divider()
                Button(interfaceText("新建分组…"), systemImage: "folder.badge.plus") { editSection(workspaceID: workspaceID, botID: bot.id) }
            }
            .disabled(changingBot)
        }
        if chat.nativeWorkspace.supportsBotLifecycle {
            Button(interfaceText("复制 Bot"), systemImage: "plus.square.on.square") {
                changeBot(.duplicate, bot: bot, workspaceID: workspaceID)
            }
            .disabled(!canChangeBot)
            Button(interfaceText("归档 Bot"), systemImage: "archivebox") {
                changeBot(.archive, bot: bot, workspaceID: workspaceID)
            }
            .disabled(!canChangeBot)
        }
        #endif
    }

    private var showBotHint: Bool {
        #if os(macOS)
        !modern || botsExpanded
        #else
        true
        #endif
    }

    @ViewBuilder private func row(_ convo: Conversation) -> some View {
        #if os(macOS)
        if modern {
            HStack(spacing: 4) {
                conversationButton(convo)
                Menu { actions(convo) } label: {
                    Image(systemName: "ellipsis").frame(width: 19, height: 24)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityIdentifier("espa.session.menu." + convo.id.uuidString)
                .accessibilityLabel(interfaceText("管理会话"))
            }
            .listRowBackground(showsActiveSelection && convo.id == chat.activeID ? Theme.accentSoft : Color.clear)
        } else {
            conversationButton(convo)
        }
        #else
        conversationButton(convo)
        #endif
    }

    @ViewBuilder private func actions(_ convo: Conversation) -> some View {
        Button { chat.togglePin(convo.id) } label: {
            Label(convo.pinned ? interfaceText("取消置顶") : interfaceText("置顶"), systemImage: convo.pinned ? "pin.slash" : "pin")
        }
        Button { beginRename(convo) } label: { Label(interfaceText("重命名"), systemImage: "pencil") }
        #if os(macOS)
        Button { tagging = convo } label: { Label(interfaceText("项目标签"), systemImage: "tag") }
        #endif
        Divider()
        Button(role: .destructive) { chat.delete(convo.id) } label: { Label(interfaceText("删除"), systemImage: "trash") }
    }

    private func conversationButton(_ convo: Conversation) -> some View {
        let unread = chat.isUnread(convo)
        return Button { chat.select(convo.id); onSelect(convo.id) } label: {
            HStack(spacing: Theme.Space.sm) {
                if let botID = convo.botID {
                    NativeBotAvatar(id: botID, bot: chat.nativeWorkspace.bot(for: convo), size: 22)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        if convo.pinned {
                            Image(systemName: "pin.fill").scaledFont(.caption2).foregroundStyle(Theme.accent)
                        }
                        SensitiveChatText.plain(convo.displayTitle == "New Chat" ? interfaceText("新聊天") : convo.displayTitle)
                            .font(.subheadline.weight(unread ? .semibold : .medium))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                    }
                    #if os(macOS)
                    if modern, !convo.projectTagList.isEmpty {
                        SensitiveChatText.plain(convo.projectTagList.prefix(2).map { "#" + $0 }.joined(separator: "  "))
                            .font(.caption2).foregroundStyle(Theme.accent).lineLimit(1)
                    }
                    #endif
                    SensitiveChatText.plain(convo.messages.isEmpty ? interfaceText("暂无消息") : convo.preview)
                        .scaledFont(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: Theme.Space.sm)
                if let run = agentRuns?.presentation(for: convo.id), !run.isTerminal {
                    AgentRunBadge(run: run)
                } else if let recoverable = agentRuns?.recoverableRuns.first(where: {
                    $0.conversationID == convo.id
                }) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Theme.fitAmber)
                            .frame(width: 7, height: 7)
                        Text(recoverable.state == .paused ? "paused" : "needs resume")
                            .scaledFont(.caption2, weight: .medium)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(
                        recoverable.state == .paused ? "Run paused" : "Run needs resume"
                    )
                }
                if unread {
                    Circle().fill(Theme.accent).frame(width: 7, height: 7).accessibilityHidden(true)
                }
                Text(Format.relative(convo.updatedAt))
                    .scaledFont(.caption2)
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize()
            }
            .contentShape(Rectangle())
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .listRowBackground(showsActiveSelection && convo.id == chat.activeID ? Theme.accentSoft : Color.clear)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) { chat.delete(convo.id) } label: { Label("Delete", systemImage: "trash") }
                .tint(Theme.danger)
        }
        .swipeActions(edge: .leading) {
            Button { chat.togglePin(convo.id) } label: {
                Label(convo.pinned ? "Unpin" : "Pin", systemImage: convo.pinned ? "pin.slash" : "pin")
            }
            .tint(Theme.accent)
        }
        .contextMenu { actions(convo) }
        .accessibilityLabel(convo.displayTitle)
        .accessibilityValue(unread ? interfaceText("未读，\(convo.preview)") : convo.preview)
    }

    // MARK: Actions

    private func startNew() {
        #if os(macOS)
        if modern { query = ""; scope = .all; projectFilter = nil }
        #endif
        if let conversation = chat.newConversation() { onSelect(conversation.id) }
    }

    private func beginRename(_ convo: Conversation) {
        renameText = convo.displayTitle
        renaming = convo
    }

    private func filteredConversations() -> [Conversation] {
        chat.modeConversations.filter { conversation in
            guard NativeChatSearchResults.matchesProject(conversation, tag: projectFilter) else { return false }
            #if os(macOS)
            if modern {
                switch scope {
                case .pinned: guard conversation.pinned else { return false }
                case .unread: guard chat.isUnread(conversation) else { return false }
                case .active:
                    let busy = agentRuns?.presentation(for: conversation.id)?.isTerminal == false ||
                        conversation.messages.last?.transfer?.isActive == true ||
                        (chat.activeID == conversation.id && chat.isStreamingHere)
                    guard busy else { return false }
                case .all: break
                }
            }
            #endif
            guard let workspaceID = conversation.hostWorkspaceID, workspaceID == chat.nativeWorkspace.workspaceID,
                  let botID = conversation.botID else { return true }
            return !botAttention(botID, workspaceID: workspaceID).isSnoozed(at: attentionNow)
        }
    }
}
