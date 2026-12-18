// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(iOS)
import SwiftUI
import AppUI
import UIKit
import CryptoKit


struct PhoneTaskReviewControl: View {
    let review: PhoneTaskReview
    let conversation: UUID
    let message: UUID
    let chat: ChatStore
    @State private var presented = false
    @State private var attempted = false

    private func handoff(inline: Bool) -> PhoneAccountHandoff {
        PhoneAccountHandoff(request: .init(text: review.text, documents: [], images: [],
            accountTask: NativeAccountTask(rawValue: review.action), sourceConversationID: conversation),
            plan: review.plan, referenceDate: review.preparedAt, inline: inline,
            event: { status, tool, arguments, result, lock in
                attempted = true
                chat.recordPhoneEvent(conversation: conversation, message: message, status: status, tool: tool,
                                      arguments: arguments, result: result, lock: lock)
            }, submitted: {})
    }

    var body: some View {
        HStack {
            handoff(inline: true)
                .disabled(!review.canOpen || presented)
                .opacity(review.canOpen ? 1 : 0)
                .frame(maxWidth: review.canOpen ? nil : 0, maxHeight: review.canOpen ? nil : 0)
                .accessibilityHidden(!review.canOpen)
            if review.canOpen {
                Button(interfaceText("核对并办理"), systemImage: "checklist") { attempted = false; presented = true }
                    .buttonStyle(.bordered)
            }
        }
        .sheet(isPresented: $presented, onDismiss: {
            if !attempted {
                chat.recordPhoneEvent(conversation: conversation, message: message, status: "已关闭核对页，尚未提交。")
            }
        }) { handoff(inline: false) }
    }
}

/// The provider confirmation is the last step for immediate mail and booked meetings.
struct PhoneAccountHandoff: View {
    let inline: Bool
    let request: NativeWorkbenchComposerDraft
    let event: (String, String?, String, String?, Bool) -> Void
    let submitted: () -> Void
    let plan: PhoneAccountPlan?
    @State private var preparing = true
    @State private var notifyByMail: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var recipient: String
    @State private var subject: String
    @State private var message: String
    @State private var start: Date
    @State private var end: Date
    @State private var notice: String?
    @State private var sendLater: Bool

    @State private var hasTime: Bool
    @State private var connected = false
    @State private var token = ""
    @State private var busy = false
    @State private var receipt: PhoneTencentBooking.Receipt?
    @State private var provider = PhoneMailSubmission.Provider.gmail
    @State private var sender: String
    @State private var mailCode = ""
    @State private var mailConnected = false
    @State private var mailAccepted = false
    @State private var deliveryUncertain = false

    init(request: NativeWorkbenchComposerDraft, plan: PhoneAccountPlan?, referenceDate: Date = .now, inline: Bool = false,
         event: @escaping (String, String?, String, String?, Bool) -> Void = { _, _, _, _, _ in },
         submitted: @escaping () -> Void) {
        self.inline = inline
        self.event = event
        self.plan = plan
        self.submitted = submitted
        self.request = request
        let mail = NativeAccountTask.mailFields(in: request.text)
        let clause = PhoneAccountPlan.notificationClause(in: request.text)
        let meetingText = clause.map { String(request.text[..<$0.lowerBound]) } ?? request.text
        let meeting = NativeAccountTask.meetingDraft(in: meetingText, now: referenceDate)
        let targets = request.accountTask == .meeting ? PhoneAccountPlan.notificationRecipients(in: request.text) : NativeAccountTask.phoneMailRecipients(in: request.text)
        _notifyByMail = State(initialValue: request.accountTask == .meeting && !targets.isEmpty)
        let start = meeting?.start ?? NativeAccountTask.mailSendTime(in: request.text, now: referenceDate) ?? NativeAccountTask.suggestedMeetingStart(in: request.text, now: referenceDate)
        _hasTime = State(initialValue: meeting != nil)
        _sender = State(initialValue: mail.sender)
        _recipient = State(initialValue: targets.joined(separator: ", "))
        _subject = State(initialValue: request.accountTask == .meeting ? meeting?.title ?? NativeAccountTask.explicitMeetingTitle(in: request.text) ?? "腾讯会议" : (mail.subject == "邮件" && !mail.body.isEmpty ? String(mail.body.prefix(45)).components(separatedBy: .newlines)[0] : mail.subject))
        _message = State(initialValue: mail.body)
        _start = State(initialValue: start)
        _end = State(initialValue: meeting?.end ?? start.addingTimeInterval(3600))
        _sendLater = State(initialValue: NativeAccountTask.isScheduledMail(in: request.text))
    }

    var body: some View {
        Group {
            if inline {
                if !preparing && !busy && !mailAccepted && receipt == nil {
                    if request.accountTask == .meeting, connected, hasTime, start > .now,
                       !subject.isEmpty, !notifyByMail || accountReady {
                        Button(notifyByMail ? interfaceText("确认预约并发送邀请") : interfaceText("确认预约")) {
                            guard !busy else { return }
                            busy = true
                            Task { await book() }
                        }.buttonStyle(.borderedProminent)
                    } else if request.accountTask == .mailSend, mailConnected, !sendLater,
                              accountReady, mailReady, !deliveryUncertain {
                        Button(interfaceText("确认发送")) {
                            guard !busy else { return }
                            busy = true
                            Task { await sendMail() }
                        }.buttonStyle(.borderedProminent)
                    }
                }
            } else { form }
        }.task {
            guard preparing else { return }
            defer { preparing = false }
            if let plan { apply(plan) }
            do {
                if request.accountTask == .meeting {
                    connected = try PhoneTencentBooking.keychain.readString(account: PhoneTencentBooking.credential) != nil
                }
                if let account = try savedMailAccount() {
                    if sender.isEmpty || sender.caseInsensitiveCompare(account.address) == .orderedSame {
                        sender = account.address
                        provider = account.provider
                        mailConnected = true
                    }
                }
            } catch { notice = interfaceText("读取本机账户授权失败。") }
        }
    }

    private func apply(_ plan: PhoneAccountPlan) {
        let addresses = plan.validatedRecipients(in: request.text)
        if request.accountTask == .meeting, plan.tools.first == .bookMeeting {
            if subject == "腾讯会议", !plan.subject.isEmpty { subject = plan.subject }
            if !hasTime, let a = plan.start.flatMap(ISO8601DateFormatter().date(from:)),
               let b = plan.end.flatMap(ISO8601DateFormatter().date(from:)), a > .now, (60...43200).contains(b.timeIntervalSince(a)) {
                start = a
                end = b
                hasTime = true
            }
            if plan.tools == [.bookMeeting, .sendMail], !notifyByMail {
                notifyByMail = true
                recipient = addresses.joined(separator: ", ")
            }
        } else if request.accountTask == .mailSend, plan.tools == [.sendMail] {
            if recipient.isEmpty { recipient = addresses.joined(separator: ", ") }
            if message.isEmpty { message = plan.body }
            if NativeAccountTask.mailFields(in: request.text).subject == "邮件", !plan.subject.isEmpty { subject = plan.subject }
        }
    }

    private var form: some View {
        NavigationStack {
            Form {
                if preparing {
                    ProgressView(interfaceText("正在整理任务…"))
                } else if request.accountTask == .meeting {
                    if let receipt {
                        Section(interfaceText("已预约 · ") + subject) {
                            Text(start.formatted() + " – " + end.formatted())
                            Text(interfaceText("会议号 ") + receipt.code).textSelection(.enabled)
                            if let link = receipt.joinURL { Link(interfaceText("加入会议"), destination: link) }
                            if notifyByMail {
                                if mailAccepted { Text(interfaceText("会议通知已发送至 ") + recipient) }
                                else {
                                    Text(interfaceText("会议已预约，通知邮件待确认送达。"))
                                    if !mailConnected { mailAccount }
                                    Button(interfaceText("仅重试通知邮件")) {
                                        busy = true
                                        Task { await sendInvitation(receipt) }
                                    }.disabled(busy || deliveryUncertain || !accountReady)
                                }
                            }
                        }
                    } else {
                        TextField(interfaceText("会议主题"), text: $subject)
                        DatePicker(interfaceText("开始时间"), selection: $start)
                            .onChange(of: start) { old, new in
                                hasTime = true
                                end = new.addingTimeInterval(max(60, end.timeIntervalSince(old)))
                            }
                        DatePicker(interfaceText("结束时间"), selection: $end)
                        if !hasTime {
                            Text(interfaceText("建议时段，可直接确认或调整时间。")).scaledFont(.footnote)
                        }
                        if connected {
                            DisclosureGroup(interfaceText("腾讯会议账户")) {
                                Button(interfaceText("断开账户连接")) {
                                    do {
                                        try PhoneTencentBooking.keychain.delete(account: PhoneTencentBooking.credential)
                                        connected = false
                                    } catch { notice = interfaceText("无法更新本机钥匙串。") }
                                }
                            }
                        } else {
                            Section(interfaceText("首次连接腾讯会议")) {
                                Link(interfaceText("前往腾讯会议获取个人 Token"), destination: URL(string: "https://meeting.tencent.com/ai-skill")!)
                                SecureField(interfaceText("腾讯会议个人 Token"), text: $token)
                                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                                if !token.isEmpty {
                                    Button(interfaceText("保存会议授权")) {
                                        do { try saveMeetingToken() } catch { notice = error.localizedDescription }
                                    }
                                }
                            }
                        }
                        if notifyByMail {
                            Section(interfaceText("预约成功后发送通知邮件")) {
                                mailAccount
                                TextField(interfaceText("通知收件人"), text: $recipient).keyboardType(.emailAddress)
                                LabeledContent(interfaceText("邮件主题"), value: interfaceText("会议邀请：") + subject)
                                Text(interfaceText("正文将使用上方的会议时间，附上预约后取得的会议号和可用的入会链接。"))
                                let details = PhoneAccountPlan.invitationDetails(in: request.text)
                                if !details.note.isEmpty { LabeledContent(interfaceText("附言"), value: details.note) }
                            }
                        }
                        Button(busy ? interfaceText("正在办理…") : (notifyByMail ? interfaceText("确认预约并发送通知") : interfaceText("确认预约"))) {
                            busy = true
                            notice = nil
                            Task { await book() }
                        }
                        .disabled(busy || start <= .now || !(60...43200).contains(end.timeIntervalSince(start))
                                  || subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (!connected && token.isEmpty) || (notifyByMail && !accountReady))
                    }
                } else if mailAccepted {
                    Section(interfaceText("邮箱服务器已接收")) {
                        Text(interfaceText("发件人 ") + sender)
                        Text(interfaceText("收件人 ") + recipient)
                        Text(subject)
                    }
                } else {
                    if !sendLater { mailAccount }
                    Section(interfaceText("邮件内容")) {
                        LabeledContent(interfaceText("收件人")) {
                            TextField(interfaceText("收件人"), text: $recipient).keyboardType(.emailAddress)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                        }
                        LabeledContent(interfaceText("主题")) { TextField(interfaceText("主题"), text: $subject) }
                        LabeledContent(interfaceText("正文")) { TextField(interfaceText("正文"), text: $message, axis: .vertical) }
                    }
                    Toggle(interfaceText("定时发送"), isOn: $sendLater)
                    if sendLater { DatePicker(interfaceText("计划发送时间"), selection: $start) }
                    if sendLater {
                      Section {
                        Button(interfaceText("在邮件 App 中确认")) {
                            guard let url = Self.composeURL(recipient: recipient, subject: subject, body: message) else { return }
                            openURL(url) { opened in
                                if !opened { notice = interfaceText("请在 iPhone 上设置可处理邮件的默认 App 后重试。") }
                            }
                        }
                        .disabled(Self.composeURL(recipient: recipient, subject: subject, body: message) == nil || (sendLater && start <= .now))
                    } footer: {
                            Text(interfaceText("请在邮件 App 中设置 \(start.formatted())。使用 Apple 邮件时，长按发送按钮，选择「稍后发送」。"))
                      }
                    } else {
                        if let missing = missingMailDetail { Text(missing).scaledFont(.footnote) }
                        Button(busy ? interfaceText("正在发送…") : interfaceText("确认发送")) {
                            guard !busy else { return }
                            busy = true
                            notice = nil
                            Task { await sendMail() }
                        }
                        .disabled(busy || deliveryUncertain || !mailReady)
                    }
                }
                if let notice { Text(notice) }
            }
            .disabled(busy)
            .interactiveDismissDisabled(busy)
            .navigationTitle(request.accountTask == .meeting ? interfaceText("在 iPhone 预订会议") : interfaceText("在 iPhone 写邮件"))
            .navigationBarTitleDisplayMode(.inline)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(interfaceText("关闭")) { dismiss() }.disabled(busy) } }
        }
    }

    private var recipients: [String] {
        recipient.components(separatedBy: CharacterSet(charactersIn: ",，;；、"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private var missingMailDetail: String? {
        if recipient.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return interfaceText("请输入收件人的邮箱。") }
        if !recipients.allSatisfy(PhoneMailSubmission.validAddress) { return interfaceText("请检查收件地址，多个邮箱用逗号分隔。") }
        if message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return interfaceText("请输入要发送的内容。") }
        if !mailConnected && !PhoneMailSubmission.validAddress(sender) { return interfaceText("请填写发件邮箱。") }
        if !mailConnected && mailCode.isEmpty { return interfaceText("请补充发件账户的授权信息。") }
        return nil
    }

    private var accountReady: Bool {
        !recipient.isEmpty && !recipients.isEmpty && recipients.allSatisfy(PhoneMailSubmission.validAddress)
            && PhoneMailSubmission.validAddress(sender) && (mailConnected || !mailCode.isEmpty)
    }

    private var mailReady: Bool {
        PhoneMailSubmission.validAddress(sender) && recipients.allSatisfy(PhoneMailSubmission.validAddress)
            && !subject.contains(where: \.isNewline) && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (mailConnected || !mailCode.isEmpty)
    }

    @ViewBuilder private var mailAccount: some View {
        if mailConnected {
            DisclosureGroup(interfaceText("发件账户 · ") + sender) {
                Button(interfaceText("更换邮箱账户")) {
                    mailConnected = false
                    mailCode = ""
                    notice = nil
                }
            }
        } else {
            Section {
                Picker(interfaceText("邮箱服务"), selection: $provider) {
                    ForEach(PhoneMailSubmission.Provider.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                TextField(interfaceText("发件邮箱"), text: $sender).keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField(provider == .gmail ? interfaceText("Google 应用专用密码") : interfaceText("客户端授权码"), text: $mailCode)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Link(provider == .gmail ? interfaceText("前往 Google 获取应用专用密码") : interfaceText("打开邮箱设置"), destination: provider.setupURL)
                if PhoneMailSubmission.validAddress(sender), !mailCode.isEmpty {
                    Button(interfaceText("验证并保存邮箱")) {
                        busy = true
                        Task { await verifyMailbox() }
                    }
                }
            } header: { Text(interfaceText("首次连接发件账户")) }
              footer: { Text(provider == .gmail ? interfaceText("在 Google 账号中开启两步验证并生成应用专用密码，首次填写后保存在本机钥匙串。") : interfaceText("在邮箱设置中启用 SMTP 并生成客户端授权码。授权信息保存在这部 iPhone 的钥匙串中。")) }
        }
    }

    private var enteredAccount: PhoneMailSubmission.Account {
        .init(provider: provider, address: sender, authorizationCode: provider == .gmail ? mailCode.filter { !$0.isWhitespace } : mailCode)
    }

    @MainActor private func verifyMailbox() async {
        defer { busy = false }
        do {
            let account = enteredAccount
            try await PhoneMailSubmission.verify(account)
            try PhoneTencentBooking.keychain.save(JSONEncoder().encode(account), account: PhoneMailSubmission.credential)
            mailConnected = true
            mailCode = ""
            notice = interfaceText("邮箱验证成功。")
        } catch { notice = error.localizedDescription }
    }

    private func savedMailAccount() throws -> PhoneMailSubmission.Account? {
        guard let data = try PhoneTencentBooking.keychain.read(account: PhoneMailSubmission.credential) else { return nil }
        return try JSONDecoder().decode(PhoneMailSubmission.Account.self, from: data)
    }

    @MainActor private func sendMail() async {
        defer { busy = false }
        do {
            let account: PhoneMailSubmission.Account
            if mailConnected {
                guard let saved = try savedMailAccount(), saved.address == sender else { throw PhoneMailSubmission.Failure.authorization }
                account = saved
            } else {
                account = enteredAccount
            }
            let tool = PhoneMailMCP { message in
                try await PhoneMailSubmission.deliver(account: account, recipients: message.recipients,
                                                      subject: message.subject, body: message.body)
            }
            let title = subject.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveSubject = title.isEmpty ? String(message.split(whereSeparator: \.isNewline).first.map(String.init)?.prefix(45) ?? "") : title
            let emailTitle = receipt == nil ? effectiveSubject : "会议邀请：" + title
            let emailBody = receipt.map { booked in
                let details = PhoneAccountPlan.invitationDetails(in: request.text)
                return [details.name.isEmpty ? "" : details.name + "，你好！",
                        PhoneAccountPlan.invitation(title: title, start: start, end: end, receipt: booked),
                        details.note].filter { !$0.isEmpty }.joined(separator: "\n\n")
            } ?? message
            event("正在向 " + recipient + " 提交邮件。", "send_email", "{}", nil, true)
            try await tool.send(.init(recipients: recipients, subject: emailTitle, body: emailBody))
            if receipt == nil { subject = effectiveSubject }
            if !mailConnected {
                do {
                    try PhoneTencentBooking.keychain.save(JSONEncoder().encode(account), account: PhoneMailSubmission.credential)
                    mailConnected = true
                    mailCode = ""
                } catch { notice = interfaceText("邮件已提交，但本机未能保存账户。") }
            }
            mailAccepted = true
            event("邮件服务器已接收发往 " + recipient + " 的「" + emailTitle + "」。", "send_email", "{}", "邮箱服务器已接收", true)
            submitted()
        } catch PhoneMailSubmission.Failure.authorization {
            mailConnected = false
            notice = PhoneMailSubmission.Failure.authorization.localizedDescription
        } catch PhoneMailSubmission.Failure.uncertain {
            deliveryUncertain = true
            notice = PhoneMailSubmission.Failure.uncertain.localizedDescription
        } catch { notice = error.localizedDescription }
        if !mailAccepted, let notice { event(notice, "send_email", "{}", "Error: " + notice, deliveryUncertain || receipt != nil) }
    }

    private func saveMeetingToken() throws {
        let secret = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty, secret.utf8.count <= 4096, secret.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw PhoneTencentBooking.Failure.authorization
        }
        try PhoneTencentBooking.keychain.save(secret, account: PhoneTencentBooking.credential)
        connected = true
        token = ""
        notice = interfaceText("会议授权已保存在本机。")
    }

    @MainActor private func book() async {
        defer { busy = false }
        do {
            let title = subject.trimmingCharacters(in: .whitespacesAndNewlines)
            if !connected {
                try saveMeetingToken()
            }
            event("正在预约「" + title + "」。", "schedule_meeting", "{}", nil, true)
            let booked = try await PhoneTencentBooking.book(subject: title, start: start, end: end)
            receipt = booked
            event("已预约「" + title + "」，会议号 " + booked.code + (booked.joinURL.map { "\n" + $0.absoluteString } ?? ""),
                  "schedule_meeting", "{}", "会议号 " + booked.code, true)
            if notifyByMail { await sendInvitation(booked) }
            else { submitted() }
        } catch PhoneTencentBooking.Failure.authorization {
            connected = false
            notice = PhoneTencentBooking.Failure.authorization.localizedDescription
        } catch PhoneTencentBooking.Failure.uncertain {
            notice = PhoneTencentBooking.Failure.uncertain.localizedDescription
            event(notice ?? "", "schedule_meeting", "{}", "Error: " + (notice ?? ""), true)
            return
        } catch { notice = error.localizedDescription }
        if receipt == nil, let notice { event(notice, "schedule_meeting", "{}", "Error: " + notice, false) }
    }

    @MainActor private func sendInvitation(_ booked: PhoneTencentBooking.Receipt) async {
        defer { busy = false }
        let targets = recipients.map { $0.lowercased() }.sorted().joined(separator: ",")
        let digest = SHA256.hash(data: Data((booked.code + "|" + targets).utf8))
        let key = "espa.invitation." + digest.map { String(format: "%02x", $0) }.joined()
        let store = PhoneTencentBooking.keychain
        do {
            if let status = try store.readString(account: key) {
                if status == "sent" { mailAccepted = true; submitted() }
                else { deliveryUncertain = true; notice = interfaceText("请先检查已发送邮件，避免重复通知。") }
                return
            }
            try store.save("pending", account: key)
            await sendMail()
            if mailAccepted { try store.save("sent", account: key) }
            else if !deliveryUncertain { try store.delete(account: key) }
        } catch { notice = interfaceText("无法核对本机通知记录，请先检查已发送邮件。") }
    }

    static func composeURL(recipient: String, subject: String, body: String) -> URL? {
        let addresses = recipient.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard addresses.allSatisfy({ $0.range(of: #"^[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}$"#, options: [.caseInsensitive, .regularExpression]) != nil }),
              !subject.contains(where: \.isNewline) else { return nil }
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let to = addresses.joined(separator: ",").addingPercentEncoding(withAllowedCharacters: unreserved.union(CharacterSet(charactersIn: "@,"))),
              let title = subject.addingPercentEncoding(withAllowedCharacters: unreserved),
              let content = body.addingPercentEncoding(withAllowedCharacters: unreserved) else { return nil }
        return URL(string: "mailto:" + to + "?subject=" + title + "&body=" + content)
    }
}
#endif
