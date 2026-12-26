// SPDX-License-Identifier: MIT

#if os(macOS)
import SwiftUI
import AppUI
import MobileLLMUI

/// A model whose LUMI acceleration on Mac is built for one specific weight release (see the README's model and device
/// support matrix). The download link opens that exact release.
struct AcceleratedModel: Identifiable, Hashable {
    let id: String          // the chat model id, "lumi-managed:dapa/…"
    let name: String
    let version: String
    let download: URL

    // UI aliases only. Setup and readiness always use explicit service results.
    var packageVariant: String? {
        switch id {
        case "lumi-managed:dapa/qwen3.8-flash-next": return "qwen38-flash-next-q2"
        case "lumi-managed:dapa/qwen36-35b-a3b-4bit": return "qwen36-35b-a3b-4bit"
        default: return nil
        }
    }

    static let mac: [AcceleratedModel] = [
        .init(id: "lumi-managed:dapa/qwen3.8-flash-next", name: "Qwen3.8 Flash-Next", version: "GSQ-RCO Q2_0 GGUF",
              download: URL(string: "https://huggingface.co/ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF/tree/main/Q2_0")!),
        .init(id: "lumi-managed:dapa/qwen36-35b-a3b-4bit", name: "Qwen3.6-35B-A3B 4-bit", version: "MLX 4-bit",
              download: URL(string: "https://huggingface.co/mlx-community/Qwen3.6-35B-A3B-4bit/tree/main")!),
        .init(id: "lumi-managed:dapa/qwen36-35b-a3b-bf16", name: "Qwen3.6-35B-A3B", version: "Official BF16",
              download: URL(string: "https://huggingface.co/Qwen/Qwen3.6-35B-A3B/tree/main")!),
        .init(id: "lumi-managed:dapa/minicpm-v-4.7-35b-a3b", name: "MiniCPM-V 4.7 35B-A3B", version: "GGUF · Q3_K LES",
              download: URL(string: "https://huggingface.co/tc-mb/MiniCPM-V-Apps-gguf/tree/main/MiniCPM-V-4.7-35B-A3B")!),
        .init(id: "lumi-managed:dapa/deepseek-v4.1-flash-1017-2bit", name: "DeepSeek V4.1 Flash-1017 2-bit",
              version: "GSQ-RCO IQ2_XXS · 2.00 bpw",
              download: URL(string: "https://huggingface.co/ISTA-DASLab/DeepSeek-V4.1-Flash-1017-GSQ-RCO-GGUF/tree/main")!),
        .init(id: "lumi-managed:dapa/deepseek-v4.1-flash-1017", name: "DeepSeek V4.1 Flash-1017",
              version: "Official FP8 · MXFP4 experts",
              download: URL(string: "https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1017/tree/main")!),
        .init(id: "lumi-managed:dapa/deepseek-v4-flash", name: "DeepSeek V4 Flash-0731", version: "Official FP4 / FP8",
              download: URL(string: "https://huggingface.co/deepseek-ai/DeepSeek-V4-Flash-0731/tree/main")!),
        .init(id: "lumi-managed:dapa/deepseek-v4-pro", name: "DeepSeek V4 Pro-0813", version: "Official MXFP8 · MXFP4 experts",
              download: URL(string: "https://huggingface.co/deepseek-ai/DeepSeek-V4-Pro-0813/tree/main")!),
        .init(id: "lumi-managed:dapa/glm-5.3", name: "GLM-5.3", version: "Official FP8",
              download: URL(string: "https://huggingface.co/zai-org/GLM-5.3/tree/main")!),
        .init(id: "lumi-managed:dapa/glm-5.3-flash", name: "GLM-5.3-Flash", version: "GGUF · IQ2_XXS / Q2_K",
              download: URL(string: "https://huggingface.co/antirez/glm-5.3-flash-gguf/blob/main/GLM-5.3-Flash-Q2.gguf")!),
    ]
}

/// The accelerated models with their weight versions: Ready when this Mac has them prepared, else a download link.
struct AcceleratedModelsSection: View {
    let readyIDs: Set<String>
    var query: String = ""
    var covered: Set<String> = []
    var previewVariants: Set<String> = []
    var setup = false

    var body: some View {
        Section {
            ForEach(AcceleratedModel.mac.filter(matches)) { model in
                HStack(spacing: Theme.Space.md) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.name)
                        Text(interfaceText("加速适配版本：") + model.version)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: Theme.Space.md)
                    if readyIDs.contains(model.id) {
                        Label(interfaceText("已就绪"), systemImage: "checkmark.circle.fill")
                            .scaledFont(.caption, weight: .semibold)
                            .foregroundStyle(.green)
                            .accessibilityIdentifier("dapa.models.accelerated.ready." + model.id)
                    } else {
                        Link(destination: model.download) {
                            Label(interfaceText("打开权重页"), systemImage: "arrow.up.right.square")
                        }
                        .buttonStyle(.bordered)
                        .help(model.download.absoluteString)
                        .accessibilityIdentifier("dapa.models.accelerated.download." + model.id)
                    }
                }
            }
        } header: {
            Text(interfaceText("LUMI 加速模型"))
        } footer: {
            if setup {
                Text("权重页由发布者提供。打开链接会访问 Hugging Face，浏览本列表无需联网。")
            } else {
                Text(interfaceText("加速只适配上面列出的权重版本。下载后用“选择模型文件夹…”导入，准备完成后显示已就绪。"))
            }
        }
    }

    private func matches(_ model: AcceleratedModel) -> Bool {
        if covered.contains(model.id) { return false }
        if let variant = model.packageVariant, previewVariants.contains(variant) { return false }
        let text = query.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || model.name.localizedCaseInsensitiveContains(text) || model.version.localizedCaseInsensitiveContains(text)
    }
}

struct EngineMemoryStatus: View {
    let memory: NativeEngineMemory

    private func size(_ bytes: Int64) -> String {
        String(format: "%.2f GiB", Double(bytes) / 1_073_741_824)
    }

    private var status: String {
        switch memory.state {
        case .ready: interfaceText("待加载 · 按本轮上下文自动分配")
        case .loading: interfaceText("正在加载")
        case .insufficient: interfaceText("可用预算不足")
        case .resident: interfaceText("主分片常驻")
        case .streaming: interfaceText("SSD 按需读取")
        case .unknown: interfaceText("等待引擎状态")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(interfaceText("最低引擎预算 \(size(memory.minimumBytes))（短上下文） · 当前可分配 \(size(memory.availableBytes))"))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { details }
                VStack(alignment: .leading, spacing: 4) { details }
            }
            if memory.availableBytes < memory.minimumBytes {
                Text(interfaceText("请释放内存，或在“引擎预算”中调整上限。")).foregroundStyle(.orange)
            }
        }
        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("espa.models.q2.memory")
    }

    @ViewBuilder private var details: some View {
        Label(status, systemImage: "memorychip")
        if let bytes = memory.cacheBytes, bytes > 0 { Text(interfaceText("专家缓存 \(size(bytes))")) }
        if let window = memory.window { Text(interfaceText("已分配窗口 \(window) 词元")) }
    }
}

/// The host supplies only verified combinations. Do not infer install permission from a preview.
struct ModelPackageOptionsView: View {
    let container: AppContainer
    private var workspace: NativeChatWorkspace { container.nativeWorkspace }
    @State private var job: NativePackageReply.Job?
    @State private var active: NativePackageReply.Active?
    @State private var localWeights: [NativePackageReply.LocalWeights] = []
    @State private var installed: Set<String>?
    @State private var canCheckUpdates = false
    private struct FolderInstall {
        let option: NativeModelPackageOption
        let folder: URL?
    }
    @State private var pendingInstall: FolderInstall?
    @State private var revision = 0
    @State private var sending = false
    @State private var notice: String?
    @State private var confirmation: Confirmation?

    private struct Confirmation: Identifiable {
        var id: String
        var title: String
        var detail: String
        var operation: NativePackageAction
    }
    let options: [NativeModelPackageOption]
    let query: String
    let refresh: Int

    private func reason(_ code: String) -> String {
        switch code {
        case "architecture": return "需要 Apple 芯片"
        case "os": return "系统版本过低"
        case "memory": return "内存不足"
        case "disk": return "可用磁盘空间不足"
        default: return "暂时无法确认兼容性"
        }
    }

    private func size(_ bytes: Int64) -> String {
        bytes == 0 ? "0 字节" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func preview(_ option: NativeModelPackageOption, scope: String, folder: URL? = nil, mirror: String? = nil) {
        guard !sending, let manage = workspace.managePackages else { return }
        sending = true
        notice = nil
        Task {
            defer { sending = false }
            do {
                let plan = try await manage(.preview(option.id, scope, folder, mirror: mirror))
                guard let id = plan.planId, let download = plan.downloadBytes, let required = plan.requiredBytes else {
                    notice = "未收到完整预览，请重新选择。"
                    return
                }
                let upgrade = scope == "upgrade"
                let full = scope == "full" || upgrade
                var lines: [String] = []
                if upgrade {
                    guard plan.weightsReused == true else { notice = interfaceText("无法复用已登记权重。"); return }
                    if let component = option.components.first(where: { $0.hasPrefix("lumi-" + option.runnerId + "@") }) {
                        lines.append(component)
                    }
                    lines.append(interfaceText("只更新加速包，保留当前 Core 和已登记权重。可以回滚至上一版本。"))
                } else if full {
                    lines.append(folder.map { "本机权重 · " + $0.lastPathComponent } ?? "使用已识别的本机权重")
                }
                if download > 0 {
                    let provider = mirror == "huggingface" ? "Hugging Face" : "GitHub"
                    lines.append(option.offlineMirror == true ? "内测使用本机镜像模拟 \(provider)，不访问公网。" : "加速包来自 \(provider)。")
                    lines.append("预计传输 \(size(download))，额外需要 \(size(required))。")
                } else {
                    lines.append("已找到所需组件，无需下载。额外需要 \(size(required))。")
                }
                lines.append(full ? "验证通过后启用，当前对话不会自动切换。" : "只安装加速包，不下载权重或切换模型。")
                confirmation = Confirmation(id: id, title: (upgrade ? interfaceText("更新加速包") : full ? "启用模型" : "安装加速包") + " · " + option.displayName,
                    detail: lines.joined(separator: "\n"), operation: .confirm(id))
            } catch { notice = error.localizedDescription }
        }
    }

    private func useFolder(_ item: NativeModelPackageOption, url: URL?) {
        if item.dualSource == true && !packageInstalled(item) {
            pendingInstall = FolderInstall(option: item, folder: url)
        } else {
            preview(item, scope: "full", folder: url)
        }
    }

    private func chooseFolder(_ item: NativeModelPackageOption) {
        guard !sending else { return }
        sending = true
        Task {
            do {
                let url = try await MacWeightPicker.folder.choose()
                sending = false
                guard let url, options.contains(item) else { return }
                useFolder(item, url: url)
            } catch {
                sending = false
                notice = error.localizedDescription
            }
        }
    }

    private func submit(_ action: NativePackageAction) {
        guard !sending, let manage = workspace.managePackages else { return }
        sending = true
        notice = nil
        Task {
            defer { sending = false; revision += 1 }
            do {
                let reply = try await manage(action)
                job = reply.job
            } catch { notice = error.localizedDescription }
        }
    }

    private func checkUpdates(mirror: String) {
        guard !sending, let manage = workspace.managePackages else { return }
        sending = true
        notice = nil
        Task {
            defer { sending = false; revision += 1 }
            do {
                let result = try await manage(.checkUpdates(mirror: mirror))
                notice = result.updated == true ? interfaceText("已验证新目录。查看模型卡片，确认后才会安装。") : interfaceText("已是最新签名目录。")
            } catch {
                notice = interfaceText("未能获取兼容的签名目录，保留当前安装。")
            }
        }
    }

    private func follow() async {
        guard let manage = workspace.managePackages else { return }
        do {
            var result = try await manage(.catalog)
            while !Task.isCancelled {
                if let allowed = result.canCheckUpdates { canCheckUpdates = allowed }
                active = result.active
                job = result.job
                if let weights = result.localWeights { localWeights = weights }
                if let components = result.installedComponents { installed = Set(components) }
                guard let current = result.job, current.running else {
                    return
                }
                try await Task.sleep(for: .seconds(1))
                result = try await manage(.job(current.jobId))
                guard result.job?.jobId == current.jobId else { return }
                if result.job?.running == false { result = try await manage(.catalog) }
            }
        } catch {
            if !Task.isCancelled { notice = error.localizedDescription }
        }
    }

    private func phase(_ item: NativePackageReply.Job) -> String {
        switch item.status {
        case "queued": return "已排队"
        case "downloading": return options.first?.localWeightsOnly == true ? "正在准备本机加速包" : "正在下载"
        case "verifying":
            if let progress = item.phaseProgress, progress.done < progress.total { return "正在校验权重" }
            return "正在校验和解包加速组件"
        case "waitingForIdle": return "等待当前对话和登记任务结束"
        case "preparing": return item.scope == "rollback" ? "正在恢复原绑定" : "正在登记权重"
        case "probing": return "正在检查加速包与权重"
        case "committing": return "正在切换本机服务"
        case "completed":
            if item.scope == "components" { return "加速包已安装，选择权重后可启用。" }
            if item.scope == "weights" { return "权重已下载，安装匹配的加速包后可启用。" }
            return item.scope == "rollback" ? "已恢复上一版本" : "模型已启用，请在聊天中选择。"
        case "cancelled": return "已取消，可重新预览并续传。"
        default:
            switch item.code {
            case "restore_failed": return "旧服务恢复失败，请重新启动并检查本机组件。"
            case "interrupted": return "任务中断，重新预览可续传。"
            case "digest_mismatch", "signature_invalid": return "文件或签名未通过校验，未切换。"
            case "memory_limit": return "当前内存预算不足，未切换。"
            case "memory_headroom": return "当前可用内存不足，请关闭部分应用释放内存后重试，未切换。"
            case "source_invalid": return "引擎无法登记这组权重。请检查模型格式和分片索引，原配置已保留。"
            case "core_conflict": return "该核心不支持当前所有模型，请选择兼容的版本。"
            case "weights_mismatch", "source_changed": return "权重与目录不符或文件已变化，未切换。"
            default: return "任务失败，请检查网络和组件后重新预览。"
            }
        }
    }

    private func selectableModel(_ id: String) -> NativeHostModel? {
        workspace.models.first { route in
            route.id == "lumi-managed:" + id && route.hasVerifiedLocalWeights &&
                container.chat.canSelectHostModel(route, inOrdinaryChat: true)
        }
    }

    @ViewBuilder private var statusRows: some View {
        if let job {
            HStack {
                VStack(alignment: .leading) {
                    Text(phase(job))
                    if let progress = job.phaseProgress {
                        ProgressView(value: Double(progress.done), total: Double(progress.total))
                        Text(size(progress.done) + " / " + size(progress.total)).font(.caption)
                    } else if job.running { ProgressView().controlSize(.small) }
                }
                Spacer()
                if job.running && job.status != "committing" {
                    Button("取消") { submit(.cancel(job.jobId)) }.disabled(sending)
                }
            }.buttonStyle(.bordered)
        }
        if let generation = active?.previous {
            let previous = options.filter { active?.previousCombinationIds?.contains($0.id) == true }
            let names = previous.map(\.displayName).joined(separator: "、")
            let title = "恢复上次的模型配置"
            Button(title) {
                confirmation = Confirmation(id: generation, title: title,
                    detail: (names.isEmpty ? "" : "恢复后启用 " + names + "。\n") +
                        "等待当前推理结束，重新检查上次使用的组件和权重。保留下载文件和对话记录。",
                    operation: .rollback(generation))
            }.disabled(sending || job?.running == true)
                .accessibilityIdentifier("espa.models.package.rollback")
        }
        if let notice {
            HStack {
                Text(notice).foregroundStyle(.secondary)
                Button("刷新状态") { self.notice = nil; revision += 1 }
            }
        }
    }

    private func matchedWeights(_ item: NativeModelPackageOption) -> Bool {
        localWeights.contains { $0.status == "present" && ($0.weightsId ?? $0.id) == item.weightsId }
    }

    private func chatRoute(_ item: NativeModelPackageOption) -> String? {
        (active?.modelIdsByCombination?[item.id] ?? active?.updates?[item.id])?.last { selectableModel($0) != nil }
    }

    private func packageInstalled(_ item: NativeModelPackageOption) -> Bool {
        // Covers manual installs, components pulled in during weight registration,
        // and a restored generation. A bundled Core on its own is insufficient.
        if let installed { return item.hasInstalledPackage(in: installed) }
        return active?.combinationIds?.contains(item.id) == true
    }

    private func canManage(_ item: NativeModelPackageOption) -> Bool {
        workspace.managePackages != nil && item.supportsPackageInstall && installed != nil &&
            !sending && job?.running != true && !item.blockers.contains(where: { $0 != "disk" })
    }

    @ViewBuilder private func installButton(_ item: NativeModelPackageOption) -> some View {
        if active?.updates?[item.id]?.isEmpty == false {
            Menu {
                Button(interfaceText("从 GitHub 更新")) { preview(item, scope: "upgrade", mirror: "github") }
                if item.dualSource == true {
                    Button(interfaceText("从 Hugging Face 更新")) { preview(item, scope: "upgrade", mirror: "huggingface") }
                }
            } label: {
                Label(interfaceText("更新加速包"), systemImage: "arrow.down.circle")
            }
            .fixedSize().disabled(!canManage(item))
            .accessibilityIdentifier("espa.models.upgrade." + item.id)
        } else if packageInstalled(item) {
            Label("加速包已安装", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("espa.models.installed." + item.id)
        } else {
            Menu {
                Button("GitHub 安装") {
                    preview(item, scope: "components", mirror: item.dualSource == true ? "github" : nil)
                }
                if item.dualSource == true {
                    Button("Hugging Face 安装") { preview(item, scope: "components", mirror: "huggingface") }
                }
                if item.offlineMirror == true {
                    Divider()
                    Text("内测使用本机镜像，不访问公网。")
                }
            } label: {
                Label("安装加速包", systemImage: "shippingbox")
            }
            .fixedSize()
            .disabled(!canManage(item))
            .accessibilityIdentifier("espa.models.components." + item.id)
        }
    }

    @ViewBuilder private func folderButton(_ item: NativeModelPackageOption) -> some View {
        let matches = localWeights.filter { $0.status == "present" && ($0.weightsId ?? $0.id) == item.weightsId }
        // The host only automatically resolves a unique managed folder in local-only mode.
        if item.requiresLocalWeights && matches.count == 1 && active?.combinationIds?.contains(item.id) != true {
            Menu {
                Button("使用已识别的本机权重") { useFolder(item, url: nil) }
                Button("选择其他文件夹…") { chooseFolder(item) }
            } label: {
                Label("选择本地权重文件夹", systemImage: "folder")
            }.fixedSize()
        } else {
            Button("选择本地权重文件夹…", systemImage: "folder") { chooseFolder(item) }
        }
    }

    @ViewBuilder private func downloadButton(_ item: NativeModelPackageOption) -> some View {
        if let source = ModelWeightSource.lookup(item.weightsId) {
            switch source.match {
            case .exact:
                Link(destination: source.page) {
                    Label("下载模型权重", systemImage: "arrow.up.right")
                }
            case .split:
                Menu {
                    Link("ISTA-DASLab · 4 个分片和 Engram", destination: source.page)
                    Link("Unsloth · Q8 首片和 dspark", destination: ModelWeightSource.iq2Supplement)
                } label: {
                    Label("下载模型权重", systemImage: "arrow.up.right")
                }.fixedSize()
            case .restricted, .reference:
                Link(destination: source.page) {
                    Label(source.match == .restricted ? "查看授权下载页" : "查看量化来源", systemImage: "arrow.up.right")
                }
            }
        } else {
            Text("暂无已核实的下载页").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func weightNote(_ item: NativeModelPackageOption) -> some View {
        switch ModelWeightSource.lookup(item.weightsId)?.match {
        case .split:
            Text("需将 IQ2_XXS 的 4 个分片、Engram、UD-Q8_K_XL 首片和 dspark Q8_0 共 7 个文件放在同一目录。")
        case .reference:
            Text("此版本需专用本地权重。公开量化文件与此版本不匹配，来源页仅供参考。")
        case .restricted:
            Text("需向发布方申请访问。公开模板与本机版本不同，选择文件夹后还需校验。")
        default:
            if item.weightsId == "qwen38-gsq-rco-q2-0" {
                Text("将两个分片保存在 Q2_0 子目录中，选择它的上一级文件夹。")
            }
        }
    }

    @ViewBuilder private func card(_ item: NativeModelPackageOption) -> some View {
        let enabled = active?.combinationIds?.contains(item.id) == true || active?.updates?[item.id]?.isEmpty == false
        let ready = chatRoute(item) != nil
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: item.displayName).font(.headline)
                Spacer(minLength: 8)
                if ready {
                    Label("可用于聊天", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else if enabled {
                    Text("已登记，暂不可用").foregroundStyle(.secondary)
                } else if matchedWeights(item) {
                    Text("已识别本机权重，待校验").foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 12) {
                Text(verbatim: item.format + " · " + size(item.weightBytes))
                if !item.blockers.isEmpty {
                    Label(item.blockers.map { code in
                        code == "memory" ? "至少需要 " + ByteCountFormatter.string(fromByteCount: item.minMemoryBytes, countStyle: .binary) + " 内存" : reason(code)
                    }.joined(separator: " · "), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                }
            }.font(.callout).foregroundStyle(.secondary)
            let states = (active?.modelIdsByCombination?[item.id] ?? active?.updates?[item.id] ?? []).compactMap {
                workspace.modelMemory["lumi-managed:" + $0]
            }
            if !states.isEmpty || item.weightsId == "qwen38-gsq-rco-q2-0" {
                if !item.blockers.contains("memory") {
                    let minimum = String(format: "%.2f GiB", Double(item.minMemoryBytes) / 1_073_741_824)
                    Text(interfaceText("最低设备内存 \(minimum)"))
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let memory = states.first(where: { $0.window != nil }) ?? states.first {
                    EngineMemoryStatus(memory: memory)
                } else {
                    Text(enabled ? interfaceText("当前组件暂未报告加速状态") : interfaceText("启用模型后显示引擎预算与加速状态"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            weightNote(item).font(.caption).foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { actions(item) }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) { actions(item) }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.primary.opacity(0.08)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("espa.models.combination." + item.id)
    }

    @ViewBuilder private func actions(_ item: NativeModelPackageOption) -> some View {
        installButton(item)
        folderButton(item)
            .buttonStyle(.bordered)
            .disabled(!canManage(item))
            .accessibilityIdentifier("espa.models.reuse." + item.id)
        downloadButton(item)
            .accessibilityIdentifier("espa.models.download." + item.id)
    }

    private var libraryHeader: some View {
        let models = workspace.models.filter { $0.hasVerifiedLocalWeights && container.chat.canSelectHostModel($0, inOrdinaryChat: true) }
        let labels = ModelDisplayLabel.hostPickerLabels(models)
        return VStack(alignment: .leading, spacing: 6) {
            if !models.isEmpty {
                Menu("用于聊天") {
                    ForEach(models) { model in
                        Button(labels[model.id] ?? model.selectionLabel) {
                            do {
                                try container.chat.selectModelFromLibrary(model)
                                container.navigationRequest = .chat
                            } catch { notice = error.localizedDescription }
                        }
                    }
                }
                .fixedSize()
                .disabled(container.chat.modelSelectionBlocker != nil || job?.running == true)
                .accessibilityIdentifier("espa.models.use")
            }
            if let blocker = container.chat.modelSelectionBlocker {
                Text(blocker).foregroundStyle(.secondary)
            }
            if options.contains(where: { $0.localWeightsOnly == true }) {
                Text("将完整权重放入下方目录的独立子文件夹。选择文件夹时可一起安装加速包。")
                Text(verbatim: "~/Library/Application Support/ESPA2-Dev/home/models/")
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
            if canCheckUpdates {
                Menu {
                    Button("GitHub") { checkUpdates(mirror: "github") }
                    Button("Hugging Face") { checkUpdates(mirror: "huggingface") }
                } label: {
                    Label(interfaceText("检查加速包更新"), systemImage: "arrow.clockwise")
                }
                .fixedSize()
                .disabled(sending || job?.running == true)
                .help(interfaceText("从所选来源获取签名目录，不自动安装。"))
                .accessibilityIdentifier("espa.models.check-updates")
            }
            if workspace.managePackages == nil { Text("当前只能浏览模型。请检查本机模型服务。") }
            else if installed == nil && notice == nil { ProgressView("正在检查安装状态…").controlSize(.small) }
        }
        .font(.callout).foregroundStyle(.secondary)
    }

    var body: some View {
        let visible = ModelPackageFilter().visible(options, query: query, active: active?.combinationIds ?? [], history: false)
        VStack(alignment: .leading, spacing: 14) {
            libraryHeader
            if workspace.managePackages != nil { statusRows }
            if visible.isEmpty { Text("未找到匹配的模型").foregroundStyle(.secondary) }
            ForEach(visible) { item in card(item) }
        }
        .task(id: [revision, refresh]) { await follow() }
        .confirmationDialog("启用此模型还需安装加速包", isPresented: Binding(
            get: { pendingInstall != nil }, set: { if !$0 { pendingInstall = nil } }
        ), titleVisibility: .visible, presenting: pendingInstall) { pending in
            Button("GitHub 安装") { preview(pending.option, scope: "full", folder: pending.folder, mirror: "github") }
            Button("Hugging Face 安装") { preview(pending.option, scope: "full", folder: pending.folder, mirror: "huggingface") }
            Button("取消", role: .cancel) {}
        } message: { pending in
            Text(pending.option.offlineMirror == true ? "内测使用本机镜像，不访问公网。" : "只安装缺少的组件，复用所选权重。")
        }
        .alert(item: $confirmation) { plan in
            Alert(title: Text(plan.title), message: Text(plan.detail),
                  primaryButton: .default(Text("确认")) { submit(plan.operation) },
                  secondaryButton: .cancel(Text("取消")))
        }
    }
}
#endif
