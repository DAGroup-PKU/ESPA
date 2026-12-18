// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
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
    @State private var catalogRefresh = 0
    @State private var showingAPIConfiguration = false
    #if os(macOS)
    @State private var macTab: MacTab = .installed
    @State private var installedMacModels: [NativeModelDownloadResponse.InstalledModel] = []
    @State private var macCheckpoints: [NativeModelDownloadResponse.LocalCheckpoint] = []
    @State private var macTrialModels: [NativeModelTrialResponse.Model] = []
    @State private var macTrialsUnavailable = false
    @State private var importingMacFolder = false
    @State private var selectedMacFolder: URL?
    @State private var preparingMacFolder = false
    @State private var presentedTrial: MacTrialPresentation?

    private struct MacTrialPresentation: Identifiable {
        let modelID: String?
        var id: String { modelID ?? "" }
    }

    private enum MacTab: String, CaseIterable, Identifiable {
        case installed = "已有模型"
        case library = "本地模型库"
        case api = "API 模型接口"

        var id: Self { self }
        var title: String {
            switch self {
            case .installed: interfaceText("已有模型")
            case .library: interfaceText("本地模型库")
            case .api: interfaceText("API 模型接口")
            }
        }
    }
    #endif
    private var models: ModelManager { container.models }
    private var workspace: NativeChatWorkspace { container.nativeWorkspace }
    private var currentCatalog: Bool { container.settings.unifiedSetup }
    #if os(iOS)
    private var legacyQwen36: URL? {
        let file = URL.applicationSupportDirectory.appending(path: "DAPA/Qwen36Pager/Qwen3.6-35B-A3B-UD-Q2_K_XL.gguf")
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }
    #endif
    private var stagedFlashDirectory: URL? {
        #if os(iOS) && !targetEnvironment(simulator)
        guard models.hasFlashFTWRuntime,
              let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let directory = documents.appendingPathComponent(QwenFlashCheckpoint.ftwDirectory, isDirectory: true)
        guard !models.allModels.flatMap(\.variants).contains(where: {
            $0.source.localDirectory?.standardizedFileURL == directory.standardizedFileURL
        }) else { return nil }
        if QwenFlashCheckpoint.installationStamp(in: directory, firstFile: QwenFlashCheckpoint.ftwManifest) != nil {
            return directory
        }
        let pending = documents.appendingPathComponent(QwenFlashTransferStage.incomingDirectory, isDirectory: true)
        guard FileManager.default.fileExists(atPath: pending.appendingPathComponent(QwenFlashTransferStage.receiptFile).path),
              QwenFlashCheckpoint.installationStamp(in: pending, firstFile: QwenFlashCheckpoint.ftwManifest) != nil else { return nil }
        return pending
        #else
        return nil
        #endif
    }

    var body: some View {
        Group {
            #if os(macOS)
            if currentCatalog { macManagement } else { modelList }
            #else
            modelList
            #endif
        }
        #if os(macOS)
        .sheet(item: $presentedTrial) { trial in
            NativeModelTrialView(workspace: workspace, initialModelID: trial.modelID)
        }
        #endif
        .sheet(isPresented: $showingAPIConfiguration) {
            NavigationStack {
                OnlineServicesView(settings: container.settings, store: container.openAICredentials,
                                   configurationOnly: container.settings.usesMacLumiForLocalChat)
            }
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 440)
            #endif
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
            #if os(macOS)
            if workspace.manageModelTrials != nil {
                Button(interfaceText("Mac 模型试跑"), systemImage: "play.circle") { openMacTrial() }
            }
            #endif
            if currentCatalog {
                if !container.settings.localOnly { phoneAPICatalog }
                lumiCatalog
                if workspace.manageModelDownloads != nil { recommendedDownloads }
                Section(interfaceText("本机已有模型")) {
                    LabeledContent(interfaceText("本机模型文件大小"), value: Format.bytes(models.installedBytes))
                    #if os(iOS)
                    if let legacy = legacyQwen36,
                       !models.localLibrary.models.contains(where: { Qwen36GGUF.matches($0.defaultVariantValue)
                           && $0.defaultVariantValue.source.localDirectory?.standardizedFileURL == legacy.deletingLastPathComponent().standardizedFileURL }) {
                        Button(interfaceText("使用已传入的 Qwen3.6 GGUF")) {
                            Task {
                                importingFlash = true
                                defer { importingFlash = false }
                                do { try await models.importPhoneQwen(legacy) }
                                catch { self.error = error.localizedDescription }
                            }
                        }.disabled(importingFlash)
                    }
                    Button(interfaceText("导入本机模型权重…"), systemImage: "folder.badge.plus") { importing = true }
                        .disabled(importingFlash)
                        .accessibilityIdentifier("dapa.models.import-ftw-directory")
                    #endif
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

    #if os(macOS)
    private var macManagement: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Space.lg) {
                Picker(interfaceText("模型管理分类"), selection: $macTab) {
                    ForEach(MacTab.allCases) { tab in Text(tab.title).tag(tab) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 420)
                .accessibilityIdentifier("dapa.models.tabs")
                Spacer(minLength: 0)
                if macTab != .api, workspace.manageModelDownloads != nil || macTrialCatalogScope.workspace != nil {
                    Button(interfaceText("刷新模型"), systemImage: "arrow.clockwise") { catalogRefresh += 1 }
                        .labelStyle(.iconOnly)
                        .help(interfaceText("刷新模型"))
                }
            }
            .padding(Theme.Space.lg)
            Divider()
            List {
                switch macTab {
                case .installed:
                    LumiRAMSettings()
                    macInstalledCatalog
                case .library: macDownloadCatalog
                case .api: macAPICatalog
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
        }
        .background(Theme.bg)
        .searchable(text: $query, prompt: interfaceText("搜索当前分类"))
        .onChange(of: macTab) { _, _ in query = "" }
        .task(id: macTrialCatalogScope) { await refreshMacTrials() }
        .fileImporter(isPresented: $importingMacFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let folder): selectedMacFolder = folder
            case .failure(let error): self.error = error.localizedDescription
            }
        }
        .task(id: selectedMacFolder) {
            guard let folder = selectedMacFolder else { return }
            await prepareMacFolder(folder)
            if selectedMacFolder == folder { selectedMacFolder = nil }
        }
    }

    @ViewBuilder private var macInstalledCatalog: some View {
        Section {
            LabeledContent(interfaceText("已准备模型占用"), value: macInstalledBytes.map(Format.bytes) ?? interfaceText("未报告"))
            if !workspace.online {
                Label(interfaceText("Mac 模型服务暂不可用。"), systemImage: "desktopcomputer").foregroundStyle(.secondary)
            } else if let catalogError {
                Text(catalogError).foregroundStyle(.secondary)
            } else if workspace.manageModelDownloads != nil && recommendations == nil && verifiedModels.isEmpty {
                ProgressView(interfaceText("正在读取已有模型")).controlSize(.small)
            } else if installedMacModels.isEmpty && verifiedModels.isEmpty && !workspace.unavailableModels.contains(where: \.hasVerifiedLocalWeights) {
                Text(interfaceText("此 Mac 暂无已准备的 LUMI 模型。")).foregroundStyle(.secondary)
            }
            ForEach(installedMacModels.filter { matches($0.name) }) { item in
                let route = verifiedModels.first { $0.id == item.chatModelID }
                macInstalledModelRow(route?.displayLabel ?? ModelDisplayLabel.formatted(item.name, id: item.id),
                                     modelID: item.chatModelID, detail: macInstalledDetail(item, route: route), route: route)
            }
            ForEach(verifiedModels.filter { model in
                matches(model.name) && !installedMacModels.contains { $0.chatModelID == model.id }
            }) { model in
                macInstalledModelRow(model.displayLabel, modelID: model.id, detail: model.catalogDetail, route: model)
            }
            ForEach(workspace.unavailableModels.filter { model in
                model.hasVerifiedLocalWeights && matches(model.name) && !installedMacModels.contains { $0.chatModelID == model.id }
            }) { model in
                macInstalledModelRow(model.displayLabel, modelID: model.id, detail: model.catalogDetail, route: nil)
            }
        } header: {
            Text("Mac · LUMI")
        } footer: {
            Text(interfaceText("新聊天沿用最近选用的 Mac LUMI 模型。已准备的权重会在聊天时按需载入。"))
        }

        AcceleratedModelsSection(readyIDs: Set(verifiedModels.map(\.id)).union(installedMacModels.map(\.chatModelID)), query: query)

        if workspace.online {
            macAdditionalInventory
        }

        Section(interfaceText("导入模型")) {
            Button(interfaceText("选择模型文件夹…"), systemImage: "folder.badge.plus") { importingMacFolder = true }
                .buttonStyle(.bordered)
                .disabled(!workspace.supportsModelFolderImport || workspace.manageModelDownloads == nil || macModelJobActive)
                .accessibilityIdentifier("dapa.models.import-mac-directory")
            VStack(alignment: .leading, spacing: 4) {
                Text(interfaceText("文件夹建议用模型名称命名。支持 GGUF / SafeTensors（含 `config.json` 与 `tokenizer.json`）或已有 LUMI 模型目录。"))
            }
            .scaledFont(.callout).foregroundStyle(.secondary)
            if !workspace.supportsModelFolderImport && workspace.online {
                Text(interfaceText("此版本的 Mac 模型服务暂不支持文件夹导入。"))
                    .scaledFont(.callout).foregroundStyle(.secondary)
            }
            if let job = downloadJob { modelJobRow(job) }
            if preparingMacFolder { ProgressView(interfaceText("正在提交文件夹")).controlSize(.small) }
        }
    }

    @ViewBuilder private var macAdditionalInventory: some View {
        let chatModelIDs = Set(verifiedModels.filter {
            container.chat.canSelectHostModel($0, inOrdinaryChat: true)
        }.map(\.id))
        let trials = macTrialModels.filter { matches($0.name) && !chatModelIDs.contains("lumi-managed:" + $0.id) }
        if !trials.isEmpty || macTrialsUnavailable {
            Section(interfaceText("本机试跑")) {
                ForEach(trials) { model in
                    HStack(spacing: Theme.Space.md) {
                        macInventoryLabel(model.displayLabel, detail: interfaceText("短推理测试"), icon: "play.circle")
                        Spacer()
                        Button(interfaceText("试跑…")) { openMacTrial(model.id) }
                            .buttonStyle(.bordered)
                            .accessibilityLabel(interfaceText("试跑 ") + model.displayLabel)
                            .accessibilityIdentifier("dapa.models.trial." + model.id)
                    }
                }
                if macTrialsUnavailable {
                    Text(interfaceText("暂时无法读取试跑列表。")).foregroundStyle(.secondary)
                }
            }
        }

        let checkpoints = macCheckpoints.filter { matches($0.name) }
        if !checkpoints.isEmpty {
            Section(interfaceText("本机原始权重")) {
                ForEach(checkpoints) { checkpoint in
                    macInventoryLabel(ModelDisplayLabel.formatted(checkpoint.name), detail: [Format.bytes(checkpoint.sizeBytes), checkpoint.reason].joined(separator: " · "),
                                      icon: "externaldrive")
                        .accessibilityIdentifier("dapa.models.checkpoint." + checkpoint.id)
                }
            }
        }
    }

    private func macInventoryLabel(_ name: String, detail: String, icon: String) -> some View {
        HStack(spacing: Theme.Space.md) {
            Image(systemName: icon).foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).scaledFont(.body, weight: .medium)
                Text(detail).scaledFont(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var macTrialCatalogScope: ModelCatalogScope {
        ModelCatalogScope(workspace: macTab == .installed && workspace.online && workspace.manageModelTrials != nil
                          ? workspace.workspaceID : nil, revision: catalogRefresh)
    }

    private func refreshMacTrials() async {
        let scope = macTrialCatalogScope
        guard let id = scope.workspace, let manage = workspace.manageModelTrials else {
            macTrialModels = []
            macTrialsUnavailable = false
            return
        }
        do {
            let response = try await manage(.catalog)
            try Task.checkCancellation()
            guard scope == macTrialCatalogScope, workspace.workspaceID == id else { return }
            macTrialModels = (response.models ?? []).filter(\.canRunOnMac)
            macTrialsUnavailable = false
        } catch {
            guard !Task.isCancelled, scope == macTrialCatalogScope else { return }
            macTrialModels = []
            macTrialsUnavailable = true
        }
    }

    private func openMacTrial(_ id: String? = nil) {
        presentedTrial = MacTrialPresentation(modelID: id)
    }

    private var macInstalledBytes: Int64? {
        guard !installedMacModels.isEmpty else { return nil }
        return installedMacModels.reduce(0) { total, item in
            let (sum, overflow) = total.addingReportingOverflow(item.sizeBytes)
            return overflow ? Int64.max : sum
        }
    }

    private func macInstalledDetail(_ item: NativeModelDownloadResponse.InstalledModel, route: NativeHostModel?) -> String {
        var labels = [route?.catalogDetail ?? (item.availability == "loaded" ? interfaceText("已载入") : interfaceText("就绪"))]
        if item.sizeBytes > 0 { labels.append(Format.bytes(item.sizeBytes)) }
        return labels.joined(separator: " · ")
    }

    private func macInstalledModelRow(_ title: String, modelID: String, detail: String, route: NativeHostModel?) -> some View {
        HStack(spacing: Theme.Space.md) {
            Image(systemName: "cpu").foregroundStyle(Theme.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: Theme.Space.sm) {
                    Text(title).scaledFont(.body, weight: .medium)
                    if container.settings.preferredMacLumiModelID == modelID {
                        Text(interfaceText("新聊天默认")).scaledFont(.caption, weight: .semibold)
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Theme.accentSoft, in: Capsule())
                            .fixedSize()
                            .accessibilityIdentifier("dapa.models.chat-default")
                    }
                }
                Text(detail).scaledFont(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let route, container.chat.canSelectHostModel(route, inOrdinaryChat: route.ordinaryMacChatOnly == true) {
                if container.chat.activeConversation?.hostModel?.id == route.id {
                    Label(interfaceText("当前对话"), systemImage: "checkmark").scaledFont(.caption).foregroundStyle(.secondary)
                } else {
                    Button(interfaceText("用于聊天")) { useHostModel(route) }
                        .buttonStyle(.bordered)
                        .disabled(container.chat.isStreaming || !workspace.online)
                        .accessibilityIdentifier("dapa.models.use." + route.id)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var macDownloadCatalog: some View {
        if workspace.manageModelDownloads != nil {
            recommendedDownloads
        } else {
            Section(interfaceText("推荐模型")) {
                Text(workspace.online ? interfaceText("此版本的 Mac 模型服务未提供推荐模型。") : interfaceText("连接 Mac 模型服务后可浏览和下载模型。"))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var macAPICatalog: some View {
        Section(interfaceText("已配置服务")) {
            if container.settings.onlineServices.isEmpty {
                Text(interfaceText("尚未配置模型接口。")).foregroundStyle(.secondary)
            }
            ForEach(container.settings.onlineServices.filter { matches($0.name) }) { service in
                LabeledContent {
                    Text(interfaceText("已配置")).scaledFont(.caption).foregroundStyle(.secondary)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(service.name)
                        if let modelID = service.modelID, !modelID.isEmpty {
                            Text(modelID).scaledFont(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Button(interfaceText("管理 API 模型接口…"), systemImage: "slider.horizontal.3") { showingAPIConfiguration = true }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("dapa.models.api.configure")
            Text(interfaceText("密钥存入此 Mac 的钥匙串。配置保存后，可在普通聊天的模型选择器中选用。"))
                .scaledFont(.callout).foregroundStyle(.secondary)
        }
    }

    private var macModelJobActive: Bool {
        preparingMacFolder || startingDownload || downloadJob?.active == true
    }

    private func prepareMacFolder(_ folder: URL) async {
        guard folder.isFileURL, let scope = workspace.workspaceID, !macModelJobActive else {
            error = interfaceText("无法开始导入。请刷新模型状态后重新选择文件夹。")
            return
        }
        let accessed = folder.startAccessingSecurityScopedResource()
        preparingMacFolder = true
        defer {
            if accessed { folder.stopAccessingSecurityScopedResource() }
            preparingMacFolder = false
        }
        do {
            // The Finder picker can temporarily deactivate the Mac app and reset its Host connection.
            for _ in 0..<16 where workspace.workspaceID == scope && !workspace.online {
                try await Task.sleep(for: .milliseconds(250))
            }
            try Task.checkCancellation()
            guard workspace.online, workspace.workspaceID == scope, let manage = workspace.manageModelDownloads else {
                error = interfaceText("未能连接 Mac 模型服务。连接恢复后，请重新选择文件夹。")
                return
            }
            guard workspace.supportsModelFolderImport else {
                error = interfaceText("此版本的 Mac 模型服务暂不支持文件夹导入。")
                return
            }
            guard downloadJob?.active != true else {
                error = interfaceText("另一个模型正在准备，请等待完成后再导入。")
                return
            }
            let response = try await manage(.importDirectory(folder))
            try Task.checkCancellation()
            guard workspace.workspaceID == scope, let job = response.job else {
                error = interfaceText("Mac 未确认本次导入。请先刷新准备状态，再决定是否重试。")
                return
            }
            downloadJob = job
            catalogRefresh += 1
        } catch {
            guard !Task.isCancelled else { return }
            self.error = workspace.online && workspace.workspaceID == scope ? error.localizedDescription :
                interfaceText("导入回执失联。连接恢复后，请先刷新准备状态。")
        }
    }
    #endif

    @ViewBuilder private var importStagedFlash: some View {
        if let directory = stagedFlashDirectory {
            Button(importingFlash ? interfaceText("正在导入…") : interfaceText("导入 Mac 传入的 Qwen3.8")) {
                importingFlash = true
                Task {
                    defer { importingFlash = false }
                    do {
                        let imported = try await Task.detached(priority: .utility) {
                            if directory.lastPathComponent == QwenFlashTransferStage.incomingDirectory {
                                return try QwenFlashTransferStage.promote(in: directory.deletingLastPathComponent())
                            }
                            return directory
                        }.value
                        try await models.importFlashFTW(imported)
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
                        if let issue = item.issue, !item.installed {
                            Text(issue).scaledFont(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    #if os(macOS)
                    if let url = item.sourceURL {
                        Link(destination: url) { Label(interfaceText("发布页"), systemImage: "arrow.up.right") }
                            .buttonStyle(.borderless)
                            .help(url.absoluteString)
                            .accessibilityIdentifier("dapa.models.publisher." + item.id)
                    }
                    #endif
                    if item.installed {
                        Text(interfaceText("已准备")).scaledFont(.caption).foregroundStyle(.secondary)
                    } else {
                        Button(interfaceText("下载并准备")) { Task { await download(item) } }
                            .buttonStyle(.bordered)
                            .disabled(item.issue != nil || modelJobActive)
                            .accessibilityIdentifier("dapa.models.download." + item.id)
                    }
                }
            }
        } header: {
            Text(interfaceText("推荐下载 · Mac LUMI"))
        } footer: {
            Text(interfaceText("从发布者下载固定版本，在 Mac 通过 LUMI 验证后加入可选模型。"))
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
        #if os(macOS)
        macModelJobActive
        #else
        startingDownload || downloadJob?.active == true
        #endif
    }

    private func refreshDownloads() async {
        guard let manage = workspace.manageModelDownloads else {
            recommendations = nil
            downloadJob = nil
            catalogError = nil
            #if os(macOS)
            installedMacModels = []
            macCheckpoints = []
            #endif
            return
        }
        let scope = workspace.workspaceID
        do {
            repeat {
                let reply = try await manage(.catalog)
                try Task.checkCancellation()
                guard workspace.workspaceID == scope else { return }
                guard let models = reply.models else {
                    catalogError = interfaceText("Mac 未返回模型推荐。")
                    return
                }
                recommendations = models.filter { ["LUMI", "Strata", "GGUF", "FTW"].contains($0.format) }
                catalogError = nil
                #if os(macOS)
                installedMacModels = (reply.installedModels ?? []).filter { $0.sizeBytes >= 0 }
                macCheckpoints = (reply.localCheckpoints ?? []).filter { $0.sizeBytes > 0 }
                if !startingDownload && !preparingMacFolder { downloadJob = reply.currentJob }
                #else
                if !startingDownload { downloadJob = reply.currentJob }
                #endif
                guard startingDownload || downloadJob?.active == true else { return }
                try await Task.sleep(for: .seconds(2))
            } while !Task.isCancelled
        } catch {
            if !Task.isCancelled && workspace.workspaceID == scope { catalogError = error.localizedDescription }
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
        let isLegacy = false
        return HStack {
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
                if !isLegacy, QwenFlashCheckpoint.matches(variant), !models.isChatReady(variant) {
                    #if os(iOS) && !targetEnvironment(simulator)
                    Button(models.flashQualificationProgress ?? interfaceText("验证本机推理")) {
                        Task {
                            do { try await models.qualifyFlashModel(variant) }
                            catch { self.error = error.localizedDescription }
                        }
                    }
                    .disabled(models.flashQualificationProgress != nil || container.chat.isStreaming
                              || (variant.backend == .llamaCppFTW && !models.hasFlashFTWRuntime))
                    #else
                    Text(interfaceText("等待 iPhone 真机验证")).scaledFont(.caption)
                    #endif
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
    #if os(iOS)
    @State private var expertCacheBytes: UInt64 = 0
    #endif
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
                    #if os(macOS)
                    LabeledContent(interfaceText("本机推理进程合计"), value: size(row.used))
                    #else
                    LabeledContent(interfaceText("ESPA 进程实占（含推理）"), value: size(row.used))
                    #endif
                    let effective = row.effective(percent)
                    ProgressView(value: min(1, Double(row.used) / Double(max(1, effective))))
                    LabeledContent(row.used > effective ? interfaceText("超过当前预算") : interfaceText("可继续分配"),
                        value: size(row.used > effective ? row.used - effective : row.remaining(percent)))
                    if effective < row.target(percent) {
                        Text(interfaceText("当前预算受系统可用内存限制。"))
                            .scaledFont(.caption).foregroundStyle(.secondary)
                    }
                    #if os(iOS)
                    LabeledContent(interfaceText("Qwen3.8 专家缓存目标"),
                        value: String(format: "%.2f GB", Double(QwenFlashCheckpoint.phoneExpertCacheTargetBytes) / 1e9))
                    if expertCacheBytes > 0 {
                        LabeledContent(interfaceText("Qwen3.8 专家缓存已分配"), value: size(expertCacheBytes))
                    }
                    Text(interfaceText("KV 缓存按需增长。可用 RAM 不足时，专家缓存会缩减。"))
                        .scaledFont(.caption).foregroundStyle(.secondary)
                    #endif
                } else {
                    Text(interfaceText("等待本机推理服务的内存采样…")).scaledFont(.caption)
                }
            }
        }
        #if os(macOS)
        .onChange(of: percent, initial: true) { _, value in
            do { try MemoryProbe.syncEnginePercent(value); saveError = nil }
            catch { saveError = interfaceText("无法保存引擎预算：") + error.localizedDescription }
        }
        #endif
        .task {
            while !Task.isCancelled {
                reading = MemoryProbe.engineReading()
                #if os(iOS)
                expertCacheBytes = QwenFlashCheckpoint.phoneExpertCacheBytes
                #endif
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}
