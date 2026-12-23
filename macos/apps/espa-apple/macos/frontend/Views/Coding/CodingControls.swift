// SPDX-License-Identifier: MIT
#if os(macOS)
import AppKit
import AppUI
import MobileLLMUI
import SwiftUI

struct CodingControls: View {
    @Binding var coding: ConversationCoding
    let isStreaming: Bool
    var exitProject: (() -> Void)? = nil
    let changes: () -> AnyView
    @State private var showingChanges = false

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            Menu {
                Button(interfaceText("选择项目文件夹…"), systemImage: "folder.badge.plus") { chooseFolder() }
                Button(interfaceText("本对话的全部改动…"), systemImage: "doc.on.doc") { showingChanges = true }
                if coding.directory != nil {
                    Button(interfaceText("在 Finder 中显示"), systemImage: "folder") { showInFinder() }
                    Divider()
                    Button(interfaceText("改用默认项目"), systemImage: "folder") {
                        coding.directory = nil
                    }
                }
                if let exitProject {
                    Button(interfaceText("退出项目模式"), systemImage: "xmark.circle", action: exitProject)
                        .accessibilityIdentifier("composer.coding.exit")
                }
            } label: {
                Label(coding.folderName ?? interfaceText(exitProject == nil ? "项目文件夹" : "默认项目"),
                      systemImage: coding.directory == nil ? "folder" : "folder.fill")
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 160)
            }
            .menuStyle(.button)
            .fixedSize()
            .scaledFont(.callout, weight: .medium)
            .help(coding.directory ?? interfaceText("选择一个项目文件夹，ESPA 会在里面读写代码、运行命令。"))
            .accessibilityIdentifier("composer.coding.folder")

            Picker(interfaceText("模式"), selection: $coding.mode) {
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
        .disabled(isStreaming)
        .sheet(isPresented: $showingChanges, content: changes)
    }

    func showInFinder(using reveal: @MainActor (String) -> Void = { path in
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }) {
        if let directory = coding.directory { reveal(directory) }
    }

    func chooseFolder(using select: @MainActor (String?) -> URL? = openPanel) {
        guard !isStreaming, let url = select(coding.directory), !isStreaming else { return }
        coding.directory = url.standardizedFileURL.path
    }

    private static func openPanel(current: String?) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = interfaceText("使用此文件夹")
        guard let account = getpwuid(getuid()) else { return nil }
        let root = URL(fileURLWithPath: String(cString: account.pointee.pw_dir), isDirectory: true)
            .appending(path: "Library/Application Support/ESPA2-Dev/home/Projects", directoryHint: .isDirectory)
        panel.message = interfaceText("请选择或新建 Projects 内的项目子目录。")
        panel.directoryURL = current.flatMap { $0.hasPrefix(root.path + "/") ? URL(fileURLWithPath: $0) : nil } ?? root
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        guard url.standardizedFileURL.path.hasPrefix(root.path + "/") else {
            let alert = NSAlert()
            alert.messageText = interfaceText("项目必须位于 ESPA 2 的专属目录内。")
            alert.informativeText = root.path
            alert.runModal()
            return nil
        }
        return url
    }
}
#endif
