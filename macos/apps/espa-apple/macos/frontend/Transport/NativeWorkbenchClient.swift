// SPDX-License-Identifier: MIT
import AgentContracts
import DAPACore
import AppUI
import Foundation
#if os(macOS)
import Darwin
#endif
import MobileLLMUI
import WebKit

// An unknown inspection version is absent evidence, never a failed business receipt.
struct HostPrivacyEvidence: Decodable {
    let summary: PrivacySummary?
    init(from decoder: Decoder) { summary = try? PrivacySummary(from: decoder) }
}

struct HostMaskingEvidence: Decodable {
    let summary: PrivacyMaskingSummary?

    init(from decoder: Decoder) {
        let value = try? PrivacyMaskingSummary(from: decoder)
        summary = value?.destination == .local && value?.replaced == 0 ? value : nil
    }
}

struct HostReceiptEvidence: Decodable {
    let receipt: NativeToolReceipt
    let privacy: PrivacySummary?

    init(from decoder: Decoder) throws {
        enum Field: CodingKey { case privacy }
        receipt = try NativeToolReceipt(from: decoder)
        let box = try decoder.container(keyedBy: Field.self)
        privacy = try? box.decode(PrivacySummary.self, forKey: .privacy)
    }
}

enum WorkspaceApprovalMode: String, Codable, Sendable {
    case ask, auto

    var fields: [String: JSONValue] {
        ["approvalMode": .string(rawValue), "workspaceApprovalVersion": .integer(1)]
    }
}

struct WorkbenchRunReceipt: Decodable {
    let privacy: HostPrivacyEvidence?
    let masking: HostMaskingEvidence?
    let runId: String
    let taskId: String?
    let modelId: String?
    let executionEnvironment: String?
    let workspaceApprovalVersion: Int?
    let approvalMode: WorkspaceApprovalMode?

    func matches(_ mode: WorkspaceApprovalMode?) -> Bool {
        guard mode == approvalMode, workspaceApprovalVersion == (mode == nil ? nil : 1) else { return false }
        if mode != nil {
            return runId.hasPrefix("mac_") && UUID(uuidString: String(runId.dropFirst(4))) != nil &&
                taskId == runId && executionEnvironment == "mac"
        }
        return [runId, taskId].compactMap { $0 }.allSatisfy { id in
            (1...256).contains(id.utf8.count) && id.utf8.allSatisfy {
                $0 == 45 || $0 == 95 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            }
        }
    }
}

struct WorkbenchApprovalCard: Decodable, Identifiable, Equatable {
    let id: String
    let approvalId: String?
    let callId: String?
    let expiresAt: Int64?
    let title: String
    let detail: String?
    let kind: String?
    let fields: [String: String]?

    var isPurchase: Bool { kind == "purchase" }

    func matches(_ step: NativeWorkspaceStep, now: Int64 = Int64(Date.now.timeIntervalSince1970 * 1_000)) -> Bool {
        guard let expiresAt, let callId, !callId.isEmpty, !id.isEmpty else { return false }
        return id == approvalId && step.type == "waiting_input" && step.callId == callId &&
            step.approvalId == id && step.expiresAt == expiresAt && expiresAt > now
    }
}

#if os(macOS)
@MainActor
final class WorkspaceTaskWebGrants {
    struct Entry: Codable {
        let nonce, workspace, bot: String
        let conversation: UUID?
        let createdAt: Date
        var runID: String?
        var revoked = false
    }

    static let shared = WorkspaceTaskWebGrants(defaults: .standard)
    private static let key = "espa.workspace.webRuns.v1"
    private let defaults: UserDefaults
    private var entries: [String: Entry] {
        didSet { defaults.set(try? JSONEncoder().encode(entries), forKey: Self.key) }
    }
    private var inFlight = Set<String>()
    private(set) var epoch = UUID()

    init(defaults: UserDefaults) {
        self.defaults = defaults
        entries = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    func track(_ nonce: String, workspace: String, bot: String, conversation: UUID?) {
        entries[nonce] = Entry(nonce: nonce, workspace: workspace, bot: bot, conversation: conversation, createdAt: .now)
    }

    func allows(_ nonce: String) -> Bool { entries[nonce]?.revoked == false }

    func bind(_ nonce: String, run: String) {
        entries[nonce]?.runID = run
    }

    func finish(_ nonce: String) {
        if entries[nonce] != nil { entries.removeValue(forKey: nonce) }
    }

    func withdraw() {
        epoch = UUID()
        for nonce in entries.keys where entries[nonce]?.revoked == false { entries[nonce]?.revoked = true }
    }

    // Tasks can outlive both the originating panel and a dropped task.start response.
    func cancelPending(using cancel: (Entry) async throws -> Void = cancelOnHost) async {
        for item in Array(entries.values) {
            if item.createdAt.timeIntervalSinceNow < -86400 {
                finish(item.nonce)
                continue
            }
            guard item.revoked, inFlight.insert(item.nonce).inserted else { continue }
            defer { inFlight.remove(item.nonce) }
            do {
                try await cancel(item)
                finish(item.nonce)
            } catch { continue }
        }
    }

    private static func cancelOnHost(_ item: Entry) async throws {
        let client = NativeWorkbenchClient()
        let run: String
        if let id = item.runID {
            run = id
        } else {
            let receipt: WorkbenchRunReceipt? = try await client.call("task.receipt", workspaceID: item.workspace,
                botID: item.bot, input: ["clientNonce": .string(item.nonce)], conversationID: item.conversation,
                requireReceipt: true)
            guard let receipt, let mode = receipt.approvalMode, receipt.matches(mode) else {
                throw NativeWorkbenchClient.Failure.missingReceipt
            }
            run = receipt.runId
        }
        struct Response: Decodable { let ok: Bool }
        let result: Response = try await client.call("task.cancel", workspaceID: item.workspace, botID: item.bot,
            input: ["runId": .string(run)], conversationID: item.conversation, requireReceipt: true)
        guard result.ok else { throw NativeWorkbenchClient.Failure.invalid }
    }
}
#endif

@MainActor
struct NativeWorkbenchClient {
    #if os(macOS)
    static let macOrigin = "http://127.0.0.1:39771"
    #endif

    private struct Operation: Encodable {
        let workspaceId: String
        let botId: String
        let operation: String
        let input: [String: JSONValue]
    }

    private struct Reply<Value: Decodable>: Decodable { let result: Value }
    private struct Rejection: Decodable { let error: String }
    private struct ReceiptReply: Decodable {
        let receipt: HostReceiptEvidence?
        let replayed: Bool?
    }

    enum Failure: LocalizedError {
        case unpaired, changed, offline, unsupported, invalid, rejected(String), receipt(NativeToolReceipt), missingReceipt

        var errorDescription: String? {
            switch self {
            case .unpaired: interfaceText("请连接已配对的 Mac。")
            case .changed: interfaceText("连接已变更，请重新打开 Bot 工作区。")
            case .offline: interfaceText("Mac 或工作区服务不可用。请检查 Mac 上的服务。")
            case .unsupported: interfaceText("请在 Mac 的配对管理中更新服务。")
            case .invalid: interfaceText("工作区返回的记录无法验证。")
            case .receipt(let receipt): receipt.message
            case .missingReceipt: interfaceText("未收到工作台回执，请先刷新并核对结果。")
            case .rejected(let code):
                switch code {
                case "workbench_not_linked", "workbench_bot_not_linked", "bot_not_linked": interfaceText("此 Bot 尚未关联工作区。")
                case "workspace_mismatch", "workbench_wrong_workspace": interfaceText("当前连接与此 Bot 的工作区不一致。")
                case "control_required", "workbench_control_required", "native_control_required": interfaceText("此操作需要当前设备持有电脑控制权。")
                case "workbench_control_busy", "native_control_in_use": interfaceText("另一处会话正在使用电脑。等待对方归还控制权后再试。")
                case "native_control_changed": interfaceText("当前设备的电脑接管已结束。")
                case "workbench_approval_changed": interfaceText("此审批已更新，请关闭后查看当前任务。")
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
                #if os(macOS)
                case "lumi_workbench_model_unavailable": interfaceText("此模型当前不可用于工作台。请在模型管理中检查状态或选择其他模型。")
                #else
                case "lumi_workbench_model_unavailable": interfaceText("此 Mac 模型尚未通过 LUMI FTW 验证。")
                #endif
                case "lumi_workbench_attach_requires_mac": interfaceText("请在 Mac 上连接工作区模型。")
                case "account_bridge_unavailable": interfaceText("Mac 的账户服务暂时无法连接。")
                case "business_fields_blocked": interfaceText("请检查 Bot 权限，并移除高敏信息和占位符后重新确认。")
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
        endpoint = try? ServerEndpoint(NativeWorkbenchClient.macOrigin)
        #else
        let authorizedOrigin = paired
        endpoint = (try? ServerEndpoint(saved)).flatMap {
            WorkspaceSessionPolicy.persistentStoreID(for: $0, explicitlyPaired: $0.displayName == authorizedOrigin) == nil ? nil : $0
        }
        #endif
    }

    func call<Output: Decodable>(_ operation: String, workspaceID: String, botID: String,
                                 input: [String: JSONValue] = [:],
                                 conversationID: UUID? = nil, runID: UUID = UUID(), callID: UUID = UUID(),
                                 requireReceipt: Bool = false,
                                 beforeSend: (() throws -> Void)? = nil,
                                 inspection: ((PrivacySummary?) -> Void)? = nil,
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
        #if os(macOS)
        if operation == "browser.manual", let conversationID {
            request.setValue(conversationID.uuidString.lowercased(), forHTTPHeaderField: "X-ESPA-Conversation-ID")
        }
        if operation != "browser.manual" {
            request.setValue(runID.uuidString.lowercased(), forHTTPHeaderField: "X-ESPA-Run-ID")
            request.setValue(callID.uuidString.lowercased(), forHTTPHeaderField: "X-ESPA-Call-ID")
            request.setValue(conversationID?.uuidString.lowercased(), forHTTPHeaderField: "X-ESPA-Conversation-ID")
            func verified(_ envelope: ReceiptReply) throws -> NativeToolReceipt? {
                guard let receipt = envelope.receipt?.receipt else { return nil }
                guard receipt.matches(workspaceID: workspaceID, botID: botID,
                                      conversationID: conversationID?.uuidString, runID: runID.uuidString),
                      UUID(uuidString: receipt.callId) == callID, receipt.deviceId == "local-mac",
                      receipt.operation == operation else { throw Failure.invalid }
                inspection?(envelope.receipt?.privacy)
                return receipt
            }
            do {
                try Task.checkCancellation()
                try beforeSend?()
                let result: Reply<Output> = try await decode(request, payloadReceipt: payloadReceipt) { data, status in
                    let envelope = try JSONDecoder().decode(ReceiptReply.self, from: data)
                    if requireReceipt && status == 200 && envelope.receipt == nil { throw Failure.invalid }
                    if let receipt = try verified(envelope) {
                        try Self.checkOutcome(receipt, data: data, httpStatus: status, replayed: envelope.replayed == true)
                    }
                }
                return result.result
            } catch let error as URLError where error.code != .cancelled {
                try Task.checkCancellation()
                // A dropped response can follow a completed write. Look up its receipt without dispatching it again.
                var lookup = request
                lookup.url = request.url?.appendingPathComponent("receipt")
                lookup.timeoutInterval = 4
                if let envelope: ReceiptReply = try? await decode(lookup), let receipt = try verified(envelope) {
                    throw Failure.receipt(receipt)
                }
                throw Failure.missingReceipt
            }
        }
        #endif
        let reply: Reply<Output> = try await decode(request, payloadReceipt: payloadReceipt)
        return reply.result
    }

    func resources<Output: Decodable>() async throws -> Output {
        try await decode(authorizedRequest("resources"))
    }

    static func checkOutcome(_ receipt: NativeToolReceipt, data: Data, httpStatus: Int, replayed: Bool) throws {
        // A server-side interruption can leave the write uncertain. Client rejections carry their own domain error.
        if httpStatus >= 500 && receipt.effect == "write" && receipt.status == .uncertain { throw Failure.receipt(receipt) }
        guard httpStatus == 200 else { return }
        if replayed { throw Failure.receipt(receipt) }
        guard receipt.effect == "write" else { return }
        switch receipt.status {
        case .succeeded, .accepted: return
        case .uncertain: throw Failure.receipt(receipt)
        case .failed, .cancelled:
            struct BusinessResult: Decodable { let status: String }
            let status = (try? JSONDecoder().decode(Reply<BusinessResult>.self, from: data))?.result.status
            switch (receipt.operation, receipt.status, status) {
            case ("account.meetingSchedule", .failed, "authorization_required"),
                 ("account.mailCancel", .cancelled, "cancelled"),
                 ("task.cancel", .cancelled, "cancelled"),
                 ("computer.stop", .cancelled, "stopped"): return
            default: throw Failure.receipt(receipt)
            }
        }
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
        let screenOrigin = try ServerEndpoint("http://127.0.0.1:39773")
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
        guard endpoint.displayName == NativeWorkbenchClient.macOrigin else { throw Failure.invalid }
        // Foundation returns the sandbox container. Only this file is shared with the development host.
        guard Bundle.main.bundleIdentifier == "app.espa2.dev", let account = getpwuid(getuid()) else {
            throw Failure.invalid
        }
        let home = URL(fileURLWithPath: String(cString: account.pointee.pw_dir), isDirectory: true)
        let file = home.appending(path: "Library/Application Support/ESPA2-Dev/NativeHost/token")
        guard let token = try? String(contentsOf: file, encoding: .utf8),
              token.wholeMatch(of: /espa2_host_[0-9a-f]{64}/) != nil else { throw Failure.offline }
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
                                           payloadReceipt: ((Int, Int) -> Void)? = nil,
                                           checkReceipt: ((Data, Int) throws -> Void)? = nil) async throws -> Output {
        let session = Self.session(endpoint: endpoint)
        defer { session.finishTasksAndInvalidate() }
        let (data, reply) = try await Self.send(request, using: session)
        try Task.checkCancellation()
        _ = try currentEndpoint()
        guard let http = reply as? HTTPURLResponse else { throw Failure.invalid }
        if http.statusCode == 404, request.url?.lastPathComponent == "resources" { throw Failure.unsupported }
        let output: Output = try Self.decodeBody(data, response: http, checkReceipt: checkReceipt)
        if let bytes = request.httpBody?.count { payloadReceipt?(bytes, data.count) }
        return output
    }

    static func decodeBody<Output: Decodable>(_ data: Data, response http: HTTPURLResponse,
                                              checkReceipt: ((Data, Int) throws -> Void)? = nil) throws -> Output {
        guard http.mimeType == "application/json" else { throw Failure.invalid }
        try checkReceipt?(data, http.statusCode)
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
        return try JSONDecoder().decode(Output.self, from: data)
    }

    static func send(_ request: URLRequest, using session: URLSession) async throws -> (Data, URLResponse) {
        #if os(iOS)
        if request.value(forHTTPHeaderField: "Origin") == NearbyInvitation.origin {
            return try await NearbyTransport.shared.send(request, using: session)
        }
        #endif
        return try await session.data(for: request)
    }

    static func session(endpoint: ServerEndpoint? = nil, certificatePin: String? = nil, directLoopback: Bool = false) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        #if os(macOS)
        #if ESPA_MAIL_ACCEPTANCE
        let direct = true
        #else
        let direct = directLoopback
        #endif
        // Keep the private host token on loopback even if the Mac has no local proxy exceptions.
        if direct, let endpoint, endpoint.isLoopback, endpoint.displayName == macOrigin {
            config.connectionProxyDictionary = [
                "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
            ]
        }
        #endif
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
