// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(macOS)
import AppKit
import AppUI
import SwiftUI

/// Composer controls for ESPA's coding mode on the Mac: the project folder this chat works in, and
/// Build (edit files, run commands with approval) or Plan (read and plan only).
struct CodingControls: View {
    let chat: ChatStore
    @State private var showingChanges = false

    private var coding: ConversationCoding { chat.conversationCoding ?? .init() }

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            Menu {
                Button(interfaceText("选择项目文件夹…"), systemImage: "folder.badge.plus") { chooseFolder() }
                Button(interfaceText("本对话的全部改动…"), systemImage: "doc.on.doc") { showingChanges = true }
                if coding.directory != nil {
                    Button(interfaceText("在 Finder 中显示"), systemImage: "folder") {
                        if let path = coding.directory { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path) }
                    }
                    Divider()
                    Button(interfaceText("不使用项目文件夹"), systemImage: "xmark.circle") {
                        update { $0.directory = nil }
                    }
                }
            } label: {
                Label(coding.folderName ?? interfaceText("项目文件夹"),
                      systemImage: coding.directory == nil ? "folder" : "folder.fill")
                    .lineLimit(1)
            }
            .menuStyle(.button)
            .fixedSize()
            .scaledFont(.callout, weight: .medium)
            .help(coding.directory ?? interfaceText("选择一个项目文件夹，ESPA 会在里面读写代码、运行命令。"))
            .accessibilityIdentifier("composer.coding.folder")

            Picker(interfaceText("模式"), selection: Binding(
                get: { coding.mode },
                set: { mode in update { $0.mode = mode } }
            )) {
                Text(interfaceText("执行")).tag(ConversationCoding.Mode.build)
                Text(interfaceText("规划")).tag(ConversationCoding.Mode.plan)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help(coding.mode == .build
                  ? interfaceText("执行：可以修改文件、运行命令（运行命令前会请你确认）。")
                  : interfaceText("规划：只阅读和分析，给出方案，不改动任何文件。"))
            .accessibilityIdentifier("composer.coding.mode")
        }
        .disabled(chat.isStreaming)
        .sheet(isPresented: $showingChanges) { CodingChangesSheet(chat: chat) }
    }

    private func update(_ change: (inout ConversationCoding) -> Void) {
        var value = coding
        change(&value)
        chat.conversationCoding = value
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = interfaceText("使用此文件夹")
        panel.message = interfaceText("ESPA 会在这个文件夹里读写代码、运行命令。")
        if let current = coding.directory { panel.directoryURL = URL(fileURLWithPath: current) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        update { $0.directory = url.standardizedFileURL.path }
    }
}

/// Every file this conversation's coding session changed, newest state, as diffs.
struct CodingChangesSheet: View {
    let chat: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var result: NativeCodingResult?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                Text(interfaceText("本对话的全部改动")).font(.headline)
                if let files = result?.files, !files.isEmpty {
                    DiffStat(additions: files.reduce(0) { $0 + $1.additions }, deletions: files.reduce(0) { $0 + $1.deletions })
                }
                Spacer()
                Button(interfaceText("完成")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if let folder = result?.directory {
                Label(folder, systemImage: "folder").scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            if let error {
                Text(verbatim: error).foregroundStyle(Theme.textSecondary)
            } else if let result {
                if result.files.isEmpty {
                    Text(interfaceText("还没有改动任何文件。")).foregroundStyle(Theme.textSecondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Theme.Space.sm) {
                            ForEach(result.files) { file in DiffBlock(file: file) }
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .padding(20)
        .frame(width: 720, height: 560)
        .task {
            do { result = try await chat.codingChanges() }
            catch { self.error = error.localizedDescription }
        }
        .accessibilityIdentifier("coding.changes-sheet")
    }
}
#endif
