// SPDX-License-Identifier: MIT

import SwiftUI
import AppUI
import LLMCore

/// The quick model switcher (DESIGN §4): the active model is a header tap-target that opens this
/// sheet to activate any installed model, or points at Models to download one. A tapped row shows an
/// inline spinner and the sheet stays up until the load succeeds (then dismisses) or fails (stays, so
/// you can pick another) — never a silent dismiss into a still-loading model.
struct ModelSwitcherSheet: View {
    let container: AppContainer
    var onOpenModels: () -> Void
    @Environment(\.dismiss) private var dismiss
    /// The variant this sheet kicked off (drives the row spinner + the dismiss-on-success).
    @State private var activating: String?

    private var isBotChat: Bool { container.chat.activeConversation?.botID != nil }

    private var installed: [(LLMModel, LLMVariant)] {
        let all = container.models.allModels.flatMap { model in
            model.variants.filter {
                container.allowsNewLocalSelection($0) && container.models.isChatReady($0)
            }.map { (model, $0) }
        }
        // The resident model leads the list — it's the row you're most likely orienting around.
        let activeID = container.models.active?.variant.id
        let ordered = all.filter { $0.1.id == activeID } + all.filter { $0.1.id != activeID }
        return ModelDisplayLabel.preferredLocalChoices(ordered, isReady: container.models.isChatReady)
    }

    private var currentLegacyModel: String? {
        if container.settings.usesMacLumiForLocalChat {
            guard let conversation = container.chat.activeConversation, !container.chat.usesHost,
                  !container.chat.isOnlineThread, !conversation.modelID.isEmpty else { return nil }
            if let model = container.models.model(id: conversation.modelID),
               let variant = model.variants.first(where: { $0.matchesPersistedID(conversation.variantID) }) {
                return ModelDisplayLabel.local(model, variant: variant)
            }
            return ModelDisplayLabel.formatted(conversation.modelID)
        }
        guard !container.chat.usesHost, !container.chat.isOnlineActive, let active = container.models.active,
              !container.allowsNewLocalSelection(active.variant) else { return nil }
        return ModelDisplayLabel.local(active.model, variant: active.variant)
    }

    /// Configured API destinations. Rendering model choices requires only non-secret settings.
    private var onlineServices: [OnlineService] {
        guard !isBotChat else { return [] }
        if container.settings.usesMacLumiForLocalChat {
            return container.settings.onlineServices.filter(container.chat.canSelectAPIService)
        }
        guard !container.settings.localOnly else { return [] }
        return container.settings.onlineServices.filter { service in
            service.modelID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                && OpenAIServiceConfiguration.normalizedBaseURL(service.baseURL) != nil
        }
    }

    private var hostOptions: [NativeHostModel] {
        var models = (container.nativeWorkspace.models + container.nativeWorkspace.unavailableModels)
            .filter { $0.supportsConversation(isBot: isBotChat) }
        if let selected = container.chat.activeConversation?.hostModel,
           selected.supportsConversation(isBot: isBotChat), !models.contains(where: { $0.id == selected.id }) {
            models.append(selected)
        }
        return models
    }

    var body: some View {
        let hostOptions = self.hostOptions
        let hostLabels = ModelDisplayLabel.pickerLabels(hostOptions.map { (id: $0.id, label: $0.displayLabel) })
        let installed = self.installed
        NavigationStack {
            Group {
                if onlineServices.isEmpty && installed.isEmpty && hostOptions.isEmpty && currentLegacyModel == nil {
                    ChatPlaceholder(icon: "square.and.arrow.down",
                                    title: isBotChat ? interfaceText("暂无可用模型") : interfaceText("暂无可用模型"),
                                    message: isBotChat || container.settings.usesMacLumiForLocalChat
                                        ? interfaceText("连接 Mac 后可查看可用的 LUMI 模型。") : interfaceText("在模型管理中查看本机和 Mac 模型。"),
                                    actionTitle: interfaceText("查看模型"), action: { dismiss(); onOpenModels() })
                } else {
                    List {
                        if !onlineServices.isEmpty {
                            Section(container.settings.usesMacLumiForLocalChat ? interfaceText("API 模型") : interfaceText("云端服务")) {
                                ForEach(onlineServices) { service in
                                    onlineRow(service)
                                }
                            }
                        }
                        if !container.settings.usesMacLumiForLocalChat && (!installed.isEmpty || currentLegacyModel != nil) {
                            Section(interfaceText("本机 · \(NativeChatWorkspace.localDevice)")) {
                                if let currentLegacyModel {
                                    LabeledContent(currentLegacyModel, value: interfaceText("当前使用 · 旧版权重"))
                                }
                                ForEach(installed, id: \.1.id) { model, variant in
                                    row(model, variant, title: ModelDisplayLabel.local(model, variant: variant))
                                }
                            }
                        }
                        if !hostOptions.isEmpty || (container.settings.usesMacLumiForLocalChat && currentLegacyModel != nil) {
                            Section(interfaceText("本地推理 · Mac")) {
                                if container.settings.usesMacLumiForLocalChat, let currentLegacyModel {
                                    LabeledContent(currentLegacyModel, value: interfaceText("聊天历史 · 旧模型"))
                                }
                                ForEach(hostOptions) { model in
                                    hostRow(model, title: hostLabels[model.id] ?? model.displayLabel)
                                }
                            }
                        }
                        Button(interfaceText("查看模型管理")) { dismiss(); onOpenModels() }
                    }
                    .scrollContentBackground(.hidden)
                    .background(Theme.bg)
                }
            }
            .navigationTitle(interfaceText("选择模型"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .tint(Theme.accent)
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
    }

    private func hostRow(_ model: NativeHostModel, title: String) -> some View {
        let workspace = container.nativeWorkspace
        let available = container.chat.canSelectHostModel(model)
        let detail = workspace.online ? model.catalogDetail : interfaceText("Mac 离线")
        return Button {
            if container.chat.selectHostModel(model) { dismiss() }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(detail).scaledFont(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.id == container.chat.activeConversation?.hostModel?.id {
                    Image(systemName: "checkmark")
                }
            }
        }
        .disabled(!workspace.online || !available || container.chat.isStreaming)
    }

    private func onlineRow(_ service: OnlineService) -> some View {
        let isActive = !container.chat.usesHost && container.chat.onlineServiceID == service.id
        return Button {
            if container.settings.usesMacLumiForLocalChat {
                if container.chat.selectAPIService(service) { dismiss() }
                return
            }
            guard let key = try? container.openAICredentials.loadAPIKey(serviceID: service.id), !key.isEmpty else {
                container.chat.showToast(Toast(interfaceText("无法读取此服务的 API 密钥。请在 API 模型接口中检查密钥。"),
                                               kind: .warning, autoDismiss: 6))
                return
            }
            if container.chat.activateOnlineService(service) {
                // Online is a first-class selection: drop the local identity/weights so the UI never shows
                // two active models at once.
                Task { await container.models.deactivate() }
                dismiss()
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OnlineModelIdentity.displayLabel(service.name))
                        .scaledFont(.subheadline, weight: .medium).foregroundStyle(Theme.textPrimary)
                    Text("\(ModelDisplayLabel.formatted(service.modelID ?? service.name)) · \(service.baseURL)")
                        .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                if isActive {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(isActive ? Theme.accentSoft : Color.clear)
        .accessibilityLabel(OnlineModelIdentity.displayLabel(service.name))
        .accessibilityValue(isActive ? "Active" : "")
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
        .disabled(container.chat.isStreaming)
    }

    private func row(_ model: LLMModel, _ variant: LLMVariant, title: String) -> some View {
        // When the online service is armed, no on-device model is the active selection.
        let isActive = !container.chat.usesHost && !container.chat.isOnlineActive
            && container.models.active?.variant.id == variant.id
        let isActivating = activating == variant.id || container.models.activatingVariantID == variant.id
        let flashFTW = variant.backend == .llamaCppFTW
        let detail = ModelDisplayLabel.expertDetail(variant)
        let presentation = container.models.fitPresentation(model, variant, context: container.settings.contextLength)
        return Button {
            // Model selection is exclusive: picking an on-device model turns the online service off.
            container.settings.openAIOnlineEnabled = false
            activating = variant.id
            Task {
                let success = await container.activateForConversation(model, variant: variant)
                activating = nil
                if success { dismiss() }
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).scaledFont(.subheadline, weight: .medium).foregroundStyle(Theme.textPrimary)
                    if let detail {
                        Text(detail).scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                    }
                }
                Spacer()
                if isActivating {
                    ProgressView().controlSize(.small).tint(Theme.accent)
                } else if isActive {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent)
                } else if !flashFTW && presentation != .unsupported {
                    LLMFitBadge(presentation: presentation)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(container.models.activatingVariantID != nil)
        .listRowBackground(isActive ? Theme.accentSoft : Color.clear)
        .accessibilityLabel(detail.map { "\(title), \($0)" } ?? title)
        .accessibilityValue(isActivating ? "Loading" : (isActive ? "Active" : ""))
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
    }
}
