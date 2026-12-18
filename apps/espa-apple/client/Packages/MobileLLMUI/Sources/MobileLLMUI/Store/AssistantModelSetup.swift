// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AppUI
import Foundation
import LLMCore

extension AppContainer {
    func allowsNewLocalSelection(_ variant: LLMVariant, phoneCompute: Bool = false) -> Bool {
        if settings.usesMacLumiForLocalChat { return false }
        if variant.isSystemProvided { return !phoneCompute }
        return true
    }

    public func isConfiguredPhoneComputeVariant(_ variant: LLMVariant) -> Bool {
        !settings.unifiedSetup || (settings.phoneComputeVariantID == variant.id && models.isChatReady(variant))
    }

    public func preparePhoneComputeModel(_ model: LLMModel, variant: LLMVariant) async throws {
        try validateSetupSelection(variant, phoneCompute: true)
        if !settings.unifiedSetup { try await models.downloadForSetup(variant) }
        try Task.checkCancellation()
        try await models.activate(model, variant: variant, context: settings.contextLength)
        settings.defaultModelID = model.id
        settings.phoneComputeVariantID = variant.id
    }

    /// All setup paths use the production model manager, runtime and conversation store.
    /// A source change starts a new conversation, so local history is not silently sent to a cloud.
    public func useLocalModelForSetup(_ model: LLMModel, variant: LLMVariant) async throws {
        guard !chat.isStreaming, !isErasingData else { throw CloudModelSetupError(message: interfaceText("请等待当前回复完成后再切换模型。")) }
        try validateSetupSelection(variant, phoneCompute: false)
        settings.openAIOnlineEnabled = false
        _ = chat.newConversation()
        if !settings.unifiedSetup { try await models.downloadForSetup(variant) }
        try Task.checkCancellation()
        guard !chat.isStreaming, !isErasingData else { throw CloudModelSetupError(message: interfaceText("模型已准备，当前回复结束后可点击载入。")) }
        try await models.activate(model, variant: variant, context: settings.contextLength)
        settings.defaultModelID = model.id
        syncActive(reseedEmptyConversation: true)
        navigationRequest = .chat
    }

    private func validateSetupSelection(_ variant: LLMVariant, phoneCompute: Bool) throws {
        guard allowsNewLocalSelection(variant, phoneCompute: phoneCompute) else {
            throw CloudModelSetupError(message: phoneCompute
                ? interfaceText("请先导入本机 LUMI 模型。")
                : interfaceText("请在模型管理中选择可用的本机或 Mac LUMI 模型。"))
        }
        if settings.unifiedSetup && !models.isChatReady(variant) {
            throw CloudModelSetupError(message: interfaceText("请先完成此模型的本机验证。"))
        }
    }

    public func useCloudModelForSetup(_ service: OnlineService, apiKey: String?) async throws {
        guard !settings.localOnly, !chat.isStreaming, !isErasingData,
              OpenAIServiceConfiguration.normalizedBaseURL(service.baseURL) != nil,
              !(service.modelID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CloudModelSetupError(message: interfaceText("请填写有效的模型配置，并等待当前回复完成。"))
        }
        if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            try openAICredentials.saveAPIKey(key, serviceID: service.id)
        }
        guard let key = try openAICredentials.loadAPIKey(serviceID: service.id), !key.isEmpty else {
            throw CloudModelSetupError(message: interfaceText("请先填写此服务的 API 密钥。"))
        }
        await models.suspend()
        settings.upsertOnlineService(service.withEnabled(true))
        if settings.usesMacLumiForLocalChat {
            if let saved = settings.onlineServices.first(where: { $0.id == service.id }) {
                chat.selectAPIService(saved)
            }
        } else {
            _ = chat.newConversation()
        }
        navigationRequest = .chat
    }
}
