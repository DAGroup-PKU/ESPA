// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation

public enum NativeHostHTTPFailure: Error, LocalizedError, Equatable, Sendable {
    case revoked, workspaceChanged, botArchived, modelBusy, modelUnavailable, authorization, invalid, offline
    case modelFormatUnverified, imageLimit, invalidImage, requestTooLarge
    case contextLimit, invalidModelInput, memoryHeadroom, runtimeFailed, incompatibleRequest

    public static func modelFailure(code: String?) -> Self? {
        switch code {
        case "context_limit": .contextLimit
        case "invalid_request": .invalidModelInput
        case "memory_headroom": .memoryHeadroom
        case "runtime_failed": .runtimeFailed
        default: nil
        }
    }

    public var isModelRejection: Bool {
        switch self {
        case .contextLimit, .invalidModelInput, .memoryHeadroom, .runtimeFailed: true
        default: false
        }
    }

    public static func classify(status: Int, mime: String?, body: Data) -> Self? {
        guard status != 200 else { return nil }
        struct ErrorEnvelope: Decodable { let error: String }
        let code = mime == "application/json" && body.count <= 4096
            ? (try? JSONDecoder().decode(ErrorEnvelope.self, from: body))?.error : nil
        if (400..<600).contains(status), let failure = modelFailure(code: code) { return failure }
        switch (status, code) {
        case (401, "device_pairing_required"): return .revoked
        case (409, "workspace_changed"), (404, "unknown_bot"): return .workspaceChanged
        case (409, "bot_archived"): return .botArchived
        case (409, "model_busy"): return .modelBusy
        case (409, "model_unavailable"): return .modelUnavailable
        case (409, "model_format_unverified"): return .modelFormatUnverified
        case (409, "model_image_limit"): return .imageLimit
        case (400, "invalid_image"): return .invalidImage
        case (400, "invalid_mac_actions"): return .incompatibleRequest
        case (413, "request_too_large"): return .requestTooLarge
        case (403, "request_origin_or_path_rejected"), (400, _), (415, _): return .invalid
        case (300..<400, _), (401, _), (403, _): return .authorization
        default: return .offline
        }
    }

    public var errorDescription: String? {
        switch self {
        case .revoked: "Mac 已拒绝此设备的配对凭据，请重新配对。"
        case .workspaceChanged: "工作区或 Bot 已变更，请重新选择 Bot。"
        case .botArchived: "此 Bot 已归档。可在 Mac 的 Robotics 中恢复后继续聊天。"
        case .modelBusy: "Mac 模型正在处理其他请求，请稍后重试。"
        case .modelUnavailable: "此模型在 Mac 上暂不可用，请检查模型管理或选择其他模型。"
        case .modelFormatUnverified: "此 Mac 上的 LUMI 尚未确认此模型的本地权重可用。请在模型管理中重新选择 LUMI 模型。"
        case .imageLimit: "所选 Mac 模型无法读取这么多图片。请减少图片数量，或切换模型。"
        case .invalidImage: "Mac 无法读取此图片，请移除后重新添加。"
        case .requestTooLarge: "发送内容太大，请减少图片、文档或文字后重试。"
        case .contextLimit: "聊天内容超过此模型的上下文上限。请缩短草稿、开始新聊天或切换模型。"
        case .invalidModelInput: "Mac 模型无法处理这次聊天内容。请检查草稿或切换模型。"
        case .memoryHeadroom: "Mac 当前没有足够的可用内存运行此模型。请稍后重试或切换模型。"
        case .runtimeFailed: "Mac 模型运行中止。请重试或切换模型。"
        case .incompatibleRequest: "Mac 后台服务不支持当前请求。请检查 ESPA 与后台服务的版本。"
        case .authorization: "Mac 服务需要授权。使用 Cloudflare Access 时，请先在工作台入口完成登录。"
        case .invalid: "Mac 拒绝了这次请求，请检查已配对的服务地址。"
        case .offline: "Mac 服务暂不可用，请检查连接后重试。"
        }
    }
}
