// SPDX-License-Identifier: MIT
#if os(macOS)
import AppKit
import SwiftUI

struct WorkControls: View {
    @Environment(\.macChatViews) private var macChatViews
    @Bindable var chat: ChatStore
    @State private var document: WorkDocument?
    @State private var error: String?

    @ViewBuilder private var project: some View {
        if chat.offersCoding {
            macChatViews?.codingControls(
                coding: Binding(get: { chat.conversationCoding ?? .init(mode: .plan) },
                                set: { chat.conversationCoding = $0 }),
                isStreaming: chat.isStreaming, exitProject: nil
            ) { AnyView(CodingChangesSheet(chat: chat)) }
        }
    }

    private var fileAndApproval: some View {
        HStack {
            Button("打开文件", systemImage: "doc.text", action: open)
                .disabled(chat.isStreaming)
                .accessibilityIdentifier("work.openFile")
            Spacer(minLength: 0)
            if chat.usesHost && chat.nativeWorkspace.supportsApprovalModes {
                macChatViews?.approvalModePicker(selection: $chat.workApprovalMode)
            }
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                project
                fileAndApproval
            }
            VStack(alignment: .leading) {
                project
                fileAndApproval
            }
        }
        .controlSize(.small)
        .sheet(item: $document) { file in
            WorkEditor(document: file) { snapshot in
                guard chat.workspaceMode == .work, chat.canAttachMoreDocuments else {
                    throw ChatDocument.ImportError.tooManyFiles
                }
                try chat.stageDocument(snapshot, at: chat.attachmentTarget)
            }
        }
        .alert("无法打开文件", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好") { error = nil }
        } message: { Text(error ?? "") }
    }

    private func open() {
        let panel = NSOpenPanel()
        panel.message = "选择 UTF-8 文本或代码文件。仅在编辑器中打开，不会自动发送给模型。"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if let path = chat.conversationCoding?.directory { panel.directoryURL = URL(fileURLWithPath: path) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { document = try WorkDocument(url: url) }
        catch { self.error = error.localizedDescription }
    }
}

private struct WorkEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var document: WorkDocument
    @State private var error: String?
    @State private var discard = false
    let attach: (ChatDocument) throws -> Void

    init(document: WorkDocument, attach: @escaping (ChatDocument) throws -> Void) {
        self.attach = attach
        _document = State(initialValue: document)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(document.url.path, systemImage: "doc.text").lineLimit(1).truncationMode(.middle)
            TextEditor(text: $document.text)
                .font(.system(.body, design: .monospaced))
                .autocorrectionDisabled()
                .border(.secondary.opacity(0.3))
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Text(document.changed ? "尚未保存" : "本地文件").foregroundStyle(.secondary)
                Spacer()
                Button("附加到工作会话") {
                    do {
                        try attach(ChatDocument(name: document.url.lastPathComponent, text: document.text))
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }
                .disabled(document.changed || document.text.isEmpty)
                .help("保存后，将文本快照放入输入框。发送前可以移除。")
                Button("关闭") {
                    if document.changed { discard = true } else { dismiss() }
                }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do { try document.save(); error = nil }
                    catch { self.error = error.localizedDescription }
                }
                .keyboardShortcut("s", modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(!document.changed)
            }
        }
        .padding(18).frame(minWidth: 600, idealWidth: 760, minHeight: 420, idealHeight: 550)
        .interactiveDismissDisabled(document.changed)
        .confirmationDialog("放弃尚未保存的改动？", isPresented: $discard) {
            Button("放弃改动", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        }
    }
}
#endif
