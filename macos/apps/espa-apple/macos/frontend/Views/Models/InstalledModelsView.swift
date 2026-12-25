// SPDX-License-Identifier: MIT
#if os(macOS)
import SwiftUI
import AppUI
import MobileLLMUI

extension MacModelManagementView {
    @ViewBuilder var macInstalledCatalog: some View {
        Section {
            if !modern {
                LabeledContent(interfaceText("已登记权重大小"), value: store.macInstalledBytes.map(bytes) ?? interfaceText("未报告"))
                LabeledContent(interfaceText("可用于聊天"), value: String(availableIDs.count))
            }
            if let reason = container.chat.modelSelectionBlocker {
                Label(reason, systemImage: "info.circle").foregroundStyle(.secondary)
            }
            if let registryWarning = store.registryWarning { Text(registryWarning).foregroundStyle(.secondary) }
            if let runtimeNotice = store.runtimeNotice, workspace.online && store.catalogError == nil {
                Label(runtimeNotice, systemImage: "info.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("dapa.models.runtime-version")
            }
            if let code = workspace.modelCatalogError {
                let explanation: InterfacePhrase = switch code {
                case "model_catalog_unauthorized": "模型目录授权失败，请检查服务版本。"
                case "model_catalog_timeout": "模型目录查询超时，正在重新连接。"
                case "model_catalog_invalid": "模型目录响应格式不兼容。"
                default: "模型服务连接中断，正在重新连接。"
                }
                Text(interfaceText(explanation)).foregroundStyle(.secondary)
            }
            if !workspace.online {
                Label(interfaceText("Mac 模型服务暂不可用。"), systemImage: "desktopcomputer").foregroundStyle(.secondary)
            } else if workspace.modelSetupRequired {
                Text("本机推理服务尚未启用，暂时无法查询已登记的权重。").foregroundStyle(.secondary)
            } else if let catalogError = store.catalogError {
                Text(catalogError).foregroundStyle(.secondary)
            } else if workspace.manageModelDownloads != nil && store.recommendations == nil && verifiedModels.isEmpty {
                ProgressView(interfaceText("正在读取已有模型")).controlSize(.small)
            } else if store.checkingRunners {
                ProgressView(interfaceText("正在检查本机运行组件")).controlSize(.small)
            } else if workspace.modelCatalogError == nil && store.installedMacModels.isEmpty && verifiedModels.isEmpty && !workspace.unavailableModels.contains(where: \.hasVerifiedLocalWeights) {
                Text(interfaceText("此 Mac 暂无已准备的 LUMI 模型。")).foregroundStyle(.secondary)
            }
            if modern, !query.isEmpty, !hasInstalledMatch, workspace.online, store.catalogError == nil {
                Label(interfaceText("已登记模型中没有匹配项"), systemImage: "magnifyingglass")
                    .foregroundStyle(.secondary)
            }
            ForEach(store.installedMacModels.filter { matches($0.name) }) { item in
                let route = store.route(for: item, in: verifiedModels)
                macInstalledModelRow(item.displayLabel, modelID: item.chatModelID,
                                     detail: macInstalledDetail(item, route: route), route: route, code: item.code)
            }
            ForEach(verifiedModels.filter { model in
                matches(model.name) && !store.installedMacModels.contains { $0.chatModelID == model.id }
            }) { model in
                macInstalledModelRow(model.displayLabel, modelID: model.id, detail: model.catalogDetail, route: model)
            }
            ForEach(workspace.unavailableModels.filter { model in
                model.hasVerifiedLocalWeights && matches(model.name) && !store.installedMacModels.contains { $0.chatModelID == model.id }
            }) { model in
                macInstalledModelRow(model.displayLabel, modelID: model.id, detail: model.catalogDetail, route: nil)
            }
        } header: {
            Text("Mac · LUMI")
        } footer: {
            Text(interfaceText("新聊天沿用最近选用的 Mac LUMI 模型。已准备的权重会在聊天时按需载入。"))
        }


        if workspace.online {
            macAdditionalInventory
        }

    }

    private var hasInstalledMatch: Bool {
        store.installedMacModels.contains { matches($0.name) } ||
            (verifiedModels + workspace.unavailableModels).contains { model in
                model.hasVerifiedLocalWeights && matches(model.name) &&
                    !store.installedMacModels.contains { $0.chatModelID == model.id }
            }
    }

    var availableIDs: Set<String> {
        Set(verifiedModels.filter { model in
            guard container.chat.canSelectHostModel(model, inOrdinaryChat: true) else { return false }
            guard let item = store.installedMacModels.first(where: { $0.chatModelID == model.id }) else { return true }
            return store.route(for: item, in: [model]) != nil
        }.map(\.id))
    }

    @ViewBuilder var macAdditionalInventory: some View {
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

        let checkpoints = store.macCheckpoints.filter { matches($0.name) }
        if !checkpoints.isEmpty {
            Section(interfaceText("本机原始权重")) {
                ForEach(checkpoints) { checkpoint in
                    macInventoryLabel(checkpoint.displayLabel, detail: [bytes(checkpoint.sizeBytes), checkpoint.reason].joined(separator: " · "),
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

    private func macInstalledDetail(_ item: NativeModelDownloadResponse.InstalledModel, route: NativeHostModel?) -> String {
        var labels = [route?.catalogDetail ?? item.issue ?? interfaceText("等待确认聊天可用性"), item.format]
        if item.sizeBytes > 0 { labels.append(bytes(item.sizeBytes)) }
        return labels.joined(separator: " · ")
    }

    private func macInstalledModelRow(_ title: String, modelID: String, detail: String, route: NativeHostModel?, code: String? = nil) -> some View {
        HStack(spacing: Theme.Space.md) {
            Image(systemName: "cpu").foregroundStyle(Theme.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: Theme.Space.sm) {
                    Text(title).scaledFont(.body, weight: .medium)
                    if container.chat.preferredLocalChatModelID == modelID {
                        Text(interfaceText("新聊天默认")).scaledFont(.caption, weight: .semibold)
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Theme.accentSoft, in: Capsule())
                            .fixedSize()
                            .accessibilityIdentifier("dapa.models.chat-default")
                    }
                }
                Text(detail).scaledFont(.caption).foregroundStyle(.secondary)
                if let memory = workspace.modelMemory[modelID] {
                    EngineMemoryStatus(memory: memory)
                }
                if modern, let route {
                    HStack(spacing: 8) {
                        if let window = route.contextWindow, window > 0 {
                            Label(String(window) + " tokens", systemImage: "text.alignleft")
                        }
                        if let precision = route.precision { Text(precision) }
                        if let limit = route.imageLimit, limit > 0 {
                            Label(String(limit), systemImage: "photo")
                        }
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let route, container.chat.canSelectHostModel(route, inOrdinaryChat: route.ordinaryMacChatOnly == true) {
                if container.chat.activeConversation?.hostModel?.id == route.id {
                    Label(interfaceText("当前对话"), systemImage: "checkmark").foregroundStyle(.secondary)
                } else {
                    Button(interfaceText("用于聊天")) {
                        do {
                            try container.chat.selectModelFromLibrary(route)
                            container.navigationRequest = .chat
                        } catch { self.error = error.localizedDescription }
                    }
                    .buttonStyle(.bordered)
                    .disabled(container.chat.modelSelectionBlocker != nil)
                    .accessibilityLabel(interfaceText("用于聊天") + " " + title)
                    .accessibilityIdentifier("dapa.models.use." + route.id)
                }
            } else {
                recoveryActions(code: code, modelID: modelID)
            }
        }
        .padding(modern ? 12 : 0)
        .background(modern ? Theme.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 10))
        .padding(.vertical, 4)
    }

    @ViewBuilder private func recoveryActions(code: String?, modelID: String) -> some View {
        HStack {
            switch MacModelRecovery(code: code) {
            case .budget:
                Button(interfaceText("查看预算")) { budgetRequest += 1 }
            case .relocate:
                Button(interfaceText("重选权重")) { macTab = .library }
            case .component:
                if workspace.modelPackageOptions.isEmpty {
                    Button(interfaceText("组件说明")) {
                        error = interfaceText("请使用包含对应 LUMI 运行组件的完整 Mac 安装包。安装后点重新检查，无需重新登记权重。")
                    }
                } else {
                    Button("查看可选加速包") { macTab = .library }
                }
            case .compatibility:
                Button(interfaceText("兼容性说明")) {
                    error = interfaceText("当前运行器与该权重不兼容。请检查文件格式与版本，更新 LUMI 或选择兼容权重。")
                }
            case .refresh:
                EmptyView()
            }
            Button(interfaceText("重新检查")) { store.refresh() }
                .disabled(!workspace.online || workspace.manageModelDownloads == nil || store.checkingRunners)
                .accessibilityIdentifier("dapa.models.recheck." + modelID)
        }
        .buttonStyle(.bordered)
    }
}
#endif
