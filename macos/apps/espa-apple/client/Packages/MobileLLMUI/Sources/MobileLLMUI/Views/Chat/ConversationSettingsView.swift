// SPDX-License-Identifier: MIT

import SwiftUI
import AppUI
import AgentContracts
import AgentRuntime
import LLMCore

/// Per-conversation settings (spec §20): reasoning + effort, approval mode, context, sampling, and the
/// reserved future slots (folder/file access and a shell terminal). Opened from the conversation's
/// top-right Settings button; New Chat lives in the list and ⌘N.
struct ConversationSettingsView: View {
    let container: AppContainer
    @Environment(\.dismiss) private var dismiss

    private var chat: ChatStore { container.chat }
    private var settings: AppSettings { container.settings }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.xl) {
                    reasoningSection
                    #if os(macOS)
                    if chat.workspaceMode == .chat {
                        EmptyView()
                    } else if chat.usesHost {
                        Text("宿主聊天、项目和工作区任务使用输入框的审批设置。切换后从下一次提交生效。")
                            .scaledFont(.callout)
                            .foregroundStyle(Theme.textSecondary)
                    } else {
                        approvalSection
                    }
                    #else
                    approvalSection
                    #endif
                    contextSection
                    samplingSection
                    if chat.workspaceMode == .epsa { futureSection }
                }
                .padding(Theme.Space.lg)
                .frame(maxWidth: 640).frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.bg)
            .navigationTitle("Conversation settings")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            #if os(macOS)
            .frame(minWidth: 480, minHeight: 560)
            #endif
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text.uppercased())
            .scaledFont(.caption2, weight: .semibold)
            .foregroundStyle(Theme.textTertiary)
    }

    // MARK: Reasoning

    private var reasoningSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            sectionTitle("Reasoning")
            Toggle(isOn: Binding(get: { chat.composerThinkingEnabled },
                                 set: { chat.composerThinkingEnabled = $0 })) {
                Text("Thinking").scaledFont(.subheadline).foregroundStyle(Theme.textPrimary)
            }
            .tint(Theme.accent)
            HStack {
                Text("Effort").scaledFont(.subheadline).foregroundStyle(Theme.textSecondary)
                Spacer()
                Menu {
                    ForEach(ReasoningEffort.allCases, id: \.self) { effort in
                        Button { chat.conversationReasoningEffort = effort } label: {
                            if chat.effectiveReasoningEffort == effort {
                                Label(effort.rawValue.capitalized, systemImage: "checkmark")
                            } else {
                                Text(effort.rawValue.capitalized)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(chat.effectiveReasoningEffort.rawValue.capitalized)
                        Image(systemName: "chevron.up.chevron.down").scaledFont(.caption2)
                    }
                    .foregroundStyle(Theme.accent)
                }
            }
            Text("Effort applies to services that expose a reasoning-effort knob; local engines treat it "
                 + "as advisory. Medium is the default.")
                .scaledFont(.caption).foregroundStyle(Theme.textTertiary)
        }
        .padding(Theme.Space.md)
        .studioCard()
    }

    // MARK: Approval

    private var approvalSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            sectionTitle("Swift 直连审批")
            approvalOption("每步确认", mode: .ask,
                           detail: "每个独立工具动作都需确认，包括读取和搜索。")
            approvalOption("自动执行", mode: .safePreset,
                           detail: "自动执行已授权的低风险操作。对外发送和重要写入仍需最终确认。")
            if chat.conversationApprovalMode != nil {
                Divider()
                Button(role: .destructive) {
                    chat.conversationApprovalMode = nil
                } label: {
                    HStack(spacing: Theme.Space.sm) {
                        Image(systemName: "arrow.uturn.backward")
                            .foregroundStyle(Theme.textTertiary)
                        Text("恢复默认设置（自动执行）")
                            .scaledFont(.subheadline)
                            .foregroundStyle(Theme.textPrimary)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("approval.reset-default")
            }
            Text("仅对本对话的下一次及后续请求生效。使用云模型仍需单独授权。")
                .scaledFont(.caption).foregroundStyle(Theme.textTertiary)
        }
        .padding(Theme.Space.md)
        .studioCard()
    }

    private func approvalOption(
        _ title: String,
        mode: AgentApprovalMode?,
        detail: String
    ) -> some View {
        let isSelected = mode.map { chat.effectiveApprovalMode == $0 } ?? false
        return Button {
            chat.conversationApprovalMode = mode
        } label: {
            HStack(alignment: .top, spacing: Theme.Space.sm) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).scaledFont(.subheadline).foregroundStyle(Theme.textPrimary)
                    Text(detail).scaledFont(.caption).foregroundStyle(Theme.textTertiary)
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Context

    private var contextSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            sectionTitle(interfaceText("上下文"))
            HStack {
                Text(interfaceText("上下文长度")).scaledFont(.subheadline).foregroundStyle(Theme.textSecondary)
                Spacer()
                Menu {
                    Button {
                        chat.setConversationContextLength(nil)
                    } label: {
                        if chat.conversationContextOverride == nil {
                            Label("Follow settings (\((contextDefault == 0 ? "Auto" : contextDefault.formatted())))",
                                  systemImage: "checkmark")
                        } else {
                            Text("Follow settings (\((contextDefault == 0 ? "Auto" : contextDefault.formatted())))")
                        }
                    }
                    if !chat.isOnlineActive {
                        Button { chat.setConversationContextLength(0) } label: {
                            if chat.conversationContextOverride == 0 {
                                Label(interfaceText("自动"), systemImage: "checkmark")
                            } else {
                                Text(interfaceText("自动"))
                            }
                        }
                    }
                    Divider()
                    ForEach(contextOptions, id: \.self) { n in
                        Button {
                            chat.setConversationContextLength(n)
                        } label: {
                            if chat.conversationContextOverride == n {
                                Label(n.formatted(), systemImage: "checkmark")
                            } else {
                                Text(n.formatted())
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(contextShown.formatted())
                        Image(systemName: "chevron.up.chevron.down").scaledFont(.caption2)
                    }
                    .foregroundStyle(Theme.accent)
                }
            }
            Text(contextFootnote).scaledFont(.caption).foregroundStyle(Theme.textTertiary)
        }
        .padding(Theme.Space.md)
        .studioCard()
    }

    private var contextOptions: [Int] {
        if chat.isOnlineActive { return OnlineModelIdentity.contextLadder }
        if let host = chat.activeHostContextModel {
            return host.chatContextOptions
        }
        guard let model = chat.activeModel?.model else { return ContextPolicy.ladder }
        return ContextPolicy.options(for: model)
    }

    private var contextDefault: Int {
        chat.isOnlineActive ? settings.onlineContextLength : settings.contextLength
    }

    private var contextShown: Int {
        chat.composerContextCapacity
    }

    private var contextFootnote: String {
        #if os(macOS)
        if chat.usesHost, chat.activeConversation?.botID == nil {
            return interfaceText("下一轮文字对话生效。自动目标为 \(ContextPolicy.automaticChatTarget.formatted()) tokens。ESPA 根据模型和可用内存确定上限，接近上限时自动整理历史并继续。")
        }
        #endif
        if chat.isOnlineActive {
            return "Online services use the setting up to the service window; device RAM doesn't bind it."
        }
        return "Local models are clamped by their native context and device memory."
    }

    // MARK: Sampling

    private var samplingSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            sectionTitle("Sampling")
            samplingRow("Temperature", value: String(format: "%.2f", chat.conversationTemperature),
                        options: [0.0, 0.2, 0.5, 0.7, 0.9, 1.0],
                        defaultLabel: String(format: "%.2f", settings.temperature),
                        selected: { chat.conversationSamplingOverride?.temperature },
                        set: { chat.setConversationTemperature($0) })
            samplingRow("Top-p", value: String(format: "%.2f", chat.conversationTopP),
                        options: [0.8, 0.9, 0.95, 1.0],
                        defaultLabel: String(format: "%.2f", settings.topP),
                        selected: { chat.conversationSamplingOverride?.topP },
                        set: { chat.setConversationTopP($0) })
            samplingRow("Max tokens", value: chat.conversationOutputBudgetLabel,
                        options: chat.isOnlineActive
                            ? [0, 512, 1_024, 2_048, 4_096, 8_192, 16_384]
                            : [0, 512, 1_024, 2_048, 4_096],
                        defaultLabel: chat.isOnlineActive
                            ? (settings.onlineMaxTokens == 0 ? "Auto" : "\(settings.onlineMaxTokens)")
                            : (settings.maxTokens == 0 ? "Auto" : "\(settings.maxTokens)"),
                        selected: { chat.conversationSamplingOverride?.maxTokens.map(Double.init) },
                        set: { chat.setConversationMaxTokens($0.map(Int.init)) },
                        label: {
                            $0 == 0 ? "Auto (model max)" : "\(Int($0))"
                        })
            if chat.isOnlineActive {
                Text("Auto lets the online service use the model's own output maximum; explicit values clamp to the service window.")
                    .scaledFont(.caption).foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(Theme.Space.md)
        .studioCard()
    }

    private func samplingRow<Value: Hashable>(
        _ title: String,
        value: String,
        options: [Value],
        defaultLabel: String,
        selected: @escaping () -> Value?,
        set: @escaping (Value?) -> Void,
        label: @escaping (Value) -> String = { String(describing: $0) }
    ) -> some View {
        HStack {
            Text(title).scaledFont(.subheadline).foregroundStyle(Theme.textSecondary)
            Spacer()
            Menu {
                Button { set(nil) } label: {
                    if selected() == nil {
                        Label("Follow (\(defaultLabel))", systemImage: "checkmark")
                    } else {
                        Text("Follow (\(defaultLabel))")
                    }
                }
                Divider()
                ForEach(options, id: \.self) { option in
                    Button { set(option) } label: {
                        if selected() == option {
                            Label(label(option), systemImage: "checkmark")
                        } else {
                            Text(label(option))
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(value)
                    Image(systemName: "chevron.up.chevron.down").scaledFont(.caption2)
                }
                .foregroundStyle(Theme.accent)
            }
        }
    }

    // MARK: Future slots

    private var futureSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            sectionTitle("Workspace")
            futureRow("Files", systemImage: "folder", detail: "Folder browsing and file reading — coming soon")
            futureRow("Terminal", systemImage: "terminal", detail: "Shell terminal window — coming soon")
        }
        .padding(Theme.Space.md)
        .studioCard()
    }

    private func futureRow(_ title: String, systemImage: String, detail: String) -> some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: systemImage).foregroundStyle(Theme.textTertiary).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).scaledFont(.subheadline).foregroundStyle(Theme.textSecondary)
                Text(detail).scaledFont(.caption).foregroundStyle(Theme.textTertiary)
            }
            Spacer()
        }
    }
}
