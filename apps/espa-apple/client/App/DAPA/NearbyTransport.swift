// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(iOS)
import DAPACore
import Darwin
import AppUI
import Foundation
import Observation
import Security

@MainActor
@Observable
final class NearbyTransport {
    static let shared = NearbyTransport()
    private static let keychainService = "app.dapa.nearby-host.v1"
    private static let cookie = "__Host-dapa_device"

    enum Preference: String, Codable, CaseIterable, Identifiable {
        case automatic, network, bluetooth, tailscale
        var id: String { rawValue }
        var label: String {
            switch self {
            case .automatic: interfaceText("自动选择")
            case .network: interfaceText("局域网 / Tailscale")
            case .bluetooth: interfaceText("仅蓝牙")
            case .tailscale: interfaceText("仅 Tailscale")
            }
        }
    }

    struct Paired: Codable, Equatable {
        let invite: NearbyInvitation
        let token: String
        let expiresAt: Date
        var preference: Preference
    }

    private enum Failure: LocalizedError {
        case unreachable, tailnetUnreachable, invalidCode, rateLimited, invalidReceipt, keychainUnavailable
        var errorDescription: String? {
            switch self {
            case .unreachable: interfaceText("无法连接到邀请中的 Mac。请检查局域网、Tailscale 或 Mac 的蓝牙入口。")
            case .tailnetUnreachable: interfaceText("无法通过 Tailscale 连接 Mac。请检查两台设备是否已加入同一 Tailnet，并刷新邀请或补充 Mac 的 Tailscale IP。")
            case .invalidCode: interfaceText("配对码错误或已过期，请在 Mac 重新生成。")
            case .rateLimited: interfaceText("尝试次数过多，请稍后重试。")
            case .invalidReceipt: interfaceText("Mac 返回的配对回执无法验证。")
            case .keychainUnavailable: interfaceText("无法在 iPhone 钥匙串保存配对。")
            }
        }
    }

    private let bluetooth = NearbyBluetoothClient()
    private var routes = NearbyRouteCache<Preference>()
    private var routeRevision = 0
    private var resolving: (id: UUID, invitation: NearbyInvitation, choice: Preference, task: Task<URL, Error>)?

    static func isNearby(_ endpoint: ServerEndpoint) -> Bool {
        guard let host = endpoint.url.host, endpoint.url.scheme == "https", endpoint.url.port == nil,
              host.hasSuffix(".dapa-nearby.invalid") else { return false }
        let id = host.dropLast(".dapa-nearby.invalid".count)
        return id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func paired(for endpoint: ServerEndpoint) -> Paired? {
        guard Self.isNearby(endpoint) else { return nil }
        var query = Self.keychainQuery(endpoint.displayName)
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let paired = try? JSONDecoder().decode(Paired.self, from: data),
              paired.expiresAt > Date(), paired.invite.workspaceOrigin == endpoint.displayName,
              (try? NearbyInvitation(fingerprint: paired.invite.fingerprint, hosts: paired.invite.hosts)) == paired.invite,
              Self.validToken(paired.token) else { return nil }
        return paired
    }

    /// The Mac origin of a still-valid pairing kept in this iPhone's keychain. App data can be reset
    /// (reinstall, restore from a build) while the device-only keychain item survives; the saved origin is
    /// then gone and the phone silently loses its Mac although the Mac still trusts it. An explicit
    /// disconnect deletes the keychain item, so it is never undone here.
    func restorablePairingOrigin() -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: Self.keychainService,
                                    kSecMatchLimit as String: kSecMatchLimitAll,
                                    kSecReturnAttributes as String: true]
        var items: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
              let rows = items as? [[String: Any]] else { return nil }
        return rows.compactMap { $0[kSecAttrAccount as String] as? String }
            .compactMap { origin -> (origin: String, expiresAt: Date)? in
                guard let endpoint = try? ServerEndpoint(origin), let record = paired(for: endpoint) else { return nil }
                return (origin, record.expiresAt)
            }
            .max { $0.expiresAt < $1.expiresAt }?.origin
    }

    func fingerprint(for endpoint: ServerEndpoint?) -> String? {
        guard let endpoint else { return nil }
        return paired(for: endpoint)?.invite.fingerprint
    }

    func authorizedRequest(_ resource: String, endpoint: ServerEndpoint, pairedOrigin: String) async throws -> URLRequest {
        guard endpoint.displayName == pairedOrigin, let paired = paired(for: endpoint) else {
            throw NativeWorkbenchClient.Failure.unpaired
        }
        let url = try await resolve(paired.invite, preference: paired.preference)
        let path = url.appendingPathComponent("__dapa/native/v1").appendingPathComponent(resource)
        let timeout: TimeInterval
        switch resource {
        case "chat", "local-chat": timeout = 600
        default: timeout = url.host == "127.0.0.1" ? 45 : 5
        }
        var request = URLRequest(url: path, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: timeout)
        request.setValue(NearbyInvitation.origin, forHTTPHeaderField: "Origin")
        request.setValue(Self.cookie + "=" + paired.token, forHTTPHeaderField: "Cookie")
        return request
    }

    func pair(invite: NearbyInvitation, code: String, preference: Preference) async throws {
        guard code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw Failure.invalidCode
        }
        let url = try await resolve(invite, preference: preference, refresh: true).appendingPathComponent("__dapa_pair")
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(NearbyInvitation.origin, forHTTPHeaderField: "Origin")
        request.httpBody = try JSONEncoder().encode(["code": code, "name": "ESPA iPhone"])
        let session = NativeWorkbenchClient.session(certificatePin: invite.fingerprint)
        defer { session.invalidateAndCancel() }
        let (body, response) = try await NativeWorkbenchClient.send(request, using: session)
        guard let response = response as? HTTPURLResponse, response.mimeType == "application/json" else {
            throw Failure.invalidReceipt
        }
        if response.statusCode == 429 { throw Failure.rateLimited }
        if response.statusCode == 401 { throw Failure.invalidCode }
        struct Receipt: Decodable {
            let paired: Bool
            let expiresAt: Double
        }
        guard response.statusCode == 200,
              let receipt = try? JSONDecoder().decode(Receipt.self, from: body),
              receipt.paired, receipt.expiresAt.isFinite,
              let raw = response.value(forHTTPHeaderField: "Set-Cookie"),
              let cookie = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": raw], for: url).first(
                where: { $0.name == Self.cookie && $0.isSecure && $0.isHTTPOnly && $0.path == "/" }),
              Self.validToken(cookie.value) else { throw Failure.invalidReceipt }
        let expiresAt = Date(timeIntervalSince1970: receipt.expiresAt / 1000)
        guard expiresAt > Date(), expiresAt.timeIntervalSinceNow <= 31 * 24 * 60 * 60 else {
            throw Failure.invalidReceipt
        }
        try save(.init(invite: invite, token: cookie.value, expiresAt: expiresAt, preference: preference))
    }

    func update(_ paired: Paired, invite: NearbyInvitation, preference: Preference) throws {
        guard paired.invite.fingerprint == invite.fingerprint else { throw Failure.invalidReceipt }
        try save(.init(invite: invite, token: paired.token, expiresAt: paired.expiresAt, preference: preference))
        forgetRoute()
    }

    func revokeStored(for endpoint: ServerEndpoint, responseTo request: URLRequest? = nil) {
        guard Self.isNearby(endpoint) else { return }
        if let request {
            guard let paired = paired(for: endpoint),
                  request.value(forHTTPHeaderField: "Cookie") == Self.cookie + "=" + paired.token else { return }
        }
        SecItemDelete(Self.keychainQuery(endpoint.displayName) as CFDictionary)
        forgetRoute()
    }

    func activeTransportLabel(for origin: String) -> String? {
        guard let route = routes.current, route.invitation.workspaceOrigin == origin, let host = route.url.host else { return nil }
        if host == "127.0.0.1" { return "蓝牙" }
        if NearbyInvitation.isTailnetAddress(host) {
            return host.contains(":") ? "Tailscale · IPv6" : "Tailscale · IPv4"
        }
        if host.hasSuffix(".local") { return "局域网 · " + host }
        return host.contains(":") ? "IPv6 · " + host : "IPv4 · " + host
    }

    func forgetRoute() {
        routeRevision += 1
        routes.clear()
        resolving?.task.cancel()
        resolving = nil
        bluetooth.stop()
    }

    func routeID(for request: URLRequest) -> UUID? { routes.routeID(for: request) }

    func recordTransportFailure(_ error: Error, routeID: UUID?) {
        routes.recordTransportFailure(error, routeID: routeID)
    }

    func send(_ request: URLRequest, using session: URLSession) async throws -> (Data, URLResponse) {
        let snapshot = routes
        return try await snapshot.perform(request, using: { try await session.data(for: $0) },
                                          onFailure: recordTransportFailure)
    }

    private func save(_ paired: Paired) throws {
        let query = Self.keychainQuery(paired.invite.workspaceOrigin)
        let bytes = try JSONEncoder().encode(paired)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: bytes] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = bytes
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Failure.keychainUnavailable }
        } else if status != errSecSuccess { throw Failure.keychainUnavailable }
    }

    private static func keychainQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService,
         kSecAttrAccount as String: account]
    }

    private static func validToken(_ token: String) -> Bool {
        token.utf8.count == 43 && token.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private func resolve(_ invite: NearbyInvitation, preference: Preference, refresh: Bool = false) async throws -> URL {
        try Task.checkCancellation()
        if !refresh, let url = routes.reusableURL(for: invite, preference: preference) { return url }
        if let resolving, resolving.invitation == invite, resolving.choice == preference {
            let url = try await resolving.task.value
            try Task.checkCancellation()
            return url
        }
        resolving?.task.cancel()
        let id = UUID()
        let revision = routeRevision
        // Catalog, workbench and chat can request a route at once. Share the same pinned probe.
        let task = Task { try await self.verifyRoute(invite, preference: preference, revision: revision) }
        resolving = (id, invite, preference, task)
        defer { if resolving?.id == id { resolving = nil } }
        let url = try await task.value
        try Task.checkCancellation()
        return url
    }

    private func verifyRoute(_ invite: NearbyInvitation, preference: Preference, revision: Int) async throws -> URL {
        let url: URL
        if preference != .bluetooth,
           let verified = await Self.firstReachable(invite.transportURLs(linkLocalInterfaces: Self.linkLocalInterfaces(),
                                                                         tailnetOnly: preference == .tailscale),
                                                    pin: invite.fingerprint) {
            url = verified
        } else if (preference == .automatic || preference == .bluetooth), revision == routeRevision, !Task.isCancelled,
                  let relay = try? await bluetooth.endpoint(fingerprint: invite.fingerprint),
                  await NearbyTLS.probe(relay, fingerprint: invite.fingerprint, timeout: 11) {
            url = relay
        } else {
            try Task.checkCancellation()
            throw preference == .tailscale ? Failure.tailnetUnreachable : Failure.unreachable
        }
        try Task.checkCancellation()
        guard revision == routeRevision else { throw NativeWorkbenchClient.Failure.changed }
        routes.remember(url, invitation: invite, preference: preference)
        return url
    }

    private static func linkLocalInterfaces() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return [] }
        defer { freeifaddrs(list) }
        let requiredFlags = UInt32(IFF_UP | IFF_RUNNING)
        return sequence(first: list, next: { $0.pointee.ifa_next }).compactMap { interface in
            let item = interface.pointee
            guard let address = item.ifa_addr, item.ifa_flags & requiredFlags == requiredFlags,
                  Int32(address.pointee.sa_family) == AF_INET6 else { return nil }
            let name = String(cString: item.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            let literal = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return NearbyInvitation.isIPv6LinkLocal(literal) ? name : nil
        }
    }

    private static func firstReachable(_ urls: [URL], pin: String) async -> URL? {
        #if DEBUG && targetEnvironment(simulator)
        let urls = UITestStorageScope.nearbyFixtureURLs(urls, pin: pin)
        #endif
        return await withTaskGroup(of: URL?.self) { group in
            for url in urls {
                group.addTask { await NearbyTLS.probe(url, fingerprint: pin) ? url : nil }
            }
            while let result = await group.next() {
                if let result {
                    group.cancelAll()
                    return result
                }
            }
            return nil
        }
    }

}
#endif
