// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import SwiftUI
import AppUI

enum NativeCommandDestination: Hashable {
    case bot(workspaceID: String, id: String)
    case chat(UUID)
    case newChat
    case newBot(workspaceID: String)
    case historySearch
    case models
    case settings
    case skills
    case workbench
    case botWorkbench(NativeBotWorkbenchRequest)
    case appearance(AppearanceMode)

    func accessibilityID(in prefix: String) -> String {
        let key: String = switch self {
        case .bot(_, let id): "bot.\(id)"
        case .chat(let id): "chat.\(id.uuidString)"
        case .newChat: "new-chat"
        case .newBot: "new-bot"
        case .historySearch: "history"
        case .models: "models"
        case .settings: "settings"
        case .skills: "skills"
        case .workbench: "workbench"
        case .botWorkbench(let request): "bot-workbench.\(request.panel.rawValue)"
        case .appearance(let mode): "appearance.\(mode.rawValue)"
        }
        return prefix + "." + key
    }
}

struct NativeCommandItem: Identifiable {
    let id: NativeCommandDestination
    let title: String
    var subtitle: String?
    var icon = "arrow.turn.down.right"
    var bot: NativeChatBot?
    var checked = false
    var shortcut: Int?

    func matches(_ term: String) -> Bool {
        term.isEmpty || title.localizedStandardContains(term) || subtitle?.localizedStandardContains(term) == true
    }
}

struct NativeCommandMenuButton: View {
    let action: () -> Void

    var body: some View {
        #if os(macOS)
        let icon = "command"
        #else
        let icon = "magnifyingglass"
        #endif
        Button(interfaceText("快捷操作"), systemImage: icon, action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .keyboardShortcut("k", modifiers: .command)
            .accessibilityIdentifier("shell.command-menu")
            .help(interfaceText("快捷操作（⌘K）"))
    }
}

struct NativeCommandMenu: View {
    enum Scope {
        case bots
        case commands(appearance: AppearanceMode, allowsWorkbench: Bool, allowsBotWorkbench: Bool)
    }

    let chat: ChatStore
    let scope: Scope
    let onSelect: (NativeCommandDestination) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var searching: Bool
    @State private var query = ""
    @State private var keyboardSelection: NativeCommandDestination?

    private struct GroupedResults {
        let bots: [NativeCommandItem]
        let conversations: [NativeCommandItem]
        let actions: [NativeCommandItem]
        var createFirst = false

        var all: [NativeCommandItem] { (createFirst ? actions + bots : bots + actions) + conversations }
    }

    private var workspace: NativeChatWorkspace { chat.nativeWorkspace }
    private var isBotPicker: Bool {
        if case .bots = scope { return true }
        return false
    }
    private var ids: String { isBotPicker ? "chat.bot-picker" : "shell.command-menu" }
    private var searchText: Binding<String> {
        Binding(get: { query }, set: { value in
            if NativeChatSearchResults.term(from: value) != NativeChatSearchResults.term(from: query) {
                keyboardSelection = nil
            }
            query = value
        })
    }

    var body: some View {
        let term = NativeChatSearchResults.term(from: query)
        let results = results(for: term)
        let rows = results.all
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                HStack(spacing: Theme.Space.sm) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.textSecondary)
                        .accessibilityHidden(true)
                    TextField(isBotPicker ? interfaceText("搜索 Bot") : interfaceText("搜索 Bot、聊天和操作"), text: searchText)
                        .textFieldStyle(.plain)
                        .focused($searching)
                        .submitLabel(.go)
                        .accessibilityIdentifier(ids + ".search")
                        .onSubmit {
                            let current = self.results(for: NativeChatSearchResults.term(from: query))
                            let fallback = isBotPicker ? current.bots.first : current.all.first
                            if let item = current.all.first(where: { $0.id == keyboardSelection }) ?? fallback {
                                onSelect(item.id)
                            }
                        }
                        .onKeyPress(.upArrow) { moveSelection(-1, proxy: proxy) }
                        .onKeyPress(.downArrow) { moveSelection(1, proxy: proxy) }
                        .onKeyPress { press in
                            guard press.modifiers == .command, let number = Int(press.characters) else { return .ignored }
                            let bots = self.results(for: NativeChatSearchResults.term(from: query)).bots
                            guard let item = bots.first(where: { $0.shortcut == number }) else { return .ignored }
                            onSelect(item.id)
                            return .handled
                        }
                    Button(interfaceText("关闭"), systemImage: "xmark", role: .cancel) { dismiss() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .frame(minWidth: 36, minHeight: 36)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier(ids + ".close")
                }
                .padding(.horizontal, Theme.Space.lg)
                .padding(.vertical, Theme.Space.sm)
                Divider()
                if rows.isEmpty {
                    if isBotPicker && term.isEmpty {
                        ContentUnavailableView(interfaceText("暂无 Bot"), systemImage: "person.crop.circle",
                                               description: workspace.online ? nil : Text(interfaceText("连接配对的 Mac 后可查看 Bot。")))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView(isBotPicker ? interfaceText("找不到匹配的 Bot") : interfaceText("找不到匹配项"), systemImage: "magnifyingglass")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    List {
                        if isBotPicker { resultSection("", items: results.actions) }
                        resultSection("Robotics", items: results.bots)
                        if !isBotPicker {
                            resultSection(interfaceText("操作"), items: results.actions)
                            resultSection(term.isEmpty ? interfaceText("最近聊天") : interfaceText("聊天"), items: results.conversations)
                        }
                    }
                    .listStyle(.plain)
                    .accessibilityIdentifier(ids + ".results")
                    .scrollContentBackground(.hidden)
                    .scrollDismissesKeyboard(.interactively)
                }
            }
        }
        .background(Theme.surface)
        .presentationDragIndicator(.visible)
        .task { searching = true }
        #if os(macOS)
        .frame(width: isBotPicker ? 360 : 520, height: 440)
        #endif
    }

    @ViewBuilder private func resultSection(_ heading: String, items: [NativeCommandItem]) -> some View {
        if !items.isEmpty {
            Section {
                ForEach(items) { item in
                    Button { onSelect(item.id) } label: {
                        HStack(spacing: Theme.Space.sm) {
                            if let bot = item.bot {
                                NativeBotAvatar(id: bot.id, bot: bot, size: 28, idleMotion: false)
                            } else {
                                Image(systemName: item.icon).foregroundStyle(Theme.textSecondary)
                                    .frame(width: 28, height: 28).accessibilityHidden(true)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title).scaledFont(.subheadline, weight: .medium).lineLimit(1)
                                if let subtitle = item.subtitle {
                                    Text(subtitle).scaledFont(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                            if item.checked {
                                Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                                    .accessibilityHidden(true)
                            }
                            #if os(macOS)
                            if let shortcut = item.shortcut {
                                Text("⌘\(shortcut)").scaledFont(.caption, design: .monospaced).foregroundStyle(Theme.textTertiary)
                            }
                            #endif
                        }
                        .frame(minHeight: 34)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(keyboardSelection == item.id ? Theme.accentSoft : Color.clear)
                    .accessibilityIdentifier(item.id.accessibilityID(in: ids))
                    .accessibilityAddTraits((item.checked || keyboardSelection == item.id) ? [.isSelected] : [])
                    .id(item.id)
                }
            } header: {
                if !heading.isEmpty { Text(heading) }
            }
        }
    }

    private func moveSelection(_ step: Int, proxy: ScrollViewProxy) -> KeyPress.Result {
        let rows = results(for: NativeChatSearchResults.term(from: query)).all
        guard !rows.isEmpty else { return .ignored }
        let index = rows.firstIndex { $0.id == keyboardSelection }
        let next = index.map { ($0 + step + rows.count) % rows.count } ?? (step > 0 ? 0 : rows.count - 1)
        keyboardSelection = rows[next].id
        proxy.scrollTo(rows[next].id)
        return .handled
    }

    private func results(for term: String) -> GroupedResults {
        let history = isBotPicker ? [] : chat.conversations.sorted { $0.updatedAt > $1.updatedAt }
        let workspaceID = workspace.workspaceID
        let recentBotChats = Dictionary(history.compactMap { conversation -> (String, Conversation)? in
            guard conversation.hostWorkspaceID == workspaceID, let id = conversation.botID,
                  !conversation.messages.isEmpty else { return nil }
            return (id, conversation)
        }, uniquingKeysWith: { first, _ in first })
        let roster = NativeBotSidebarGroup.expanded(bots: workspace.bots, sections: workspace.sections, searching: true)
            .flatMap(\.bots)
        let bots = workspaceID.map { id in
            roster.compactMap { bot -> NativeCommandItem? in
                let preview = recentBotChats[bot.id]?.preview
                let subtitle = bot.description.flatMap { $0.isEmpty ? nil : $0 } ?? preview
                let current = chat.activeConversation
                let item = NativeCommandItem(id: .bot(workspaceID: id, id: bot.id), title: bot.name,
                                             subtitle: subtitle, bot: bot,
                                             checked: isBotPicker && current?.hostWorkspaceID == id && current?.botID == bot.id)
                return item.matches(term) || (!term.isEmpty && preview?.localizedStandardContains(term) == true) ? item : nil
            }
        } ?? []
        let limit = isBotPicker ? bots.count : (term.isEmpty ? 9 : 60)
        let visibleBots = bots.prefix(limit).enumerated().map { index, item in
            var item = item
            if index < 9 { item.shortcut = index + 1 }
            return item
        }
        let conversations = history.lazy.filter { conversation in
            term.isEmpty || conversation.displayTitle.localizedStandardContains(term) ||
                (conversation.displayTitle == "New Chat" && "新聊天".localizedStandardContains(term))
        }.prefix(term.isEmpty ? 5 : 30).map { conversation in
            NativeCommandItem(id: .chat(conversation.id),
                              title: conversation.displayTitle == "New Chat" ? interfaceText("新聊天") : conversation.displayTitle,
                              subtitle: conversation.botName, icon: "bubble.left")
        }
        return GroupedResults(bots: visibleBots, conversations: Array(conversations),
                              actions: actions.filter { $0.matches(term) }, createFirst: isBotPicker)
    }

    private var actions: [NativeCommandItem] {
        let newBot = workspace.workspaceID.flatMap { id in
            workspace.manageBot.map { _ in NativeCommandItem(id: .newBot(workspaceID: id), title: interfaceText("新建 Bot"), icon: "plus") }
        }
        guard case let .commands(appearance, allowsWorkbench, allowsBotWorkbench) = scope else {
            return newBot.map { [$0] } ?? []
        }
        var items: [NativeCommandItem] = [
            .init(id: .newChat, title: interfaceText("新聊天"), icon: "square.and.pencil"),
            .init(id: .historySearch, title: interfaceText("搜索聊天消息"), icon: "text.magnifyingglass"),
            .init(id: .models, title: interfaceText("模型管理"), icon: "externaldrive"),
            .init(id: .settings, title: interfaceText("设置"), icon: "gearshape"),
            .init(id: .skills, title: interfaceText("技能"), icon: "scroll"),
        ]
        if let newBot { items.insert(newBot, at: 1) }
        if allowsWorkbench { items.append(.init(id: .workbench, title: interfaceText("连接旧工作台"), icon: "link")) }
        if allowsBotWorkbench, let target = NativeBotProfileTarget(chat.activeConversation),
           workspace.canOpenWorkbench(botID: target.botID, workspaceID: target.workspaceID) {
            let name = target.resolve(in: workspace)?.name ?? target.name
            for panel in NativeBotWorkbenchRequest.Panel.allCases {
                let request = NativeBotWorkbenchRequest(workspaceID: target.workspaceID, botID: target.botID, panel: panel,
                                                        conversationID: panel == .workspaceTask || panel == .files ? chat.activeID : nil)
                items.append(.init(id: .botWorkbench(request), title: interfaceText("\(name) 的\(panel.title)"), icon: panel.icon))
            }
        }
        for (mode, title, icon) in [(AppearanceMode.system, interfaceText("跟随系统外观"), "display"),
                                    (.light, interfaceText("浅色外观"), "sun.max"), (.dark, interfaceText("深色外观"), "moon")] {
            items.append(.init(id: .appearance(mode), title: title, icon: icon,
                               checked: appearance == mode))
        }
        return items
    }
}
