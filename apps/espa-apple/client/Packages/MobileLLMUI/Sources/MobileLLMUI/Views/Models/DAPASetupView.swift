// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import SwiftUI
import UniformTypeIdentifiers
import LLMCore
import AgentRuntime
import AppUI

/// The same model picker is used for first launch and subsequent changes.
public struct DAPASetupView: View {
    @Bindable private var container: AppContainer
    private let onReady: () -> Void
    private let initialModelID: String?
    private let phoneComputeOnly: Bool
    @State private var cloud = false
    @State private var family = "all"
    @State private var selectedModelID = ""
    @State private var selectedVariantID = ""
    @State private var importing = false
    @State private var exploring = false
    @State private var advancedCloud = false
    @State private var advancedLocal = false
    @State private var manualCloudModel = false
    @State private var modelQuery = ""
    @State private var provider: CloudProviderPreset = .openAI
    @State private var baseURL = CloudProviderPreset.openAI.baseURL
    @State private var protocolStyle: OnlineAPIProtocol = .responses
    @State private var credential = ""
    @State private var serviceID = UUID().uuidString
    @State private var cloudModel = ""
    @State private var remoteModels: [String] = []
    @State private var busy = false
    @State private var bootstrapped = false
    @State private var status = ""
    @State private var error: String?
    @State private var operation: Task<Void, Never>?
    @State private var pendingVariant: LLMVariant?

    public init(container: AppContainer, initialCloud: Bool = false, initialModelID: String? = nil,
                phoneComputeOnly: Bool = false,
                onReady: @escaping () -> Void) {
        self.container = container; self.onReady = onReady
        self.initialModelID = initialModelID
        self.phoneComputeOnly = phoneComputeOnly
        _cloud = State(initialValue: initialCloud && !container.settings.localOnly && !phoneComputeOnly)
    }

    private var catalog: [LLMModel] {
        container.models.presentedModels.filter {
            $0.defaultVariantValue.source.localDirectory == nil
                && (!phoneComputeOnly || !$0.defaultVariantValue.isSystemProvided)
                && (!$0.defaultVariantValue.isSystemProvided || container.models.isInstalled($0.defaultVariantValue))
                && (family == "all" || $0.family.rawValue == family)
        }
    }
    private var selectedModel: LLMModel? { catalog.first { $0.id == selectedModelID } ?? catalog.first }
    private var selectedVariant: LLMVariant? {
        guard let model = selectedModel else { return nil }
        return model.variants.first { $0.id == selectedVariantID }
            ?? AppSettings.preferredVariant(for: model, device: container.models.device,
                                             preference: container.settings.enginePreference, context: container.settings.contextLength)
    }

    private var deviceName: String {
        #if os(iOS)
        interfaceText("这台设备")
        #else
        interfaceText("这台 Mac")
        #endif
    }
    private var deviceIcon: String {
        #if os(iOS)
        "iphone"
        #else
        "desktopcomputer"
        #endif
    }
    private var matchingModels: [LLMModel] {
        let query = modelQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalog.filter { query.isEmpty || "\($0.displayName) \($0.publisher)".localizedCaseInsensitiveContains(query) }
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    Image("ESPAWordmark", bundle: .main)
                        .renderingMode(.original)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 64, height: 27)
                        .accessibilityLabel("ESPA")
                    Text(phoneComputeOnly ? interfaceText("准备 iPhone 模型") : interfaceText("给你的助理，选一个大脑。"))
                        .font(.system(size: 32, weight: .bold)).accessibilityIdentifier("dapa.setup.title")
                    Text(phoneComputeOnly ? interfaceText("准备好后，在个人助理的模型菜单里选择这台 iPhone。") : interfaceText("选择模型，马上开始。不需要配置端口或安装额外服务。"))
                        .foregroundStyle(Theme.textSecondary)
                }
                if !cloud { LumiRAMSettings() }
                if !phoneComputeOnly && !container.settings.localOnly {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 14)], spacing: 14) {
                        sourceButton(interfaceText("在\(deviceName)上运行"), detail: interfaceText("使用本地权重，聊天留在设备上"), icon: deviceIcon, isCloud: false)
                        sourceButton(interfaceText("使用云端模型"), detail: interfaceText("选择服务商，使用自己的 API 密钥"), icon: "cloud", isCloud: true)
                    }
                }
                Group {
                    if cloud { cloudPanel }
                    else if container.settings.unifiedSetup { unifiedLocalPanel }
                    else { localPanel }
                }
                    .disabled(busy || !bootstrapped || (!phoneComputeOnly && container.chat.isStreaming))
                if busy {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(container.models.flashQualificationProgress ?? status)
                        }
                        if let variant = pendingVariant, let download = container.models.downloadState(variant) {
                            ProgressView(value: download.fraction)
                            Text(interfaceText("已下载 \(Int(download.fraction * 100))%")).scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                        }
                        Button(interfaceText("取消本次操作")) {
                            operation?.cancel()
                            if let variant = pendingVariant, container.models.isDownloading(variant) { container.models.pauseDownload(variant) }
                        }.buttonStyle(.bordered)
                    }.accessibilityIdentifier("dapa.setup.progress")
                }
                if let error { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(Theme.danger).textSelection(.enabled).accessibilityIdentifier("dapa.setup.error") }
                if !phoneComputeOnly {
                    if container.chat.isStreaming { Text(interfaceText("当前回复完成后可以切换模型。")).foregroundStyle(Theme.textSecondary) }
                    Text(interfaceText("更换模型会开启新对话。已有聊天会保留，不会自动发送到新的云服务。"))
                        .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(20).frame(maxWidth: 860).frame(maxWidth: .infinity)
        }
        .background(Theme.bg).tint(Theme.accent)
        .task {
            if phoneComputeOnly { await container.bootstrapPhoneCompute() }
            else { await container.bootstrap() }
            selectedModelID = initialModelID ?? container.models.recommendedModel.id
            if phoneComputeOnly, let active = container.models.active, active.model.id == selectedModelID {
                selectedVariantID = active.variant.id
            }
            bootstrapped = true
        }
        .onDisappear { operation?.cancel() }
        .fileImporter(isPresented: $importing,
            allowedContentTypes: [.folder, UTType(filenameExtension: "gguf") ?? .data],
            allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                if container.settings.unifiedSetup {
                    perform(interfaceText("正在导入本机模型…")) { try await container.models.importPhoneQwen(url) }
                    return
                }
                perform(interfaceText("正在检查并载入已有权重…")) {
                    let model = try await container.models.localLibrary.add(url)
                    container.models.refreshInstalled()
                    try await prepareLocalModel(model, model.defaultVariantValue)
                    onReady()
                }
            case .failure(let failure): error = failure.localizedDescription
            }
        }
        .sheet(isPresented: $exploring) {
            NavigationStack {
                ExploreView(models: container.models, settings: container.settings, onPrepare: { model, variant in
                    exploring = false
                    useLocal(model, variant)
                }) { model, variant in
                    exploring = false
                    useLocal(model, variant)
                }
                .navigationTitle(interfaceText("发现更多本地模型"))
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(interfaceText("完成")) { exploring = false } } }
            }
            #if os(macOS)
            .frame(minWidth: 650, minHeight: 600)
            #endif
        }
    }

    private var unifiedLocalPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            #if os(iOS)
            Text(interfaceText("Qwen3.6 / Qwen3.8 · iPhone 本机推理")).scaledFont(.headline)
            Text(interfaceText("Qwen3.6 选择 UD-Q2_K_XL.gguf；Qwen3.8 选择包含两片 Q2_0 GGUF 和 hc-Q5_0.gguf 的文件夹。也可导入已有 FTW。"))
                .foregroundStyle(Theme.textSecondary)
            if let staged = stagedPhoneFTW {
                Button(interfaceText("导入 Mac 传入的 FTW"), systemImage: "iphone.and.arrow.forward") {
                    perform(interfaceText("正在导入 FTW…")) {
                        let directory = try await Task.detached(priority: .utility) {
                            if staged.lastPathComponent == QwenFlashTransferStage.incomingDirectory {
                                return try QwenFlashTransferStage.promote(in: staged.deletingLastPathComponent())
                            }
                            return staged
                        }.value
                        try Task.checkCancellation()
                        try await container.models.importFlashFTW(directory)
                    }
                }
            }
            Button(interfaceText("选择模型权重…"), systemImage: "folder.badge.plus") { importing = true }
                .accessibilityIdentifier("dapa.setup.import")
            #endif
            ForEach(container.models.presentedModels) { model in
                ForEach(model.variants.filter {
                    container.allowsNewLocalSelection($0, phoneCompute: phoneComputeOnly)
                        && container.models.isInstalled($0)
                }) { variant in
                    HStack {
                        Text(ModelDisplayLabel.local(model, variant: variant))
                        Spacer()
                        if container.models.isChatReady(variant) {
                            Button(phoneComputeOnly ? interfaceText("用于个人助理") : interfaceText("载入并开始")) { useLocal(model, variant) }
                        } else {
                            Button(interfaceText("验证本机推理")) {
                                perform(interfaceText("正在验证本机推理…")) { try await container.models.qualifyFlashModel(variant) }
                            }
                        }
                    }
                }
            }
            if !phoneComputeOnly {
                Button(interfaceText("查看 Mac LUMI 模型与推荐下载")) {
                    onReady()
                    container.navigationRequest = .models
                }
            }
        }
        .padding(22).background(Theme.surface, in: RoundedRectangle(cornerRadius: 16))
    }

    private var stagedPhoneFTW: URL? {
        guard container.models.hasFlashFTWRuntime,
              let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let directory = documents.appendingPathComponent(QwenFlashCheckpoint.ftwDirectory, isDirectory: true)
        if hasCompletePhoneFTW(directory) {
            return containsLocalWeights(at: directory) ? nil : directory
        }
        let incoming = documents.appendingPathComponent(QwenFlashTransferStage.incomingDirectory, isDirectory: true)
        return FileManager.default.fileExists(atPath: incoming.appendingPathComponent(QwenFlashTransferStage.receiptFile).path)
            && hasCompletePhoneFTW(incoming) ? incoming : nil
    }

    private func hasCompletePhoneFTW(_ directory: URL) -> Bool {
        QwenFlashCheckpoint.installationStamp(in: directory, firstFile: QwenFlashCheckpoint.ftwManifest) != nil
    }

    private func containsLocalWeights(at directory: URL) -> Bool {
        container.models.localLibrary.models.contains {
            $0.defaultVariantValue.source.localDirectory?.standardizedFileURL == directory.standardizedFileURL
        }
    }

    private func sourceButton(_ title: String, detail: String, icon: String, isCloud: Bool) -> some View {
        Button {
            cloud = isCloud; error = nil
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: icon).scaledFont(.title2)
                Text(title).scaledFont(.headline)
                Text(detail).scaledFont(.caption).foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, minHeight: 90, alignment: .leading).padding(18)
            .background(cloud == isCloud ? Theme.accent.opacity(0.08) : Theme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(cloud == isCloud ? Theme.accent : Theme.hairline, lineWidth: 1.5))
        }.buttonStyle(.plain).disabled(busy).accessibilityIdentifier(isCloud ? "dapa.setup.cloud" : "dapa.setup.local")
    }

    private var localPanel: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text(interfaceText("已经下载过模型？")).scaledFont(.headline)
                Text(interfaceText("选择 GGUF 文件或完整的 MLX 模型文件夹，直接读取原路径，不再下载或复制一份。"))
                    .scaledFont(.callout).foregroundStyle(Theme.textSecondary)
                Button { importing = true } label: { Label(interfaceText("选择已有权重…"), systemImage: "folder.badge.plus") }
                    .buttonStyle(.bordered).controlSize(.large).accessibilityIdentifier("dapa.setup.import")
            }
            if !container.models.localLibrary.models.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text(interfaceText("已添加的本地模型")).scaledFont(.headline)
                    let library = container.models.localLibrary
                    let imported = ModelDisplayLabel.preferredLocalChoices(
                        library.presentedModels.map { ($0, $0.defaultVariantValue) },
                        isReady: library.isAccessible
                    )
                    ForEach(imported, id: \.1.id) { model, variant in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(ModelDisplayLabel.local(model, variant: variant)).lineLimit(2)
                                if container.models.localLibrary.unavailableIDs.contains(model.id) {
                                    Text(interfaceText("原路径不可用，请重新选择权重"))
                                        .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                                }
                            }
                            Spacer()
                            Button(phoneComputeOnly ? interfaceText("用于个人助理") : interfaceText("载入并开始")) { useLocal(model, variant) }
                                .disabled(!container.models.localLibrary.isAccessible(variant))
                            Button(interfaceText("移除引用"), role: .destructive) {
                                perform(interfaceText("正在移除模型引用…")) {
                                    try await container.models.removeImportedReference(variant)
                                }
                            }
                        }
                    }
                    Text(interfaceText("移除引用不会删除你原来的权重文件。")).scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                }
            }
            Divider()
            Text(interfaceText("还没有模型？选一个，一键准备好。")).scaledFont(.headline)
            Picker(interfaceText("模型系列"), selection: $family) {
                Text(interfaceText("全部系列")).tag("all")
                ForEach(LLMFamily.allCases.filter { item in container.models.catalog.contains(where: { $0.family == item }) }, id: \.self) {
                    Text($0.displayName).tag($0.rawValue)
                }
            }.onChange(of: family) { _, _ in selectedModelID = catalog.first?.id ?? ""; selectedVariantID = "" }
            TextField(interfaceText("搜索模型或发布者"), text: $modelQuery)
                .textFieldStyle(.roundedBorder)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 10)], spacing: 10) {
                ForEach(matchingModels) { model in
                    let chosen = selectedModel?.id == model.id
                    let recommended = model.id == container.models.recommendedModel.id
                    let variant = AppSettings.preferredVariant(for: model, device: container.models.device,
                        preference: container.settings.enginePreference, context: container.settings.contextLength)
                    Button {
                        selectedModelID = model.id; selectedVariantID = variant.id
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(ModelDisplayLabel.local(model, variant: variant)).scaledFont(.headline)
                                Spacer(minLength: 2)
                                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(chosen ? Theme.accent : Theme.textTertiary)
                            }
                            Text(model.publisher).scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                            HStack {
                                Text(variant.isSystemProvided ? interfaceText("系统内置") : Format.bytes(variant.totalOnDiskBytes))
                                Spacer()
                                if recommended { Text(interfaceText("适合此设备")).foregroundStyle(Theme.accent) }
                            }.scaledFont(.caption)
                        }
                        .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading).padding(14)
                        .background(chosen ? Theme.accentSoft : Theme.bg, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(chosen ? Theme.accent : Theme.hairline))
                    }.buttonStyle(.plain).accessibilityAddTraits(chosen ? [.isSelected] : [])
                }
            }
            if matchingModels.isEmpty { Text(interfaceText("没有找到对应模型，试试“发现更多模型”。")).foregroundStyle(Theme.textSecondary) }
            if let model = selectedModel, let variant = selectedVariant {
                Label(interfaceText("已选择 \(ModelDisplayLabel.local(model, variant: variant))"), systemImage: "checkmark.circle.fill")
                    .scaledFont(.headline).foregroundStyle(Theme.accent)
                DisclosureGroup(interfaceText("其他版本"), isExpanded: $advancedLocal) {
                    Picker(interfaceText("版本"), selection: Binding(get: { selectedVariant?.id ?? "" }, set: { selectedVariantID = $0 })) {
                        ForEach(model.variants) { option in
                            let title = ModelDisplayLabel.local(model, variant: option)
                            Text("\(title) · \(Format.bytes(option.totalOnDiskBytes))").tag(option.id)
                        }
                    }
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220))], alignment: .leading) {
                    Button {
                        useLocal(model, variant)
                    } label: {
                        Label(container.models.isInstalled(variant)
                              ? (phoneComputeOnly ? interfaceText("用于个人助理") : interfaceText("载入并开始使用"))
                              : interfaceText("下载并载入"), systemImage: "arrow.down.circle.fill")
                    }.buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("dapa.setup.download")
                    Button(interfaceText("发现更多模型")) { exploring = true }.buttonStyle(.bordered)
                }
                Text(interfaceText("权重大小 \(Format.bytes(variant.totalOnDiskBytes))。推理还需要额外内存；首次可选择较小模型。下载可暂停、继续，完成后自动载入。"))
                    .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
            }
        }.padding(22).background(Theme.surface, in: RoundedRectangle(cornerRadius: 16))
    }

    private var cloudPanel: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(interfaceText("连接你自己的云模型")).scaledFont(.headline)
            if !container.settings.onlineServices.isEmpty {
                ForEach(container.settings.onlineServices) { service in
                    Button(interfaceText("使用已保存的 \(service.name) · \(service.modelID ?? "未选择模型")")) {
                        perform(interfaceText("正在切换到云模型…")) {
                            try await container.useCloudModelForSetup(service, apiKey: nil)
                            onReady()
                        }
                    }.disabled((service.modelID ?? "").isEmpty)
                }
                Divider()
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 10)], spacing: 10) {
                ForEach(CloudProviderPreset.allCases) { preset in
                    Button { provider = preset } label: {
                        HStack {
                            Text(preset.name).scaledFont(.subheadline, weight: .medium)
                            Spacer(minLength: 0)
                            if provider == preset { Image(systemName: "checkmark.circle.fill") }
                        }.frame(maxWidth: .infinity, minHeight: 34, alignment: .leading).padding(12)
                            .background(provider == preset ? Theme.accentSoft : Theme.bg, in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(provider == preset ? Theme.accent : Theme.hairline))
                    }.buttonStyle(.plain).accessibilityAddTraits(provider == preset ? [.isSelected] : [])
                }
            }.accessibilityIdentifier("dapa.setup.provider")
            .onChange(of: provider) { _, value in
                baseURL = value.baseURL; protocolStyle = value.apiProtocol; credential = ""
                cloudModel = ""; remoteModels = []; manualCloudModel = false; advancedCloud = false
                error = nil; serviceID = UUID().uuidString
            }
            SecureField(interfaceText("粘贴该服务商的 API 密钥"), text: $credential).textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("dapa.setup.api-key")
            if provider == .claude {
                Text(interfaceText("请使用 Claude Console 中属于具体工作区的 API 密钥。")).scaledFont(.caption).foregroundStyle(Theme.textSecondary)
            }
            if provider == .custom {
                endpointFields
            } else {
                DisclosureGroup(interfaceText("高级：专属地址或接口设置"), isExpanded: $advancedCloud) { endpointFields }
            }
            Text(interfaceText("连接目标：\(URL(string: baseURL)?.host ?? "请填写服务地址")")).scaledFont(.caption).foregroundStyle(Theme.textSecondary)
            Button(interfaceText("连接并获取模型")) {
                perform(interfaceText("正在获取账号可用的模型…")) {
                    let ids = try await CloudModelDiscovery.models(baseURL: baseURL, apiKey: credential)
                    remoteModels = ids
                    cloudModel = provider.defaultChatModel(in: ids) ?? ""
                }
            }.buttonStyle(.bordered).disabled(credential.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if !remoteModels.isEmpty {
                Picker(interfaceText("可用模型"), selection: $cloudModel) {
                    if !remoteModels.contains(cloudModel) { Text(cloudModel.isEmpty ? interfaceText("请选择模型") : interfaceText("手动填写的模型")).tag(cloudModel) }
                    ForEach(remoteModels, id: \.self) { Text($0).tag($0) }
                }
            }
            DisclosureGroup(interfaceText("手动填写模型 ID"), isExpanded: $manualCloudModel) {
                TextField(interfaceText("服务商提供的模型 ID"), text: $cloudModel).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("dapa.setup.cloud-model")
            }
            if !cloudModel.isEmpty {
                Label(interfaceText("将使用 \(cloudModel)"), systemImage: "checkmark.circle.fill")
                    .scaledFont(.callout).foregroundStyle(Theme.accent)
            }
            Button(interfaceText("使用这个云模型")) {
                perform(interfaceText("正在保存模型配置…")) {
                    guard let normalized = OpenAIServiceConfiguration.normalizedBaseURL(baseURL) else { throw CloudModelSetupError(message: interfaceText("服务地址无效。")) }
                    let service = OnlineService(id: serviceID, name: provider.name, baseURL: normalized,
                        modelID: cloudModel.trimmingCharacters(in: .whitespacesAndNewlines), apiProtocol: protocolStyle)
                    try await container.useCloudModelForSetup(service, apiKey: credential)
                    credential = ""
                    onReady()
                }
            }.buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(credential.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || cloudModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("dapa.setup.use-cloud")
            Text(interfaceText("密钥仅保存在设备钥匙串。云端对话会发送给选定服务商；API 用量由该服务商计费。订阅聊天产品不一定包含 API 额度。"))
                .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
        }.padding(22).background(Theme.surface, in: RoundedRectangle(cornerRadius: 16))
    }

    private var endpointFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(interfaceText("HTTPS API 地址"), text: $baseURL).textFieldStyle(.roundedBorder)
            Picker(interfaceText("接口格式"), selection: $protocolStyle) {
                Text("OpenAI Responses").tag(OnlineAPIProtocol.responses)
                Text("OpenAI Chat Completions").tag(OnlineAPIProtocol.chatCompletions)
            }
            Text(interfaceText("通常无需修改。专属网关、不同区域或订阅套餐，请使用服务商提供的 API 地址。"))
                .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
        }.padding(.vertical, 8)
    }

    private func useLocal(_ model: LLMModel, _ variant: LLMVariant) {
        pendingVariant = variant
        perform(container.models.isInstalled(variant) ? interfaceText("正在载入模型…") : interfaceText("正在下载，完成后自动载入…")) {
            try await prepareLocalModel(model, variant)
            onReady()
        }
    }

    private func prepareLocalModel(_ model: LLMModel, _ variant: LLMVariant) async throws {
        if phoneComputeOnly {
            try await container.preparePhoneComputeModel(model, variant: variant)
        } else {
            try await container.useLocalModelForSetup(model, variant: variant)
        }
    }

    private func perform(_ message: String, action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        error = nil; status = message; busy = true
        operation = Task { @MainActor in
            defer { busy = false; operation = nil; pendingVariant = nil }
            do { try await action() }
            catch is CancellationError { status = interfaceText("已取消；已下载的内容会保留。") }
            catch { self.error = error.localizedDescription }
        }
    }
}
