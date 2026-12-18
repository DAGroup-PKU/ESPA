// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import DAPACore
import MobileLLMUI
import SwiftUI
import AppUI
#if os(iOS)
import Contacts
import ContactsUI
import MessageUI
#elseif os(macOS)
import AppKit
#endif

struct PhoneMessageDraft: Identifiable {
    let id = UUID()
    let text: String
    let proposal: NativeMessageProposal?

    init(text: String) {
        proposal = NativeMessageProposal(reply: text)
        self.text = proposal?.body ?? text
    }

    var messagesNumber: String? {
        guard let proposal, proposal.channel == .messages else { return nil }
        return WhatsAppDraft.internationalNumber(proposal.recipient)
    }

    var messagesRecipientSuggestion: String? {
        guard let proposal, proposal.channel == .messages, messagesNumber == nil else { return nil }
        return proposal.recipient
    }
}

private struct AppleMessagesRecipientFields: View {
    @Binding var number: String
    let suggestion: String?

    var body: some View {
        if let suggestion {
            LabeledContent(interfaceText("建议收件人"), value: suggestion)
                .accessibilityIdentifier("dapa.phone-message.recipient-suggestion")
        }
        TextField(interfaceText("国际号码（选填）"), text: $number)
            .accessibilityIdentifier("dapa.phone-message.messages-recipient")
            #if os(iOS)
            .keyboardType(.phonePad)
            .textContentType(.telephoneNumber)
            #endif
        if number.isEmpty {
            Text(interfaceText("可在「信息」内选收件人。"))
                .foregroundStyle(.secondary)
        }
    }
}

#if os(iOS)
struct PhoneMessageDraftView: View {
    private enum Channel: String, CaseIterable, Identifiable {
        case messages = "信息"
        case whatsApp = "WhatsApp"
        var id: String { rawValue }
        var title: String { self == .messages ? interfaceText("信息") : rawValue }
    }

    private enum Review: Identifiable {
        case messages(body: String, number: String?)
        case whatsApp(WhatsAppDraft)

        var id: Channel {
            switch self {
            case .messages: .messages
            case .whatsApp: .whatsApp
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var channel: Channel = .messages
    @State private var recipient = ""
    @State private var messagesNumber: String
    @State private var message: String
    @State private var editingMessage = false
    @State private var choosingContact = false
    @State private var handoff: Review?
    @State private var completedNotice: String?
    @State private var error: String?
    private let recipientSuggestion: String?
    private let onCompleted: (String) -> Void

    private var whatsAppNumberNeedsCountryCode: Bool {
        WhatsAppDraft.internationalNumber(recipient) == nil
            && recipient.range(of: #"^\s*[+＋(]?[0-9]"#, options: .regularExpression) != nil
    }

    init(draft: PhoneMessageDraft, onCompleted: @escaping (String) -> Void) {
        if let proposal = draft.proposal, proposal.channel == .whatsapp {
            _channel = State(initialValue: .whatsApp)
            _recipient = State(initialValue: proposal.recipient)
        }
        _messagesNumber = State(initialValue: draft.messagesNumber ?? "")
        self._message = State(initialValue: draft.text)
        recipientSuggestion = draft.messagesRecipientSuggestion
        self.onCompleted = onCompleted
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker(interfaceText("发送方式"), selection: $channel) {
                    ForEach(Channel.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)

                Section(interfaceText("收件人")) {
                    if channel == .whatsApp {
                        TextField(interfaceText("联系人姓名或国际号码"), text: $recipient)
                            .accessibilityIdentifier("dapa.phone-message.recipient")
                        Button(interfaceText("从通讯录选择")) {
                            editingMessage = false
                            choosingContact = true
                        }
                        .accessibilityIdentifier("dapa.phone-message.choose-contact")
                        if whatsAppNumberNeedsCountryCode {
                            Text(interfaceText("请填写带 + 和国家或地区区号的完整号码。"))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        AppleMessagesRecipientFields(number: $messagesNumber, suggestion: recipientSuggestion)
                    }
                }
                Section(interfaceText("消息")) {
                    VStack(alignment: .leading) {
                        PrivacyMarkedTextEditor(text: $message, focused: $editingMessage,
                                                placeholder: interfaceText("消息正文"), identifier: "dapa.phone-message.body")
                        ChatDraftPrivacyAdvisory(text: channel == .whatsApp ? [recipient, message] : [messagesNumber, message])
                    }
                }
                Section {
                    Button(channel == .whatsApp ? interfaceText("预览 WhatsApp 草稿") : interfaceText("用「信息」编写")) { review() }
                        .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || (channel == .whatsApp && (whatsAppNumberNeedsCountryCode
                                      || recipient.trimmingCharacters(in: .whitespaces).isEmpty)))
                        .accessibilityIdentifier("dapa.phone-message.review")
                    if let error { Text(error).scaledFont(.footnote).foregroundStyle(.red) }
                }
            }
            .navigationTitle(interfaceText("发消息草稿"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(interfaceText("关闭")) { dismiss() } } }
        }
        .onChange(of: channel) { _, _ in error = nil }
        .background {
            PhoneContactNumberPicker(isPresented: choosingContact) { number in
                if let number {
                    recipient = WhatsAppDraft.internationalNumber(number) ?? number
                    error = nil
                }
                choosingContact = false
            }
        }
        .sheet(item: $handoff, onDismiss: finishReview) { selected in
            switch selected {
            case .messages(let body, let number):
                PhoneMessagesComposer(message: body, number: number) { result in
                    switch result {
                    case .sent: completedNotice = interfaceText("已交由「信息」发送。")
                    case .cancelled: break
                    case .failed: error = interfaceText("「信息」发送失败，草稿已保留。")
                    @unknown default: error = interfaceText("「信息」未返回可确认的结果，草稿已保留。")
                    }
                    handoff = nil
                }
                .ignoresSafeArea()
            case .whatsApp(let draft):
                WhatsAppDraftView(draft: draft) { result in
                    switch result {
                    case .completed: completedNotice = interfaceText("WhatsApp 快捷指令已完成。")
                    case .opened: completedNotice = interfaceText("已在 WhatsApp 打开草稿。")
                    case .cancelled: break
                    case .unavailable, .busy: error = interfaceText("WhatsApp 草稿暂不可用。")
                    }
                    handoff = nil
                }
            }
        }
    }

    private func review() {
        error = nil
        editingMessage = false
        switch channel {
        case .messages:
            let number = WhatsAppDraft.internationalNumber(messagesNumber)
            guard number != nil || messagesNumber.trimmingCharacters(in: .whitespaces).isEmpty else {
                error = interfaceText("请输入带 + 和区号的号码，或留空后在「信息」内选择。")
                return
            }
            guard MFMessageComposeViewController.canSendText() else {
                error = interfaceText("此设备暂时无法使用「信息」发送消息。")
                return
            }
            handoff = .messages(body: message, number: number)
        case .whatsApp:
            guard let draft = WhatsAppDraft(recipient: recipient, message: message) else {
                error = interfaceText("请填写收件人，并将消息控制在 4,000 字节内。")
                return
            }
            handoff = .whatsApp(draft)
        }
    }

    private func finishReview() {
        guard let completedNotice else { return }
        onCompleted(completedNotice)
        dismiss()
    }
}

private struct PhoneContactNumberPicker: UIViewControllerRepresentable {
    let isPresented: Bool
    let onSelection: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSelection: onSelection) }

    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        guard isPresented, controller.viewIfLoaded?.window != nil, context.coordinator.picker == nil else { return }
        let picker = CNContactPickerViewController()
        picker.delegate = context.coordinator
        picker.displayedPropertyKeys = [CNContactPhoneNumbersKey]
        picker.predicateForEnablingContact = NSPredicate(format: "phoneNumbers.@count > 0")
        picker.predicateForSelectionOfContact = NSPredicate(value: false)
        picker.predicateForSelectionOfProperty = NSPredicate(format: "key == %@", CNContactPhoneNumbersKey)
        context.coordinator.picker = picker
        // ContactsUI dismisses its presented controller after returning a selection.
        controller.present(picker, animated: true)
    }

    @MainActor final class Coordinator: NSObject, CNContactPickerDelegate {
        let onSelection: (String?) -> Void
        weak var picker: CNContactPickerViewController?

        init(onSelection: @escaping (String?) -> Void) { self.onSelection = onSelection }

        nonisolated func contactPicker(_ picker: CNContactPickerViewController, didSelect property: CNContactProperty) {
            let number = (property.value as? CNPhoneNumber)?.stringValue
            Task { @MainActor in onSelection(number) }
        }

        nonisolated func contactPickerDidCancel(_ picker: CNContactPickerViewController) {
            Task { @MainActor in onSelection(nil) }
        }
    }
}

private struct PhoneMessagesComposer: UIViewControllerRepresentable {
    let message: String
    let number: String?
    let onResult: (MessageComposeResult) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onResult: onResult) }

    func makeUIViewController(context: Context) -> MFMessageComposeViewController {
        let controller = MFMessageComposeViewController()
        controller.messageComposeDelegate = context.coordinator
        controller.body = message
        controller.recipients = number.map { [$0] }
        return controller
    }

    func updateUIViewController(_ controller: MFMessageComposeViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, MFMessageComposeViewControllerDelegate {
        let onResult: (MessageComposeResult) -> Void
        init(onResult: @escaping (MessageComposeResult) -> Void) { self.onResult = onResult }

        nonisolated func messageComposeViewController(_ controller: MFMessageComposeViewController,
                                                      didFinishWith result: MessageComposeResult) {
            Task { @MainActor in onResult(result) }
        }
    }
}
#elseif os(macOS)
struct PhoneMessageDraftView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var channel: NativeMessageProposal.Channel
    @State private var messagesNumber: String
    @State private var whatsAppNumber: String
    @State private var message: String
    @State private var editingMessage = false
    @State private var error: String?
    private let recipientSuggestion: String?
    private let whatsAppRecipientSuggestion: String?
    private let onCompleted: (String) -> Void

    init(draft: PhoneMessageDraft, onCompleted: @escaping (String) -> Void) {
        let whatsAppRecipient = draft.proposal.flatMap {
            $0.channel == .whatsapp && !$0.recipient.isEmpty ? $0.recipient : nil
        }
        let number = whatsAppRecipient.flatMap(WhatsAppDraft.internationalNumber)
        _channel = State(initialValue: draft.proposal?.channel ?? .messages)
        _messagesNumber = State(initialValue: draft.messagesNumber ?? "")
        _whatsAppNumber = State(initialValue: number ?? "")
        self._message = State(initialValue: draft.text)
        recipientSuggestion = draft.messagesRecipientSuggestion
        whatsAppRecipientSuggestion = number == nil ? whatsAppRecipient : nil
        self.onCompleted = onCompleted
    }

    static func whatsAppConversationURL(number: String) -> URL? {
        guard let international = WhatsAppDraft.internationalNumber(number) else { return nil }
        return URL(string: "https://wa.me/\(international.dropFirst())")
    }

    private var hasMessage: Bool { !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                Picker(interfaceText("发送方式"), selection: $channel) {
                    Text(interfaceText("信息")).tag(NativeMessageProposal.Channel.messages)
                    Text("WhatsApp").tag(NativeMessageProposal.Channel.whatsapp)
                }
                .pickerStyle(.segmented)
                Section(interfaceText("收件人")) {
                    if channel == .messages {
                        AppleMessagesRecipientFields(number: $messagesNumber, suggestion: recipientSuggestion)
                    } else {
                        if let whatsAppRecipientSuggestion {
                            LabeledContent(interfaceText("建议收件人"), value: whatsAppRecipientSuggestion)
                        }
                        TextField(interfaceText("国际号码"), text: $whatsAppNumber)
                            .accessibilityIdentifier("dapa.phone-message.recipient")
                        Text(interfaceText("请输入带 + 和国家或地区代码的完整号码。"))
                            .foregroundStyle(.secondary)
                    }
                }
                Section(interfaceText("消息")) {
                    PrivacyMarkedTextEditor(text: $message, focused: $editingMessage, placeholder: interfaceText("消息正文"),
                                            identifier: "dapa.phone-message.body")
                    ChatDraftPrivacyAdvisory(text: [channel == .messages ? messagesNumber : whatsAppNumber, message])
                    if let error { Text(error).scaledFont(.footnote).foregroundStyle(.red) }
                }
                if channel == .whatsapp {
                    Section {
                        Button(interfaceText("复制正文"), action: copyBody)
                            .disabled(!hasMessage)
                            .accessibilityIdentifier("dapa.phone-message.copy-body")
                        Text(interfaceText("打开对话后，可在 WhatsApp 粘贴正文并发送。"))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(interfaceText("发消息草稿"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(interfaceText("关闭")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if channel == .messages {
                        Button(interfaceText("用「信息」编写"), action: compose)
                            .disabled(!hasMessage)
                            .accessibilityIdentifier("dapa.phone-message.review")
                    } else {
                        Button(interfaceText("打开 WhatsApp 对话"), action: openWhatsAppConversation)
                            .disabled(Self.whatsAppConversationURL(number: whatsAppNumber) == nil)
                            .accessibilityIdentifier("dapa.phone-message.open-whatsapp")
                    }
                }
            }
        }
        .frame(minWidth: 420, minHeight: 290)
        .onChange(of: channel) { _, _ in error = nil }
    }

    private func compose() {
        let number = WhatsAppDraft.internationalNumber(messagesNumber)
        guard number != nil || messagesNumber.trimmingCharacters(in: .whitespaces).isEmpty else {
            error = interfaceText("请输入带 + 和区号的号码，或留空后在「信息」内选择。")
            return
        }
        let items = [message]
        guard let service = NSSharingService(named: .composeMessage), service.canPerform(withItems: items) else {
            error = interfaceText("此 Mac 暂时无法用「信息」编写草稿。")
            return
        }
        error = nil
        editingMessage = false
        service.recipients = number.map { [$0] }
        service.perform(withItems: items)
        onCompleted(interfaceText("已交给「信息」编写草稿。"))
    }

    private func openWhatsAppConversation() {
        guard let url = Self.whatsAppConversationURL(number: whatsAppNumber) else { return }
        error = nil
        openURL(url) { accepted in
            if !accepted { error = interfaceText("暂时无法打开 WhatsApp 对话。") }
        }
    }

    private func copyBody() {
        guard hasMessage else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(message, forType: .string) {
            onCompleted(interfaceText("已复制正文。"))
        } else {
            error = interfaceText("无法复制正文。")
        }
    }
}
#endif
