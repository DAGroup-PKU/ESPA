// SPDX-License-Identifier: MIT

import SwiftUI
import AppUI
import AgentRuntime

/// Settings → Online models: a managed list of OpenAI-compatible Responses API services, mirroring the
/// MCP servers pattern. Each service owns its base URL, model id, and Keychain key; exactly one can be
/// armed as the active online model.
struct OnlineServicesView: View {
    @Bindable var settings: AppSettings
    let store: any OpenAICredentialStoring
    var configurationOnly = false
    @Environment(\.dismiss) private var dismiss
    @State private var showAdd = false
    @State private var editing: OnlineService?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                if configurationOnly {
                    #if os(macOS)
                    Text(interfaceText("支持 OpenAI Responses 和 Chat Completions 接口。密钥仅存于此 Mac 的钥匙串。"))
                        .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                    #else
                    Text(interfaceText("支持 OpenAI Responses 和 Chat Completions 接口。密钥仅存于此设备的钥匙串。"))
                        .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                    #endif
                } else {
                    Text("Services use the selected Responses or Chat Completions API. The key for each "
                         + "service lives in the device Keychain only — never synced, backed up, or "
                         + "committed. Sending to any service is data egress and asks for approval once "
                         + "per conversation.")
                        .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                }

                if settings.onlineServices.isEmpty {
                    emptyState
                } else {
                    ForEach(settings.onlineServices) { service in
                        Button { editing = service } label: { row(service) }
                            .buttonStyle(.plain)
                    }
                    if !configurationOnly {
                        Text("At most one service can be active at a time; the active one is what a send uses.")
                            .scaledFont(.caption).foregroundStyle(Theme.textTertiary).padding(.horizontal, 2)
                    }
                }

                Button { showAdd = true } label: {
                    Label(configurationOnly ? interfaceText("添加模型接口") : "Add a service", systemImage: "plus.circle.fill")
                        .scaledFont(.subheadline, weight: .medium).foregroundStyle(Theme.accent)
                        .frame(maxWidth: .infinity).padding(.vertical, Theme.Space.md)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card,
                                                                        style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                            .strokeBorder(Theme.hairline))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("dapa.models.api.add")
            }
            .padding(Theme.Space.lg)
            .frame(maxWidth: 640).frame(maxWidth: .infinity)
        }
        .background(Theme.bg)
        .navigationTitle(configurationOnly ? interfaceText("API 模型接口") : "Online models")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(configurationOnly ? interfaceText("完成") : "Done") { dismiss() }
            }
        }
        .sheet(isPresented: $showAdd) {
            NavigationStack {
                OnlineServiceEditorView(settings: settings, store: store, configurationOnly: configurationOnly)
            }
            #if os(macOS)
            .frame(minWidth: 480, minHeight: 520)
            #endif
        }
        .sheet(item: $editing) { service in
            NavigationStack {
                OnlineServiceEditorView(settings: settings, store: store, serviceID: service.id,
                                        configurationOnly: configurationOnly)
            }
            #if os(macOS)
            .frame(minWidth: 480, minHeight: 560)
            #endif
        }
    }

    private var emptyState: some View {
        VStack(spacing: Theme.Space.sm) {
            Image(systemName: "network")
                .scaledFont(.largeTitle).foregroundStyle(Theme.textTertiary)
            Text(configurationOnly ? interfaceText("尚未配置模型接口") : "No online services yet")
                .scaledFont(.subheadline, weight: .medium).foregroundStyle(Theme.textSecondary)
            Text(configurationOnly ? interfaceText("添加兼容 OpenAI 的 HTTPS 接口。") : "Add an OpenAI-compatible endpoint to chat without loading a local model.")
                .scaledFont(.caption).foregroundStyle(Theme.textTertiary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, Theme.Space.xl)
        .studioCard()
    }

    private func row(_ service: OnlineService) -> some View {
        HStack(spacing: Theme.Space.md) {
            Image(systemName: !configurationOnly && service.isEnabled ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(!configurationOnly && service.isEnabled ? Theme.fitGreen : Theme.textTertiary)
            VStack(alignment: .leading, spacing: 2) {
                Text(service.name).scaledFont(.subheadline, weight: .medium).foregroundStyle(Theme.textPrimary)
                Text(service.summary)
                    .scaledFont(.caption).foregroundStyle(Theme.textTertiary).lineLimit(1)
            }
            Spacer()
            Text(keyLabel(service.id))
                .scaledFont(.caption2).foregroundStyle(Theme.textTertiary)
            Image(systemName: "chevron.right").scaledFont(.caption).foregroundStyle(Theme.textTertiary)
        }
        .padding(Theme.Space.md)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            .strokeBorder(!configurationOnly && service.isEnabled ? Theme.fitGreen : Theme.hairline))
        .contentShape(Rectangle())
    }

    private func keyLabel(_ serviceID: String) -> String {
        guard let stored = try? store.hasSavedAPIKey(serviceID: serviceID) else {
            return configurationOnly ? interfaceText("密钥状态暂不可用") : "Key status unavailable"
        }
        return configurationOnly ? (stored ? interfaceText("已保存密钥") : interfaceText("未保存密钥")) : (stored ? "Key stored" : "No key")
    }
}

/// Add/edit one online service: name, base URL, model, key (Keychain), active toggle, delete.
private struct OnlineServiceEditorView: View {
    @Bindable var settings: AppSettings
    let store: any OpenAICredentialStoring
    /// nil = adding a new service; otherwise the stable id being edited.
    let serviceID: String?
    let configurationOnly: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var draftID = UUID().uuidString
    @State private var name = ""
    @State private var baseURL = ""
    @State private var modelID = ""
    @State private var maximumOutputTokens = ""
    @State private var key = ""
    @State private var enabled = false
    @State private var apiProtocol: OnlineAPIProtocol = .automatic
    @State private var stored = false
    @State private var status = ""
    @State private var connectionTestID: UUID?

    init(settings: AppSettings, store: any OpenAICredentialStoring, serviceID: String? = nil, configurationOnly: Bool) {
        self.settings = settings
        self.store = store
        self.serviceID = serviceID
        self.configurationOnly = configurationOnly
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                field(configurationOnly ? interfaceText("显示名称（可选）") : "Name (optional)", text: $name, placeholder: configurationOnly ? interfaceText("例如 我的模型接口") : "e.g. My gateway")
                field(configurationOnly ? interfaceText("HTTPS API 地址") : "API base URL", text: $baseURL, placeholder: "https://api.openai.com/v1",
                      keyboard: .url)
                Text(interfaceText("可粘贴 API 基础地址，也可粘贴以 /chat/completions 或 /responses 结尾的完整地址。"))
                    .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                field(configurationOnly ? interfaceText("模型 ID") : "Model (optional)", text: $modelID, placeholder: "gpt-4o-mini")
                Picker(interfaceText("API 协议"), selection: $apiProtocol) {
                    Text(configurationOnly ? interfaceText("自动选择") : interfaceText("自动（兼容已有配置）")).tag(OnlineAPIProtocol.automatic)
                    Text("OpenAI Responses").tag(OnlineAPIProtocol.responses)
                    Text("Chat Completions").tag(OnlineAPIProtocol.chatCompletions)
                }
                field(configurationOnly ? interfaceText("最大输出 Token（可选）") : "Max output tokens (optional)", text: $maximumOutputTokens,
                      placeholder: configurationOnly ? interfaceText("例如 16384，留空使用服务默认值") : "e.g. 16384 — 0 = unknown (auto)")

                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Text(configurationOnly ? interfaceText("API 密钥") : "API key").scaledFont(.subheadline, weight: .medium)
                    SecureField(stored ? (configurationOnly ? interfaceText("已保存，粘贴可替换") : "Key stored — paste to replace") : "sk-…", text: $key)
                        .textFieldStyle(.plain)
                        .studioField()
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .accessibilityLabel(configurationOnly ? interfaceText("API 密钥") : "API key")
                        .accessibilityIdentifier("dapa.models.api.key")
                    Text(configurationOnly ? interfaceText("留空会保留钥匙串中已有的密钥。") :
                         stored ? "Stored in the device Keychain. Leave empty to keep it." : "Stored in the device Keychain only.")
                        .scaledFont(.caption).foregroundStyle(Theme.textTertiary)
                }

                if configurationOnly {
                    if enabled {
                        Text(interfaceText("保存修改后，请在聊天中重新选择此接口。"))
                            .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                    }
                } else {
                    Divider().background(Theme.hairline)
                    Toggle(isOn: $enabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Active online model").scaledFont(.subheadline).foregroundStyle(Theme.textPrimary)
                            Text("The next message goes to this service instead of the on-device model.")
                                .scaledFont(.caption).foregroundStyle(Theme.textTertiary)
                        }
                    }
                    .tint(Theme.accent)
                }

                HStack(spacing: Theme.Space.md) {
                    Button(configurationOnly ? interfaceText("保存接口") : "Save") { save() }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("dapa.models.api.save")
                        .disabled(connectionTestID != nil)
                    if !settings.localOnly {
                        Button(interfaceText("测试模型"), systemImage: "network") { connectionTestID = UUID() }
                            .buttonStyle(.bordered)
                            .disabled(connectionTestID != nil)
                            .accessibilityIdentifier("dapa.models.api.test")
                        if connectionTestID != nil { ProgressView().controlSize(.small) }
                    }
                    if serviceID != nil {
                        Button(configurationOnly ? interfaceText("删除接口") : "Delete service", role: .destructive) { delete() }
                            .buttonStyle(.bordered)
                            .disabled(connectionTestID != nil)
                    }
                }
                if !status.isEmpty {
                    Text(status).scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                } else if configurationOnly {
                    Text(interfaceText("测试只向此接口发送一条固定文本。"))
                        .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(Theme.Space.lg)
            .frame(maxWidth: 560).frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.bg)
        .navigationTitle(configurationOnly ? (serviceID == nil ? interfaceText("添加模型接口") : interfaceText("编辑模型接口")) :
                         (serviceID == nil ? "Add service" : "Edit service"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(configurationOnly ? interfaceText("完成") : "Done") { dismiss() }
            }
        }
        .task { hydrate() }
        .task(id: connectionTestID) {
            if let id = connectionTestID { await testConnection(id) }
        }
        #if os(macOS)
        .frame(minWidth: 460)
        #endif
    }

    private func field(
        _ label: String,
        text: Binding<String>,
        placeholder: String,
        keyboard: FieldKeyboard = .default
    ) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(label).scaledFont(.subheadline, weight: .medium)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .studioField()
                .autocorrectionDisabled()
                #if os(iOS)
                .keyboardType(keyboard == .url ? .URL : .default)
                .textInputAutocapitalization(.never)
                #endif
                .accessibilityLabel(label)
        }
    }

    private enum FieldKeyboard {
        case `default`
        case url
    }

    private func hydrate() {
        if let serviceID,
           let service = settings.onlineServices.first(where: { $0.id == serviceID })
        {
            draftID = service.id
            name = service.name
            baseURL = service.baseURL
            modelID = service.modelID ?? ""
            maximumOutputTokens = service.maximumOutputTokens.map(String.init) ?? ""
            enabled = service.isEnabled
            apiProtocol = service.apiProtocol ?? .automatic
        } else {
            baseURL = settings.openAIBaseURL
            enabled = !configurationOnly && settings.onlineServices.isEmpty
        }
        stored = (try? store.hasSavedAPIKey(serviceID: draftID)) == true
    }

    private func resolvedAPIEndpoint() throws -> APIModelEndpoint {
        let existing = settings.onlineServices.first { $0.id == serviceID }
        let unchangedBase = existing?.baseURL == OpenAIServiceConfiguration.normalizedBaseURL(baseURL)
        return try APIModelEndpoint.resolve(baseURL, apiProtocol: apiProtocol,
                                            preserveLegacyAutomatic: existing != nil && unchangedBase)
    }

    private func save() {
        let normalized: String
        let savedProtocol: OnlineAPIProtocol
        do {
            let endpoint = try resolvedAPIEndpoint()
            normalized = endpoint.baseURL
            savedProtocol = endpoint.apiProtocol
        } catch {
            status = error.localizedDescription
            return
        }
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if configurationOnly, trimmedModel.isEmpty {
            status = interfaceText("请填写服务商提供的模型 ID。")
            return
        }
        let trimmedMaxOutput = maximumOutputTokens.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedMaxOutput = Int(trimmedMaxOutput)
        if !trimmedMaxOutput.isEmpty, parsedMaxOutput == nil || parsedMaxOutput! < 0 {
            status = configurationOnly ? interfaceText("最大输出 Token 必须是非负整数。") : "Max output tokens must be a non-negative integer (0 = unknown)."
            return
        }
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if configurationOnly, trimmedKey.isEmpty, !stored {
            status = interfaceText("请输入 API 密钥。")
            return
        }
        if !trimmedKey.isEmpty {
            do {
                try store.saveAPIKey(trimmedKey, serviceID: draftID)
                stored = true
                key = ""
            } catch {
                status = configurationOnly ? interfaceText("无法保存 API 密钥。") : "Couldn't save the key: \(error.localizedDescription)"
                return
            }
        }
        settings.upsertOnlineService(OnlineService(
            id: draftID,
            name: name,
            baseURL: normalized,
            modelID: trimmedModel.isEmpty ? nil : trimmedModel,
            maximumOutputTokens: parsedMaxOutput.flatMap { $0 > 0 ? $0 : nil },
            isEnabled: !configurationOnly && enabled,
            apiProtocol: savedProtocol
        ))
        dismiss()
    }

    private func testConnection(_ id: UUID) async {
        let model = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let inputKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let originalURL = baseURL
        let originalProtocol = apiProtocol
        status = interfaceText("正在用固定文本测试模型…")
        defer { if connectionTestID == id { connectionTestID = nil } }

        do {
            let endpoint = try resolvedAPIEndpoint()
            guard !model.isEmpty else {
                status = interfaceText("请填写服务商提供的模型 ID。")
                return
            }
            var credential = inputKey
            if credential.isEmpty,
               let service = settings.onlineServices.first(where: { $0.id == draftID }),
               let original = URL(string: service.baseURL),
               let target = URL(string: endpoint.baseURL),
               original.host?.lowercased() == target.host?.lowercased(),
               original.port ?? 443 == target.port ?? 443 {
                credential = try store.loadAPIKey(serviceID: service.id) ?? ""
            }
            guard !credential.isEmpty else {
                status = interfaceText("请填写此接口的 API 密钥。")
                return
            }
            try await OnlineModelConnectionTest.run(
                baseURL: endpoint.baseURL, apiProtocol: endpoint.apiProtocol, modelID: model, apiKey: credential
            )
            if !Task.isCancelled, baseURL == originalURL, apiProtocol == originalProtocol,
               modelID.trimmingCharacters(in: .whitespacesAndNewlines) == model,
               key.trimmingCharacters(in: .whitespacesAndNewlines) == inputKey {
                status = interfaceText("连接成功。模型已返回测试文本。")
            } else if !Task.isCancelled {
                status = ""
            }
        } catch {
            guard !Task.isCancelled else { return }
            status = (error as? OnlineModelConnectionTest.Failure)?.message
                ?? (error as? CloudModelSetupError)?.message
                ?? interfaceText("无法读取 API 密钥或完成测试。")
        }
    }

    private func delete() {
        do {
            try store.deleteAPIKey(serviceID: draftID)
        } catch {
            status = configurationOnly ? interfaceText("暂时无法删除 API 密钥。") : "The API key could not be deleted."
            return
        }
        settings.removeOnlineService(id: draftID)
        dismiss()
    }
}
