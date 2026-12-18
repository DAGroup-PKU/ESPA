// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(iOS)
import Contacts
import ContactsUI
import DAPACore
import MobileLLMUI
import SwiftUI
import AppUI
import UIKit
import UniformTypeIdentifiers

enum WhatsAppDraftResult: String {
    case completed, opened, cancelled, unavailable, busy
}

@MainActor
struct WhatsAppDraftView: View {
    let draft: WhatsAppDraft
    let onResult: (WhatsAppDraftResult) -> Void

    @ObservedObject private var shortcuts = WhatsAppShortcutCoordinator.shared
    @AppStorage("dapa.whatsappShortcutName.v1") private var savedShortcutName = ""
    @State private var lookup: Lookup = .idle
    @State private var selected: ContactNumber?
    @State private var manualNumber = ""
    @State private var opening = false
    @State private var shortcutNonce: UUID?
    @State private var shortcutNotice: String?
    @State private var showingShortcutSetup = false

    private enum Lookup {
        case idle, loading, permissionAvailable, permissionUnavailable, failed
        case matches([MatchedContact], limited: Bool)
    }

    private var directNumber: String? { WhatsAppDraft.internationalNumber(draft.recipient) }
    private var shortcutName: String? { WhatsAppDraft.validatedShortcutName(savedShortcutName) }

    private var activeShortcut: WhatsAppShortcutRun? {
        guard let run = shortcuts.run, run.nonce == shortcutNonce else { return nil }
        return run
    }

    private var phoneNumber: String? {
        if let directNumber { return directNumber }
        if !manualNumber.isEmpty { return WhatsAppDraft.internationalNumber(manualNumber) }
        return selected?.internationalNumber
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(interfaceText("收件人")) {
                    if let directNumber {
                        LabeledContent(interfaceText("WhatsApp 号码"), value: directNumber)
                    } else {
                        LabeledContent(interfaceText("联系人姓名"), value: draft.recipient)
                        contactLookup
                        TextField(interfaceText("完整国际号码（含 + 和区号）"), text: $manualNumber)
                            .keyboardType(.phonePad)
                            .textContentType(.telephoneNumber)
                            .accessibilityIdentifier("dapa.whatsapp.international-number")
                        if let phoneNumber {
                            LabeledContent(interfaceText("WhatsApp 号码"), value: phoneNumber)
                        } else if !manualNumber.isEmpty {
                            Text(interfaceText("请输入带 + 和国家或地区区号的号码。"))
                                .scaledFont(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }.disabled(shortcutNonce != nil || opening)
                Section(interfaceText("消息")) {
                    SensitiveChatText.plain(draft.message)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("dapa.whatsapp.message")
                }
                Section {
                    if let run = activeShortcut {
                        if run.isWaitingForResult {
                            ProgressView(interfaceText("等待快捷指令执行结果…"))
                            Button(interfaceText("结束等待")) { shortcuts.endWaiting(run.nonce) }
                        } else if run.requiresSendCheck {
                            Text(sendCheckNotice(for: run.outcome))
                                .scaledFont(.footnote).foregroundStyle(.secondary)
                            Button(interfaceText("我已核对，原消息未发送")) {
                                guard activeShortcut?.requiresSendCheck == true else { return }
                                clearShortcut(nil)
                            }
                        }
                    } else {
                        if shortcutName != nil {
                            Button(interfaceText("确认并发送")) { Task { await sendWithShortcut() } }
                                .disabled(phoneNumber == nil || opening)
                                .accessibilityIdentifier("dapa.whatsapp.send")
                        }
                        Button(interfaceText("在 WhatsApp 中打开草稿")) { Task { await openDraft() } }
                            .disabled(phoneNumber == nil || opening)
                            .accessibilityIdentifier("dapa.whatsapp.open-draft")
                        Button(shortcutName == nil ? interfaceText("设置 WhatsApp 快捷指令") : interfaceText("管理 WhatsApp 快捷指令")) {
                            showingShortcutSetup = true
                        }
                        .disabled(opening)
                        .accessibilityIdentifier("dapa.whatsapp.shortcut-settings")
                    }
                    if let shortcutNotice {
                        Text(shortcutNotice).scaledFont(.footnote).foregroundStyle(.secondary)
                    }
                } footer: {
                    if shortcutName != nil {
                        Text(interfaceText("确认后会运行本机已配置的快捷指令。"))
                    } else {
                        Text(interfaceText("设置快捷指令后可在 ESPA 确认发送。打开草稿后也可在 WhatsApp 内发送。"))
                    }
                }
            }
            .navigationTitle(interfaceText("WhatsApp 草稿"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(shortcutNonce == nil ? interfaceText("取消") : interfaceText("关闭")) { onResult(.cancelled) }
                        .disabled(opening || activeShortcut?.isWaitingForResult == true)
                }
            }
        }
        .sheet(isPresented: $showingShortcutSetup) {
            WhatsAppShortcutSetupView(savedName: shortcutName) { savedShortcutName = $0 }
        }
        .interactiveDismissDisabled(opening || activeShortcut?.isWaitingForResult == true)
        .onChange(of: shortcuts.run) { _, run in
            guard let run, run.nonce == shortcutNonce, run.outcome == .success else { return }
            clearShortcut(nil)
            onResult(.completed)
        }
        .onDisappear {
            if let shortcutNonce { shortcuts.release(shortcutNonce) }
        }
        .task {
            guard directNumber == nil else { return }
            await findContact()
        }
    }

    @ViewBuilder
    private var contactLookup: some View {
        switch lookup {
        case .idle, .loading:
            ProgressView(interfaceText("查找通讯录…"))
        case .permissionAvailable:
            Button(interfaceText("在 iPhone 通讯录查找")) { Task { await findContact(requestPermission: true) } }
        case .permissionUnavailable:
            Text(interfaceText("通讯录未授权，可以直接输入号码。"))
                .scaledFont(.footnote).foregroundStyle(.secondary)
        case .failed:
            Text(interfaceText("暂时无法读取通讯录，可以直接输入号码。"))
                .scaledFont(.footnote).foregroundStyle(.secondary)
        case .matches(let contacts, let limited):
            if contacts.isEmpty {
                Text(interfaceText("通讯录中没有匹配的姓名，可以直接输入号码。"))
                    .scaledFont(.footnote).foregroundStyle(.secondary)
                if #available(iOS 18.0, *), limited {
                    ContactAccessButton(queryString: draft.recipient) { identifiers in
                        guard !identifiers.isEmpty else { return }
                        Task { await findContact() }
                    }
                }
            } else {
                ForEach(contacts) { contact in
                    if contact.numbers.isEmpty {
                        Text(interfaceText("\(contact.name) 没有保存号码。"))
                            .scaledFont(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(contact.numbers) { number in
                        Button {
                            selected = number
                            manualNumber = number.internationalNumber == nil ? number.rawNumber : ""
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(contact.name)
                                    Text("\(number.label) · \(number.rawNumber)")
                                        .scaledFont(.footnote).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if selected == number && manualNumber.isEmpty {
                                    Image(systemName: "checkmark")
                                        .accessibilityHidden(true)
                                }
                            }
                        }
                        .accessibilityAddTraits(selected == number && manualNumber.isEmpty ? .isSelected : [])
                    }
                }
            }
        }
    }

    @MainActor
    private func findContact(requestPermission: Bool = false) async {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        if status == .notDetermined && !requestPermission {
            lookup = .permissionAvailable
            return
        }
        lookup = .loading
        if status == .notDetermined {
            _ = try? await CNContactStore().requestAccess(for: .contacts)
        }
        let current = CNContactStore.authorizationStatus(for: .contacts)
        let limited: Bool
        if #available(iOS 18.0, *), current == .limited { limited = true } else { limited = false }
        guard current == .authorized || limited else {
            lookup = .permissionUnavailable
            return
        }
        let name = draft.recipient
        do {
            let matches = try await Task.detached(priority: .userInitiated) {
                try MatchedContact.lookup(name)
            }.value
            guard !Task.isCancelled else { return }
            if manualNumber.isEmpty, matches.count == 1, let match = matches.first,
               match.numbers.count == 1, let number = match.numbers.first {
                selected = number
                if number.internationalNumber == nil { manualNumber = number.rawNumber }
            }
            lookup = .matches(matches, limited: limited)
        } catch {
            guard !Task.isCancelled else { return }
            lookup = .failed
        }
    }

    @MainActor
    private func openDraft() async {
        guard !opening, shortcutNonce == nil, let phoneNumber, let url = draft.link(to: phoneNumber) else { return }
        opening = true
        let opened = await UIApplication.shared.open(url, options: [.universalLinksOnly: true])
        onResult(opened ? .opened : .unavailable)
    }

    private func sendWithShortcut() async {
        guard !opening, shortcutNonce == nil, let phoneNumber, let shortcutName else { return }
        guard let nonce = shortcuts.begin() else {
            shortcutNotice = interfaceText("已有一条消息正在等待快捷指令结果。")
            return
        }
        shortcutNonce = nonce
        shortcutNotice = nil
        guard let url = draft.shortcutLink(to: phoneNumber, name: shortcutName, nonce: nonce) else {
            clearShortcut(interfaceText("无法准备快捷指令，草稿已保留。"))
            return
        }
        let opened = await UIApplication.shared.open(url)
        if !opened, shortcutNonce == nonce {
            clearShortcut(interfaceText("无法打开快捷指令，草稿已保留。"))
        }
    }

    private func sendCheckNotice(for outcome: WhatsAppShortcutCallback.Outcome?) -> String {
        switch outcome {
        case .cancel: interfaceText("快捷指令已取消。请先在 WhatsApp 核对原消息。")
        case .error: interfaceText("快捷指令执行失败。请先在 WhatsApp 核对原消息。")
        case .unconfirmed: interfaceText("快捷指令没有确认发送操作完成。请先在 WhatsApp 核对原消息。")
        case .success: ""
        case nil: interfaceText("已结束等待。快捷指令可能仍在运行，请等它结束后在 WhatsApp 核对原消息。")
        }
    }

    private func clearShortcut(_ notice: String?) {
        if let shortcutNonce { shortcuts.release(shortcutNonce) }
        shortcutNonce = nil
        shortcutNotice = notice
    }
}

@MainActor
final class WhatsAppShortcutCoordinator: ObservableObject {
    static let shared = WhatsAppShortcutCoordinator()

    @Published private(set) var run: WhatsAppShortcutRun?

    private init() {}

    func begin() -> UUID? {
        guard run == nil else { return nil }
        let next = WhatsAppShortcutRun()
        run = next
        return next.nonce
    }

    func release(_ nonce: UUID) {
        if run?.nonce == nonce { run = nil }
    }

    func endWaiting(_ nonce: UUID) {
        guard var current = run, current.nonce == nonce else { return }
        current.endWaiting()
        run = current
    }

    func accept(_ url: URL) {
        guard var current = run, let callback = WhatsAppShortcutCallback(url: url), current.accept(callback) else { return }
        run = current
    }
}

private struct ContactNumber: Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    let rawNumber: String

    var internationalNumber: String? { WhatsAppDraft.internationalNumber(rawNumber) }
}

private struct MatchedContact: Identifiable, Sendable {
    let id: String
    let name: String
    let numbers: [ContactNumber]

    static func lookup(_ input: String) throws -> [Self] {
        let key = WhatsAppDraft.contactNameKey(input)
        guard !key.isEmpty else { return [] }
        let store = CNContactStore()
        let request = CNContactFetchRequest(keysToFetch: [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactIdentifierKey as NSString,
            CNContactGivenNameKey as NSString,
            CNContactMiddleNameKey as NSString,
            CNContactFamilyNameKey as NSString,
            CNContactNicknameKey as NSString,
        ])
        // Search only names first, then fetch numbers for the exact matching contacts.
        var matchingNames: [String: String] = [:]
        try store.enumerateContacts(with: request) { contact, _ in
            let displayName = CNContactFormatter.string(from: contact, style: .fullName) ?? contact.nickname
            let givenNames = [contact.givenName, contact.middleName].filter { !$0.isEmpty }.joined(separator: " ")
            let nameForms = [displayName, contact.nickname, givenNames + " " + contact.familyName,
                             contact.familyName + " " + givenNames]
            if nameForms.contains(where: { WhatsAppDraft.contactNameKey($0) == key }) {
                matchingNames[contact.identifier] = displayName.isEmpty ? input : displayName
            }
        }
        guard !matchingNames.isEmpty else { return [] }
        let predicate = CNContact.predicateForContacts(withIdentifiers: Array(matchingNames.keys))
        return try store.unifiedContacts(matching: predicate, keysToFetch: [
            CNContactIdentifierKey as NSString,
            CNContactPhoneNumbersKey as NSString,
        ]).compactMap { contact in
            guard let name = matchingNames[contact.identifier] else { return nil }
            let numbers = contact.phoneNumbers.map { value in
                ContactNumber(id: value.identifier,
                              label: value.label.map { CNLabeledValue<CNPhoneNumber>.localizedString(forLabel: $0) } ?? interfaceText("号码"),
                              rawNumber: value.value.stringValue)
            }
            return Self(id: contact.identifier, name: name, numbers: numbers)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
#endif
