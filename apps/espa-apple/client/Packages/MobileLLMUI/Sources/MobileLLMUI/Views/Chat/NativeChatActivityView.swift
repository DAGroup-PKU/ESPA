// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import SwiftUI
import AppUI

struct NativeChatActivityButton: View {
    var selected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: selected ? "bell.fill" : "bell")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(selected ? Theme.accent : Theme.textSecondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .background(selected ? Theme.accentSoft : .clear, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(selected ? interfaceText("返回 Bot 列表") : interfaceText("本机活动"))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityIdentifier("chat.activity.toggle")
        .help(selected ? interfaceText("返回 Bot 列表") : interfaceText("本机活动"))
    }
}

struct NativeChatActivityView: View {
    let chat: ChatStore
    let agentRuns: AgentRunStore?
    let onClose: () -> Void
    let onOpen: (NativeChatActivity.Row) -> Void

    @State private var query = ""
    @State private var status: NativeChatActivity.Status?
    @State private var days: Int?
    @State private var collapsed: Set<NativeChatActivity.Section> = []
    @State private var result: Result?
    @Environment(\.scenePhase) private var scenePhase

    private struct Result: Equatable {
        let filter: NativeChatActivity.Filter
        let rows: [NativeChatActivity.Row]
    }

    private var filter: NativeChatActivity.Filter {
        .init(query: NativeChatSearchResults.term(from: query), status: status, days: days)
    }

    var body: some View {
        let filter = filter
        VStack(spacing: 0) {
            HStack(spacing: Theme.Space.xs) {
                Text(interfaceText("本机活动"))
                    .scaledFont(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                NativeChatActivityButton(selected: true, action: onClose)
            }
            .padding(.horizontal, Theme.Space.lg)

            HStack(spacing: Theme.Space.xs) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
                TextField(interfaceText("搜索活动"), text: $query)
                    .textFieldStyle(.plain)
                    .scaledFont(.subheadline)
                    .accessibilityIdentifier("chat.activity.search")
                if !query.isEmpty {
                    Button(interfaceText("清除搜索"), systemImage: "xmark.circle.fill") { query = "" }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
                filters
            }
            .padding(.leading, Theme.Space.sm)
            .padding(.trailing, Theme.Space.xs)
            .frame(minHeight: 40)
            .background(Theme.surface2, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.hairline).allowsHitTesting(false))
            .padding(.horizontal, Theme.Space.md)
            .padding(.bottom, Theme.Space.xs)

            if let result, result.filter == filter {
                if result.rows.isEmpty {
                    ContentUnavailableView(filter == .init() ? interfaceText("暂无活动") : interfaceText("没有匹配的活动"),
                                           systemImage: filter == .init() ? "bell" : "magnifyingglass")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    activityList(result.rows)
                }
            } else {
                ProgressView(interfaceText("正在读取本机活动…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.bg)
        .task(id: scenePhase == .active ? filter : nil) {
            // Refresh only while this pane is presented. Sampling state here keeps transport
            // progress and streamed text out of the sidebar's SwiftUI observation graph.
            guard scenePhase == .active else { return }
            await refresh(filter)
        }
    }

    private var filters: some View {
        Menu {
            Picker(interfaceText("状态"), selection: $status) {
                Text(interfaceText("所有状态")).tag(nil as NativeChatActivity.Status?)
                ForEach(NativeChatActivity.Status.allCases) { value in
                    Text(value.title).tag(Optional(value))
                }
            }
            Picker(interfaceText("时间"), selection: $days) {
                Text(interfaceText("全部时间")).tag(nil as Int?)
                Text(interfaceText("今天")).tag(Int?.some(1))
                Text(interfaceText("最近 7 天")).tag(Int?.some(7))
                Text(interfaceText("最近 30 天")).tag(Int?.some(30))
            }
            if status != nil || days != nil {
                Button(interfaceText("清除筛选")) { status = nil; days = nil }
            }
        } label: {
            Image(systemName: status != nil || days != nil ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                .frame(minWidth: 36, minHeight: 40)
        }
        .menuStyle(.borderlessButton)
        #if os(macOS)
        .menuIndicator(.hidden)
        .fixedSize()
        #endif
        .accessibilityLabel(interfaceText("筛选活动"))
        .accessibilityIdentifier("chat.activity.filters")
    }

    private func activityList(_ rows: [NativeChatActivity.Row]) -> some View {
        let grouped = Dictionary(grouping: rows, by: \.section)
        return List {
            ForEach(NativeChatActivity.Section.allCases) { section in
                if let items = grouped[section] {
                    DisclosureGroup(isExpanded: Binding(get: { !collapsed.contains(section) }, set: { open in
                        if open { collapsed.remove(section) } else { collapsed.insert(section) }
                    })) {
                        ForEach(items) { item in
                            Button { onOpen(item) } label: { activityRow(item) }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("chat.activity.row." + item.id.uuidString)
                        }
                    } label: {
                        Text("\(section.title)（\(items.count)）")
                            .scaledFont(.subheadline, weight: .semibold)
                    }
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.sidebar)
        #endif
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("chat.activity.list")
    }

    private func activityRow(_ row: NativeChatActivity.Row) -> some View {
        HStack(spacing: Theme.Space.sm) {
            if let id = row.botID {
                NativeBotAvatar(id: id, bot: row.bot, size: 28, working: row.status == .working, idleMotion: false)
            } else {
                Image(systemName: "bubble.left")
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                SensitiveChatText.plain(row.botName ?? row.title)
                    .scaledFont(.subheadline, weight: .medium)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                if let name = row.botName, row.title != name {
                    SensitiveChatText.plain(row.title).scaledFont(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                if !row.preview.isEmpty, row.preview != row.title {
                    SensitiveChatText.plain(row.preview).scaledFont(.caption).foregroundStyle(Theme.textSecondary).lineLimit(2)
                }
                HStack(spacing: Theme.Space.xs) {
                    Text(row.status.title)
                        .fontWeight(.medium)
                        .foregroundStyle(row.status == .failed ? Theme.danger : (row.section == .attention ? Theme.fitAmber : Theme.accent))
                    Text(Format.relative(row.updatedAt)).foregroundStyle(Theme.textTertiary)
                }
                .scaledFont(.caption2)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func refresh(_ filter: NativeChatActivity.Filter) async {
        while !Task.isCancelled {
            let workspace = chat.nativeWorkspace
            let snapshot = NativeChatActivity.Snapshot(conversations: chat.conversations, workspaceID: workspace.workspaceID,
                bots: workspace.bots, attention: workspace.attention.activitySnapshot, activeMessageID: chat.streamingMessageID,
                agentRuns: agentRuns?.activitySnapshot() ?? [:])
            let worker = Task.detached(priority: .utility) { snapshot.rows(matching: filter, now: Date()) }
            let rows = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            let next = Result(filter: filter, rows: rows)
            if next != result { result = next }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }
}
