// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation

public struct WorkspaceInvitation: Identifiable, Equatable, Sendable {
    public let endpoint: ServerEndpoint
    public let protectsPairing: Bool
    public var id: String { endpoint.displayName }

    public init(endpoint: ServerEndpoint, protectsPairing: Bool = false) {
        self.endpoint = endpoint
        self.protectsPairing = protectsPairing && WorkspaceSessionPolicy.canUseDevicePairing(for: endpoint)
    }

    public init(url: URL) throws {
        guard url.absoluteString.utf8.count < 4096,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "dapa", parts.host?.lowercased() == "connect",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              let items = parts.queryItems,
              items.filter({ $0.name == "v" }).count == 1,
              let version = items.first(where: { $0.name == "v" })?.value,
              items.filter({ $0.name == "origin" }).count == 1,
              let origin = items.first(where: { $0.name == "origin" })?.value
        else { throw WorkspaceConnectionError.invalidInvitation }
        let endpoint = try ServerEndpoint(origin)
        if version == "1", items.count == 2 {
            self.init(endpoint: endpoint)
        } else if version == "2", items.count == 3,
                  items.filter({ $0.name == "pair" && $0.value == "1" }).count == 1,
                  WorkspaceSessionPolicy.canUseDevicePairing(for: endpoint) {
            self.init(endpoint: endpoint, protectsPairing: true)
        } else {
            throw WorkspaceConnectionError.invalidInvitation
        }
    }

    public var url: URL {
        var parts = URLComponents()
        parts.scheme = "dapa"; parts.host = "connect"
        var items = [URLQueryItem(name: "v", value: protectsPairing ? "2" : "1"),
                     URLQueryItem(name: "origin", value: endpoint.displayName)]
        if protectsPairing { items.append(URLQueryItem(name: "pair", value: "1")) }
        parts.queryItems = items
        return parts.url!
    }
}

public enum WorkspaceConnectionError: Error, LocalizedError, Sendable {
    case invalidInvitation, notDAPA, unreachable
    case focusedBotPanelsUnavailable
    public var errorDescription: String? {
        switch self {
        case .invalidInvitation: "连接邀请无效。请从 Mac 的工作台重新分享邀请。"
        case .notDAPA: "这个地址未返回可识别的 ESPA 工作台。请检查服务是否已经升级并启动。"
        case .unreachable: "没有找到运行中的本机工作台。请先启动 ESPA 主机服务，或输入已有服务器地址。"
        case .focusedBotPanelsUnavailable: "当前工作台版本不支持直达 Bot 面板。请更新 Mac 上的工作台后重试。"
        }
    }
}

private final class WorkspaceRedirectBlocker: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = WorkspaceRedirectBlocker()
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

public enum WorkspaceDiscovery {
    public struct Result: Equatable, Sendable {
        public let endpoint: ServerEndpoint
        public let version: String
        public let supportsFocusedBotPanels: Bool
    }
    private struct Identity: Decodable {
        let product: String
        let schemaVersion: Int
        let capabilities: [String]
        let version: String
    }

    /// Probes a single documented loopback service, without LAN scans or saved credentials.
    public static func findLocal(session: URLSession? = nil) async throws -> Result {
        let endpoint = try ServerEndpoint("http://127.0.0.1:5173")
        return try await identify(at: endpoint, session: session)
    }

    /// Reads the origin's public identity through the same paired gateway as the workbench, if any.
    public static func identify(at endpoint: ServerEndpoint, gatewayCookies: [HTTPCookie] = [],
                                session: URLSession? = nil) async throws -> Result {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let client = session ?? URLSession(configuration: config)
        defer { if session == nil { client.finishTasksAndInvalidate() } }
        var request = URLRequest(url: endpoint.url.appendingPathComponent(".well-known/dapa.json"))
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if endpoint.url.scheme == "https", let host = endpoint.url.host?.lowercased() {
            let gatewayNames: Set<String> = ["CF_Authorization", "__Host-dapa_device"]
            let access = gatewayCookies.filter {
                gatewayNames.contains($0.name) && $0.isSecure && $0.path == "/"
                    && $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() == host
                    && ($0.expiresDate.map { $0 > Date() } ?? true)
            }
            if Set(access.map(\.name)).count == access.count {
                request.setValue(HTTPCookie.requestHeaderFields(with: access)["Cookie"], forHTTPHeaderField: "Cookie")
            }
        }
        do {
            let (stream, response) = try await client.bytes(for: request, delegate: WorkspaceRedirectBlocker.shared)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url.map(endpoint.contains) == true,
                  http.mimeType == "application/json" else { throw WorkspaceConnectionError.notDAPA }
            var data = Data()
            for try await byte in stream {
                guard data.count < 16_384 else { throw WorkspaceConnectionError.notDAPA }
                data.append(byte)
            }
            guard let identity = try? JSONDecoder().decode(Identity.self, from: data),
                  identity.product == "DAPA", identity.schemaVersion == 1,
                  identity.capabilities.contains("workbench"),
                  !identity.version.isEmpty, identity.version.utf8.count < 128 else {
                throw WorkspaceConnectionError.notDAPA
            }
            // The probed origin is authoritative; a response cannot redirect us via webOrigin.
            return Result(endpoint: endpoint, version: identity.version,
                          supportsFocusedBotPanels: identity.capabilities.contains("focused-bot-workbench"))
        } catch let error as WorkspaceConnectionError { throw error }
        catch is CancellationError { throw CancellationError() }
        catch { throw WorkspaceConnectionError.unreachable }
    }
}
