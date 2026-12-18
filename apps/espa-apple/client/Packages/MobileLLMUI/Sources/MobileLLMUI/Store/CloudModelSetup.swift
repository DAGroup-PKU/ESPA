// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AppUI
import Foundation
import AgentRuntime

public enum CloudProviderPreset: String, CaseIterable, Identifiable {
    case openAI, claude, gemini, deepSeek, qwen, qwenInternational, zhipu, siliconFlow, openRouter, custom
    public var id: String { rawValue }
    public var name: String {
        switch self {
        case .openAI: "OpenAI"; case .deepSeek: "DeepSeek"; case .qwen: "通义千问 · 中国区"
        case .claude: "Anthropic Claude"; case .gemini: "Google Gemini"
        case .siliconFlow: "硅基流动"; case .openRouter: "OpenRouter"
        case .qwenInternational: "通义千问 · 国际区"; case .zhipu: "智谱 GLM"; case .custom: "其他兼容服务"
        }
    }
    public var baseURL: String {
        switch self {
        case .openAI: "https://api.openai.com/v1"
        case .claude: "https://api.anthropic.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai"
        case .deepSeek: "https://api.deepseek.com"
        case .qwen: "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .qwenInternational: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1"
        case .zhipu: "https://open.bigmodel.cn/api/paas/v4"
        case .siliconFlow: "https://api.siliconflow.cn/v1"
        case .openRouter: "https://openrouter.ai/api/v1"
        case .custom: ""
        }
    }
    public var apiProtocol: OnlineAPIProtocol { self == .openAI ? .responses : .chatCompletions }

    /// Model lists may also include embeddings, speech and image-only endpoints. Never choose
    /// one of those as the initial chat model; keep the returned identifier unchanged.
    public func defaultChatModel(in ids: [String]) -> String? {
        let excluded = ["embed", "bge-", "e5-", "rerank", "moderation", "image", "imagen", "cogview", "flux", "stable-diffusion", "tts", "transcri", "whisper", "realtime", "audio", "asr"]
        let candidates = ids.filter { id in !excluded.contains(where: { id.lowercased().contains($0) }) }
        let prefix: String? = switch self {
        case .openAI: "gpt-"
        case .claude: "claude-"
        case .gemini: "gemini-"
        case .deepSeek: "deepseek-"
        case .qwen, .qwenInternational: "qwen"
        case .zhipu: "glm-"
        case .custom, .siliconFlow, .openRouter: nil
        }
        if let prefix, let model = candidates.first(where: {
            $0.lowercased().replacingOccurrences(of: "models/", with: "").hasPrefix(prefix)
        }) { return model }
        return candidates.first
    }
}

public struct APIModelEndpoint: Equatable, Sendable {
    public let baseURL: String
    public let apiProtocol: OnlineAPIProtocol

    public static func resolve(_ raw: String, apiProtocol: OnlineAPIProtocol,
                               preserveLegacyAutomatic: Bool = false) throws -> Self {
        guard let normalized = OpenAIServiceConfiguration.normalizedBaseURL(raw),
              var components = URLComponents(string: normalized) else {
            throw CloudModelSetupError(message: interfaceText("请输入有效的 HTTPS API 地址。"))
        }
        let suffixes: [(String, OnlineAPIProtocol)] = [
            ("/chat/completions", .chatCompletions),
            ("/responses", .responses),
        ]
        if let (suffix, detected) = suffixes.first(where: { components.percentEncodedPath.hasSuffix($0.0) }) {
            guard apiProtocol == .automatic || apiProtocol == detected else {
                throw CloudModelSetupError(message: interfaceText("完整接口地址与所选 API 协议不一致。请调整协议或填写 API 基础地址。"))
            }
            components.percentEncodedPath.removeLast(suffix.count)
            guard let base = components.string else {
                throw CloudModelSetupError(message: interfaceText("请输入有效的 HTTPS API 地址。"))
            }
            return Self(baseURL: base, apiProtocol: detected)
        }
        if apiProtocol != .automatic {
            return Self(baseURL: normalized, apiProtocol: apiProtocol)
        }
        let preset = CloudProviderPreset.allCases.first { $0 != .custom && $0.baseURL == normalized }
        let dialect = preset?.apiProtocol ?? (preserveLegacyAutomatic ? .automatic : .chatCompletions)
        return Self(baseURL: normalized, apiProtocol: dialect)
    }
}

public struct CloudModelSetupError: Error, LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

private final class CloudSetupRedirectBlocker: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = CloudSetupRedirectBlocker()
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

public enum CloudModelDiscovery {
    /// Explicit user action only. No chat history or local files accompany this request.
    public static func models(baseURL: String, apiKey: String, session: URLSession? = nil) async throws -> [String] {
        guard let normalized = DAPACloudEndpoint.normalized(baseURL), let base = URL(string: normalized),
              !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CloudModelSetupError(message: interfaceText("请填写有效的服务地址和 API 密钥。"))
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false; config.urlCache = nil
        let client = session ?? URLSession(configuration: config)
        defer { if session == nil { client.finishTasksAndInvalidate() } }
        var request = URLRequest(url: base.appendingPathComponent("models"))
        request.timeoutInterval = 30
        request.setValue("Bearer " + apiKey.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "Authorization")
        DAPACloudEndpoint.addProviderHeaders(to: &request)
        let (stream, response) = try await client.bytes(for: request, delegate: CloudSetupRedirectBlocker.shared)
        guard let http = response as? HTTPURLResponse else { throw CloudModelSetupError(message: interfaceText("服务返回了无法识别的响应。")) }
        guard (200..<300).contains(http.statusCode) else {
            let message: String
            switch http.statusCode {
            case 401, 403: message = "密钥无效或没有访问权限，请检查服务商、区域与密钥。"
            case 404, 405: message = "这个服务没有模型列表接口。可以在下方填写服务商提供的模型 ID。"
            case 429: message = "服务请求过于频繁或额度不足，请稍后重试。"
            case 300..<400: message = "服务返回了跳转，已停止发送密钥。请填写服务商提供的最终 API 地址。"
            default: message = "服务暂时不可用（HTTP \(http.statusCode)），请稍后重试。"
            }
            throw CloudModelSetupError(message: message)
        }
        var data = Data()
        for try await byte in stream {
            guard data.count < 2_000_000 else { throw CloudModelSetupError(message: interfaceText("模型列表超出支持大小。")) }
            data.append(byte)
        }
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = body["data"] as? [[String: Any]] else {
            throw CloudModelSetupError(message: interfaceText("服务没有返回兼容的模型列表，可以手动填写模型 ID。"))
        }
        let ids = Set(rows.compactMap { $0["id"] as? String }.filter { !$0.isEmpty && $0.utf8.count <= 256 })
        guard !ids.isEmpty else { throw CloudModelSetupError(message: interfaceText("这个账号没有可用模型，请先在服务商处开通模型。")) }
        return Array(ids.sorted().prefix(5000))
    }
}
