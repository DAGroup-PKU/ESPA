// SPDX-License-Identifier: MIT
#if os(macOS)
import SwiftUI
import AppUI
import MobileLLMUI

struct MacModelManagementView: View {
    let container: AppContainer
    @AppStorage("espa2.workspace.v3") var modern = true
    @State var budgetRequest = 0
    @State var store = MacModelLibraryStore()
    @State var error: String?
    @State var query = ""
    @State var macTab: MacTab = .library
    @State var picker: MacWeightPicker?
    @State var macTrialModels: [NativeModelTrialResponse.Model] = []
    @State var macTrialsUnavailable = false
    @State var presentedTrial: MacTrialPresentation?

    var workspace: NativeChatWorkspace { container.nativeWorkspace }
    var verifiedModels: [NativeHostModel] { workspace.models.filter(\.hasVerifiedLocalWeights) }

    func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    func matches(_ name: String) -> Bool { query.isEmpty || name.localizedCaseInsensitiveContains(query) }

    struct MacTrialPresentation: Identifiable {
        let modelID: String?
        var id: String { modelID ?? "" }
    }

    enum MacTab: String, CaseIterable, Identifiable {
        case library = "本地模型库"
        case budget = "引擎预算"
        case api = "API 模型接口"

        var id: Self { self }
        var title: String {
            switch self {
            case .library: interfaceText("本地模型库")
            case .budget: interfaceText("引擎预算")
            case .api: interfaceText("API 模型接口")
            }
        }
    }
    struct ModelCatalogScope: Equatable {
        let workspace: String?
        let revision: Int
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(interfaceText("模型中心")).font(.title2.bold())
                Spacer()
                if macTab != .budget {
                    TextField(interfaceText("搜索当前分类"), text: $query)
                        .textFieldStyle(.roundedBorder).frame(maxWidth: 230)
                        .accessibilityIdentifier("espa.models.search")
                }
            }
            HStack(spacing: 10) {
                indicator("desktopcomputer", "Mac · LUMI",
                          workspace.online ? interfaceText("此 Mac") : interfaceText("Mac 离线"))
                indicator("bubble.left", interfaceText("可用于聊天"),
                          workspace.online && workspace.modelCatalogError == nil ? String(availableIDs.count) : "—")
                indicator("internaldrive", interfaceText("已登记权重大小"),
                          store.macInstalledBytes.map(bytes) ?? "—")
            }
        }
        .padding(.horizontal, Theme.Space.lg).padding(.top, Theme.Space.lg)
    }

    private func indicator(_ symbol: String, _ title: String, _ value: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(Theme.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(value).font(.headline).monospacedDigit()
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    var body: some View {
        if modern { center }
        else { center.searchable(text: $query, prompt: interfaceText("搜索当前分类")) }
    }

    private var standardCatalog: some View {
        ScrollViewReader { proxy in
            List {
                if let job = store.downloadJob { modelJobRow(job) }
                if macTab == .budget {
                    MacEngineBudgetView().id("memory")
                } else {
                    if !modern { MacEngineBudgetView().id("memory") }
                    if !workspace.modelSetupRequired { macInstalledCatalog }
                    macDownloadCatalog
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .onChange(of: budgetRequest) { _, _ in
                if modern {
                    macTab = .budget
                    return
                }
                withAnimation { proxy.scrollTo("memory", anchor: .top) }
            }
        }
    }

    private var center: some View {
        VStack(spacing: 0) {
            if modern { summary }
            HStack(spacing: Theme.Space.lg) {
                Picker(interfaceText("模型管理分类"), selection: $macTab) {
                    ForEach(MacTab.allCases.filter { modern || $0 != .budget }) { tab in Text(tab.title).tag(tab) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: modern ? 530 : 420)
                .accessibilityIdentifier("dapa.models.tabs")
                Spacer(minLength: 0)
                if macTab == .library, workspace.manageModelDownloads != nil || macTrialCatalogScope.workspace != nil || workspace.managePackages != nil {
                    Button(interfaceText("刷新模型"), systemImage: "arrow.clockwise") { store.refresh() }
                        .labelStyle(.iconOnly)
                        .help(interfaceText("刷新模型"))
                }
            }
            .padding(Theme.Space.lg)
            Divider()
            if macTab == .api {
                MacOnlineServicesView(settings: container.settings, store: container.openAICredentials,
                                      configurationOnly: true, query: query)
                    .accessibilityIdentifier("dapa.models.api.configure")
            } else if macTab == .library && !workspace.modelPackageOptions.isEmpty {
                // A SwiftUI List collapses the picker and action controls into AX rows on macOS.
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.lg) {
                        if !modern { MacEngineBudgetView().id("memory") }
                        if let job = store.downloadJob { modelJobRow(job) }
                        macDownloadCatalog
                        if workspace.online && (!macTrialModels.isEmpty || macTrialsUnavailable) {
                            macAdditionalInventory
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Space.lg)
                }
                .onChange(of: budgetRequest) { _, _ in
                    macTab = modern ? .budget : .library
                }
            } else {
                standardCatalog
            }
        }
        .background(Theme.bg)
        .onChange(of: modern) { _, value in
            if !value && macTab == .budget { macTab = .library }
        }
        .onChange(of: macTab) { _, _ in query = "" }
        .task(id: macTrialCatalogScope) { await refreshMacTrials() }
        .task(id: ModelCatalogScope(workspace: workspace.online && workspace.manageModelDownloads != nil ?
                                   workspace.workspaceID : nil, revision: store.catalogRefresh)) {
            await store.refreshDownloads(workspace)
        }
        .task(id: picker) {
            guard let picker, let scope = workspace.workspaceID else { self.picker = nil; return }
            defer { self.picker = nil }
            do {
                guard let url = try await picker.choose(), !Task.isCancelled else { return }
                try await store.prepare(url, workspace: workspace, scope: scope)
                if store.downloadJob?.status != "failed" { store.refresh() }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .sheet(item: $presentedTrial) { trial in
            NativeModelTrialView(workspace: workspace, initialModelID: trial.modelID)
        }
        .alert(interfaceText("模型管理"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button(interfaceText("好")) { error = nil }
        } message: { Text(error ?? "") }
    }

    private var macTrialCatalogScope: ModelCatalogScope {
        ModelCatalogScope(workspace: macTab == .library && workspace.online && workspace.manageModelTrials != nil
                          ? workspace.workspaceID : nil, revision: store.catalogRefresh)
    }

    private func refreshMacTrials() async {
        let scope = macTrialCatalogScope
        guard let id = scope.workspace, let manage = workspace.manageModelTrials else {
            macTrialModels = []
            macTrialsUnavailable = false
            return
        }
        do {
            repeat {
                let response = try await manage(.catalog)
                try Task.checkCancellation()
                guard scope == macTrialCatalogScope, workspace.workspaceID == id else { return }
                macTrialModels = (response.models ?? []).filter(\.canRunOnMac)
                macTrialsUnavailable = false
                guard response.checksPending == true else { return }
                try await Task.sleep(for: .seconds(2))
            } while !Task.isCancelled
        } catch {
            guard !Task.isCancelled, scope == macTrialCatalogScope else { return }
            macTrialModels = []
            macTrialsUnavailable = true
        }
    }

    func openMacTrial(_ id: String? = nil) {
        presentedTrial = MacTrialPresentation(modelID: id)
    }
}
#endif
