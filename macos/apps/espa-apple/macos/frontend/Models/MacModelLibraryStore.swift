// SPDX-License-Identifier: MIT
#if os(macOS)
import Foundation
import AppUI
import MobileLLMUI
import Observation

enum MacModelRecovery: Equatable {
    case budget, relocate, component, compatibility, refresh

    init(code: String?) {
        switch code?.uppercased() {
        case "MEMORY_LIMIT", "MEMORY_HEADROOM": self = .budget
        case "SOURCE_CHANGED": self = .relocate
        case "RUNTIME_NOT_INSTALLED": self = .component
        case "RUNTIME_INCOMPATIBLE": self = .compatibility
        default: self = .refresh
        }
    }
}

/// Public weight pages only. Never form a URL from a catalog label or use a local
/// manifest fingerprint as a Hugging Face commit. Installation verifies every file.
struct ModelWeightSource {
    enum Match { case exact, split, restricted, reference }
    let page: URL
    let match: Match
    private init(_ path: String, _ match: Match) {
        page = URL(string: "https://huggingface.co/" + path)!
        self.match = match
    }

    static let iq2Supplement = URL(string: "https://huggingface.co/unsloth/DeepSeek-V4.1-Flash-1017-GGUF/tree/dfcee0ec8d6b874c6663eca0fc55d90ab32534c8")!

    static func lookup(_ weightsID: String) -> Self? {
        switch weightsID {
        case "qwen36-mlx-affine-4bit":
            return .init("mlx-community/Qwen3.6-35B-A3B-4bit/tree/38740b847e4cb78f352aba30aa41c76e08e6eb46", .exact)
        case "qwen38-gsq-rco-q2-0":
            return .init("ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF/tree/ed59f92082b1e93c0e96d60a8b11aab089b52f09/Q2_0", .exact)
        case "qwen36-bf16-554506ed283c":
            return .init("Qwen/Qwen3.6-35B-A3B/tree/345d467b117d1fd5eda9b879a5988de9ae5f47a7", .exact)
        case "glm53-flash-gguf-5e45795b5f4c":
            return .init("antirez/glm-5.3-flash-gguf/tree/b2fa29d7a6b410db11221c904973967b80b760f5", .reference)
        case "glm53-gguf-c8216d2e5afa":
            return .init("antirez/glm-5.3-gguf/tree/1434dad1a25c6318c9befef38d7735a1e0e15f1d", .reference)
        case "glm53-flash-fp8-dd9cff8cffb6":
            return .init("zai-org/GLM-5.3-Flash/tree/46a050bec13002ad29ee795c16e61cf4fa3c4a9c", .exact)
        case "glm53-fp8-23502a069ec7":
            return .init("zai-org/GLM-5.3/tree/ba32f8c19c8738e2c57c71798c601d477a7bf844", .exact)
        case "qwen38-bf16-cf779a42ea50":
            return .init("Qwen/Qwen3.8-Flash-Next/tree/7ecef55a2e549814c62143fcf8b5be457695e3b9", .exact)
        case "deepseek-v4-flash-1e919f1abb85":
            return .init("deepseek-ai/DeepSeek-V4-Flash-0731/tree/7872f01b1d1fe23eabc4c98b48bffcef5a386062", .exact)
        case "deepseek-v4-pro-3be8288698f1":
            return .init("deepseek-ai/DeepSeek-V4-Pro/tree/b5968e9190ef611bbf34a7229255be88a0e937c1", .exact)
        case "deepseek-v41-flash-f3de94c48119":
            return .init("deepseek-ai/DeepSeek-V4.1-Flash-1017/tree/08c8657f02291e11b6f6b63e0e16014f8e748518", .exact)
        case "muse-spark-nvfp4-46f2373ab2ec":
            return .init("meta-models/Muse-Spark-Open-816B-A42B-NVFP4/tree/75271573ed1e94a216d2e69a988c3354a4b69208", .restricted)
        case "deepseek-v4-flash-awq-0267aa85c62f":
            return .init("True2456/DeepSeek-V4-Flash-0731-AWQ/tree/f3af692a5ea0733f604978f7ba6e2649c6ea4537", .exact)
        case "deepseek-v41-flash-iq2-c3e6b6c0111c":
            return .init("ISTA-DASLab/DeepSeek-V4.1-Flash-1017-GSQ-RCO-GGUF/tree/ad1e899190574bee6c66d0112afc00a945737869", .split)
        default: return nil
        }
    }
}

extension NativeModelPackageOption {
    var requiresLocalWeights: Bool { localManifest == true || localWeightsOnly == true }
    func hasInstalledPackage(in installed: Set<String>) -> Bool {
        components.contains { !$0.hasPrefix("lumi-core@") } && installed.isSuperset(of: components)
    }
    func componentSummary(_ planned: [String]? = nil) -> String {
        let prefix = "lumi-core@"
        return (planned ?? components).map { component in
            guard bundledCore == true, component.hasPrefix(prefix), components.contains(component) else {
                return component
            }
            return "LUMI Core " + String(component.dropFirst(prefix.count)) + "（ESPA 已内置）"
        }.joined(separator: " · ")
    }
    var supportsPackageInstall: Bool {
        if localManifest == true { return true }
        switch (runnerId, format, weightsId) {
        case ("qwen36-affine", "SafeTensors", "qwen36-mlx-affine-4bit"),
             ("qwen38-gsqrco", "GGUF", "qwen38-gsq-rco-q2-0"): return true
        default: return false
        }
    }
}

struct ModelPackageFilter {
    var runner = ""
    var weights = ""

    func visible(_ options: [NativeModelPackageOption], query: String, active: [String], history: Bool) -> [NativeModelPackageOption] {
        let matching = options.filter { matches($0, query: query) }
        if history { return matching }
        // Catalog revisions append versions. Preserve active versions when a new build appears.
        var seen = Set<[String]>()
        return matching.reversed().filter {
            seen.insert([$0.variantId, $0.weightsId, $0.runnerId]).inserted || active.contains($0.id)
        }.reversed()
    }

    func matches(_ option: NativeModelPackageOption, query: String) -> Bool {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let labels = [option.displayName, option.format, option.precision, option.runnerId, option.weightsId]
        return (runner.isEmpty || option.runnerId == runner) && (weights.isEmpty || option.weightsId == weights)
            && (text.isEmpty || labels.contains { $0.localizedCaseInsensitiveContains(text) })
    }

    func runnerChoices(in options: [NativeModelPackageOption]) -> [String] {
        Set(options.filter { weights.isEmpty || $0.weightsId == weights }.map(\.runnerId)).sorted()
    }

    func weightChoices(in options: [NativeModelPackageOption]) -> [String] {
        Set(options.filter { runner.isEmpty || $0.runnerId == runner }.map(\.weightsId)).sorted()
    }
}

@MainActor @Observable
final class MacModelLibraryStore {
    private(set) var recommendations: [NativeModelDownloadResponse.Recommendation]?
    private(set) var downloadJob: NativeModelDownloadResponse.Job?
    private(set) var startingDownload = false
    private(set) var catalogError: String?
    private(set) var registryWarning: String?
    private(set) var supportsSourceAPI = false
    private(set) var runtimeNotice: String?
    private(set) var checkingRunners = false
    private(set) var catalogRefresh = 0
    private(set) var installedMacModels: [NativeModelDownloadResponse.InstalledModel] = []
    private(set) var macCheckpoints: [NativeModelDownloadResponse.LocalCheckpoint] = []
    private(set) var preparingMacFolder = false

    private var owner: String?

    func refresh() { catalogRefresh += 1 }

    func route(for item: NativeModelDownloadResponse.InstalledModel, in models: [NativeHostModel]) -> NativeHostModel? {
        guard item.issue == nil, item.code == nil, ["prepared", "loaded"].contains(item.availability) else { return nil }
        return models.first {
            $0.id == item.chatModelID && $0.hasVerifiedLocalWeights && $0.weightFormat == item.format &&
            ($0.availability == "prepared" || $0.availability == "loaded")
        }
    }

    var macInstalledBytes: Int64? {
        guard !installedMacModels.isEmpty else { return nil }
        return installedMacModels.reduce(0) { total, item in
            let (sum, overflow) = total.addingReportingOverflow(item.sizeBytes)
            return overflow ? Int64.max : sum
        }
    }

    var macModelJobActive: Bool {
        preparingMacFolder || startingDownload || downloadJob?.active == true
    }

    func prepare(_ folder: URL, workspace: NativeChatWorkspace, scope: String) async throws {
        guard folder.isFileURL, workspace.workspaceID == scope else {
            throw Failure(reason: interfaceText("工作区已切换，请重新选择权重。"))
        }
        guard !macModelJobActive else {
            throw Failure(reason: interfaceText("另一个模型正在准备，请等待完成后再导入。"))
        }
        let accessed = folder.startAccessingSecurityScopedResource()
        preparingMacFolder = true
        downloadJob = nil
        defer {
            if accessed { folder.stopAccessingSecurityScopedResource() }
            preparingMacFolder = false
        }
        // The system picker may briefly suspend the host connection.
        for _ in 0..<16 where workspace.workspaceID == scope && !workspace.online {
            try await Task.sleep(for: .milliseconds(250))
        }
        try Task.checkCancellation()
        guard workspace.online, workspace.workspaceID == scope, let manage = workspace.manageModelDownloads else {
            throw Failure(reason: interfaceText("未能连接 Mac 模型服务。连接恢复后，请重新选择权重。"))
        }
        guard workspace.supportsModelFolderImport && workspace.supportsOriginalModelSources else {
            throw Failure(reason: interfaceText("请更新 Mac 宿主和模型管理器，以原格式导入或下载权重。"))
        }
        let response = try await manage(.importDirectory(folder))
        try Task.checkCancellation()
        guard workspace.workspaceID == scope, let job = response.job else {
            throw Failure(reason: interfaceText("Mac 未确认本次导入。请先刷新准备状态，再决定是否重试。"))
        }
        downloadJob = job
        refresh()
    }

    private struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    func refreshDownloads(_ workspace: NativeChatWorkspace) async {
        if owner != workspace.workspaceID {
            owner = workspace.workspaceID
            downloadJob = nil
            installedMacModels = []
            macCheckpoints = []
            recommendations = nil
            catalogError = nil
            registryWarning = nil
            supportsSourceAPI = false
            checkingRunners = false
            runtimeNotice = nil
        }
        guard workspace.online, let manage = workspace.manageModelDownloads else {
            supportsSourceAPI = false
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
                installedMacModels = (reply.installedModels ?? []).filter { NativeHostModel.supportsLocalFormat($0.format) }
                macCheckpoints = (reply.localCheckpoints ?? []).filter { NativeHostModel.supportsLocalFormat($0.format) }
                if !startingDownload && !preparingMacFolder { downloadJob = reply.visibleJob(following: downloadJob) ?? finished }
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

    func download(_ item: NativeModelDownloadResponse.Recommendation, workspace: NativeChatWorkspace) async {
        guard let manage = workspace.manageModelDownloads, !macModelJobActive else { return }
        let scope = workspace.workspaceID
        downloadJob = nil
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

}
#endif
