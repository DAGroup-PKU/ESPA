// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AgentContracts
import DAPACore
import AppUI
import Foundation
import WebKit

@MainActor
struct NativeWorkbenchClient {
    private struct Operation: Encodable {
        let workspaceId: String
        let botId: String
        let operation: String
        let input: [String: JSONValue]
    }

    private struct Reply<Value: Decodable>: Decodable { let result: Value }
    private struct Rejection: Decodable { let error: String }

    enum Failure: LocalizedError {
        case unpaired, changed, offline, unsupported, invalid, rejected(String)

        var errorDescription: String? {
            switch self {
            case .unpaired: interfaceText("请连接已配对的 Mac。")
            case .changed: interfaceText("连接已变更，请重新打开 Bot 工作区。")
            case .offline: interfaceText("Mac 或工作区服务不可用。请检查 Mac 上的服务。")
            case .unsupported: interfaceText("请在 Mac 的配对管理中更新服务。")
            case .invalid: interfaceText("工作区返回的记录无法验证。")
            case .rejected(let code):
                switch code {
                case "workbench_not_linked", "workbench_bot_not_linked", "bot_not_linked": interfaceText("此 Bot 尚未关联工作区。")
                case "workspace_mismatch", "workbench_wrong_workspace": interfaceText("当前连接与此 Bot 的工作区不一致。")
                case "control_required", "workbench_control_required", "native_control_required": interfaceText("此操作需要当前设备持有电脑控制权。")
                case "workbench_control_busy", "native_control_in_use": interfaceText("另一处会话正在使用电脑。等待对方归还控制权后再试。")
                case "native_control_changed": interfaceText("当前设备的电脑接管已结束。")
                case "workbench_conflict": interfaceText("工作区记录已更新。请重新读取后再试。")
                case "workbench_task_busy": interfaceText("工作区正在处理另一项任务。该任务结束后，可以在这里重新提交。")
                case "automation_permission_required": interfaceText("请先授权此类自动控制。")
                case "native_browser_unavailable": interfaceText("Mac 上的 Chromium 浏览器运行时尚未就绪。请先安装运行时并更新 Mac Bot 服务。")
                case "native_browser_frame_changed": interfaceText("网页画面已变化。请刷新画面后再操作。")
                case "native_browser_navigation_rejected": interfaceText("此浏览器只接受公开的 HTTPS 网页。")
                case "native_browser_navigation_timeout": interfaceText("网页加载超时。可以刷新或重新打开。")
                case "native_browser_tls_failed": interfaceText("Chromium 无法验证网站证书。")
                case "native_browser_network_unavailable": interfaceText("Chromium 暂时无法连接这个网站。")
                case "native_web_search_invalid_query": interfaceText("请填写有效的搜索词。")
                case "native_web_search_no_results": interfaceText("搜索服务没有找到可用来源。可以换一组关键词再试。")
                case "native_web_search_rate_limited": interfaceText("搜索服务暂时限流，请稍后再试。")
                case "native_web_search_unavailable": interfaceText("Mac 暂时无法连接网页搜索服务。请检查网络后再试。")
                case "automation_settings_unavailable": interfaceText("暂时无法读取自动控制授权。")
                case "workbench_upgrade_required": interfaceText("请更新 Mac 上的工作区服务后重试。")
                case "lumi_workbench_model_unavailable": interfaceText("此 Mac 模型尚未通过 LUMI FTW 验证。")
                case "lumi_workbench_attach_requires_mac": interfaceText("请在 Mac 上连接工作区模型。")
                case "account_bridge_unavailable": interfaceText("Mac 的账户服务暂时无法连接。")
                case "account_invalid_fields": interfaceText("请核对账户、收件人和操作内容。")
                case "mac_app_not_found": interfaceText("Mac 上未找到这个名称的应用。")
                case "mac_app_ambiguous": interfaceText("Mac 上存在多个同名应用。")
                case "mac_app_open_failed": interfaceText("Mac 无法打开这个应用。")
                case "mail_access_unavailable": interfaceText("请在 Mac 邮件中登录目标账户，并允许 DAPA App Bridge 访问邮件。")
                case "meeting_access_unavailable": interfaceText("请在 Mac 上连接并授权腾讯会议账户。")
                case "workbench_unavailable", "native_host_unavailable", "dapa_unavailable": interfaceText("工作区服务当前不可用。")
                default: interfaceText("工作区未完成请求（\(code)）。")
                }
            }
        }
    }

    private static let savedKey = "dapa.serverOrigin"
    private static let pairingKey = "dapa.pairedOrigin.v1"
    private let endpoint: ServerEndpoint?
    private let paired: String
    var controlOrigin: String? { endpoint?.displayName }

    init() {
        let saved = UserDefaults.standard.string(forKey: Self.savedKey) ?? ""
        paired = UserDefaults.standard.string(forKey: Self.pairingKey) ?? ""
        #if os(macOS)
        endpoint = try? ServerEndpoint("http://127.0.0.1:8771")
        #else
        let authorizedOrigin = paired
        endpoint = (try? ServerEndpoint(saved)).flatMap {
            WorkspaceSessionPolicy.persistentStoreID(for: $0, explicitlyPaired: $0.displayName == authorizedOrigin) == nil ? nil : $0
        }
        #endif
    }

    func call<Output: Decodable>(_ operation: String, workspaceID: String, botID: String,
                                 input: [String: JSONValue] = [:],
                                 payloadReceipt: ((Int, Int) -> Void)? = nil) async throws -> Output {
        let command = Operation(workspaceId: workspaceID, botId: botID, operation: operation, input: input)
        #if DEBUG && targetEnvironment(simulator)
        if let fixture = NativeWorkbenchUITestTransport.active,
           fixture.workspaceID == workspaceID {
            let response = try fixture.response(operation, botID: botID, input: input)
            let output = try JSONDecoder().decode(Output.self, from: response)
            if let payloadReceipt { payloadReceipt(try JSONEncoder().encode(command).count, response.count) }
            return output
        }
        #endif
        var request = try await authorizedRequest("workbench")
        request.httpMethod = "POST"
        request.timeoutInterval = ["computer.boot", "computer.stop"].contains(operation) ? 95 : 45
        request.httpBody = try JSONEncoder().encode(command)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let reply: Reply<Output> = try await decode(request, payloadReceipt: payloadReceipt)
        return reply.result
    }

    func resources<Output: Decodable>() async throws -> Output {
        try await decode(authorizedRequest("resources"))
    }

    #if os(iOS)
    func unpair() async throws -> Bool {
        struct Receipt: Decodable { let unpaired: Bool }
        var request = try await authorizedRequest("unpair")
        request.httpMethod = "POST"
        let session = Self.session(endpoint: endpoint)
        defer { session.finishTasksAndInvalidate() }
        let (data, reply) = try await Self.send(request, using: session)
        _ = try currentEndpoint()
        guard let http = reply as? HTTPURLResponse, http.mimeType == "application/json" else { return false }
        switch http.statusCode {
        case 200:
            return try JSONDecoder().decode(Receipt.self, from: data).unpaired
        case 401:
            return (try? JSONDecoder().decode(Rejection.self, from: data).error) == "device_pairing_required"
        default:
            return false
        }
    }
    #endif

    func screenURL(_ value: String) throws -> URL {
        #if os(macOS)
        let screenOrigin = try ServerEndpoint("http://127.0.0.1:5173")
        #else
        let screenOrigin = try currentEndpoint()
        guard !NearbyTransport.isNearby(screenOrigin) else { throw Failure.unsupported }
        #endif
        // A screen token conveys access to a single sandbox. Never load an arbitrary response URL.
        guard value.count <= 32_768, value.hasPrefix("/novnc/session/"),
              !value.contains("\\"),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              var parts = URLComponents(string: value), parts.scheme == nil, parts.host == nil,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              !parts.percentEncodedPath.contains("%") else { throw Failure.invalid }
        let path = parts.path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.count == 6, path[3] == "view" || path[3] == "control",
              !path[4].isEmpty, path[4].utf8.allSatisfy({ (45...46).contains($0) || (48...57).contains($0) || (65...90).contains($0) || $0 == 95 || (97...122).contains($0) }),
              path[4] != ".", path[4] != "..", path[5] != ".", path[5] != ".." else { throw Failure.invalid }
        parts.scheme = screenOrigin.url.scheme
        parts.host = screenOrigin.url.host
        parts.port = screenOrigin.url.port
        guard let url = parts.url, screenOrigin.contains(url) else { throw Failure.invalid }
        return url
    }

    func screenRequest(_ value: String) async throws -> URLRequest {
        let url = try screenURL(value)
        return URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    }

    func screenDataStore() async throws -> WKWebsiteDataStore {
        let isolated = WKWebsiteDataStore.nonPersistent()
        #if os(iOS)
        let endpoint = try currentEndpoint()
        let cookies = try await Self.pairingCookies(endpoint: endpoint, paired: paired)
        _ = try currentEndpoint()
        for cookie in cookies { await isolated.httpCookieStore.setCookie(cookie) }
        #endif
        return isolated
    }

    private func currentEndpoint() throws -> ServerEndpoint {
        guard let endpoint else { throw Failure.unpaired }
        #if os(iOS)
        let now = UserDefaults.standard.string(forKey: Self.savedKey) ?? ""
        let pairedNow = UserDefaults.standard.string(forKey: Self.pairingKey) ?? ""
        guard (try? ServerEndpoint(now)) == endpoint, pairedNow == paired else { throw Failure.changed }
        #endif
        return endpoint
    }

    private func authorizedRequest(_ resource: String) async throws -> URLRequest {
        let endpoint = try currentEndpoint()
        let request = try await Self.authorizedRequest(resource, endpoint: endpoint, paired: paired)
        _ = try currentEndpoint()
        return request
    }

    static func authorizedRequest(_ resource: String, endpoint: ServerEndpoint, paired: String) async throws -> URLRequest {
        let url = endpoint.url.appendingPathComponent("__dapa/native/v1").appendingPathComponent(resource)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: ["chat", "local-chat"].contains(resource) ? 600 : 5)
        #if os(macOS)
        guard endpoint.displayName == "http://127.0.0.1:8771" else { throw Failure.invalid }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: false)
        guard let token = try? String(contentsOf: support.appendingPathComponent("DAPA/NativeHost/token"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else { throw Failure.offline }
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        #else
        if NearbyTransport.isNearby(endpoint) {
            return try await NearbyTransport.shared.authorizedRequest(resource, endpoint: endpoint, pairedOrigin: paired)
        }
        let selected = try await pairingCookies(endpoint: endpoint, paired: paired)
        request.setValue(HTTPCookie.requestHeaderFields(with: selected)["Cookie"], forHTTPHeaderField: "Cookie")
        request.setValue(endpoint.displayName, forHTTPHeaderField: "Origin")
        #endif
        return request
    }

    #if os(iOS)
    private static func pairingCookies(endpoint: ServerEndpoint, paired: String) async throws -> [HTTPCookie] {
        guard let id = WorkspaceSessionPolicy.persistentStoreID(for: endpoint, explicitlyPaired: endpoint.displayName == paired),
              let host = endpoint.url.host?.lowercased() else { throw Failure.unpaired }
        let cookies = await RakazoWebSession.pairedDataStore(for: id).httpCookieStore.allCookies()
        let selected = cookies.filter { cookie in
            ["__Host-dapa_device", "CF_Authorization"].contains(cookie.name) && cookie.isSecure
                && cookie.path == "/" && cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() == host
                && (cookie.expiresDate.map { $0 > Date() } ?? true)
        }
        guard selected.contains(where: { $0.name == "__Host-dapa_device" }),
              Set(selected.map(\.name)).count == selected.count else { throw Failure.unpaired }
        return selected
    }
    #endif

    private func decode<Output: Decodable>(_ request: URLRequest,
                                           payloadReceipt: ((Int, Int) -> Void)? = nil) async throws -> Output {
        let session = Self.session(endpoint: endpoint)
        defer { session.finishTasksAndInvalidate() }
        let (data, reply) = try await Self.send(request, using: session)
        try Task.checkCancellation()
        _ = try currentEndpoint()
        guard let http = reply as? HTTPURLResponse else { throw Failure.invalid }
        if http.statusCode == 404, request.url?.lastPathComponent == "resources" { throw Failure.unsupported }
        guard http.mimeType == "application/json" else { throw Failure.invalid }
        guard http.statusCode == 200 else {
            let code = try? JSONDecoder().decode(Rejection.self, from: data).error
            if http.statusCode == 401 { throw Failure.unpaired }
            if http.statusCode == 404, ["", "native_route_unavailable", "not_found"].contains(code ?? "") {
                throw Failure.unsupported
            }
            if let code, code.count <= 80, code.utf8.allSatisfy({ (97...122).contains($0) || $0 == 95 || (48...57).contains($0) }) {
                throw Failure.rejected(code)
            }
            throw Failure.offline
        }
        let output = try JSONDecoder().decode(Output.self, from: data)
        if let bytes = request.httpBody?.count { payloadReceipt?(bytes, data.count) }
        return output
    }

    static func send(_ request: URLRequest, using session: URLSession) async throws -> (Data, URLResponse) {
        #if os(iOS)
        if request.value(forHTTPHeaderField: "Origin") == NearbyInvitation.origin {
            return try await NearbyTransport.shared.send(request, using: session)
        }
        #endif
        return try await session.data(for: request)
    }

    static func session(endpoint: ServerEndpoint? = nil, certificatePin: String? = nil) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let delegate: any URLSessionTaskDelegate
        var pin = certificatePin
        #if os(iOS)
        if let endpoint, NearbyTransport.isNearby(endpoint) {
            pin = NearbyTransport.shared.fingerprint(for: endpoint) ?? ""
        }
        #endif
        if let pin {
            config.tlsMinimumSupportedProtocolVersion = .TLSv12
            delegate = NearbyTLS(fingerprint: pin)
        } else {
            delegate = NativeHostRedirectPolicy()
        }
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }
}

private final class NativeHostRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
