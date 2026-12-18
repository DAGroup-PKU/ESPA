// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation

/// A bounded text draft handed from the iPhone workbench to the native UI.
public struct WhatsAppDraft: Equatable, Sendable {
    public static let recipientByteLimit = 160
    public static let messageByteLimit = 4_000

    public let recipient: String
    public let message: String

    public init?(recipient: String, message: String) {
        let name = recipient.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, recipient.utf8.count <= Self.recipientByteLimit,
              !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }),
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              message.utf8.count <= Self.messageByteLimit,
              !message.unicodeScalars.contains(where: {
                  ($0.value < 0x20 && ![0x09, 0x0a, 0x0d].contains($0.value)) || $0.value == 0x7f
              }) else { return nil }
        self.recipient = name
        self.message = message
    }

    /// Contacts may contain local-format numbers. Require the user to supply the country code.
    public static func internationalNumber(_ value: String) -> String? {
        let number = value.trimmingCharacters(in: .whitespaces)
        guard number.hasPrefix("+"), number.utf8.count <= 64 else { return nil }
        var digits = ""
        var groupStart: Int?
        for scalar in number.unicodeScalars.dropFirst() {
            switch scalar {
            case "0"..."9": digits.unicodeScalars.append(scalar)
            case "(":
                guard groupStart == nil else { return nil }
                groupStart = digits.count
            case ")":
                guard let start = groupStart, start < digits.count, digits.dropFirst(start) != "0" else { return nil }
                groupStart = nil
            case "-", ".": break
            default:
                guard CharacterSet.whitespaces.contains(scalar) else { return nil }
            }
        }
        guard groupStart == nil, (2...15).contains(digits.count), digits.first != "0" else { return nil }
        return "+" + digits
    }

    public static func contactNameKey(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                      locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .joined(separator: " ")
    }

    /// The receiving app opens a composer, where the person sends the message themselves.
    public func link(to number: String) -> URL? {
        guard let international = Self.internationalNumber(number),
              let text = message.addingPercentEncoding(withAllowedCharacters: Self.unreserved) else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "wa.me"
        components.path = "/" + international.dropFirst()
        components.percentEncodedQueryItems = [URLQueryItem(name: "text", value: text)]
        return components.url
    }

    /// Apple Shortcuts runs the locally configured WhatsApp action on the iPhone.
    public func shortcutLink(to number: String, name: String, nonce: UUID) -> URL? {
        guard let name = Self.validatedShortcutName(name), let recipient = Self.internationalNumber(number),
              let data = try? JSONEncoder().encode(ShortcutInput(recipient: recipient, message: message))
        else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        let items = [URLQueryItem(name: "name", value: name),
                     URLQueryItem(name: "input", value: "text"),
                     URLQueryItem(name: "text", value: text)]
            + WhatsAppShortcutCallback.routes.map { outcome in
                URLQueryItem(name: "x-" + outcome.rawValue,
                             value: WhatsAppShortcutCallback.address(nonce: nonce, outcome: outcome))
            }
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "x-callback-url"
        components.path = "/run-shortcut"
        components.percentEncodedQueryItems = items.map { item in
            URLQueryItem(name: item.name, value: item.value?.addingPercentEncoding(withAllowedCharacters: Self.unreserved))
        }
        return components.url
    }

    public static func newShortcutName() -> String {
        shortcutNamePrefix + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    public static func validatedShortcutName(_ value: String) -> String? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.hasPrefix(shortcutNamePrefix) else { return nil }
        let suffix = name.dropFirst(shortcutNamePrefix.count)
        guard suffix.utf8.count == 32,
              suffix.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { return nil }
        return name
    }

    private static let shortcutNamePrefix = "DAPA WhatsApp "

    private struct ShortcutInput: Encodable {
        let recipient: String
        let message: String
    }

    private static let unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}

public struct WhatsAppShortcutCallback: Equatable, Sendable {
    public enum Outcome: String, Sendable {
        case success, cancel, error, unconfirmed
    }

    public static let completionMarker = "DAPAWhatsAppCompleted"
    fileprivate static let routes: [Outcome] = [.success, .cancel, .error]

    public let nonce: UUID
    public let outcome: Outcome

    public static func isCallbackURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "dapa" && url.host?.lowercased() == "whatsapp-shortcut"
    }

    public init?(url: URL) {
        guard Self.isCallbackURL(url), url.absoluteString.utf8.count <= 65_536,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              let outcome = Outcome(rawValue: String(parts.percentEncodedPath.dropFirst())),
              Self.routes.contains(outcome), parts.percentEncodedPath == "/" + outcome.rawValue else { return nil }
        let parameters = parts.queryItems ?? []
        let nonces = parameters.filter { $0.name == "nonce" }
        guard nonces.count == 1, let value = nonces.first?.value, let nonce = UUID(uuidString: value) else { return nil }
        let results = parameters.filter { $0.name == "result" }
        let markedComplete = results.count == 1 && results.first?.value == Self.completionMarker
        // A shortcut can exit without running WhatsApp. Require its explicit final output.
        self.nonce = nonce
        self.outcome = outcome == .success && !markedComplete ? .unconfirmed : outcome
    }

    fileprivate static func address(nonce: UUID, outcome: Outcome) -> String {
        "dapa://whatsapp-shortcut/\(outcome.rawValue)?nonce=\(nonce.uuidString)"
    }
}

/// Correlates a run without holding the phone number, message, or callback output.
public struct WhatsAppShortcutRun: Equatable, Sendable {
    public let nonce: UUID
    public private(set) var outcome: WhatsAppShortcutCallback.Outcome?
    private var waitingEnded = false

    public var isWaitingForResult: Bool { outcome == nil && !waitingEnded }

    public var requiresSendCheck: Bool {
        if let outcome { return outcome != .success }
        return waitingEnded
    }

    public init(nonce: UUID = UUID()) {
        self.nonce = nonce
    }

    public mutating func endWaiting() {
        guard outcome == nil else { return }
        waitingEnded = true
    }

    public mutating func accept(_ callback: WhatsAppShortcutCallback) -> Bool {
        guard outcome == nil, callback.nonce == nonce else { return false }
        outcome = callback.outcome
        return true
    }
}
