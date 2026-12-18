// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import DAPACore

/// The three fields of a message draft the user can choose to review in a native composer.
public struct NativeMessageProposal: Equatable, Sendable {
    public enum Channel: String, Sendable {
        case messages, whatsapp
    }

    public let channel: Channel
    public let recipient: String
    public let body: String

    static func directDraft(from input: String) -> String? {
        let appName = #"(?<![A-Za-z0-9])(?:WhatsApp|WhatsAap|WhatsAp|WatsApp)(?![A-Za-z0-9])"#
        guard input.utf8.count <= 4_512,
              input.range(of: appName, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        let text = NativeAccountTask.directCommand(input.trimmingCharacters(in: .whitespacesAndNewlines))
        let number = #"[+＋][0-9][0-9\p{Zs}().-]{1,62}"#
        let contact = #"[\p{Han}\p{Latin}][\p{Han}\p{Latin}\p{Zs}.'’·-]{0,59}?"#
        let app = appName + #"(?:\s*(?:里|上|中))?"#
        let recipient = #"(?:给|向|发给)\s*(?:号码|手机号|电话号码)?\s*("# + number + "|" + contact + ")"
            + #"\s*(?:这个号码|的?(?:号码|手机号|电话号码)(?:的用户)?|的用户)?"#
        let send = #"发(?:送)?\s*(?:(?:一?条|个)\s*)?(?:消息|信息|讯息)"#
        let separator = #"\s*[,，]?\s*(?:(?:正文|内容)(?:是|为)?|说|写)\s*[:：，,]?\s*"#
            + #"|\s*发(?:送)?\s*[:：]\s*|(?:\s*[,，]\s*|\s+)发(?:送)?\s*[:：]?\s*"#
            + #"|\s*[:：]\s*|\s*(?=[“「『"])"#
        let patterns = [
            #"^(?:在|用|通过)\s*"# + app + #"\s*"# + recipient + #"\s*"# + send,
            #"^"# + recipient + #"\s*(?:在|用|通过)\s*"# + app + #"\s*"# + send,
            #"^"# + recipient + #"\s*发(?:送)?\s*(?:(?:一?条|个)\s*)?"# + app + #"\s*(?:消息|信息|讯息)?"#,
            #"^发(?:送)?\s*(?:一条\s*)?"# + app + #"\s*(?:消息|信息|讯息)?\s*"# + recipient,
            #"^"# + app + #"\s*"# + send + #"\s*"# + recipient,
            #"^(?:send\s+(?:a\s+)?"# + appName + #"\s+message\s+to|"# + appName + #")\s+("# + number + ")",
        ]
        for heading in patterns {
            guard let regex = try? NSRegularExpression(
                pattern: heading + "(?:" + separator + #"|\s+saying\s+)([\s\S]+)\z"#,
                options: .caseInsensitive),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let address = Range(match.range(at: 1), in: text),
                  let content = Range(match.range(at: 2), in: text),
                  let normalized = whatsAppRecipient(String(text[address]))
            else { continue }
            var body = String(text[content]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let first = body.first, let end = ["“": "”", "「": "」", "『": "』", "\"": "\""][String(first)],
               body.last.map(String.init) == end {
                body = String(body.dropFirst().dropLast())
            }
            guard let payload = try? JSONEncoder().encode(["channel": "whatsapp", "recipient": normalized, "body": body]) else {
                return nil
            }
            let reply = "```message-draft\n" + String(decoding: payload, as: UTF8.self) + "\n```"
            return Self(reply: reply).map { _ in reply }
        }
        return nil
    }

    private static func whatsAppRecipient(_ address: String) -> String? {
        let address = address.trimmingCharacters(in: .whitespaces)
        if address.hasPrefix("+") || address.hasPrefix("＋") {
            return WhatsAppDraft.internationalNumber(address.replacingOccurrences(of: "＋", with: "+"))
        }
        let contact = address.replacingOccurrences(
            of: #"^(?:我(?:的)?\s*)?(?:手机)?通讯录(?:里|中|上)(?:面)?的?\s*"#,
            with: "", options: .regularExpression)
        let unspecified = #"^(?:我(?:的)?\s*)?(?:一[个位名]?\s*)?(?:好友|朋友|联系人|同事)$"#
        if contact.range(of: unspecified, options: .regularExpression) != nil { return "" }
        return contact
    }

    static var hostGuidance: String {
        #if os(iOS)
        let channels = "channel 是 messages（信息）或 whatsapp；用户没指定渠道时先询问。"
        #else
        let channels = "channel 是 messages（信息）或 whatsapp；用户没指定渠道时先询问。使用 whatsapp 时需要带 + 和区号的完整号码，只有姓名时先询问号码。"
        #endif
        return """
        请根据这条消息和相关对话拟一条消息，供用户核对。\(channels) recipient 为一个明确的联系人姓名或带 + 和区号的完整号码。不要猜测收件人或号码，缺少收件人时先询问。信息齐全时用实际内容替换占位符，只返回这个代码块。只拟稿，别声称已发送。
        ```message-draft
        {"channel":"messages","recipient":"联系人姓名或国际号码","body":"消息正文"}
        ```
        """
    }

    public init?(reply: String) {
        guard let fields = NativeDraftProposalKind.message.fields(in: reply),
              Set(fields.keys) == ["channel", "recipient", "body"],
              let rawChannel = fields["channel"], let channel = Channel(rawValue: rawChannel),
              let recipient = fields["recipient"]?.trimmingCharacters(in: .whitespaces),
              channel == .whatsapp || !recipient.isEmpty, recipient.utf8.count <= 160,
              !recipient.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let body = fields["body"], !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              body.utf8.count <= 4_000,
              !body.unicodeScalars.contains(where: {
                  ($0.value < 32 && ![9, 10, 13].contains($0.value)) || $0.value == 127
              }) else { return nil }
        self.channel = channel
        self.recipient = recipient
        self.body = body
    }
}
