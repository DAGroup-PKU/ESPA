// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import CryptoKit

public enum WorkspaceSessionPolicy {
    /// Only the paired private gateway remembers its web login across native app launches.
    /// The identifier isolates WebKit storage by origin and contains no account or credential.
    public static func persistentStoreID(for endpoint: ServerEndpoint, explicitlyPaired: Bool = false) -> UUID? {
        let hasPrivateGatewayOrigin = endpoint.url.port == 8443
            && endpoint.url.host?.lowercased().hasSuffix(".ts.net") == true
        guard canUseDevicePairing(for: endpoint), hasPrivateGatewayOrigin || explicitlyPaired else { return nil }
        var bytes = Array(SHA256.hash(data: Data(("DAPA.paired-workspace.v1|" + endpoint.displayName).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x40
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    public static func canUseDevicePairing(for endpoint: ServerEndpoint) -> Bool {
        endpoint.url.scheme == "https" && !endpoint.isLoopback
    }

    /// Cloudflare Access email-PIN navigation stays in the isolated WebKit store for the selected origin.
    public static func cloudflareAccessTeam(for url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443, let host = parts.host?.lowercased(),
              host.hasSuffix(".cloudflareaccess.com"),
              host.split(separator: ".").count == 3,
              parts.path.hasPrefix("/cdn-cgi/access/")
        else { return nil }
        return host
    }

    /// Device actions are offered only to the direct chat UI at the selected gateway origin.
    public static func permitsDeviceChatAction(on document: URL, from source: URL,
                                               endpoint: ServerEndpoint, explicitlyPaired: Bool = false) -> Bool {
        guard persistentStoreID(for: endpoint, explicitlyPaired: explicitlyPaired) != nil, endpoint.contains(document),
              endpoint.contains(source) else { return false }
        let path = document.pathComponents
        return path.prefix(2) == ["/", "app"] && path.count <= 3
    }

    public static func permitsPhoneProcessMetrics(on document: URL, from source: URL,
                                                   endpoint: ServerEndpoint, explicitlyPaired: Bool) -> Bool {
        guard persistentStoreID(for: endpoint, explicitlyPaired: explicitlyPaired) != nil,
              endpoint.contains(document), endpoint.contains(source),
              let parts = URLComponents(url: document, resolvingAgainstBaseURL: false),
              parts.queryItems?.first(where: { $0.name == "view" })?.value == "monitor"
        else { return false }
        let path = document.pathComponents
        return path.prefix(2) == ["/", "app"] && (path.count <= 3 || (path.count == 4 && path[2] == "g"))
    }
}
