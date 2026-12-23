// SPDX-License-Identifier: MIT
#if os(macOS)
import SwiftUI
import AppUI
import MobileLLMUI

extension MacModelManagementView {
    private var importBlocker: String? {
        if !workspace.online { return interfaceText("请等待 Mac 模型服务重新连接。") }
        if workspace.manageModelDownloads == nil || !workspace.supportsModelFolderImport {
            return interfaceText("此版本的 Mac 模型服务暂不支持文件夹导入。")
        }
        if !store.supportsSourceAPI { return store.catalogError ?? interfaceText("正在读取模型库…") }
        if store.macModelJobActive { return interfaceText("正在准备模型，请在当前任务结束后再导入。") }
        return nil
    }

    var macFolderImport: some View {
        Section(interfaceText("导入模型")) {
            HStack {
                Button(interfaceText("选择模型文件夹…"), systemImage: "folder.badge.plus") { picker = .folder }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                    .accessibilityIdentifier("dapa.models.import-mac-directory")
                Button(interfaceText("选择权重文件…"), systemImage: "doc.badge.plus") { picker = .file }
                    .accessibilityIdentifier("dapa.models.import-mac-file")
            }
            .buttonStyle(.bordered)
            .disabled(importBlocker != nil || picker != nil)
            Text(importBlocker ?? interfaceText("支持 SafeTensors 和 GGUF。选择文件夹或首个权重分片，原文件保留在原处。"))
                .scaledFont(.callout).foregroundStyle(.secondary)
            if modern {
                Text(interfaceText("开发版仅接受以下目录内的权重副本"))
                    .font(.caption).foregroundStyle(.secondary)
                Text(verbatim: "~/Library/Application Support/ESPA2-Dev/home/models/")
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
            if store.preparingMacFolder { ProgressView(interfaceText("正在登记权重")).controlSize(.small) }
        }
    }

    @ViewBuilder var macDownloadCatalog: some View {
        if !workspace.modelPackageOptions.isEmpty {
            ModelPackageOptionsView(container: container, options: workspace.modelPackageOptions,
                                    query: query, refresh: store.catalogRefresh)
                .id(workspace.workspaceID)
        } else {
            legacyModelCatalog
        }
    }

    @ViewBuilder private var legacyModelCatalog: some View {
        if workspace.modelSetupRequired {
            Text("本机推理服务尚未启用，可先浏览模型。").foregroundStyle(.secondary)
        } else {
            macFolderImport
        }
        if workspace.manageModelDownloads != nil {
            recommendedDownloads
        } else if !workspace.modelSetupRequired {
            Section(interfaceText("推荐模型")) {
                Text(workspace.online ? interfaceText("此版本的 Mac 模型服务未提供推荐模型。") : interfaceText("连接 Mac 模型服务后可浏览和下载模型。"))
                    .foregroundStyle(.secondary)
            }
        }
        AcceleratedModelsSection(readyIDs: availableIDs, query: query,
                covered: Set((store.recommendations ?? []).map { "lumi-managed:" + $0.id }),
                previewVariants: Set(workspace.modelPackageOptions.map(\.variantId)),
                setup: workspace.modelSetupRequired)
    }

    private var recommendedDownloads: some View {
        let packaged = Set(workspace.modelPackageOptions.filter {
            workspace.managePackages != nil && $0.supportsPackageInstall
        }.map(\.variantId))
        let covered = Set(AcceleratedModel.mac.compactMap { model -> String? in
            guard let variant = model.packageVariant, packaged.contains(variant) else { return nil }
            return model.id
        })
        let remaining = (store.recommendations ?? []).filter { !covered.contains("lumi-managed:" + $0.id) }
        return Section {
            if let catalogError = store.catalogError {
                Text(catalogError).foregroundStyle(.secondary)
                Button(interfaceText("刷新推荐")) { store.refresh() }
            } else if store.recommendations == nil && store.downloadJob == nil {
                ProgressView()
            }
            if store.recommendations != nil && remaining.isEmpty {
                Text(covered.isEmpty ? interfaceText("暂无可下载的推荐模型。") : "暂无其他推荐模型。").foregroundStyle(.secondary)
            }
            ForEach(remaining.filter { matches($0.name) }) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.displayLabel)
                        Text("\(item.description) · \(bytes(item.approxBytes))")
                            .scaledFont(.caption).foregroundStyle(.secondary)
                        if let issue = item.issue {
                            Text(issue).scaledFont(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if let url = item.sourceURL {
                        Link(destination: url) { Label(interfaceText("发布页"), systemImage: "arrow.up.right") }
                            .buttonStyle(.borderless)
                            .help(url.absoluteString)
                            .accessibilityIdentifier("dapa.models.publisher." + item.id)
                    }
                    if item.installed {
                        Text(interfaceText("已登记")).scaledFont(.caption).foregroundStyle(.secondary)
                    } else {
                        Button(interfaceText("下载并准备")) { Task { await store.download(item, workspace: workspace) } }
                            .buttonStyle(.bordered)
                            .disabled(!store.supportsSourceAPI || item.issue != nil || store.macModelJobActive)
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

    func modelJobRow(_ job: NativeModelDownloadResponse.Job) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(job.message)
            if job.status == "failed" {
                Button(interfaceText("重新选择权重")) { macTab = .library }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("dapa.models.retry-import")
            }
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
}
#endif
