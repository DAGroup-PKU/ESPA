// SPDX-License-Identifier: MIT
#if os(macOS)
import SwiftUI
import AppUI
import MobileLLMUI
import AgentRuntime

struct MacOnlineServicesView: View {
    let settings: AppSettings
    let store: any OpenAICredentialStoring
    var configurationOnly = false
    var query = ""
    @Environment(\.dismiss) private var dismiss
    @State private var editor: Editor?

    private struct Editor: Identifiable {
        let service: OnlineService?
        let id = UUID()
    }

    @ViewBuilder
    private var serviceRows: some View {
        if settings.onlineServices.isEmpty {
            Text(interfaceText("尚未配置模型接口")).foregroundStyle(.secondary)
        }
        ForEach(settings.onlineServices.filter { service in
            query.isEmpty || service.name.localizedCaseInsensitiveContains(query) ||
                service.modelID?.localizedCaseInsensitiveContains(query) == true
        }) { service in
            Button { editor = Editor(service: service) } label: {
                HStack {
                    if !configurationOnly && service.isEnabled {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.fitGreen)
                    }
                    VStack(alignment: .leading) {
                        Text(service.name)
                        Text(service.summary).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !configurationOnly {
                        Text(keyStatus(service.id)).font(.caption).foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        Button(interfaceText("添加模型接口"), systemImage: "plus.circle.fill") {
            editor = Editor(service: nil)
        }
        .accessibilityIdentifier("dapa.models.api.add")
    }

    private var apiHelp: some View {
        Text(interfaceText("支持 OpenAI Responses 和 Chat Completions 接口。密钥仅存于此 Mac 的钥匙串。"))
    }

    var body: some View {
        Group {
            if configurationOnly {
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.lg) {
                        Text(interfaceText("已配置服务")).font(.headline)
                        serviceRows
                        Text(interfaceText("密钥存入此 Mac 的钥匙串。配置保存后，可在普通聊天的模型选择器中选用。"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Space.lg)
                }
            } else {
                List {
                    Section { serviceRows } footer: { apiHelp }
                }
                .navigationTitle(interfaceText("模型服务账号"))
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(interfaceText("完成")) { dismiss() }
                    }
                }
            }
        }
        .sheet(item: $editor) { editor in
            NavigationStack {
                MacOnlineServiceEditor(settings: settings, store: store, service: editor.service,
                                       configurationOnly: configurationOnly)
            }
            .frame(minWidth: 515, minHeight: 560)
        }
    }

    private func keyStatus(_ id: String) -> String {
        guard let stored = try? store.hasSavedAPIKey(serviceID: id) else {
            return interfaceText("密钥状态暂不可用")
        }
        return stored ? interfaceText("已保存密钥") : interfaceText("未保存密钥")
    }
}

private struct MacOnlineServiceEditor: View {
    let settings: AppSettings
    let store: any OpenAICredentialStoring
    let service: OnlineService?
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

    var body: some View {
        Form {
            Section {
                TextField(interfaceText("显示名称（可选）"), text: $name)
                TextField(interfaceText("HTTPS API 地址"), text: $baseURL, prompt: Text("https://api.openai.com/v1"))
                TextField(interfaceText("模型 ID"), text: $modelID)
                Picker(interfaceText("API 协议"), selection: $apiProtocol) {
                    Text(interfaceText("自动选择")).tag(OnlineAPIProtocol.automatic)
                    Text("OpenAI Responses").tag(OnlineAPIProtocol.responses)
                    Text("Chat Completions").tag(OnlineAPIProtocol.chatCompletions)
                }
                TextField(interfaceText("最大输出 Token（可选）"), text: $maximumOutputTokens)
                SecureField(interfaceText("API 密钥"), text: $key,
                            prompt: Text(stored ? interfaceText("已保存，粘贴可替换") : "sk-…"))
                    .accessibilityIdentifier("dapa.models.api.key")
            } footer: {
                Text(interfaceText("可粘贴 API 基础地址，也可粘贴以 /chat/completions 或 /responses 结尾的完整地址。"))
            }
            if !configurationOnly && !settings.localOnly {
                Toggle(interfaceText("启用此模型服务"), isOn: $enabled)
                if enabled { Text(baseURL).foregroundStyle(.secondary) }
            } else if enabled {
                Text(interfaceText("保存修改后，请在聊天中重新选择此接口。"))
            }
            if let service {
                Button(interfaceText("删除接口"), role: .destructive) { delete(service) }
                    .disabled(connectionTestID != nil)
            }
            if !settings.localOnly {
                HStack {
                    Button(interfaceText("测试模型"), systemImage: "network") { connectionTestID = UUID() }
                        .disabled(connectionTestID != nil)
                        .accessibilityIdentifier("dapa.models.api.test")
                    if connectionTestID != nil { ProgressView().controlSize(.small) }
                    Text(interfaceText("测试只向此接口发送一条固定文本。")).font(.caption)
                }
            }
            if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
        }
        .formStyle(.grouped)
        .autocorrectionDisabled()
        .navigationTitle(service == nil ? interfaceText("添加模型接口") : interfaceText("编辑模型接口"))
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(interfaceText("取消")) { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(interfaceText("保存接口")) { save() }
                    .disabled(connectionTestID != nil)
                    .accessibilityIdentifier("dapa.models.api.save")
            }
        }
        .task {
            if let service {
                draftID = service.id
                name = service.name
                modelID = service.modelID ?? ""
                maximumOutputTokens = service.maximumOutputTokens.map(String.init) ?? ""
                enabled = service.isEnabled
                apiProtocol = service.apiProtocol ?? .automatic
                stored = (try? store.hasSavedAPIKey(serviceID: service.id)) == true
            }
            baseURL = service?.baseURL ?? settings.openAIBaseURL
        }
        .task(id: connectionTestID) {
            if let id = connectionTestID { await testConnection(id) }
        }
    }

    private func resolvedAPIEndpoint() throws -> APIModelEndpoint {
        try APIModelEndpoint.resolve(baseURL, apiProtocol: apiProtocol,
            preserveLegacyAutomatic: service != nil && service?.baseURL == OpenAIServiceConfiguration.normalizedBaseURL(baseURL))
    }

    private func sameDestination(_ endpoint: APIModelEndpoint) -> Bool {
        guard let service, let original = URL(string: service.baseURL),
              let target = URL(string: endpoint.baseURL) else { return false }
        return original.host?.lowercased() == target.host?.lowercased() && (original.port ?? 443) == (target.port ?? 443)
    }

    private func save() {
        let endpoint: APIModelEndpoint
        do { endpoint = try resolvedAPIEndpoint() }
        catch { status = error.localizedDescription; return }
        let model = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if configurationOnly && model.isEmpty {
            status = interfaceText("请填写服务商提供的模型 ID。")
            return
        }
        let limit = maximumOutputTokens.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let maximum = Int(limit.isEmpty ? "0" : limit), maximum >= 0 else {
            status = interfaceText("最大输出 Token 必须是非负整数。")
            return
        }
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKey.isEmpty {
            if (configurationOnly && !stored) || (stored && !sameDestination(endpoint)) {
                status = interfaceText("请填写此接口的 API 密钥。")
                return
            }
        } else {
            do {
                try store.saveAPIKey(trimmedKey, serviceID: draftID)
                key = ""
            } catch {
                status = interfaceText("无法保存 API 密钥。")
                return
            }
        }
        settings.upsertOnlineService(OnlineService(
            id: draftID, name: name, baseURL: endpoint.baseURL, modelID: model.isEmpty ? nil : model,
            maximumOutputTokens: maximum > 0 ? maximum : nil,
            isEnabled: !configurationOnly && enabled, apiProtocol: endpoint.apiProtocol
        ))
        dismiss()
    }

    private func testConnection(_ id: UUID) async {
        let model = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let originalURL = baseURL
        let originalProtocol = apiProtocol
        defer { if connectionTestID == id { connectionTestID = nil } }
        guard !settings.localOnly, !Task.isCancelled else { return }
        status = interfaceText("正在用固定文本测试模型…")
        do {
            let endpoint = try resolvedAPIEndpoint()
            guard !model.isEmpty else {
                status = interfaceText("请填写服务商提供的模型 ID。")
                return
            }
            var credential = input
            if credential.isEmpty && sameDestination(endpoint) {
                credential = try store.loadAPIKey(serviceID: draftID) ?? ""
            }
            guard !credential.isEmpty else {
                status = interfaceText("请填写此接口的 API 密钥。")
                return
            }
            try await OnlineModelConnectionTest.run(
                baseURL: endpoint.baseURL, apiProtocol: endpoint.apiProtocol, modelID: model, apiKey: credential
            )
            guard !Task.isCancelled else { return }
            let unchanged = baseURL == originalURL && apiProtocol == originalProtocol
                && modelID.trimmingCharacters(in: .whitespacesAndNewlines) == model
                && key.trimmingCharacters(in: .whitespacesAndNewlines) == input
            status = unchanged ? interfaceText("连接成功。模型已返回测试文本。") : ""
        } catch {
            guard !Task.isCancelled else { return }
            status = (error as? OnlineModelConnectionTest.Failure)?.message
                ?? (error as? CloudModelSetupError)?.message
                ?? interfaceText("无法读取 API 密钥或完成测试。")
        }
    }

    private func delete(_ service: OnlineService) {
        do { try store.deleteAPIKey(serviceID: service.id) }
        catch {
            status = interfaceText("暂时无法删除 API 密钥。")
            return
        }
        settings.removeOnlineService(id: service.id)
        dismiss()
    }
}
#endif
