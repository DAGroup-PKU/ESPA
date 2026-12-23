// SPDX-License-Identifier: MIT
import AppUI
import Foundation
import LLMCore

extension AppContainer {
    func allowsNewLocalSelection(_ variant: LLMVariant, phoneCompute: Bool = false) -> Bool {
        !settings.usesMacLumiForLocalChat
            && models.allowsLocalSelection(variant, phoneCompute: phoneCompute, unified: settings.unifiedSetup)
    }

    #if os(iOS)
    func setupVariants(for model: LLMModel, phoneCompute: Bool) -> [LLMVariant] {
        model.variants.filter {
            allowsNewLocalSelection($0, phoneCompute: phoneCompute)
                && (!$0.isSystemProvided || models.isInstalled($0))
        }
    }

    func preferredSetupVariant(for model: LLMModel, phoneCompute: Bool, selectedID: String = "") -> LLMVariant? {
        let choices = setupVariants(for: model, phoneCompute: phoneCompute)
        if let selected = choices.first(where: { $0.id == selectedID }) { return selected }
        let preferred = AppSettings.preferredVariant(for: model, device: models.device,
            preference: settings.enginePreference, context: settings.contextLength)
        return choices.contains(preferred) ? preferred : choices.first
    }
    #endif

    public func isConfiguredPhoneComputeVariant(_ variant: LLMVariant) -> Bool {
        #if os(iOS)
        guard allowsNewLocalSelection(variant, phoneCompute: true), models.isChatReady(variant) else { return false }
        return !settings.unifiedSetup || settings.phoneComputeVariantID == variant.id
        #else
        return !settings.unifiedSetup || (settings.phoneComputeVariantID == variant.id && models.isChatReady(variant))
        #endif
    }

    public func preparePhoneComputeModel(_ model: LLMModel, variant: LLMVariant) async throws {
        try validateSetupSelection(model, variant: variant, phoneCompute: true)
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
        try validateSetupSelection(model, variant: variant, phoneCompute: false)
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

    private func validateSetupSelection(_ model: LLMModel, variant: LLMVariant, phoneCompute: Bool) throws {
        guard models.ownsVariant(variant, in: model), allowsNewLocalSelection(variant, phoneCompute: phoneCompute) else {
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
