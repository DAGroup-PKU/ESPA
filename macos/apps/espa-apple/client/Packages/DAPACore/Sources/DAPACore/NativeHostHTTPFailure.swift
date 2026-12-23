// SPDX-License-Identifier: MIT
import Foundation

public enum NativeHostHTTPFailure: Error, LocalizedError, Equatable, Sendable {
    case revoked, workspaceChanged, botArchived, modelBusy, modelUnavailable, modelMismatch, authorization, invalid, offline
    case modelFormatUnverified, imageLimit, invalidImage, requestTooLarge
    case contextLimit, invalidModelInput, memoryHeadroom, runtimeFailed, runtimeTimeout, incompatibleRequest
    case engineUnavailable, modelGenerationFailed

    case queueTimeout, sourceChanged, verificationFailed, missingRuntime, runtimeVersion, loadingFailed, loadingTimeout, runtimeStopping, runtimeOffline, modelAuthorization, runtimeInterrupted

    public static func modelFailure(code: String?) -> Self? {
        switch code {
        case "context_limit": .contextLimit
        case "invalid_request": .invalidModelInput
        case "memory_headroom": .memoryHeadroom
        case "runtime_failed": .runtimeFailed
        case "runtime_timeout": .runtimeTimeout
        case "model_busy": .modelBusy
        case "model_unavailable": .modelUnavailable
        case "model_mismatch": .modelMismatch
        case "memory_limit": .memoryHeadroom
        case "model_queue_timeout": .queueTimeout
        case "source_changed": .sourceChanged
        case "weight_verification_failed": .verificationFailed
        case "runtime_not_installed": .missingRuntime
        case "runtime_incompatible": .runtimeVersion
        case "model_load_failed": .loadingFailed
        case "model_load_timeout": .loadingTimeout
        case "runtime_stopping": .runtimeStopping
        case "runtime_offline": .runtimeOffline
        case "runtime_unauthorized": .modelAuthorization
        case "runtime_interrupted", "model_interrupted": .runtimeInterrupted
        case "engine_unavailable": .engineUnavailable
        case "model_generation_failed": .modelGenerationFailed
        default: nil
        }
    }

    public var isModelRejection: Bool {
        switch self {
        case .contextLimit, .invalidModelInput, .memoryHeadroom, .runtimeFailed, .modelUnavailable, .modelMismatch, .modelBusy,
             .queueTimeout, .sourceChanged, .verificationFailed, .missingRuntime, .runtimeVersion, .loadingFailed,
             .loadingTimeout, .runtimeStopping, .runtimeOffline, .modelAuthorization, .runtimeInterrupted,
             .engineUnavailable, .modelGenerationFailed: true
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
        case .modelBusy: "Mac 模型队列已满或正在试跑，请稍后重试。"
        case .queueTimeout: "模型排队超时。请等其他对话完成后重试。"
        case .sourceChanged: "原始权重已移动或更改。请检查源目录和分片，再到模型管理中刷新。"
        case .verificationFailed: "权重校验失败。请确认主分片与 PLE 来自同一受支持的版本，再选择完整目录。"
        case .missingRuntime: "缺少模型运行组件。请更新 Mac 模型服务或选择其他模型。"
        case .runtimeVersion: "运行器版本与权重不兼容。请更新运行组件或更换权重。"
        case .loadingFailed: "模型运行器加载失败。请检查权重完整性和可用内存，再重试。"
        case .loadingTimeout: "模型加载超时。请检查存储设备连接和内存，再重试。"
        case .runtimeStopping: "模型服务正在重启，请稍后重试。"
        case .runtimeOffline: "无法连接模型管理器，请检查本机模型服务后重试。"
        case .modelAuthorization: "模型服务授权失败。请检查宿主与管理器的版本和绑定。"
        case .runtimeInterrupted: "模型输出中断，回答可能不完整。请检查模型服务后重试。"
        case .engineUnavailable: "本机引擎不可用，请检查 Mac 服务后重试。"
        case .modelGenerationFailed: "模型生成失败，请重试或切换模型。"
        case .modelMismatch: "无法确认本轮使用的是所选模型，已停止推理。请刷新模型库并重新选择模型。"
        case .modelUnavailable: "此模型在 Mac 上暂不可用，请检查模型管理或选择其他模型。"
        case .modelFormatUnverified: "此 Mac 上的 LUMI 尚未确认此模型的本地权重可用。请在模型管理中重新选择 LUMI 模型。"
        case .imageLimit: "所选 Mac 模型无法读取这么多图片。请减少图片数量，或切换模型。"
        case .invalidImage: "Mac 无法读取此图片，请移除后重新添加。"
        case .requestTooLarge: "发送内容太大，请减少图片、文档或文字后重试。"
        case .contextLimit: "聊天内容超过此模型的上下文上限。请缩短草稿、开始新聊天或切换模型。"
        case .invalidModelInput: "Mac 模型无法处理这次聊天内容。请检查草稿或切换模型。"
        case .memoryHeadroom: "Mac 当前没有足够的可用内存运行此模型。请稍后重试或切换模型。"
        case .runtimeFailed: "Mac 模型运行中止。请重试或切换模型。"
        case .runtimeTimeout: "Mac 推理超时。请缩短输入、开始新聊天或切换模型后重试。"
        case .incompatibleRequest: "Mac 后台服务不支持当前请求。请检查 ESPA 与后台服务的版本。"
        case .authorization: "Mac 服务需要授权。使用 Cloudflare Access 时，请先在工作台入口完成登录。"
        case .invalid: "Mac 拒绝了这次请求，请检查已配对的服务地址。"
        case .offline: "Mac 服务暂不可用，请检查连接后重试。"
        }
    }
}
