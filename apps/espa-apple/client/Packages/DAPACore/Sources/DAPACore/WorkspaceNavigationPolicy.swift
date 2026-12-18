// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation

/// Native credentials and request bodies never cross the workspace's origin boundary.
public enum WorkspaceNavigationPolicy {
    public enum Target: Equatable, Sendable { case mainFrame, subframe, newWindow }
    public enum Decision: Equatable, Sendable {
        case allow
        case external(URL, authorization: Bool)
        case offerExternal(URL)
        case block
    }

    public static func decide(_ url: URL, endpoint: ServerEndpoint, target: Target,
                              userActivated: Bool = false, method: String = "GET") -> Decision {
        guard url.absoluteString.utf8.count <= 16_384,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil,
              let scheme = parts.scheme?.lowercased() else { return .block }
        if scheme == "about" {
            return url.absoluteString == "about:blank" && target != .mainFrame ? .allow : .block
        }
        if scheme == "blob" {
            guard let inner = URL(string: String(url.absoluteString.dropFirst(5))),
                  endpoint.contains(inner) else { return .block }
            return target == .newWindow ? .block : .allow
        }
        guard scheme == "http" || scheme == "https", parts.host?.isEmpty == false else { return .block }
        if endpoint.contains(url) { return .allow }
        // Never turn a cross-origin form POST into a request in another browser.
        guard scheme == "https", method.uppercased() == "GET" else { return .block }
        if target == .subframe { return .allow }
        let authorization = isAuthorizationURL(url)
        if target == .newWindow || userActivated || authorization {
            return .external(url, authorization: authorization)
        }
        // A script/redirect may offer a link, but cannot silently launch another app.
        return .offerExternal(url)
    }

    public static func isAuthorizationURL(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        let keys = Set((parts.queryItems ?? []).map { $0.name.lowercased() })
        let path = parts.path.lowercased()
        return (keys.contains("client_id") && (keys.contains("redirect_uri") || keys.contains("response_type")))
            || path.contains("/oauth/") || path.hasSuffix("/authorize") || path.hasSuffix("/device")
    }
}

public enum WorkspaceBotPanel: String, Sendable {
    case routines, pages
    case openWork = "open-work"
    case memory

    public func url(in endpoint: ServerEndpoint, workspaceID: String, botID: String) -> URL? {
        let validID: (String) -> Bool = { identifier in
            (1...128).contains(identifier.utf8.count) && identifier.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }
        }
        guard validID(workspaceID), validID(botID),
              !["g", "x", "board", "artifacts"].contains(botID),
              var parts = URLComponents(url: endpoint.url, resolvingAgainstBaseURL: false) else { return nil }
        parts.path = "/app/" + botID
        parts.queryItems = [
            URLQueryItem(name: "dapaBotPanel", value: rawValue),
            URLQueryItem(name: "dapaBotSpace", value: workspaceID),
        ]
        return parts.url
    }
}
