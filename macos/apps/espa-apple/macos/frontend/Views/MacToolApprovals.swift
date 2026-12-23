// SPDX-License-Identifier: MIT
#if os(macOS)
import AppUI
import AgentContracts
import MobileLLMUI
import SwiftUI

extension MacProjectCommand {
    var title: String {
        switch self {
        case .path: interfaceText("当前目录")
        case .list: interfaceText("列出文件")
        case .disk: interfaceText("卷可用空间")
        }
    }
}

extension View {
    func macNativeTaskActions() -> some View {
        modifier(MacNativeTaskApprovals())
    }
}

private struct MacNativeTaskApprovals: ViewModifier {
    let state = MacNativeToolState.shared
    func body(content: Content) -> some View {
        let pending = state.pending
        content.sheet(isPresented: Binding(get: { state.pending?.showsPreview == true }, set: {
            if !$0, let pending, pending.showsPreview { state.approve(pending.id, false) }
        })) {
            if let pending, let proposal = pending.proposal {
                if let fields = pending.displayFields, !fields.isEmpty {
                    EditableApprovalSheet(proposal: proposal, fields: fields,
                                          deny: { state.approve(pending.id, false) },
                                          confirm: { values in state.approve(pending.id, values: values) })
                        .id(pending.id)
                } else {
                    CodingApprovalSheet(proposal: proposal,
                                        deny: { state.approve(pending.id, false) },
                                        allowOnce: { state.approve(pending.id, true) },
                                        allowAlways: { state.approveAlways(pending.id) })
                }
            }
        }
        .alert(interfaceText("允许 Bot 在此 Mac 执行？"), isPresented: Binding(get: { state.pending != nil && state.pending?.showsPreview != true }, set: {
            if !$0, let pending, !pending.showsPreview { state.approve(pending.id, false) }
        }), presenting: pending) { approval in
            Button(interfaceText("取消"), role: .cancel) { state.approve(approval.id, false) }
            Button(interfaceText("仅本次允许")) { state.approve(approval.id, true) }
        } message: { approval in
            switch approval.action {
            case .command(let command, let directory):
                Text(interfaceText("\(command.display)\n工作目录：\(directory.canonical.path)"))
            case .chatBrowser(let detail), .app(let detail):
                Text(verbatim: detail)
            case .browser(let url, let mode):
                Text("\(mode == .read ? "在独立会话读取网页" : "在 ESPA 面板打开网页")\n\(url.absoluteString)")
            }
        }
    }
}

/// A missing recipient and a final send have separate cards, labels and decisions.
private struct TaskSourceReview: View {
    let sources: [MacNativeToolState.Proposal.Source]

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(interfaceText("原稿查证来源 · 仅供核对，不随邮件发送"))
                .font(.caption.weight(.medium))
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(sources.indices, id: \.self) { index in
                        let source = sources[index]
                        let checked = Date(timeIntervalSince1970: Double(source.checkedAt) / 1_000)
                        if index > 0 { Divider() }
                        Text(verbatim: source.title)
                            .fontWeight(.semibold)
                            .accessibilityIdentifier("send.source.\(index).title")
                        Text(verbatim: interfaceText("查证于 \(checked.formatted(date: .abbreviated, time: .standard))"))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("send.source.\(index).checkedAt")
                        Text(verbatim: source.url)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("send.source.\(index).url")
                        Text(verbatim: source.claims.joined(separator: "、"))
                            .accessibilityIdentifier("send.source.\(index).claims")
                    }
                }
                .textSelection(.enabled)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            .frame(height: 112)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

struct EditableApprovalSheet: View {
    let proposal: MacNativeToolState.Proposal
    let fields: [MacNativeToolState.EditableField]
    let deny: () -> Void
    let confirm: ([String: String]) -> Void
    @State private var values: [String: String] = [:]

    private func binding(_ field: MacNativeToolState.EditableField) -> Binding<String> {
        Binding(get: { values[field.key] ?? field.value }, set: { values[field.key] = $0 })
    }
    private var complete: Bool {
        fields.allSatisfy {
            !(values[$0.key] ?? $0.value).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
    private var changed: Bool { fields.contains { values[$0.key] != nil && values[$0.key] != $0.value } }
    private var clarifies: Bool { proposal.operation == "understand" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: clarifies ? "at" : proposal.title == "微信消息" ? "message" : "envelope")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(clarifies ? interfaceText("补充收件人") : proposal.heading ?? interfaceText("确认发送？"))
                        .font(.headline)
                    Text(verbatim: clarifies ? interfaceText("请补充一个收件邮箱。此步不会发送邮件。")
                        : proposal.title ?? interfaceText("操作"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if proposal.operation == "mail_send", let sender = proposal.sender {
                Text(verbatim: proposal.channel == "smtp" ? interfaceText("SMTP · 发件人 \(sender)")
                     : interfaceText("网页邮箱 · 发件人 \(sender)"))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("send.edit.sender")
            }
            ForEach(fields) { field in
                let label = clarifies ? (field.value.isEmpty ? interfaceText("收件人") : interfaceText("建议收件人")) : field.label
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if field.multiline == true {
                        TextEditor(text: binding(field))
                            .font(.body)
                            .frame(minHeight: 90, maxHeight: 220)
                            .padding(6)
                            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
                            .accessibilityLabel(Text(verbatim: label))
                            .accessibilityIdentifier("send.edit.\(field.key)")
                    } else {
                        TextField("", text: binding(field))
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(Text(verbatim: label))
                            .accessibilityIdentifier(clarifies ? "task.clarify.to" : "send.edit.\(field.key)")
                    }
                }
            }
            if proposal.operation == "mail_send", let sources = proposal.sources {
                TaskSourceReview(sources: sources)
            }
            let reviewed: [(PrivacySource, String)] = fields.map { field in
                let recipient = PrivacyDetector.isRecipient(field.key)
                return (recipient ? .recipient : .toolArguments, values[field.key] ?? field.value)
            }
            let invalidMail = proposal.operation == "mail_send" && (reviewed.count != 3 ||
                !MacNativeToolState.Proposal.validMailEdits(to: reviewed[0].1, subject: reviewed[1].1, body: reviewed[2].1))
            let invalidRecipient = clarifies && (reviewed.count != 1 || !proposal.matchesClarification() ||
                !NativeChatMail.validRecipient(reviewed[0].1))
            let blocked = BusinessFieldReview.needsEditing(reviewed)
            ChatDraftPrivacyAdvisory(fields: reviewed)
            if blocked {
                Text(BusinessFieldReview.warning).font(.caption).foregroundStyle(.red)
            } else if invalidRecipient && complete {
                Text(interfaceText("请填写一个完整的收件邮箱。")).font(.caption).foregroundStyle(.red)
            } else if invalidMail && complete {
                Text(interfaceText("请核对单一收件人地址、主题和正文。")).font(.caption).foregroundStyle(.red)
            } else if changed && !clarifies {
                Text(interfaceText("将按修改后的内容发送。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(clarifies ? interfaceText("取消") : proposal.cancelLabel ?? interfaceText("取消"), role: .cancel, action: deny)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(clarifies ? "task.clarify.cancel" : "send.edit.cancel")
                Spacer()
                Button(clarifies ? interfaceText("继续拟稿") : proposal.confirmLabel ?? interfaceText("确认发送")) {
                    // End composition before sending. A newly committed edit needs another review.
                    let editor = NSApp.keyWindow?.firstResponder as? NSTextView
                    let composing = editor?.hasMarkedText() == true
                    guard NSApp.keyWindow?.makeFirstResponder(nil) != false, !composing else { return }
                    var result: [String: String] = [:]
                    for (field, checked) in zip(fields, reviewed) {
                        let current = values[field.key] ?? field.value
                        guard current.utf8.elementsEqual(checked.1.utf8) else { return }
                        result[field.key] = current
                    }
                    confirm(result)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!complete || blocked || invalidMail || invalidRecipient)
                .accessibilityIdentifier(clarifies ? "task.clarify.continue" : "send.edit.confirm")
                // AppKit can retain the default action with the draft from an earlier render.
                .id(reviewed.map { Data($0.1.utf8) })
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

struct CodingApprovalSheet: View {
    let proposal: MacNativeToolState.Proposal
    let deny: () -> Void
    let allowOnce: () -> Void
    let allowAlways: () -> Void

    private var isRobot: Bool { ChatApprovalEvent.robotOperations.contains(proposal.operation ?? "") }

    private var operationTitle: String {
        switch proposal.operation {
        case "robot_submit_task": interfaceText("提交机器人任务")
        case "robot_get_task": interfaceText("查询机器人任务")
        case "robot_cancel_task": interfaceText("请求取消机器人任务")
        default: proposal.title ?? interfaceText("操作")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: proposal.previewSymbol)
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(isRobot ? interfaceText("允许 ESPA 向机器人发送本次请求？") :
                            proposal.heading ?? interfaceText("允许 ESPA 在此 Mac 执行？"))
                        .font(.headline)
                    Text(verbatim: operationTitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            ScrollView {
                Text(verbatim: proposal.preview ?? "")
                    .font(proposal.heading == nil ? .system(.body, design: .monospaced) : .body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(minHeight: 44, maxHeight: 220)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
            .accessibilityIdentifier("coding.approval.preview")
            ChatDraftPrivacyAdvisory(fields: [(.toolArguments, proposal.preview ?? ""),
                                               (.workspace, proposal.workingDirectory ?? "")])
            if let folder = proposal.workingDirectory {
                Label(folder, systemImage: "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if proposal.allowsAlways == true, let pattern = proposal.alwaysPattern {
                Text(interfaceText("「本对话总是允许」会记住：\(pattern)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(proposal.cancelLabel ?? interfaceText("取消"), role: .cancel, action: deny)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("coding.approval.deny")
                Spacer()
                if proposal.allowsAlways == true {
                    Button(interfaceText("本对话总是允许"), action: allowAlways)
                        .accessibilityIdentifier("coding.approval.always")
                }
                Button(proposal.confirmLabel ?? interfaceText("仅本次允许"), action: allowOnce)
                    .keyboardShortcut(isRobot ? nil : .defaultAction)
                    .accessibilityIdentifier("coding.approval.once")
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
#endif
