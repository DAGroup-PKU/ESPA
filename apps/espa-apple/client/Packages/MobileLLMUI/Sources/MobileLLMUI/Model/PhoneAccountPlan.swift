// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import LLMCore

struct PhoneAccountPlan: Codable, Equatable, Sendable {
    enum Tool: String, Codable, Sendable { case bookMeeting, sendMail }
    let tools: [Tool]
    let recipients: [String]
    let subject: String
    let body: String
    let start: String?
    let end: String?

    var action: NativeAccountTask? {
        switch tools {
        case [.bookMeeting], [.bookMeeting, .sendMail]: .meeting
        case [.sendMail]: .mailSend
        default: nil
        }
    }

    func validatedRecipients(in text: String) -> [String] {
        let email = #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#
        guard let regex = try? NSRegularExpression(pattern: email, options: .caseInsensitive) else { return [] }
        let addresses = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { text[$0].lowercased() }
        }
        return recipients.filter { PhoneMailSubmission.validAddress($0) && addresses.contains($0.lowercased()) }
    }

    static func notificationClause(in text: String) -> Range<String.Index>? {
        text.range(of: #"(?i)(?:并且|并|然后|再|同时|，|,|\band\s+|\bthen\s+)?\s*(?:邮件邀请|邮件通知|通知|邀请|发邮件给|邮件告知|email\b|notify\b|invite\b)(?=\s*(?:[^\s，,。；;@]{1,60}\s+)?[A-Z0-9._%+-]+@)"#, options: .regularExpression)
    }

    static func notificationRecipients(in text: String) -> [String] {
        guard let clause = notificationClause(in: text),
              text[..<clause.lowerBound].range(of: #"(?:不要|不用|无需|别|不必|do not|don't)\s*$"#, options: [.regularExpression, .caseInsensitive]) == nil else { return [] }
        let tail = String(text[clause.upperBound...])
        guard let email = tail.range(of: #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#, options: [.caseInsensitive, .regularExpression]) else { return [] }
        return NativeAccountTask.phoneMailRecipients(in: "Email " + tail[email.lowerBound...])
    }

    static func invitationDetails(in text: String) -> (name: String, note: String) {
        guard let clause = notificationClause(in: text), let last = notificationRecipients(in: text).last,
              let address = text[clause.upperBound...].range(of: last, options: .caseInsensitive) else { return ("", "") }
        let tail = text[clause.upperBound...]
        let prefix = String(tail[..<address.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = !prefix.isEmpty && !prefix.contains("@") ? prefix : ""
        let note = text[address.upperBound...].trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。;；!！")))
        return (cleanName, ["记得", "请记得", "请准时", "请参加", "提醒"].contains(where: note.hasPrefix) ? note : "")
    }

    static func invitation(title: String, start: Date, end: Date, receipt: PhoneTencentBooking.Receipt) -> String {
        var lines = [title, start.formatted(date: .abbreviated, time: .shortened) + " – " + end.formatted(date: .abbreviated, time: .shortened), "腾讯会议号：" + receipt.code]
        if let link = receipt.joinURL { lines.append("入会链接：" + link.absoluteString) }
        return lines.joined(separator: "\n")
    }

    @MainActor static func interpret(_ text: String, models: ModelManager,
                                     onTool: @escaping @MainActor @Sendable (String) -> Void = { _ in }) async throws -> Self? {
        guard let model = models.active else { return nil }
        let instruction = """
        Select tools for the user's requested actions. Return only JSON {"calls":[{"name":"...","arguments":{...}}]}.
        schedule_meeting accepts subject, start_time and end_time (ISO8601 with timezone).
        send_email accepts recipients (array), subject and body. Use only explicitly requested email destinations.
        For booking plus invitation, first call schedule_meeting, then send_email. Use $meeting.meeting_code and
        $meeting.join_url for values that the first tool must return. Never fabricate them. A display name may precede an address.
        Preserve a title in its own clause or sentence. Preserve dictated body and trailing title separately.
        Use an empty calls list for ordinary conversation, negated actions and unsupported services.
        Current time: \(Date.now.formatted(.iso8601)); device timezone: \(TimeZone.current.identifier).
        """
        var answer = ""
        var announced = Set<String>()
        try await models.generateForPairedWorkspace(modelID: model.model.id, variantID: model.variant.id,
            messages: [.init(role: .system, content: instruction), .init(role: .user, content: text)],
            sampling: .init(temperature: 0, maxTokens: 240, thinking: false, contextTokenCap: 2048)) { event in
                if case .answer(let fragment) = event {
                    answer += fragment
                    for name in ["schedule_meeting", "send_email"] where !announced.contains(name) {
                        if answer.range(of: #""name"\s*:\s*""# + name + #"""#, options: .regularExpression) != nil {
                            announced.insert(name)
                            onTool(name)
                        }
                    }
                }
            }
        guard let first = answer.firstIndex(of: "{"), let last = answer.lastIndex(of: "}"), first <= last else { return nil }
        return try decodeCalls(Data(answer[first...last].utf8))
    }

    static func decodeCalls(_ data: Data) throws -> Self? {
        struct CallList: Decodable {
            struct Call: Decodable {
                struct Arguments: Decodable {
                    let subject, body, start_time, end_time: String?
                    let recipients: [String]?
                }
                let name: String
                let arguments: Arguments
            }
            let calls: [Call]
        }
        let calls = try JSONDecoder().decode(CallList.self, from: data).calls
        let tools = calls.compactMap { call -> Tool? in
            switch call.name {
            case "schedule_meeting": return .bookMeeting
            case "send_email": return .sendMail
            default: return nil
            }
        }
        guard tools.count == calls.count, [[Tool.bookMeeting], [.sendMail], [.bookMeeting, .sendMail]].contains(tools) else { return nil }
        let meeting = calls.first(where: { $0.name == "schedule_meeting" })?.arguments
        let mail = calls.first(where: { $0.name == "send_email" })?.arguments
        return Self(tools: tools, recipients: mail?.recipients ?? [], subject: meeting?.subject ?? mail?.subject ?? "",
                    body: mail?.body ?? "", start: meeting?.start_time, end: meeting?.end_time)
    }
}

/// The interpretation timestamp anchors relative dates when reopening a saved review.
struct PhoneTaskReview: Codable, Equatable, Sendable {
    let text: String
    let action: String
    let preparedAt: Date
    let plan: PhoneAccountPlan?
    var canOpen = true

    var meeting: Bool { action == NativeAccountTask.meeting.rawValue }
    var meetingFields: CalendarEventDraft? {
        let prefix = PhoneAccountPlan.notificationClause(in: text).map { String(text[..<$0.lowerBound]) } ?? text
        return NativeAccountTask.meetingDraft(in: prefix, now: preparedAt)
    }
    var recipients: [String] {
        let explicit = meeting ? PhoneAccountPlan.notificationRecipients(in: text) : NativeAccountTask.phoneMailRecipients(in: text)
        return explicit.isEmpty ? plan?.validatedRecipients(in: text) ?? [] : explicit
    }
    var summary: String {
        let fields = NativeAccountTask.mailFields(in: text)
        if !meeting {
            let fallbackTitle: String = plan?.subject ?? String(fields.body.prefix(45))
            let title: String = fields.subject == "邮件" ? fallbackTitle : fields.subject
            let body: String = fields.body.isEmpty ? (plan?.body ?? "") : fields.body
            let to: String = recipients.joined(separator: "、")
            return "准备发送邮件给 \(to)。\n主题：\(title)\n正文：\(body)"
        }
        let draft = meetingFields
        let title = draft?.title == "腾讯会议" ? plan?.subject ?? "腾讯会议" : draft?.title ?? plan?.subject ?? "腾讯会议"
        let formatter = ISO8601DateFormatter()
        let start = draft?.start ?? plan?.start.flatMap(formatter.date(from:))
        let end = draft?.end ?? plan?.end.flatMap(formatter.date(from:))
        let interval = start.flatMap { a in end.map { b in a.formatted(date: .abbreviated, time: .shortened) + " – " + b.formatted(date: .omitted, time: .shortened) } } ?? "时间待核对"
        var result = "1. 预约腾讯会议 · `schedule_meeting`\n「" + title + "」\n" + interval
        if !recipients.isEmpty {
            let details = PhoneAccountPlan.invitationDetails(in: text)
            let target = ([details.name] + recipients).filter { !$0.isEmpty }.joined(separator: " ")
            result += "\n\n2. 发送会议邀请 · `send_email`\n取得会议号后，发给 " + target + "，附上会议时间和入会信息。"
            if !details.note.isEmpty { result += "\n附言：" + details.note }
        }
        return result
    }
}
