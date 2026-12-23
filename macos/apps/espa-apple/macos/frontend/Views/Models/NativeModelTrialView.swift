// SPDX-License-Identifier: MIT
#if os(macOS)
import SwiftUI
import AppUI
import MobileLLMUI

struct NativeModelTrialView: View {
    let workspace: NativeChatWorkspace
    var initialModelID: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var models: [NativeModelTrialResponse.Model] = []
    @State private var selection: String?
    @State private var prompt = ""
    @State private var focused = false
    @State private var loading = true
    @State private var submitting = false
    @State private var cancelling = false
    @State private var job: NativeModelTrialResponse.Job?
    @State private var catalogError: String?
    @State private var jobError: String?
    @State private var refresh = 0

    private var selectedModel: NativeModelTrialResponse.Model? { models.first { $0.id == selection } }
    private var canRun: Bool {
        guard let selectedModel, job?.active != true, !submitting, !cancelling else { return false }
        if workspace.lastModelTrialID != nil && job == nil && jobError == nil { return false }
        return !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && prompt.utf8.count <= selectedModel.maxPromptBytes
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(interfaceText("Mac 模型试跑")).scaledFont(.title2, weight: .bold)
            if loading {
                ProgressView(interfaceText("正在查看本机模型"))
            } else if let catalogError {
                Text(catalogError).foregroundStyle(.secondary)
                Button(interfaceText("重新查看模型")) { Task { await loadCatalog() } }
            } else if models.isEmpty {
                Text(initialModelID == nil ? interfaceText("此 Mac 暂无可试跑的本机模型。") : interfaceText("此模型当前无法试跑。"))
                    .foregroundStyle(.secondary)
            } else {
                Picker(interfaceText("本机模型"), selection: $selection) {
                    ForEach(models) { Text($0.displayLabel).tag(Optional($0.id)) }
                }
                .disabled(job?.active == true || submitting)
                PrivacyMarkedTextEditor(text: $prompt, focused: $focused, placeholder: interfaceText("输入一条短提示"),
                                        identifier: "espa.lumi-trial.prompt")
                if let selectedModel, prompt.utf8.count > selectedModel.maxPromptBytes {
                    Text(interfaceText("提示超出此模型的试跑长度。")).scaledFont(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button(interfaceText("开始试跑")) { Task { await start() } }
                        .disabled(!canRun)
                        .accessibilityIdentifier("espa.lumi-trial.start")
                    if job?.active == true || (job == nil && workspace.lastModelTrialID != nil) {
                        Button(interfaceText("取消试跑")) { Task { await cancel() } }
                            .accessibilityIdentifier("espa.lumi-trial.cancel")
                            .disabled(cancelling || job?.status == .cancelling)
                    }
                }
            }
            if submitting || job?.active == true {
                ProgressView(job?.status == .cancelling ? interfaceText("正在停止") : interfaceText("Mac 正在试跑"))
            } else if let job, initialModelID == nil || job.modelId == initialModelID {
                switch job.status {
                case .completed:
                    if let text = job.text {
                        Text(interfaceText("生成片段")).scaledFont(.caption).foregroundStyle(.secondary)
                        SensitiveChatText.plain(text).textSelection(.enabled)
                    }
                case .failed:
                    Text(job.error ?? interfaceText("Mac 无法完成试跑。")).foregroundStyle(.secondary)
                case .cancelled: Text(interfaceText("试跑已取消。")).foregroundStyle(.secondary)
                case .running, .cancelling: EmptyView()
                }
            }
            if let jobError {
                Text(jobError).foregroundStyle(.secondary)
                if workspace.lastModelTrialID != nil { Button(interfaceText("刷新状态")) { refresh += 1 } }
            }
            HStack { Spacer(); Button(interfaceText("关闭")) { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(24)
        .frame(width: 450)
        .task(id: workspace.online) { await loadCatalog() }
        .task(id: PollScope(id: workspace.lastModelTrialID, online: workspace.online, refresh: refresh)) { await poll() }
    }

    private struct PollScope: Equatable { let id: String?; let online: Bool; let refresh: Int }

    private func loadCatalog() async {
        loading = true
        defer { loading = false }
        guard let manage = workspace.manageModelTrials else {
            catalogError = interfaceText("Mac 试跑服务暂不可用。")
            return
        }
        do {
            let result = try await manage(.catalog)
            models = (result.models ?? []).filter { $0.canRunOnMac && (initialModelID == nil || $0.id == initialModelID) }
            if selectedModel == nil { selection = models.first?.id }
            catalogError = nil
        } catch where !Task.isCancelled { catalogError = error.localizedDescription }
        catch {}
    }

    private func start() async {
        guard canRun, let manage = workspace.manageModelTrials, let model = selectedModel else { return }
        let id = UUID().uuidString.lowercased()
        let workspaceID = workspace.workspaceID
        let input = prompt
        focused = false
        jobError = nil
        job = nil
        submitting = true
        defer { submitting = false }
        do {
            let result = try await manage(.run(id: id, modelId: model.id, prompt: input))
            accept(result, id: id)
        } catch {
            jobError = error.localizedDescription
        }
        // Keep the original ID after transport loss, so reopening or refreshing checks the same request.
        if workspace.workspaceID == workspaceID { workspace.lastModelTrialID = id }
    }

    private func cancel() async {
        guard !cancelling, let id = workspace.lastModelTrialID, let manage = workspace.manageModelTrials else { return }
        cancelling = true
        defer { cancelling = false }
        do {
            let result = try await manage(.cancel(id))
            if workspace.lastModelTrialID == id, accept(result, id: id) { refresh += 1 }
        } catch { jobError = error.localizedDescription }
    }

    private func poll() async {
        guard let id = workspace.lastModelTrialID else {
            if !submitting { job = nil }
            return
        }
        guard let manage = workspace.manageModelTrials else {
            jobError = interfaceText("Mac 试跑服务暂不可用。")
            return
        }
        do {
            repeat {
                let result = try await manage(.status(id))
                try Task.checkCancellation()
                guard workspace.lastModelTrialID == id, accept(result, id: id), job?.active == true else { return }
                try await Task.sleep(for: .seconds(2))
            } while !Task.isCancelled
        } catch where !Task.isCancelled {
            if workspace.lastModelTrialID == id { jobError = error.localizedDescription }
        } catch {}
    }

    @discardableResult
    private func accept(_ response: NativeModelTrialResponse, id: String) -> Bool {
        guard let receipt = response.job, receipt.id == id else {
            jobError = interfaceText("Mac 未能确认本次试跑。")
            return false
        }
        if job?.id != receipt.id, initialModelID == nil { selection = receipt.modelId }
        job = receipt
        jobError = nil
        return true
    }
}
#endif
