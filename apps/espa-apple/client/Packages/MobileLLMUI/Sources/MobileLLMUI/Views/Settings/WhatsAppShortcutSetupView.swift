// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(iOS)
import AppUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import DAPACore

@MainActor
public struct WhatsAppShortcutSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var copied = false
    let savedName: String?
    let onSave: (String) -> Void

    public init(savedName: String?, onSave: @escaping (String) -> Void) {
        self.savedName = savedName
        self.onSave = onSave
        _name = State(initialValue: savedName ?? WhatsAppDraft.newShortcutName())
    }

    private var validName: String? { WhatsAppDraft.validatedShortcutName(name) }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(interfaceText("快捷指令全名"), text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("dapa.whatsapp.shortcut-name")
                    Button(copied ? interfaceText("已复制") : interfaceText("复制名称")) {
                        guard let validName else { return }
                        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: validName]], options: [
                            .localOnly: true,
                            .expirationDate: Date().addingTimeInterval(300),
                        ])
                        copied = true
                    }.disabled(validName == nil)
                    Button(interfaceText("生成专用名称")) { name = WhatsAppDraft.newShortcutName() }
                } header: {
                    Text(interfaceText("本机快捷指令名称"))
                } footer: {
                    Text(interfaceText("使用 ESPA 生成的专用名称，并把它保存在本机。"))
                }
                Section(interfaceText("设置快捷指令")) {
                    Text(interfaceText("在「快捷指令」中创建同名指令。将「快捷指令输入」转为词典，分别读取 recipient 和 message 的值。"))
                    Text(interfaceText("打开 WhatsApp 的动作列表，在「其他（Other）」中选择显示为 Send [Message] to [Recipients] 的动作。"))
                    Text(interfaceText("将 message 的值接到 Message，将 recipient 的值接到 Recipients。每次运行时，ESPA 都会传入这两个值。"))
                    Text(interfaceText("展开动作的蓝色箭头，将 Show Compose Sheet 设为关闭。发送前在 ESPA 核对收件人和正文并确认。"))
                    Text(interfaceText("在发送操作之后输出 \(WhatsAppShortcutCallback.completionMarker)，用于确认快捷指令已运行完成。"))
                    Button(interfaceText("打开快捷指令")) {
                        guard let url = URL(string: "shortcuts://") else { return }
                        Task { await UIApplication.shared.open(url) }
                    }
                }
                Section {
                    Button(interfaceText("启用发送")) {
                        guard let validName else { return }
                        onSave(validName)
                        dismiss()
                    }
                    .disabled(validName == nil)
                    .accessibilityIdentifier("dapa.whatsapp.enable-shortcut")
                    if savedName != nil {
                        Button(interfaceText("在 ESPA 中停用发送"), role: .destructive) {
                            onSave("")
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(interfaceText("WhatsApp 快捷指令"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(interfaceText("取消")) { dismiss() } }
            }
            .onChange(of: name) { _, _ in copied = false }
        }
    }
}

#endif
