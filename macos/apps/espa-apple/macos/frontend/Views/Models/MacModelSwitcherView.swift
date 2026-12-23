// SPDX-License-Identifier: MIT
#if os(macOS)
import SwiftUI
import AppUI
import MobileLLMUI

struct MacModelSwitcherView: View {
    let container: AppContainer
    let onOpenModels: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    private var chat: ChatStore { container.chat }

    private var historicalModel: String? {
        guard let conversation = chat.activeConversation, !chat.usesHost,
              !chat.isOnlineThread, !conversation.modelID.isEmpty else { return nil }
        if let model = container.models.model(id: conversation.modelID),
           let variant = model.variants.first(where: { $0.matchesPersistedID(conversation.variantID) }) {
            return ModelDisplayLabel.local(model, variant: variant)
        }
        return ModelDisplayLabel.formatted(conversation.modelID)
    }

    var body: some View {
        let models = chat.macChatModelChoices
        let labels = ModelDisplayLabel.hostPickerLabels(models)
        let services = chat.macChatAPIChoices
        NavigationStack {
            List {
                if let error {
                    Text(error).foregroundStyle(.red)
                }
                Section(interfaceText("本地推理 · Mac")) {
                    if let blocker = chat.modelSelectionBlocker {
                        Text(blocker).foregroundStyle(.secondary)
                    } else if models.isEmpty {
                        Text(interfaceText("暂无可用模型")).foregroundStyle(.secondary)
                    }
                    if let historicalModel {
                        LabeledContent(historicalModel, value: interfaceText("聊天历史 · 旧模型"))
                    }
                    ForEach(models) { model in
                        hostRow(model, title: labels[model.id] ?? model.selectionLabel)
                    }
                }
                if !services.isEmpty {
                    Section(interfaceText("API 模型")) {
                        ForEach(services) { service in
                            apiRow(service)
                        }
                    }
                }
                Button(interfaceText("查看模型管理")) {
                    dismiss()
                    onOpenModels()
                }
                .accessibilityIdentifier("dapa.models.switcher.manage")
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .navigationTitle(interfaceText("选择模型"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(Theme.accent)
        .frame(minWidth: 420, minHeight: 360)
    }

    private func hostRow(_ model: NativeHostModel, title: String) -> some View {
        let available = chat.canSelectHostModel(model)
        let detail = available ? model.catalogDetail : interfaceText("当前不可用，请在模型管理中重新检查。")
        return Button {
            do {
                try chat.selectModelFromLibrary(model, allowNewOrdinaryChat: false)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        } label: {
            rowLabel(title, detail: detail, selected: chat.composerHostModel?.id == model.id)
        }
        .accessibilityIdentifier("dapa.models.switcher.use." + model.id)
        .disabled(!available || chat.modelSelectionBlocker != nil)
    }

    private func apiRow(_ service: OnlineService) -> some View {
        let selected = !chat.usesHost && chat.onlineServiceID == service.id
        return Button {
            if chat.selectAPIService(service) {
                dismiss()
            } else {
                error = interfaceText("暂时无法选用此服务，请检查 API 模型接口配置。")
            }
        } label: {
            rowLabel(OnlineModelIdentity.displayLabel(service.name),
                     detail: "\(service.modelID ?? service.name) · \(service.baseURL)", selected: selected)
        }
        .accessibilityIdentifier("dapa.models.switcher.api." + service.id)
        .disabled(chat.isStreaming)
    }

    private func rowLabel(_ title: String, detail: String, selected: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).scaledFont(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if selected { Image(systemName: "checkmark") }
        }
        .contentShape(Rectangle())
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}
#endif
