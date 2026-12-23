// SPDX-License-Identifier: MIT
#if os(macOS)
import SwiftUI
import AppUI
import UniformTypeIdentifiers

struct MacHistoryImport: View {
    let chat: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var choosing = false
    @State private var busy = false
    @State private var preview: HistoryImport?
    @State private var undo: UUID?
    @State private var status = ""

    private var batches: [HistoryOrigin] {
        var known = Set<UUID>()
        return chat.conversations.compactMap(\.historyOrigin).filter { known.insert($0.batch).inserted }
            .sorted { $0.importedAt > $1.importedAt }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(interfaceText("导入聊天记录")).font(.title2.bold())
                Spacer()
                Button(interfaceText("完成")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(interfaceText("选择 Electron 或 Mac 导出的 JSON 副本（最多 32 MB）。仅保留标题、时间、对话正文和内嵌 JPEG。正文原样保留，请先移除敏感内容。"))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(interfaceText("选择导出副本…"), systemImage: "doc.badge.plus") { choosing = true }
                if busy { ProgressView().controlSize(.small) }
                Text(status).font(.callout)
            }
            if let preview {
                let rows = preview.newChats(excluding: chat.conversations)
                let ignored = preview.skipped + preview.chats.count - rows.count
                HStack {
                    Text(verbatim: "\(preview.source)  ·  \(rows.count) " + interfaceText("条会话"))
                    Text(verbatim: interfaceText("跳过重复或空会话") + " \(ignored)  ·  " +
                         interfaceText("缺失图片") + " \(preview.omittedPictures)")
                        .foregroundStyle(.secondary)
                }.font(.callout)
                List(rows) { row in
                    HStack {
                        Text(verbatim: row.title).lineLimit(1)
                        Spacer()
                        Text(verbatim: "\(row.messages.count) " + interfaceText("条消息"))
                        Text(row.updatedAt, style: .date).foregroundStyle(.secondary)
                    }
                }.frame(minHeight: 95)
                Button(interfaceText("确认导入")) {
                    perform {
                        let count = try await chat.applyHistory(preview)
                        self.preview = nil
                        status = interfaceText("已导入会话数") + " \(count)"
                    }
                }.buttonStyle(.borderedProminent).disabled(rows.isEmpty)
            }
            Divider()
            Text(interfaceText("导入批次")).font(.headline)
            if batches.isEmpty {
                Text(interfaceText("尚无导入记录")).foregroundStyle(.secondary)
                Spacer()
            } else {
                List(batches, id: \.batch) { origin in
                    HStack {
                        Text(verbatim: origin.source + " · " + String(origin.batch.uuidString.prefix(8)))
                        Spacer()
                        Text(origin.importedAt, format: .dateTime.month().day().hour().minute())
                        Button(interfaceText("撤销批次…")) { undo = origin.batch }
                    }
                }.frame(minHeight: 84)
            }
        }
        .padding(24).frame(width: 590, height: 565)
        .disabled(busy).interactiveDismissDisabled(busy)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.json]) { result in
            preview = nil
            perform {
                let url = try result.get()
                preview = try await Task.detached(priority: .userInitiated) { try HistoryImport.read(url) }.value
            }
        }
        .alert(interfaceText("删除这批导入的会话和图片？"),
               isPresented: Binding(get: { undo != nil }, set: { if !$0 { undo = nil } }), presenting: undo) { batch in
            Button(interfaceText("取消"), role: .cancel) {}
            Button(interfaceText("撤销导入"), role: .destructive) {
                perform {
                    try await chat.undoHistory(batch)
                    status = interfaceText("已撤销导入")
                }
            }
        } message: { batch in
            Text(verbatim: String(batch.uuidString.prefix(8)) + " · " +
                 interfaceText("删除后无法恢复。若会话已更改或有草稿，整批保留。"))
        }
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        busy = true
        status = ""
        Task { @MainActor in
            defer { busy = false }
            do { try await work() }
            catch {
                status = interfaceText("操作未完成，请检查格式、会话更改或草稿。")
            }
        }
    }
}
#endif
