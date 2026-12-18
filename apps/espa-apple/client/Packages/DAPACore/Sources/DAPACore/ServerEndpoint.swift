// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation

/// A server origin, never a bearer link, redirect destination or arbitrary URL.
public struct ServerEndpoint: Equatable, Sendable {
    public let url: URL

    public init(_ input: String) throws {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.contains("\\"),
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              var parts = URLComponents(string: value),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              parts.port == nil || (1...65535).contains(parts.port!)
        else { throw EndpointError.invalidOrigin }
        guard scheme == "https" || Self.isLocalHost(host) else {
            throw EndpointError.requiresHTTPS
        }
        parts.scheme = scheme
        parts.host = host
        parts.path = ""
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        guard let url = parts.url else { throw EndpointError.invalidOrigin }
        self.url = url
    }

    public var displayName: String { url.absoluteString }

    /// Loopback URLs cannot be shared with another physical device.
    public var isLoopback: Bool {
        let host = (url.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return host == "localhost" || host == "::1" || host.hasPrefix("127.")
    }

    public func contains(_ destination: URL) -> Bool {
        guard let origin = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let target = URLComponents(url: destination, resolvingAgainstBaseURL: false),
              target.user == nil, target.password == nil,
              target.scheme?.lowercased() == origin.scheme?.lowercased(),
              target.host?.lowercased() == origin.host?.lowercased()
        else { return false }
        return effectivePort(origin) == effectivePort(target)
    }

    private func effectivePort(_ parts: URLComponents) -> Int {
        parts.port ?? (parts.scheme?.lowercased() == "https" ? 443 : 80)
    }

    private static func isLocalHost(_ value: String) -> Bool {
        let host = value.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host == "::1" { return true }
        if host.hasSuffix(".local"), host.count > 6 { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let number = Int(part), (0...255).contains(number),
                  String(number) == part else { return nil }
            return number
        }
        guard octets.count == 4 else { return false }
        // Tailscale uses 100.64.0.0/10 for device addresses. This permits explicitly
        // configured mesh endpoints, never arbitrary public HTTP origins.
        return octets[0] == 127 || octets[0] == 10
            || (octets[0] == 100 && (64...127).contains(octets[1]))
            || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 192 && octets[1] == 168)
    }
}

public enum EndpointError: Error, LocalizedError {
    case invalidOrigin
    case requiresHTTPS

    public var errorDescription: String? {
        switch self {
        case .invalidOrigin: "请输入服务器根地址，不包含用户名、密码、路径或访问令牌。"
        case .requiresHTTPS: "公网服务器需要 HTTPS；HTTP 仅用于本机、可信局域网或 Tailscale 设备地址。"
        }
    }
}
