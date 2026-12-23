// SPDX-License-Identifier: MIT
#if os(macOS)
import CFNetwork
import Foundation
import Network
import Security

actor NativeSMTPTool {
    typealias Current = @Sendable () async -> Bool
    fileprivate typealias Check = @Sendable (_ recheckItem: Bool) async -> Bool
    enum Failure: Error { case unavailable, cancelled, rejected, invalidResponse }

    enum Route: Equatable, Sendable {
        case direct
        case connect(host: String, port: UInt16)
    }

    private static func scope(workspaceID: String, sender: String, accountID: String) -> LocalCredentialScope? {
        guard let host = service(for: sender) else { return nil }
        let provider: String
        switch host {
        case "smtp.gmail.com": provider = "gmail"
        case "smtp.qq.com": provider = "qq"
        case "smtp.163.com", "smtp.126.com", "smtp.yeah.net": provider = "netease"
        default: return nil
        }
        return LocalCredentialScope(workspaceID: workspaceID, provider: provider, accountID: accountID)
    }

    private static func service(for sender: String) -> String? {
        if sender.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,63}@(gmail\.com|googlemail\.com)/) != nil {
            return "smtp.gmail.com"
        }
        if sender.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,63}@(qq\.com|vip\.qq\.com|foxmail\.com)/) != nil {
            return "smtp.qq.com"
        }
        guard let match = sender.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,63}@(163\.com|126\.com|yeah\.net)/) else { return nil }
        return "smtp." + match.output.1
    }
    private static let submissionPort: NWEndpoint.Port = 465

    private struct Grant {
        let id: String
        let revision: UUID
        let sender: String
        let route: Route
        let expiry: ContinuousClock.Instant
        var attempts = Set<String>()
    }

    private let vault: LocalServiceCredentials
    private let now: @Sendable () -> ContinuousClock.Instant
    private let network: @Sendable () -> Route?
    private var verifying: [LocalCredentialScope: UUID] = [:]
    private var grants: [LocalCredentialScope: Grant] = [:]

    #if ESPA_SYNTHETIC_CREDENTIALS
    static let shared = NativeSMTPTool(vault: .shared, port: 0, anchor: Data())
    private let port: UInt16
    private let anchor: Data

    init(vault: LocalServiceCredentials, port: UInt16, anchor: Data,
         proxyPort: @escaping @Sendable () -> UInt16? = { nil },
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.vault = vault
        self.port = port
        self.anchor = anchor
        network = {
            guard let port = proxyPort() else { return .direct }
            return port > 1024 ? .connect(host: "127.0.0.1", port: port) : nil
        }
        self.now = now
    }
    #else
    static let shared = NativeSMTPTool()
    private init() {
        vault = .shared
        now = { .now }
        network = { NativeSMTPTool.route(CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]) }
    }
    #endif

    func revoke(verificationID: String) {
        grants = grants.filter { $0.value.id != verificationID }
    }

    func usesProxy(verificationID: String) -> Bool? {
        guard let (scope, grant) = grants.first(where: { $0.value.id == verificationID }),
              valid(scope, id: verificationID) else { return nil }
        return grant.route != .direct
    }

    func verify(workspaceID: String, accountID: String, sender: String, allowProxy: Bool = false,
                current: @escaping Current) async throws -> String {
        guard let scope = Self.scope(workspaceID: workspaceID, sender: sender, accountID: accountID),
              verifying[scope] == nil else { throw Failure.unavailable }
        grants.removeValue(forKey: scope)
        guard let route = network(), route == .direct || allowProxy else { throw Failure.unavailable }
        let attempt = UUID()
        verifying[scope] = attempt
        defer { verifying.removeValue(forKey: scope) }
        guard await current(), !Task.isCancelled else { throw Failure.cancelled }
        let revision = try await vault.revision(for: scope)
        let session = try makeSession(sender: sender, mail: nil, route: route) { [vault, network] recheck in
            guard await current(), await vault.current(revision, for: scope, recheckItem: recheck) else { return false }
            return network() == route
        }
        try await session.start()
        defer { session.close() }
        try await vault.authenticate(session, scope: scope, revision: revision)
        try await session.check(recheckItem: true)
        let id = attempt.uuidString.lowercased()
        grants[scope] = Grant(id: id, revision: revision, sender: sender, route: route, expiry: now() + .seconds(1800))
        return id
    }

    func send(workspaceID: String, accountID: String, sender: String, verificationID: String, callID: String,
              to: String, subject: String, body: String, current: @escaping Current) async -> String {
        guard let scope = Self.scope(workspaceID: workspaceID, sender: sender, accountID: accountID),
              valid(scope, id: verificationID), var grant = grants[scope], grant.sender == sender,
              !callID.isEmpty, callID.utf8.count <= 128,
              grant.attempts.insert(callID).inserted else { return "cancelled" }
        // Reserve before the first suspension. An ambiguous response must not allow another attempt.
        grants[scope] = grant
        guard let mail = Message(to: to, subject: subject, body: body) else { return "failed" }
        let revision = grant.revision
        do {
            let session = try makeSession(sender: sender, mail: mail, route: grant.route) { [vault] recheck in
                guard await current(), await vault.current(revision, for: scope, recheckItem: recheck) else { return false }
                return await self.valid(scope, id: verificationID)
            }
            try await session.start()
            defer { session.close() }
            try await vault.authenticate(session, scope: scope, revision: revision)
            return try await session.submit(mail)
        } catch Failure.cancelled {
            return "cancelled"
        } catch {
            return Task.isCancelled ? "cancelled" : "failed"
        }
    }

    private func valid(_ scope: LocalCredentialScope, id: String) -> Bool {
        guard let grant = grants[scope], id == grant.id else { return false }
        guard now() < grant.expiry, network() == grant.route else {
            grants.removeValue(forKey: scope)
            return false
        }
        return true
    }

    // Only a global loopback HTTPS setting selects CONNECT. Never infer a route from other proxy types.
    static func route(_ settings: [String: Any]?) -> Route? {
        guard var settings else { return nil }
        // CFNetwork can repeat the global proxy per interface. A different route is never a fallback.
        if let scoped = settings.removeValue(forKey: "__SCOPED__") {
            guard let interfaces = scoped as? [String: [String: Any]], let global = route(settings) else { return nil }
            for configuration in interfaces.values {
                guard configuration["__SCOPED__"] == nil, route(configuration) == global else { return nil }
            }
            return global
        }
        for key in ["ProxyAutoDiscoveryEnable", "ProxyAutoConfigEnable"] where settings[key] != nil {
            guard settings[key] as? Int == 0 else { return nil }
        }
        func unscoped(_ value: Any) -> Bool {
            if let child = value as? [String: Any] {
                return child["HTTPSProxy"] == nil && child["HTTPSPort"] == nil && route(child) == .direct
            }
            if let list = value as? [Any] { return list.allSatisfy(unscoped) }
            return true
        }
        guard settings.values.allSatisfy(unscoped) else { return nil }
        for key in ["HTTPEnable", "HTTPSEnable", "SOCKSEnable"] where settings[key] != nil {
            guard let flag = settings[key] as? Int, flag == 0 || flag == 1 else { return nil }
        }
        guard settings["HTTPSEnable"] as? Int == 1 else {
            guard settings["HTTPSEnable"] != nil || (settings["HTTPSProxy"] == nil && settings["HTTPSPort"] == nil),
                  settings["HTTPEnable"] as? Int != 1, settings["SOCKSEnable"] as? Int != 1 else { return nil }
            return .direct
        }
        guard let host = settings["HTTPSProxy"] as? String, ["localhost", "127.0.0.1", "::1"].contains(host),
              let number = settings["HTTPSPort"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let port = number as? UInt16, port > 0 else { return nil }
        return .connect(host: host == "localhost" ? "127.0.0.1" : host, port: port)
    }

    private func makeSession(sender: String, mail: Message?, route: Route, current: @escaping Check) throws -> Session {
        let tls = NWProtocolTLS.Options()
        guard let host = Self.service(for: sender) else { throw Failure.unavailable }
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        #if ESPA_SYNTHETIC_CREDENTIALS
        guard let localPort = NWEndpoint.Port(rawValue: port), port > 1024, !anchor.isEmpty else { throw Failure.unavailable }
        let direct = NWEndpoint.hostPort(host: "127.0.0.1", port: localPort)
        let anchor = self.anchor
        #else
        let direct = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: Self.submissionPort)
        #endif
        // The TCP peer may be loopback. Validate the TLS peer against the mail service in either case.
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, object, finish in
            let trust = sec_trust_copy_ref(object).takeRetainedValue()
            guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
                  SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { finish(false); return }
            #if ESPA_SYNTHETIC_CREDENTIALS
            guard let cert = SecCertificateCreateWithData(nil, anchor as CFData),
                  SecTrustSetAnchorCertificates(trust, [cert] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { finish(false); return }
            #endif
            finish(SecTrustEvaluateWithError(trust, nil))
        }, DispatchQueue.global())
        let parameters = NWParameters(tls: tls)
        let context = NWParameters.PrivacyContext(description: "SMTP")
        context.disableLogging()
        parameters.setPrivacyContext(context)
        let endpoint: NWEndpoint
        switch route {
        case .direct:
            endpoint = direct
        case let .connect(proxyHost, number):
            guard let port = NWEndpoint.Port(rawValue: number) else { throw Failure.unavailable }
            // System proxy selection may silently exclude a destination. This stack has no direct candidate.
            endpoint = .hostPort(host: NWEndpoint.Host(proxyHost), port: port)
            parameters.requiredInterfaceType = .loopback
            let tunnel = NWProtocolFramer.Options(definition: NWProtocolFramer.Definition(implementation: Tunnel.self))
            tunnel["smtpHost"] = host
            parameters.defaultProtocolStack.applicationProtocols.append(tunnel)
        }
        let connection = NWConnection(to: endpoint, using: parameters)
        return Session(connection: connection, sender: sender, mail: mail, current: current)
    }

    // Positioned below TLS. Only the fixed CONNECT handshake is sent before the tunnel is ready.
    private final class Tunnel: NWProtocolFramerImplementation {
        static let label = "ESPA SMTP CONNECT"
        private var header = Data()

        init(framer: NWProtocolFramer.Instance) {}

        func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
            guard let service = framer.options["smtpHost"] as? String else {
                framer.markFailed(error: .posix(.EINVAL))
                return .willMarkReady
            }
            let target = "\(service):\(NativeSMTPTool.submissionPort.rawValue)"
            framer.writeOutput(data: Data("CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\n\r\n".utf8))
            return .willMarkReady
        }

        func handleInput(framer: NWProtocolFramer.Instance) -> Int {
            let limit = 8192
            let end = Data([13, 10, 13, 10])
            while header.count < limit {
                var complete = false
                let previous = header.count
                let parsed = framer.parseInput(minimumIncompleteLength: 1, maximumLength: limit - header.count) { data, eof in
                    complete = eof
                    guard let data else { return 0 }
                    header.append(contentsOf: data)
                    return data.count
                }
                if complete { break }
                if !parsed || previous == header.count { return 1 }
                guard let delimiter = header.range(of: end) else { continue }
                guard delimiter.upperBound == header.endIndex,
                      let text = String(data: header[..<delimiter.lowerBound], encoding: .ascii) else { break }
                let lines = text.components(separatedBy: "\r\n")
                guard lines.first?.wholeMatch(of: /HTTP\/1\.[01] 200( [ -~]*)?/) != nil,
                      lines.dropFirst().allSatisfy({ $0.wholeMatch(of: /[!#$%&'*+.^_`|~0-9A-Za-z-]+:[\t -~]*/) != nil })
                else { break }
                framer.passThroughInput()
                framer.passThroughOutput()
                framer.markReady()
                return 0
            }
            framer.markFailed(error: .posix(.EPROTO))
            return 0
        }

        func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message,
                          messageLength: Int, isComplete: Bool) {
            framer.markFailed(error: .posix(.EPROTO))
        }
        func wakeup(framer: NWProtocolFramer.Instance) {}
        func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
        func cleanup(framer: NWProtocolFramer.Instance) {}
    }

    fileprivate struct Message: Sendable {
        let to, subject, body: String

        init?(to: String, subject: String, body: String) {
            guard to.utf8.count <= 254,
                  to.wholeMatch(of: /[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/) != nil,
                  !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  subject.utf16.count <= 20_000, body.utf16.count <= 20_000,
                  !subject.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0.properties.isBidiControl }),
                  !body.unicodeScalars.contains(where: { $0.properties.isBidiControl }),
                  !body.utf8.contains(0) else { return nil }
            self.to = to
            self.subject = subject
            self.body = body
        }

        private var encodedSubject: String {
            // Bound encoded words to 75 bytes, preserving the exact scalar sequence across folds.
            var words = [String]()
            var chunk = Data()
            func word() -> String { "=?UTF-8?B?" + chunk.base64EncodedString() + "?=" }
            for scalar in subject.unicodeScalars {
                if chunk.count + scalar.utf8.count > 45 {
                    words.append(word())
                    chunk.removeAll(keepingCapacity: true)
                }
                chunk.append(contentsOf: scalar.utf8)
            }
            words.append(word())
            return words.joined(separator: "\r\n ")
        }

        func bytes(from: String) -> Data {
            let date = DateFormatter()
            date.locale = Locale(identifier: "en_US_POSIX")
            date.timeZone = TimeZone(secondsFromGMT: 0)
            date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
            let payload = Data(body.utf8).base64EncodedString(options: [.lineLength76Characters,
                                                                         .endLineWithCarriageReturn, .endLineWithLineFeed])
            let domain = from.split(separator: "@").last ?? ""
            let text = ["From: <\(from)>", "To: <\(to)>", "Subject: \(encodedSubject)",
                        "Date: \(date.string(from: Date()))", "Message-ID: <\(UUID().uuidString)@\(domain)>",
                        "MIME-Version: 1.0", "Content-Type: text/plain; charset=UTF-8",
                        "Content-Transfer-Encoding: base64", "", payload, ".", ""].joined(separator: "\r\n")
            return Data(text.utf8)
        }
    }

    final class Session: Sendable {
        private let connection: NWConnection
        private let sender: String
        private let mail: Message?
        private let current: Check

        fileprivate init(connection: NWConnection, sender: String, mail: Message?, current: @escaping Check) {
            self.connection = connection
            self.sender = sender
            self.mail = mail
            self.current = current
        }

        fileprivate func check(recheckItem: Bool = false) async throws {
            guard !Task.isCancelled, await current(recheckItem), !Task.isCancelled else { throw Failure.cancelled }
        }

        fileprivate func start() async throws {
            try await check()
            let queue = DispatchQueue(label: "app.dapa.personal.smtp")
            queue.asyncAfter(deadline: .now() + 30) { [weak connection] in connection?.cancel() }
            connection.start(queue: queue)
            do {
                _ = try await expect(220)
                guard connection.metadata(definition: NWProtocolTLS.definition) != nil else { throw Failure.unavailable }
            } catch { close(); throw error }
        }

        fileprivate func close() { connection.cancel() }

        private func write(_ bytes: Data) async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    connection.send(content: bytes, completion: .contentProcessed { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    })
                }
            } onCancel: { self.close() }
        }

        private func receive() async throws -> Data {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                        if let data, !data.isEmpty { continuation.resume(returning: data) }
                        else { continuation.resume(throwing: Failure.invalidResponse) }
                    }
                }
            } onCancel: { self.close() }
        }

        private func expect(_ expected: Int) async throws -> [String] {
            var bytes = Data()
            var lines = [String]()
            let end = Data([13, 10])
            while lines.count < 64 {
                if bytes.range(of: end) == nil { bytes.append(try await receive()) }
                guard let delimiter = bytes.range(of: end) else {
                    if bytes.count > 1024 { throw Failure.invalidResponse }
                    continue
                }
                let raw = bytes[..<delimiter.lowerBound]
                guard (3...1024).contains(raw.count), let code = Int(String(decoding: raw.prefix(3), as: UTF8.self)),
                      let marker = raw.count > 3 ? raw.dropFirst(3).first : UInt8(32), marker == 45 || marker == 32
                else { throw Failure.invalidResponse }
                if (400...599).contains(code), lines.isEmpty, marker == 32, delimiter.upperBound == bytes.endIndex {
                    throw Failure.rejected
                }
                guard code == expected else { throw Failure.invalidResponse }
                lines.append(String(decoding: raw.dropFirst(4), as: UTF8.self))
                bytes.removeSubrange(..<delimiter.upperBound)
                if marker == 32 {
                    guard bytes.isEmpty else { throw Failure.invalidResponse }
                    return lines
                }
            }
            throw Failure.invalidResponse
        }

        @discardableResult
        private func command(_ text: String, expecting code: Int, recheckItem: Bool = false) async throws -> [String] {
            try await check(recheckItem: recheckItem)
            try await write(Data((text + "\r\n").utf8))
            return try await expect(code)
        }

        enum Method { case login, plain }

        func negotiate() async throws -> Method {
            let greeting = try await command("EHLO espa.local", expecting: 250)
            let methods = greeting.flatMap { line -> [String] in
                let tokens = line.uppercased().split(separator: " ")
                return tokens.first == "AUTH" ? tokens.dropFirst().map(String.init) : []
            }
            try await check()
            if methods.contains("LOGIN") { return .login }
            if methods.contains("PLAIN") { return .plain }
            throw Failure.invalidResponse
        }

        func authenticate(code: Data, method: Method) async throws {
            guard code.count == 16,
                  code.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) }),
                  ![sender, mail?.to, mail?.subject, mail?.body].compactMap({ $0 }).contains(where: {
                      Data($0.utf8).range(of: code) != nil
                  }) else { throw Failure.unavailable }
            switch method {
            case .login:
                try await command("AUTH LOGIN", expecting: 334)
                try await command(Data(sender.utf8).base64EncodedString(), expecting: 334)
                // The LOGIN challenge introduces a network round trip during which the item can be replaced.
                try await command(code.base64EncodedString(), expecting: 235, recheckItem: true)
            case .plain:
                let bytes = Data(("\0" + sender + "\0").utf8) + code
                try await command("AUTH PLAIN " + bytes.base64EncodedString(), expecting: 235, recheckItem: true)
            }
        }

        fileprivate func submit(_ message: Message) async throws -> String {
            try await command("MAIL FROM:<\(sender)>", expecting: 250)
            // A 251 explicitly forwards to a different destination. The grant covers only the approved address.
            try await command("RCPT TO:<\(message.to)>", expecting: 250)
            try await command("DATA", expecting: 354)
            let data = message.bytes(from: sender)
            try await check(recheckItem: true)
            do {
                try await write(data)
                _ = try await expect(250)
                return "accepted"
            } catch Failure.rejected {
                return "failed"
            } catch {
                return "uncertain"
            }
        }
    }
}
#endif
