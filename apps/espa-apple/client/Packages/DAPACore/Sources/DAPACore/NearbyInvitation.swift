// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Darwin
import Foundation

public struct NearbyInvitation: Codable, Equatable, Identifiable, Sendable {
    public static let port = 8772
    public static let origin = "https://dapa-nearby.invalid"
    private static let hostLimit = 12
    public let fingerprint: String
    public let hosts: [String]
    public var id: String { fingerprint }
    public var workspaceOrigin: String { "https://" + fingerprint.prefix(32) + ".dapa-nearby.invalid" }

    public init(fingerprint: String, hosts: [String]) throws {
        let pin = fingerprint.lowercased()
        guard pin.utf8.count == 64,
              pin.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              hosts.count <= Self.hostLimit, hosts.allSatisfy(Self.validHost) else { throw EndpointError.invalidOrigin }
        self.fingerprint = pin
        var seen = Set<String>()
        self.hosts = hosts.map { $0.lowercased() }.filter { seen.insert($0).inserted }
    }

    public init(url: URL) throws {
        guard url.absoluteString.utf8.count <= 1536,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "dapa", parts.host == "nearby", parts.path.isEmpty,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              let items = parts.queryItems, items.allSatisfy({ ["pin", "host"].contains($0.name) && $0.value != nil }),
              items.filter({ $0.name == "pin" }).count == 1,
              let pin = items.first(where: { $0.name == "pin" })?.value else { throw EndpointError.invalidOrigin }
        try self.init(fingerprint: pin, hosts: items.filter { $0.name == "host" }.compactMap(\.value))
    }

    public var url: URL {
        var parts = URLComponents()
        parts.scheme = "dapa"
        parts.host = "nearby"
        parts.queryItems = [URLQueryItem(name: "pin", value: fingerprint)] +
            hosts.map { URLQueryItem(name: "host", value: $0) }
        return parts.url!
    }

    public func transportURL(for host: String) -> URL? {
        guard Self.validHost(host) else { return nil }
        let literal = host.contains(":") ? "[" + host.replacingOccurrences(of: "%", with: "%25") + "]" : host
        return URL(string: "https://\(literal):\(Self.port)")
    }

    public func transportURLs(linkLocalInterfaces: [String], tailnetOnly: Bool = false) -> [URL] {
        let interfaces = Set(linkLocalInterfaces.filter(Self.validScope)).sorted()
        let scopes = (interfaces.filter { $0.hasPrefix("en") } +
                      interfaces.filter { !$0.hasPrefix("en") }).prefix(2)
        var seen = Set<URL>()
        return (tailnetOnly ? tailnetHosts : hosts).flatMap { host in
            if Self.isIPv6LinkLocal(host), !host.contains("%") {
                // A link-local scope names an interface on the client, not on the inviting Mac.
                return scopes.compactMap { transportURL(for: host + "%" + $0) }
            }
            return transportURL(for: host).map { [$0] } ?? []
        }.filter { seen.insert($0).inserted }
    }

    public var tailnetHosts: [String] { hosts.filter(Self.isTailnetAddress) }

    public static func isTailnetAddress(_ host: String) -> Bool {
        let literal = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var ipv4 = in_addr()
        if inet_pton(AF_INET, literal, &ipv4) == 1 {
            return UInt32(bigEndian: ipv4.s_addr) & 0xFFC00000 == 0x64400000
        }
        var ipv6 = in6_addr()
        guard inet_pton(AF_INET6, literal, &ipv6) == 1 else { return false }
        return withUnsafeBytes(of: ipv6) { $0.prefix(6).elementsEqual([0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0]) }
    }

    public static func isIPv6LinkLocal(_ host: String) -> Bool {
        let literal = String(host.prefix { $0 != "%" })
        var address = in6_addr()
        guard inet_pton(AF_INET6, literal, &address) == 1 else { return false }
        return withUnsafeBytes(of: address) { $0[0] == 0xFE && $0[1] & 0xC0 == 0x80 }
    }

    public static func discoveredHosts(_ addresses: [String]) -> [String] {
        var seen = Set<String>()
        let valid = addresses.map { $0.lowercased() }.filter { validHost($0) && seen.insert($0).inserted }
        let tailnet = valid.filter(isTailnetAddress)
        var preferred = [tailnet.first { !$0.contains(":") }, tailnet.first { $0.contains(":") }].compactMap { $0 }
        if valid.count > hostLimit {
            let lan = valid.filter { !isTailnetAddress($0) }
            preferred += [
                lan.first { $0.hasSuffix(".local") },
                lan.first { !$0.contains(":") && !$0.hasSuffix(".local") },
                lan.first { $0.contains(":") && !isIPv6LinkLocal($0) },
                lan.first(where: isIPv6LinkLocal),
            ].compactMap { $0 }
        }
        return Array((preferred + valid.filter { !preferred.contains($0) }).prefix(hostLimit))
    }

    private static func validHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 128 else { return false }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            let firstOctet = UInt32(bigEndian: ipv4.s_addr) >> 24
            return (1...223).contains(firstOctet) && firstOctet != 127
        }
        let address = host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        var ipv6 = in6_addr()
        if let literal = address.first, inet_pton(AF_INET6, String(literal), &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: ipv6, Array.init)
            guard bytes[0] != 0xFF, bytes.prefix(12).contains(where: { $0 != 0 }),
                  !bytes.prefix(12).elementsEqual(Array(repeating: UInt8(0), count: 10) + [0xFF, 0xFF])
            else { return false }
            if address.count == 1 { return true }
            return bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 && validScope(String(address[1]))
        }
        guard host.lowercased().hasSuffix(".local") else { return false }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0.utf8.count <= 63 && $0.first != "-" && $0.last != "-" &&
                $0.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }
        }
    }

    private static func validScope(_ scope: String) -> Bool {
        (1...15).contains(scope.utf8.count) && scope.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}
