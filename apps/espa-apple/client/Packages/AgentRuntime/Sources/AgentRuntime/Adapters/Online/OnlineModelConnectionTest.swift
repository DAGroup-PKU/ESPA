// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation

/// An explicit settings action. A fixed one-turn probe exercises the selected inference endpoint.
public enum OnlineModelConnectionTest {
    public static func run(
        baseURL: String,
        apiProtocol: OnlineAPIProtocol,
        modelID: String,
        apiKey: String,
        session: URLSession? = nil
    ) async throws {
        guard let normalized = DAPACloudEndpoint.normalized(baseURL),
              let base = URL(string: normalized), !modelID.isEmpty, !apiKey.isEmpty else {
            throw Failure("请填写有效的 HTTPS API 地址、模型 ID 和密钥。")
        }
        let dialect = ResponsesAPIModelProvider.wireDialect(
            baseURL: normalized, modelID: modelID, apiProtocol: apiProtocol
        )
        let usesResponses = dialect == .responses
        let prompt = "Reply with OK."
        var payload: [String: Any] = ["model": modelID, "stream": false]
        if usesResponses {
            payload["input"] = prompt
            payload["max_output_tokens"] = 256
            if base.host == "api.openai.com" { payload["store"] = false }
        } else {
            payload["messages"] = [["role": "user", "content": prompt]]
            payload[base.host == "api.openai.com" ? "max_completion_tokens" : "max_tokens"] = 256
            if dialect == .deepSeekChatCompletions {
                payload["thinking"] = ["type": "disabled"]
            } else if base.host?.lowercased() == "api.siliconflow.cn", base.port == nil || base.port == 443,
                      modelID.lowercased() == "qwen/qwen3.6-27b" {
                payload["enable_thinking"] = false
            }
        }

        var request = URLRequest(url: base.appending(path: usesResponses ? "responses" : "chat/completions"))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        request.timeoutInterval = 25
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization")
        DAPACloudEndpoint.addProviderHeaders(to: &request)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 30
        let client = session ?? URLSession(configuration: configuration)
        defer { if session == nil { client.invalidateAndCancel() } }
        do {
            let (bytes, response) = try await client.bytes(for: request, delegate: ResponsesAPIRedirectBlocker.shared)
            guard let http = response as? HTTPURLResponse else {
                throw Failure("没有收到有效的 HTTP 响应。")
            }
            guard (200..<300).contains(http.statusCode) else { throw httpError(http.statusCode) }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 262_144 else { throw Failure("测试响应超出大小上限。") }
                data.append(byte)
            }
            guard let result = try? usesResponses ? ResponsesAPIModelProvider.parseResponse(data)
                    : ResponsesAPIModelProvider.parseChatCompletion(data) else {
                throw Failure("服务已响应，但无法读取模型响应。请检查所选 API 协议。")
            }
            guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                let message = result.hasReasoning
                    ? "服务已响应，模型只返回了推理过程，未生成测试答案。"
                    : "服务已响应，但模型没有返回可读的测试答案。"
                throw Failure(message)
            }
        } catch let error as URLError {
            try Task.checkCancellation()
            if error.code == .timedOut { throw Failure("接口测试超时，请稍后重试。") }
            throw Failure("无法建立 HTTPS 连接，请检查 API 地址、网络或服务证书。")
        }
    }

    private static func httpError(_ status: Int) -> Failure {
        let guidance = switch status {
        case 300..<400: "服务返回了跳转，请填写最终 API 地址。"
        case 400, 422: "服务拒绝了测试请求。请检查模型 ID 和 API 协议。"
        case 401: "服务未接受 API 凭据。请检查 API 密钥。"
        case 403: "服务拒绝访问。请检查账号和模型权限。"
        case 404, 405: "请检查 API 地址、协议和模型 ID。"
        case 402, 429: "请检查服务额度或频率限制。"
        default: "请检查服务状态。"
        }
        return Failure("测试失败（HTTP \(status)）。\(guidance)")
    }

    public struct Failure: LocalizedError, Sendable {
        public let message: String
        init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }
}
