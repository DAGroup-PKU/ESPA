// SPDX-License-Identifier: MIT
#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import LLMCore
import AppUI
import AppRuntime

struct ModelManagementView: View {
    let container: AppContainer
    @State private var importing = false
    @State private var importingFlash = false
    @State private var exploring = false
    @State private var pendingDelete: LLMVariant?
    @State private var error: String?
    @State private var query = ""
    @State private var recommendations: [NativeModelDownloadResponse.Recommendation]?
    @State private var downloadJob: NativeModelDownloadResponse.Job?
    @State private var startingDownload = false
    @State private var catalogError: String?
    @State private var registryWarning: String?
    @State private var supportsSourceAPI = false
    @State private var runtimeNotice: String?
    @State private var checkingRunners = false
    @State private var catalogRefresh = 0
    @State private var showingAPIConfiguration = false
    private var models: ModelManager { container.models }
    private var workspace: NativeChatWorkspace { container.nativeWorkspace }
    private var currentCatalog: Bool { container.settings.unifiedSetup }

    var body: some View {
        modelList
        .sheet(isPresented: $showingAPIConfiguration) {
            NavigationStack {
                OnlineServicesView(settings: container.settings, store: container.openAICredentials,
                                   configurationOnly: container.settings.usesMacLumiForLocalChat)
            }
        }
        .task(id: ModelCatalogScope(workspace: workspace.manageModelDownloads == nil ? nil : workspace.workspaceID,
                                   revision: catalogRefresh)) {
            await refreshDownloads()
        }
        .sheet(isPresented: $exploring) {
            NavigationStack {
                ExploreView(models: models, settings: container.settings, onPrepare: { model, variant in
                    models.adopt(model)
                    models.download(variant)
                    exploring = false
                }) { _, _ in exploring = false }
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(interfaceText("完成")) { exploring = false } } }
            }
        }
        .confirmationDialog(interfaceText("移除模型？"), isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            presenting: pendingDelete) { variant in
            Button(variant.source.localDirectory == nil ? interfaceText("删除权重") : interfaceText("移除导入记录"), role: .destructive) { models.delete(variant) }
            Button(interfaceText("取消"), role: .cancel) {}
        }
        .alert(interfaceText("模型管理"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button(interfaceText("好")) { error = nil }
        } message: { Text(error ?? "") }
    }

    private var modelList: some View {
        List {
            LumiRAMSettings()
            if currentCatalog {
                if !container.settings.localOnly { phoneAPICatalog }
                lumiCatalog
                if workspace.manageModelDownloads != nil { recommendedDownloads }
                Section(interfaceText("本机已有模型")) {
                    LabeledContent(interfaceText("本机模型文件大小"), value: Format.bytes(models.installedBytes))
                    if let transferred = models.transferredQwen36 {
                        Button(interfaceText("使用已传入的 Qwen3.6 GGUF")) {
                            Task {
                                importingFlash = true
                                defer { importingFlash = false }
                                do { try await models.importPhoneQwen(transferred) }
                                catch { self.error = error.localizedDescription }
                            }
                        }.disabled(importingFlash)
                    }
                    Button(interfaceText("导入本机模型权重…"), systemImage: "folder.badge.plus") { importing = true }
                        .disabled(importingFlash)
                        .accessibilityIdentifier("dapa.models.import-ftw-directory")
                    importStagedFlash
                    localRows(installedOnly: true)
                }
            } else {
                Section {
                    LabeledContent(interfaceText("本机模型文件大小"), value: Format.bytes(models.installedBytes))
                    Button(interfaceText("导入权重"), systemImage: "folder.badge.plus") { importing = true }
                    importStagedFlash
                    Button(interfaceText("发现更多模型"), systemImage: "magnifyingglass") { exploring = true }
                }
                localRows(installedOnly: false)
            }
        }
        .searchable(text: $query, prompt: interfaceText("搜索模型"))
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [.folder, UTType(filenameExtension: "gguf") ?? .data]) { result in
            do {
                let url = try result.get()
                Task {
                    do {
                        if currentCatalog {
                            importingFlash = true
                            defer { importingFlash = false }
                            try await models.importPhoneQwen(url)
                        } else {
                            _ = try await models.localLibrary.add(url)
                            models.refreshInstalled()
                        }
                    } catch { self.error = error.localizedDescription }
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    @ViewBuilder private var importStagedFlash: some View {
        if let directory = models.stagedPhoneFTW {
            Button(importingFlash ? interfaceText("正在导入…") : interfaceText("导入 Mac 传入的 Qwen3.8")) {
                importingFlash = true
                Task {
                    defer { importingFlash = false }
                    do {
                        try await models.importStagedPhoneFTW(directory)
                    } catch { self.error = error.localizedDescription }
                }
            }
            .disabled(importingFlash)
            .accessibilityIdentifier("dapa.models.import-transferred-ftw")
        }
    }

    private struct ModelCatalogScope: Equatable {
        let workspace: String?
        let revision: Int
    }

    private var recommendedDownloads: some View {
        Section {
            if let job = downloadJob { modelJobRow(job) }
            if let catalogError {
                Text(catalogError).foregroundStyle(.secondary)
                Button(interfaceText("刷新推荐")) { catalogRefresh += 1 }
            } else if recommendations == nil && downloadJob == nil {
                ProgressView()
            }
            if recommendations?.isEmpty == true {
                Text(interfaceText("暂无可下载的推荐模型。")).foregroundStyle(.secondary)
            }
            ForEach((recommendations ?? []).filter { matches($0.name) }) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(ModelDisplayLabel.formatted(item.name, id: item.id))
                        Text("\(item.description) · \(Format.bytes(item.approxBytes))")
                            .scaledFont(.caption).foregroundStyle(.secondary)
                        if let issue = item.issue {
                            Text(issue).scaledFont(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if item.installed {
                        Text(interfaceText("已登记")).scaledFont(.caption).foregroundStyle(.secondary)
                    } else {
                        Button(interfaceText("下载并准备")) { Task { await download(item) } }
                            .buttonStyle(.bordered)
                            .disabled(!supportsSourceAPI || item.issue != nil || modelJobActive)
                            .accessibilityIdentifier("dapa.models.download." + item.id)
                    }
                }
            }
        } header: {
            Text(interfaceText("推荐下载 · Mac LUMI"))
        } footer: {
            Text(interfaceText("下载并校验发布者的原始权重。首次对话时按需加载。"))
        }
    }

    private func modelJobRow(_ job: NativeModelDownloadResponse.Job) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(job.message)
            if job.active {
                if job.total > 0 {
                    ProgressView(value: Double(min(max(job.completed, 0), job.total)), total: Double(job.total))
                        .accessibilityLabel(interfaceText("模型下载和准备进度"))
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel(interfaceText("正在准备模型"))
                }
            }
        }
        .foregroundStyle(job.status == "failed" ? Theme.danger : Theme.textSecondary)
        .accessibilityIdentifier("dapa.models.preparation-status")
    }

    private var modelJobActive: Bool {
        startingDownload || downloadJob?.active == true
    }

    private func refreshDownloads() async {
        guard let manage = workspace.manageModelDownloads else {
            recommendations = nil
            downloadJob = nil
            catalogError = nil
            registryWarning = nil
            supportsSourceAPI = false
            runtimeNotice = nil
            checkingRunners = false
            return
        }
        let scope = workspace.workspaceID
        do {
            var finished = downloadJob?.active == false ? downloadJob : nil
            repeat {
                if workspace.supportsModelJobLookup, let pending = downloadJob, pending.active {
                    let result = try await manage(.job(pending.id))
                    try Task.checkCancellation()
                    guard workspace.workspaceID == scope, downloadJob?.id == pending.id else { return }
                    guard let job = result.job, job.id == pending.id else {
                        catalogError = interfaceText("模型任务回执不匹配，请刷新。")
                        return
                    }
                    downloadJob = job
                    if job.active {
                        try await Task.sleep(for: .seconds(2))
                        continue
                    }
                    finished = job
                }
                let reply = try await manage(.catalog)
                try Task.checkCancellation()
                guard workspace.workspaceID == scope else { return }
                guard let models = reply.models else {
                    catalogError = interfaceText("Mac 未返回模型推荐。")
                    return
                }
                recommendations = models.filter { NativeHostModel.supportsLocalFormat($0.format) }
                supportsSourceAPI = workspace.supportsOriginalModelSources && reply.sourceAPI == 1
                catalogError = supportsSourceAPI ? nil : interfaceText("请更新 Mac 宿主和模型管理器，以原格式导入或下载权重。")
                if reply.runtimeAPI != 1 {
                    runtimeNotice = "当前管理器不支持详细推理进度。请更新 Mac 模型管理器。"
                } else if !workspace.supportsModelRuntimeProgress {
                    runtimeNotice = "当前宿主未启用推理进度。请更新或重新连接 Mac 宿主。"
                } else {
                    runtimeNotice = nil
                }
                registryWarning = reply.registryWarning
                checkingRunners = reply.checksPending == true
                if !startingDownload { downloadJob = reply.visibleJob(following: downloadJob) ?? finished }
                guard checkingRunners || startingDownload || downloadJob?.active == true else { return }
                try await Task.sleep(for: .seconds(2))
            } while !Task.isCancelled
        } catch {
            if !Task.isCancelled && workspace.workspaceID == scope {
                catalogError = error.localizedDescription
                supportsSourceAPI = false
                if downloadJob?.active == true { downloadJob = nil }
            }
        }
    }

    private func download(_ item: NativeModelDownloadResponse.Recommendation) async {
        guard let manage = workspace.manageModelDownloads, !modelJobActive else { return }
        let scope = workspace.workspaceID
        startingDownload = true
        defer { startingDownload = false }
        do {
            let reply = try await manage(.download(item.id))
            guard workspace.workspaceID == scope else { return }
            guard let job = reply.job, job.model == item.id else {
                catalogError = interfaceText("Mac 未确认下载请求。")
                return
            }
            downloadJob = job
            catalogRefresh += 1
        } catch {
            if workspace.workspaceID == scope { catalogError = error.localizedDescription }
        }
    }

    private var verifiedModels: [NativeHostModel] { workspace.models.filter(\.hasVerifiedLocalWeights) }

    private var phoneAPICatalog: some View {
        Section {
            if container.settings.onlineServices.isEmpty {
                Text(interfaceText("尚未配置联网 API 模型接口。")).foregroundStyle(.secondary)
            }
            ForEach(container.settings.onlineServices.filter { matches($0.name) || matches($0.modelID ?? "") }) { service in
                let isActive = !container.chat.usesHost && container.chat.onlineServiceID == service.id
                let canActivate = service.modelID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    && OpenAIServiceConfiguration.normalizedBaseURL(service.baseURL) != nil
                HStack(spacing: Theme.Space.md) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(service.name).foregroundStyle(.primary)
                        Text(service.summary).scaledFont(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    if isActive {
                        Label(interfaceText("当前使用"), systemImage: "checkmark").scaledFont(.caption).foregroundStyle(.secondary)
                    } else if canActivate {
                        Button(interfaceText("用于聊天")) {
                            guard let key = try? container.openAICredentials.loadAPIKey(serviceID: service.id), !key.isEmpty else {
                                container.chat.showToast(Toast(interfaceText("无法读取此服务的 API 密钥。请在 API 模型接口中检查密钥。"),
                                                               kind: .warning, autoDismiss: 6))
                                return
                            }
                            if container.chat.activateOnlineService(service) {
                                Task { await container.models.deactivate() }
                                container.navigationRequest = .chat
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(container.chat.isStreaming)
                    }
                }
            }
            Button(interfaceText("管理 API 模型接口…"), systemImage: "network") { showingAPIConfiguration = true }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("dapa.models.api.configure")
        } header: {
            Text(interfaceText("联网 API 模型"))
        } footer: {
            Text(interfaceText("支持 OpenAI Responses 与 Chat Completions 兼容接口。密钥仅保存在本机钥匙串。"))
        }
    }

    private var lumiCatalog: some View {
        Section(interfaceText("本地推理 · Mac LUMI")) {
            if !workspace.online {
                Label(interfaceText("连接 Mac 后查看已准备的 LUMI 模型。"), systemImage: "desktopcomputer")
                    .foregroundStyle(.secondary)
            } else if verifiedModels.isEmpty {
                Text(interfaceText("此 Mac 暂无可载入的 LUMI 模型。")).foregroundStyle(.secondary)
            }
            ForEach(verifiedModels.filter { matches($0.name) }) { model in
                Button {
                    useHostModel(model)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.displayLabel).foregroundStyle(.primary)
                            Text(model.catalogDetail).scaledFont(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.id == container.chat.activeConversation?.hostModel?.id {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                .disabled(container.chat.isStreaming)
            }
            ForEach((workspace.models.filter { !$0.hasVerifiedLocalWeights } + workspace.unavailableModels)
                .filter { matches($0.name) }) { model in
                    LabeledContent(model.displayLabel, value: model.catalogDetail).foregroundStyle(.secondary)
                }
        }
        .accessibilityIdentifier("dapa.models.lumi-catalog")
    }

    private func useHostModel(_ model: NativeHostModel) {
        if model.ordinaryMacChatOnly == true && container.chat.activeConversation?.botID != nil {
            guard container.chat.canSelectHostModel(model, inOrdinaryChat: true),
                  container.chat.newConversation() != nil else { return }
        }
        if container.chat.selectHostModel(model) {
            container.navigationRequest = .chat
        }
    }

    @ViewBuilder private func localRows(installedOnly: Bool) -> some View {
        let candidates = models.presentedModels.flatMap { model in
            model.variants.filter { !installedOnly || models.isInstalled($0) || models.isDownloading($0) }
                .map { (model, $0) }
        }
        let choices = ModelDisplayLabel.preferredLocalChoices(candidates, isReady: models.isChatReady)
        ForEach(choices.filter { matches($0.0.displayName) || matches(ModelDisplayLabel.local($0.0, variant: $0.1)) },
                id: \.1.id) { model, variant in
            row(variant, title: ModelDisplayLabel.local(model, variant: variant))
        }
    }

    private func matches(_ name: String) -> Bool { query.isEmpty || name.localizedCaseInsensitiveContains(query) }

    private func row(_ variant: LLMVariant, title: String? = nil) -> some View {
        HStack {
            VStack(alignment: .leading) {
                if let title { Text(title) }
                if let detail = ModelDisplayLabel.expertDetail(variant) {
                    Text(detail).scaledFont(.caption).foregroundStyle(.secondary)
                }
                if let download = models.downloadState(variant), !models.isInstalled(variant) {
                    ProgressView(value: download.fraction)
                    if let detail = download.error ?? download.meter.compactDetail { Text(detail).scaledFont(.caption) }
                } else if !variant.isSystemProvided {
                    Text(Format.bytes(variant.totalOnDiskBytes)).scaledFont(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if variant.isSystemProvided {
                Text(models.isInstalled(variant) ? interfaceText("可用") : interfaceText("不可用")).scaledFont(.caption)
            } else if models.isInstalled(variant) {
                switch models.installedAction(for: variant) {
                case .verifyFlash:
                    Button(models.flashQualificationProgress ?? interfaceText("验证本机推理")) {
                        Task {
                            do { try await models.qualifyFlashModel(variant) }
                            catch { self.error = error.localizedDescription }
                        }
                    }
                    .disabled(models.flashQualificationProgress != nil || container.chat.isStreaming)
                case .unavailable:
                    Text(interfaceText("本机推理不可用")).scaledFont(.caption)
                case .load:
                    EmptyView()
                }
                Button(interfaceText("移除"), systemImage: "trash") { pendingDelete = variant }.labelStyle(.iconOnly)
            } else if models.isDownloading(variant) {
                Button(interfaceText("暂停")) { models.pauseDownload(variant) }
            } else {
                Button(models.downloadState(variant) == nil ? interfaceText("下载") : interfaceText("继续")) { models.download(variant) }
            }
        }.buttonStyle(.borderless)
    }
}


public struct LumiRAMSettings: View {
    public init() {}
    @AppStorage("lumiRAMPercent") private var percent = 65
    @State private var reading: EngineMemoryReading?
    @State private var saveError: String?
    @State private var expertCacheBytes: UInt64 = 0
    private func size(_ bytes: UInt64) -> String {
        String(format: "%.2f GiB", Double(bytes) / 1_073_741_824)
    }
    public var body: some View {
        let total = ProcessInfo.processInfo.physicalMemory
        let target = total * UInt64(min(80, max(25, percent))) / 100
        Section(interfaceText("本机 LUMI 推理配置")) {
            VStack(alignment: .leading, spacing: 9) {
                LabeledContent(interfaceText("物理内存"), value: size(total))
                LabeledContent(interfaceText("引擎目标 · \(percent)%"), value: size(target))
                Slider(value: Binding(get: { Double(percent) }, set: { percent = Int($0.rounded()) }),
                       in: 25...80, step: 1) { Text(interfaceText("引擎预算比例")) }
                HStack { Text("25%"); Spacer(); Text("80%") }.scaledFont(.caption).foregroundStyle(.secondary)
                if let saveError { Text(saveError).foregroundStyle(.red) }
                if let row = reading {
                    LabeledContent(interfaceText("当前有效预算"), value: size(row.effective(percent)))
                    LabeledContent(interfaceText("ESPA 进程实占（含推理）"), value: size(row.used))
                    let effective = row.effective(percent)
                    ProgressView(value: min(1, Double(row.used) / Double(max(1, effective))))
                    LabeledContent(row.used > effective ? interfaceText("超过当前预算") : interfaceText("可继续分配"),
                        value: size(row.used > effective ? row.used - effective : row.remaining(percent)))
                    if effective < row.target(percent) {
                        Text(interfaceText("当前预算受系统可用内存限制。"))
                            .scaledFont(.caption).foregroundStyle(.secondary)
                    }
                    LabeledContent(interfaceText("Qwen3.8 专家缓存目标"),
                        value: String(format: "%.2f GB", Double(QwenFlashCheckpoint.phoneExpertCacheTargetBytes) / 1e9))
                    if expertCacheBytes > 0 {
                        LabeledContent(interfaceText("Qwen3.8 专家缓存已分配"), value: size(expertCacheBytes))
                    }
                    Text(interfaceText("KV 缓存按需增长。可用 RAM 不足时，专家缓存会缩减。"))
                        .scaledFont(.caption).foregroundStyle(.secondary)
                } else {
                    Text(interfaceText("等待本机推理服务的内存采样…")).scaledFont(.caption)
                }
            }
        }
        .task {
            while !Task.isCancelled {
                reading = MemoryProbe.engineReading()
                expertCacheBytes = QwenFlashCheckpoint.phoneExpertCacheBytes
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}
#endif
