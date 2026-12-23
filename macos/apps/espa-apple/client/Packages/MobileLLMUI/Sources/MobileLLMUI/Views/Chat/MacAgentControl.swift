// SPDX-License-Identifier: MIT
#if os(macOS)
import SwiftUI
import AppUI

struct AgentConfirmation: Identifiable {
    let id = UUID()
    let title, detail, button: String
    let request: AgentControlRequest
    var destructive = true
}

struct AgentSkillDraft: Identifiable {
    let id = UUID()
    let state: NativeAgentControl
    let original: NativeAgentControl.Skill?
}

struct AgentSkillEditor: View {
    let draft: AgentSkillDraft
    let save: (AgentControlRequest) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(interfaceText("本地文本技能")).font(.title2.bold())
            TextField(interfaceText("技能名，例如 verify"), text: $name)
                .textFieldStyle(.roundedBorder).disabled(draft.original != nil)
                .accessibilityIdentifier("agent.skill.name")
            Text(interfaceText("小写英文字母开头，可包含数字、下划线和短横线，最多 40 字符。"))
                .font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $text).font(.body).frame(minHeight: 145)
                .accessibilityIdentifier("agent.skill.text")
            Text(interfaceText("仅保存文字指令，限 2048 字符。请勿填写凭据。保存后需重新启用。"))
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(interfaceText("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(interfaceText("保存")) {
                    let state = draft.state
                    dismiss()
                    save(.init(workspaceId: state.workspaceId, action: "saveSkill",
                               revision: state.revision, id: name, text: text))
                }.buttonStyle(.borderedProminent)
                .disabled(name.range(of: "^[a-z][a-z0-9_-]{0,39}$", options: .regularExpression) == nil ||
                          text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.utf16.count > 2048 ||
                          (draft.original == nil && draft.state.skills.contains { $0.id == name }))
            }
        }
        .padding(22).frame(width: 485)
        .onAppear {
            name = draft.original?.id ?? ""
            text = draft.original?.text ?? ""
        }
    }
}

extension MacAgentPanel {
    enum Page: CaseIterable {
        case overview, skills, connections, permissions, execution, activity
        var title: String {
            switch self {
            case .overview: interfaceText("配置")
            case .skills: interfaceText("技能")
            case .connections: "MCP"
            case .permissions: interfaceText("权限")
            case .execution: interfaceText("执行中心")
            case .activity: interfaceText("审批与记录")
            }
        }
    }

    func refresh() { Task { await load() } }

    func submit(_ input: AgentControlRequest) {
        Task { await load(input) }
    }

    func load(_ input: AgentControlRequest? = nil) async {
        guard !busy, let manage = workspace.manageAgent, let id = workspace.workspaceID, workspace.online else { return }
        busy = true
        defer { busy = false }
        warning = nil
        let read = AgentControlRequest(workspaceId: id, action: "state")
        do {
            let state = try await manage(input ?? read)
            guard workspace.workspaceID == id, workspace.online else { return }
            snapshot = state
        } catch {
            guard workspace.workspaceID == id, workspace.online, !Task.isCancelled else { return }
            warning = error.localizedDescription
            snapshot = input == nil ? nil : try? await manage(read)
        }
    }

    private func command(_ state: NativeAgentControl, _ action: String, _ id: String? = nil,
                         effect: String? = nil) -> AgentControlRequest {
        .init(workspaceId: state.workspaceId, action: action, revision: state.revision, id: id, effect: effect)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func example(_ value: String) -> some View {
        Text(verbatim: value).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
    }

    func profile(_ state: NativeAgentControl) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(interfaceText("本机回答偏好")).font(.headline)
            Picker(interfaceText("回答方式"), selection: Binding(
                get: { state.profile }, set: { submit(command(state, "profile", $0)) }
            )) {
                Text(interfaceText("标准")).tag("standard")
                Text(interfaceText("简洁")).tag("concise")
                Text(interfaceText("核算")).tag("verify")
            }.pickerStyle(.segmented).labelsHidden().disabled(busy)
                .accessibilityIdentifier("agent.profile")
            note(interfaceText("用于下一轮本机普通文字对话。核算模式会要求模型列出可检查的算式。"))
        }
    }

    func skills(_ state: NativeAgentControl) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(interfaceText("本机技能库")).font(.headline)
                Spacer()
                Button(interfaceText("新建技能"), systemImage: "plus") {
                    editing = AgentSkillDraft(state: state, original: nil)
                }.accessibilityIdentifier("agent.skill.create")
            }
            note(interfaceText("仅在关闭联网的普通文字聊天中直接输入指令。技能仅对本轮生效，不授予任何工具权限。"))
            example(interfaceText("/skill verify 9 × 7 − 8 − 14 等于多少？"))
            ForEach(state.skills) { item in
                Divider()
                HStack {
                    Text(verbatim: item.id).font(.headline)
                    Text(verbatim: "v\(item.version)").foregroundStyle(.secondary)
                    Spacer()
                    Toggle(interfaceText("启用"), isOn: Binding(get: { item.enabled }, set: { value in
                        submit(command(state, value ? "enableSkill" : "disableSkill", item.id))
                    })).toggleStyle(.switch).fixedSize().accessibilityIdentifier("agent.enable." + item.id)
                }
                Text(verbatim: item.text).textSelection(.enabled).font(.callout)
                HStack {
                    Button(interfaceText("编辑指令")) { editing = AgentSkillDraft(state: state, original: item) }
                    if item.canRollback {
                        Button(interfaceText("恢复上一版")) {
                            confirmation = .init(title: item.id, detail: interfaceText("恢复后将停用该技能。"),
                                button: interfaceText("恢复上一版"), request: command(state, "rollbackSkill", item.id))
                        }
                    }
                    Spacer()
                    Button(interfaceText("删除"), role: .destructive) {
                        confirmation = .init(title: item.id, detail: interfaceText("删除此技能及其保留的上一版本。"),
                            button: interfaceText("删除"), request: command(state, "removeSkill", item.id))
                    }
                }
            }
        }.disabled(busy)
    }

    func connections(_ state: NativeAgentControl) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("ESPA Local · stdio", systemImage: "cable.connector").font(.headline)
                Spacer()
                Text(state.connected ? interfaceText("已连接") : state.registered ?
                     interfaceText("已断开") : interfaceText("未注册"))
                    .foregroundStyle(state.connected ? Color.green : Color.secondary)
            }
            note(interfaceText("仅启动随开发版提供的只读 Node 子进程。无账号、无外部请求。退出后需手动重连。"))
            example("node --permission …/extensions/local-tools.mjs")
            HStack {
                if !state.registered {
                    Button(interfaceText("注册本机服务")) { submit(command(state, "register")) }
                        .accessibilityIdentifier("agent.mcp.register")
                } else {
                    if state.connected {
                        Button(interfaceText("断开并撤权")) { submit(command(state, "disconnect")) }
                            .accessibilityIdentifier("agent.mcp.disconnect")
                    } else {
                        Button(interfaceText("连接")) { submit(command(state, "connect")) }
                            .accessibilityIdentifier("agent.mcp.connect")
                    }
                    Button(interfaceText("移除连接"), role: .destructive) {
                        confirmation = .init(title: "ESPA Local", detail: interfaceText("停止子进程并移除注册记录。"),
                            button: interfaceText("移除连接"), request: command(state, "remove"))
                    }
                }
            }.buttonStyle(.bordered)
            Divider()
            Text(state.connected ? interfaceText("已发现的工具") : interfaceText("连接前预览")).font(.headline)
            note(interfaceText("在关闭联网的本机聊天中输入以下命令。仅将 JSON 参数传给此进程。"))
            ForEach(state.connected ? state.tools : ["sum", "text_length", "hf_snapshot"], id: \.self) { name in
                switch name {
                case "sum": example(#"/mcp sum {"values":[137,285,19]}"#)
                case "text_length": example(#"/mcp text_length {"text":"Hello"}"#)
                case "hf_snapshot":
                    note(interfaceText("用提供的 Hugging Face 论文、模型或数据集快照生成摘要。不会打开网址。"))
                    example(#"/mcp hf_snapshot {"url":"https://huggingface.co/papers/2612.04464","data":{"id":"2612.04464","title":"Example"}}"#)
                default: EmptyView()
                }
            }
        }.disabled(busy)
    }

    private func label(_ id: String) -> String {
        switch id {
        case "inherit": interfaceText("沿用原策略")
        case "ask": interfaceText("每次确认")
        case "deny": interfaceText("禁用")
        case "allow": interfaceText("允许")
        case "skill": interfaceText("加载技能")
        case "workbench": interfaceText("工作台任务")
        case "routines": interfaceText("自动例程")
        case "project": interfaceText("项目与终端")
        case "robot": interfaceText("机器人任务")
        case "browser": interfaceText("浏览器操作")
        case "connected": interfaceText("已连接")
        case "disconnected": interfaceText("已断开")
        case "saved": interfaceText("已保存")
        case "mail_send", "wechat_send", "meeting_schedule", "mac_reminder_create", "web_search", "web_fetch", "find_in_page":
            ChatTransferRecord.Step.stepName(id)
        default: id
        }
    }

    func permissions(_ state: NativeAgentControl) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(interfaceText("工作区工具权限")).font(.headline)
                Spacer()
                Button(interfaceText("全部撤销"), role: .destructive) {
                    confirmation = .init(title: interfaceText("撤销以下全部权限？"),
                        detail: interfaceText("停止相关对话，关闭 MCP 并禁用下列工具。已完成的外部操作无法撤回。"),
                        button: interfaceText("全部撤销"), request: command(state, "revokeAll"))
                }.accessibilityIdentifier("agent.revoke.all")
            }
            note(interfaceText("禁用立即阻止后续调用。更改配置会使待审批卡失效。联网、系统权限及敏感操作确认仍需单独满足。"))
            ForEach(state.rules) { rule in
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label(rule.id)).fontWeight(.medium)
                        if label(rule.id) != rule.id { Text(rule.id).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Picker(label(rule.id), selection: Binding(get: { rule.effect }, set: { effect in
                        let request = command(state, "rule", rule.id, effect: effect)
                        if effect == "allow" {
                            confirmation = .init(title: label(rule.id),
                                detail: interfaceText("自动执行模式下允许该类本机指令免单次确认。每步确认模式仍会询问。"),
                                button: label(effect), request: request, destructive: false)
                        } else { submit(request) }
                    })) {
                        ForEach(rule.choices, id: \.self) { item in Text(label(item)).tag(item) }
                    }.labelsHidden().frame(width: 148).accessibilityIdentifier("agent.rule." + rule.id)
                }
            }
        }.disabled(busy)
    }

    func reviews(_ state: NativeAgentControl) -> some View {
        ForEach(state.pending) { review in
            VStack(alignment: .leading, spacing: 11) {
                Label(interfaceText("本轮请求确认"), systemImage: "hand.raised.fill")
                    .font(.headline).foregroundStyle(.orange)
                Text(verbatim: review.operation + (review.version.map { " · v\($0)" } ?? "")).bold()
                note(interfaceText("会话") + " " + String(review.conversationId.prefix(8)) + "  ·  " +
                     interfaceText("运行") + " " + String(review.runId.prefix(8)))
                note(review.version == nil ?
                     interfaceText("目标为本机 ESPA Local。仅以下参数会送入只读工具，返回值将交给本机模型。") :
                     interfaceText("以下技能指令将用于当前本机模型请求。"))
                example(review.preview)
                TimelineView(.periodic(from: .now, by: 1)) { clock in
                    HStack {
                        Text(interfaceText("有效至") + " " + review.deadline.formatted(date: .omitted, time: .standard))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(interfaceText("拒绝")) { submit(review.decide(false)) }
                            .accessibilityIdentifier("agent.review.deny")
                        Button(interfaceText("仅允许一次")) { submit(review.decide(true)) }
                            .buttonStyle(.borderedProminent).accessibilityIdentifier("agent.review.once")
                    }.disabled(busy || review.deadline <= clock.date)
                }
            }
            .padding(16)
            .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    func activity(_ state: NativeAgentControl) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if state.pending.isEmpty { Label(interfaceText("暂无待审批请求"), systemImage: "checkmark.circle") }
            note(interfaceText("仅保留宿主本次启动的最近 40 条配置与扩展活动。普通内置工具审批仍在对应对话中显示。"))
            ForEach(state.history) { item in
                Divider()
                HStack {
                    Text(label(item.operation)).fontWeight(.medium)
                    if let run = item.runId { Text(String(run.prefix(8))).font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Text(["connected", "disconnected", "saved", "allow", "ask", "inherit", "deny"].contains(item.status)
                        ? label(item.status) : ChatTransferRecord.Step.stepStatus(item.status))
                    if let time = try? Date(item.at, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
                        Text(time.formatted(date: .omitted, time: .standard)).monospacedDigit().foregroundStyle(.secondary)
                    }
                }.font(.callout)
            }
        }
    }
}
#endif
