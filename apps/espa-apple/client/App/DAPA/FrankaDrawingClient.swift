// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import AppUI
import Foundation
import Security

enum FrankaGateway: String, CaseIterable, Identifiable {
    case lab
    case tailnet

    var id: Self { self }
    var address: String {
        switch self {
        case .lab: "192.168.20.6"
        case .tailnet: "100.85.62.45"
        }
    }
    var label: String {
        switch self {
        case .lab: interfaceText("实验室局域网")
        case .tailnet: interfaceText("Tailscale 内网")
        }
    }
    var origin: URL {
        var components = URLComponents()
        components.scheme = "http"
        components.host = address
        components.port = 8785
        return components.url!
    }
}

struct FrankaDrawingClient {
    static let inputLimit = 4 * 1024 * 1024
    private static let responseLimit = 12 * 1024 * 1024

    struct Status: Decodable {
        let ok: Bool
        let ready: Bool
        let busy: Bool
        let motionArmed: Bool
        let activeJobId: String?

        var canStart: Bool { ready && !busy && motionArmed }
    }

    struct Preview: Decodable {
        let strokeCount: Int
        let estimatedDurationS: Double
        let warnings: [String]?
        let previewImageDataUrl: String?
    }

    struct Job: Decodable {
        enum State: String, Decodable {
            case running, completed, stopped, timeout, error

            var label: String {
                switch self {
                case .running: interfaceText("绘制中")
                case .completed: interfaceText("已完成")
                case .stopped: interfaceText("已停止")
                case .timeout: interfaceText("超时")
                case .error: interfaceText("失败")
                }
            }
        }

        let jobId: String
        let status: State
        let stage: String?
        let elapsedS: Double?
        let hasResultImage: Bool?

        static func isValidID(_ id: String) -> Bool {
            id.range(of: #"\A[A-Za-z0-9_][A-Za-z0-9_-]{0,127}\z"#,
                     options: .regularExpression) != nil
        }
    }

    enum Failure: LocalizedError {
        case token, invalidResponse, image, emptyPreview, notReady, http(Int)

        var errorDescription: String? {
            switch self {
            case .token: interfaceText("请输入有效的 Franka API Token。")
            case .invalidResponse: interfaceText("网关返回了无法识别的响应。")
            case .image: interfaceText("请选择一张不超过 4 MiB 的 PNG、JPEG 或 WebP 图片。")
            case .emptyPreview: interfaceText("网关没有返回可用的笔画预览。请检查线稿。")
            case .notReady: interfaceText("机械臂未就绪、正在工作或未允许运动。")
            case .http(401): interfaceText("Franka API Token 无效或已过期。")
            case .http(403): interfaceText("网关当前限制了此操作。")
            case .http(409): interfaceText("机械臂正忙，请先核对当前任务。")
            case .http(503): interfaceText("机械臂网关的子系统尚未就绪。")
            case .http(let status): interfaceText("Franka 网关返回 HTTP \(status)。")
            }
        }
    }

    struct Sketch {
        let data: Data
        let name: String
        let autoLineart: Bool
    }

    private struct DrawRequest: Encodable {
        let image_base64: String
        let image_name: String
        let auto_lineart: Bool
        let dry_run: Bool
        let confirm_motion: Bool
        let wait = false
        let record_video = false
    }

    private struct DrawResponse: Decodable {
        let ok: Bool
        let dryRun: Bool
        let motionTriggered: Bool
        let preview: Preview?
        let job: Job?
    }

    private struct JobResponse: Decodable {
        let ok: Bool?
        let job: Job
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    private let origin: URL
    private let token: String
    private let session: URLSession

    init(gateway: FrankaGateway, token: String) throws {
        try self.init(origin: gateway.origin, token: token, session: Self.session)
    }

    init(origin: URL, token: String, session: URLSession) throws {
        self.token = try Self.normalizedToken(token)
        self.origin = origin
        self.session = session
    }

    static func normalizedToken(_ token: String) throws -> String {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.utf8.count <= 4096,
              token.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else { throw Failure.token }
        return token
    }

    func status() async throws -> Status {
        let value: Status = try await json("/v1/status")
        guard value.ok else { throw Failure.invalidResponse }
        return value
    }

    func preview(_ sketch: Sketch) async throws -> Preview {
        let reply: DrawResponse = try await json("/v1/draw", expected: 200, body: drawBody(sketch, motion: false))
        guard reply.ok, reply.dryRun, !reply.motionTriggered else { throw Failure.invalidResponse }
        guard let preview = reply.preview, preview.strokeCount > 0,
              preview.estimatedDurationS >= 0 else { throw Failure.emptyPreview }
        return preview
    }

    func start(_ sketch: Sketch) async throws -> Job {
        let reply: DrawResponse = try await json("/v1/draw", expected: 202, body: drawBody(sketch, motion: true))
        guard reply.ok, !reply.dryRun, reply.motionTriggered,
              let job = reply.job, Job.isValidID(job.jobId) else { throw Failure.invalidResponse }
        return job
    }

    func job(_ id: String) async throws -> Job {
        let path = try jobPath(id)
        let reply: JobResponse = try await json(path)
        guard reply.ok != false, reply.job.jobId == id else { throw Failure.invalidResponse }
        return reply.job
    }

    func result(_ id: String) async throws -> Data {
        let (data, response) = try await request(try jobPath(id) + "/result_image", expected: 200..<201,
                                                 accept: "image/jpeg", body: nil)
        guard response.mimeType == "image/jpeg", !data.isEmpty else { throw Failure.invalidResponse }
        return data
    }

    func stop() async throws {
        struct StopResponse: Decodable { let ok: Bool? }
        let (data, _) = try await request("/v1/stop", expected: 200..<300, body: Data("{}".utf8))
        if !data.isEmpty {
            guard let response = try? JSONDecoder().decode(StopResponse.self, from: data), response.ok != false
            else { throw Failure.invalidResponse }
        }
    }

    private func jobPath(_ id: String) throws -> String {
        guard Job.isValidID(id) else { throw Failure.invalidResponse }
        return "/v1/jobs/" + id
    }

    private func drawBody(_ sketch: Sketch, motion: Bool) throws -> Data {
        guard !sketch.data.isEmpty, sketch.data.count <= Self.inputLimit else { throw Failure.image }
        return try JSONEncoder().encode(DrawRequest(image_base64: sketch.data.base64EncodedString(),
            image_name: sketch.name, auto_lineart: sketch.autoLineart, dry_run: !motion, confirm_motion: motion))
    }

    private func json<Value: Decodable>(_ path: String, expected: Int = 200, body: Data? = nil) async throws -> Value {
        let (data, _) = try await request(path, expected: expected..<(expected + 1), body: body)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do { return try decoder.decode(Value.self, from: data) }
        catch { throw Failure.invalidResponse }
    }

    private func request(_ path: String, expected: Range<Int>, accept: String = "application/json",
                         body: Data?) async throws -> (Data, HTTPURLResponse) {
        guard var url = URLComponents(url: origin, resolvingAgainstBaseURL: false) else {
            throw Failure.invalidResponse
        }
        url.path = path
        guard let endpoint = url.url else { throw Failure.invalidResponse }
        var request = URLRequest(url: endpoint)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw Failure.invalidResponse }
        guard expected.contains(response.statusCode) else { throw Failure.http(response.statusCode) }
        guard response.expectedContentLength <= Self.responseLimit else { throw Failure.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.responseLimit else { throw Failure.invalidResponse }
            data.append(byte)
        }
        return (data, response)
    }
}

@MainActor
enum FrankaCredential {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "app.dapa.personal.franka",
        kSecAttrAccount as String: "gateway-token",
    ]

    private static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    static func load() throws -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecReturnAttributes as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
              let attributes = item as? [String: Any],
              let data = attributes[kSecValueData as String] as? Data,
              let token = String(data: data, encoding: .utf8), !token.isEmpty
        else { throw StorageError(status: status) }
        if attributes[kSecAttrAccessible as String] as? String != accessibility as String {
            // Migrate the original device-only item in place when its protection class is available.
            SecItemUpdate(query as CFDictionary,
                          [kSecAttrAccessible as String: accessibility] as CFDictionary)
        }
        return token
    }

    static func save(_ token: String) throws {
        let token = try FrankaDrawingClient.normalizedToken(token)
        let value: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: accessibility,
        ]
        var result = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if result == errSecItemNotFound {
            result = SecItemAdd(query.merging(value) { _, new in new } as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw StorageError(status: result) }
    }

    static func remove() throws {
        let result = SecItemDelete(query as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw StorageError(status: result) }
    }

    struct StorageError: LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            status == errSecInteractionNotAllowed
                ? "请在 iPhone 本机解锁一次，再读取 Franka 钥匙串凭证。"
                : "暂时无法读取或更新 Franka 钥匙串凭证。"
        }
    }
}
