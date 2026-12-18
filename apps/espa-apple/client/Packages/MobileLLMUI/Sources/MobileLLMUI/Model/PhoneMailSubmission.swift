// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import Network

/// A phone connects directly to the selected provider using implicit TLS on port 465.
enum PhoneMailSubmission {
    enum Provider: String, Codable, CaseIterable {
        case gmail = "Gmail", personal = "QQ 邮箱", enterprise = "腾讯企业邮"
        var host: String {
            switch self {
            case .gmail: "smtp.gmail.com"
            case .personal: "smtp.qq.com"
            case .enterprise: "smtp.exmail.qq.com"
            }
        }
        var setupURL: URL {
            switch self {
            case .gmail: URL(string: "https://myaccount.google.com/apppasswords")!
            case .personal: URL(string: "https://mail.qq.com/")!
            case .enterprise: URL(string: "https://exmail.qq.com/")!
            }
        }
    }

    struct Account: Codable {
        let provider: Provider
        let address: String
        let authorizationCode: String
    }

    static let credential = "espa.phone.mail.smtp"
    enum Failure: LocalizedError {
        case invalid, authorization, rejected, unavailable, uncertain
        var errorDescription: String? {
            switch self {
            case .invalid: "请检查邮箱地址、收件人、主题和正文。"
            case .authorization: "邮箱未接受授权，请检查 SMTP 服务和客户端授权码。"
            case .rejected: "邮箱服务器拒绝了本次提交，请核对收件地址和账户设置。"
            case .unavailable: "连接邮箱服务器失败，请检查网络后重试。"
            case .uncertain: "连接中断，邮箱可能已经接收邮件。请先核对，避免重复发送。"
            }
        }
    }
    static func validAddress(_ address: String) -> Bool {
        address.utf8.count <= 254 && address.range(of: #"\A[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\z"#, options: [.caseInsensitive, .regularExpression]) != nil
    }

    static func send(account: Account, recipients: [String], subject: String, body: String,
                     exchange: (String?) async throws -> Int) async throws {
        guard validAddress(account.address), !account.authorizationCode.isEmpty,
              !recipients.isEmpty, recipients.allSatisfy(validAddress), !subject.isEmpty,
              !subject.contains(where: { $0.isNewline }), !body.isEmpty else { throw Failure.invalid }
        func expect(_ command: String?, _ accepted: [Int]) async throws {
            let code = try await exchange(command)
            if [530, 534, 535].contains(code) { throw Failure.authorization }
            guard accepted.contains(code) else { throw Failure.rejected }
        }
        try await authenticate(account, expect: expect)
        try await expect("MAIL FROM:<" + account.address + ">", [250])
        for address in recipients { try await expect("RCPT TO:<" + address + ">", [250, 251]) }
        try await expect("DATA", [354])
        // Fold UTF-8 encoded words at character boundaries to keep headers valid for long Chinese subjects.
        var parts: [String] = [], chunk = Data()
        for scalar in subject.unicodeScalars {
            let bytes = Data(String(scalar).utf8)
            if chunk.count + bytes.count > 45 { parts.append(chunk.base64EncodedString()); chunk.removeAll() }
            chunk.append(bytes)
        }
        parts.append(chunk.base64EncodedString())
        let title = parts.map { "=?UTF-8?B?" + $0 + "?=" }.joined(separator: "\r\n ")
        let encoded = Data(body.utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let message = ["Date: " + date.string(from: .now), "Message-ID: <" + UUID().uuidString + "@" + account.provider.host + ">",
                       "From: <" + account.address + ">", "To: " + recipients.joined(separator: ",\r\n "),
                       "Subject: " + title, "MIME-Version: 1.0", "Content-Type: text/plain; charset=utf-8",
                       "Content-Transfer-Encoding: base64", "", encoded, "."].joined(separator: "\r\n")
        let result: Int
        do { result = try await exchange(message) } catch { throw Failure.uncertain }
        guard result == 250 else { throw Failure.rejected }
    }

    private static func authenticate(_ account: Account, expect: (String?, [Int]) async throws -> Void) async throws {
        try await expect(nil, [220])
        try await expect("EHLO espa.local", [250])
        try await expect("AUTH LOGIN", [334])
        try await expect(Data(account.address.utf8).base64EncodedString(), [334])
        try await expect(Data(account.authorizationCode.utf8).base64EncodedString(), [235])
    }

    static func verify(_ account: Account) async throws {
        guard validAddress(account.address), !account.authorizationCode.isEmpty else { throw Failure.invalid }
        let channel = SMTPChannel(host: account.provider.host)
        defer { channel.connection.cancel() }
        try await authenticate(account) { command, accepted in
            let code = try await channel.exchange(command)
            if [530, 534, 535].contains(code) { throw Failure.authorization }
            guard accepted.contains(code) else { throw Failure.rejected }
        }
    }

    static func deliver(account: Account, recipients: [String], subject: String, body: String) async throws {
        let channel = SMTPChannel(host: account.provider.host)
        defer { channel.connection.cancel() }
        try await send(account: account, recipients: recipients, subject: subject, body: body, exchange: channel.exchange)
    }
}

private final class SMTPChannel: @unchecked Sendable {
    let connection: NWConnection
    private var buffer = Data()
    init(host: String) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: 465, using: .tls)
        connection.start(queue: DispatchQueue(label: "espa.phone.smtp"))
    }
    // Sequential exchanges only; a stalled connection is cancelled to wake pending network callbacks.
    func exchange(_ command: String?) async throws -> Int {
        let timeout = DispatchWorkItem { [connection] in connection.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 25, execute: timeout)
        defer { timeout.cancel() }
        if let command {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: Data((command + "\r\n").utf8), completion: .contentProcessed { error in
                    if error != nil { continuation.resume(throwing: PhoneMailSubmission.Failure.unavailable) }
                    else { continuation.resume() }
                })
            }
        }
        let crlf = Data([13,10])
        var size = 0
        while size < 65_536 {
            if let terminator = buffer.range(of: crlf) {
                let line = Array(buffer[..<terminator.lowerBound])
                buffer.removeSubrange(buffer.startIndex..<terminator.upperBound)
                guard line.count >= 3, let code = Int(String(decoding: line.prefix(3), as: UTF8.self)) else { throw PhoneMailSubmission.Failure.unavailable }
                if line.count == 3 || line[3] == 32 { return code }
                guard line[3] == 45 else { throw PhoneMailSubmission.Failure.unavailable }
                continue
            }
            let bytes: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                    if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: PhoneMailSubmission.Failure.unavailable) }
                }
            }
            size += bytes.count
            buffer.append(bytes)
        }
        throw PhoneMailSubmission.Failure.unavailable
    }
}
