// SPDX-License-Identifier: MIT
#if os(macOS)
import AppUI
import SwiftUI

struct WorkspaceNavigation: View {
    let store: ChatStore
    let selectMode: (ESPAMode) -> Void
    private var workspace: NativeChatWorkspace { store.nativeWorkspace }
    let modelsSelected: Bool
    let chat: () -> Void
    let models: () -> Void
    let agent: () -> Void
    let history: () -> Void
    let useClassic: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 9) {
                WorkspaceModePicker(store: store, select: selectMode)
                Spacer(minLength: 2)
                Circle().fill(workspace.online ? Color.green : Color.secondary).frame(width: 6, height: 6)
                Text(workspace.online ? interfaceText("此 Mac") : interfaceText("离线"))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Menu {
                    Button(interfaceText("导入聊天记录"), systemImage: "square.and.arrow.down", action: history)
                    Divider()
                    Button(interfaceText("切换到经典布局"), action: useClassic)
                } label: {
                    Image(systemName: "ellipsis").frame(width: 18, height: 20)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(interfaceText("布局选项"))
            }
            HStack(spacing: 6) {
                if modelsSelected {
                    destination(interfaceText("返回聊天"), "bubble.left", "chat", chat)
                } else {
                    destination(interfaceText("模型中心"), "cpu", "models", models)
                }
                if store.workspaceMode == .epsa { destination("Agent", "shield.lefthalf.filled", "agent", agent) }
            }
        }
        .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 4)
    }

    private func destination(_ name: String, _ symbol: String, _ id: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(name, systemImage: symbol)
                .font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, minHeight: 30)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(id == "agent" ? interfaceText("Agent 能力与权限") : name)
        .accessibilityIdentifier("espa.navigation." + id)
    }
}

struct MacAgentPanel: View {
    let chat: ChatStore
    @Bindable var settings: AppSettings
    @Environment(\.macChatViews) private var controls
    @Environment(\.dismiss) private var dismiss
    var workspace: NativeChatWorkspace { chat.nativeWorkspace }
    @State var page: Page = .overview
    @State var snapshot: NativeAgentControl?
    @State var busy = false
    @State var warning: String?
    @State var editing: AgentSkillDraft?
    @State var confirmation: AgentConfirmation?
    @State private var didLoad = false
    private var manifest: NativeAgentManifest? { workspace.liveAgentManifest }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "shield.lefthalf.filled").font(.title).foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text(interfaceText("Agent 能力与权限")).font(.title2.bold())
                    Text(interfaceText("此 Mac · 根据当前工作区的宿主清单显示"))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button(interfaceText("完成")) { dismiss() }
                    .keyboardShortcut(.cancelAction).accessibilityIdentifier("espa.agent.done")
            }.padding(20)
            Divider()
            if workspace.manageAgent != nil {
                HStack {
                    Picker("Agent", selection: $page) {
                        ForEach(Page.allCases, id: \.self) { tab in Text(tab.title).tag(tab) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    .accessibilityIdentifier("agent.pages")
                    Button { refresh() } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(busy).help(interfaceText("刷新配置"))
                }.padding(.horizontal, 20).padding(.top, 16)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let manifest {
                        if let warning {
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange).font(.callout)
                        }
                        if let state = snapshot, state.workspaceId == workspace.workspaceID, workspace.manageAgent != nil {
                            if !state.pending.isEmpty { reviews(state) }
                            switch page {
                            case .overview:
                                profile(state)
                                preferences(manifest)
                                capabilities(manifest)
                            case .skills: skills(state)
                            case .connections: connections(state)
                            case .permissions: permissions(state)
                            case .execution:
                                MacExecutionCenter(state: state) { job in
                                    confirmation = .init(title: interfaceText("停止此任务？"),
                                        detail: interfaceText("停止后请检查已有操作回执。已发送或已写入的内容无法自动撤回。"),
                                        button: interfaceText("停止任务"),
                                        request: .init(workspaceId: state.workspaceId, action: "stopTask",
                                                       revision: state.revision, id: job.id))
                                }
                            case .activity: activity(state)
                            }
                        } else if workspace.manageAgent == nil || page == .overview {
                            preferences(manifest)
                            capabilities(manifest)
                        } else if busy {
                            ProgressView()
                        }
                    } else {
                        Label(workspace.online ? interfaceText("当前宿主未提供兼容的能力清单。") :
                                interfaceText("本机宿主离线，暂时无法核对能力。"),
                              systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
            }
        }
        .frame(minWidth: 650, idealWidth: 730, minHeight: 480, idealHeight: 650)
        .task(id: page) {
            guard page == .execution else { return }
            while !Task.isCancelled {
                if workspace.online, confirmation == nil, !busy { await load() }
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
            }
        }
        .task(id: workspace.workspaceID) {
            snapshot = nil
            editing = nil
            confirmation = nil
            await load()
            didLoad = true
        }
        .onChange(of: workspace.agentReviewRunID) { _, id in
            if id != nil { page = .activity }
            if didLoad { refresh() }
        }
        .onChange(of: workspace.online) { _, online in
            if online { refresh() }
            else { snapshot = nil; editing = nil; confirmation = nil }
        }
        .sheet(item: $editing) { draft in
            AgentSkillEditor(draft: draft) { request in submit(request) }
        }
        .alert(confirmation?.title ?? "", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), presenting: confirmation
        ) { proposed in
            Button(interfaceText("取消"), role: .cancel) {}
            Button(proposed.button, role: proposed.destructive ? .destructive : nil) { submit(proposed.request) }
        } message: { proposed in Text(proposed.detail) }
        .background(Theme.bg)
    }

    private func preferences(_ m: NativeAgentManifest) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(interfaceText("执行策略")).font(.headline)
            if m.approvals, workspace.supportsApprovalModes, let controls {
                controls.approvalModePicker(selection: $settings.agentApprovalMode)
                Text(interfaceText("执行方式从下一轮生效。敏感操作仍需单独确认。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Label(interfaceText("当前没有可用的审批通道"), systemImage: "lock")
            }
            Divider()
            if chat.offersMacRunWebControl, chat.supportsMacRunWeb, !m.webTools.isEmpty, let controls {
                controls.runWebControl(.init(settings: settings, supportsWebPolicy: true,
                    supportsParallel: workspace.supportsMacParallelSearch, supportsMultiSource: workspace.supportsMacMultiSourceSearch, chat: nil))
            } else {
                Label(interfaceText("请在支持联网的普通文字会话中管理联网设置。"),
                      systemImage: "globe").foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 12))
    }

    private func capabilities(_ m: NativeAgentManifest) -> some View {
        let web = settings.macRunWebEnabled
        let needsWeb = interfaceText("联网已关闭")
        let unavailable = interfaceText("未提供")
        let supported = interfaceText("已支持")
        let conditional = interfaceText("按任务核验")
        return VStack(alignment: .leading, spacing: 10) {
            Text(interfaceText("宿主能力")).font(.headline)
            Text(interfaceText("清单只反映服务支持情况。每次执行仍需检查当前会话、账号与系统权限。"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            item("cpu", "OpenCode · LUMI", m.inference ? supported : unavailable, m.inference,
                 m.engine == nil ? interfaceText("引擎未启动") :
                    m.inference ? interfaceText("普通文字对话使用本机权重") :
                    interfaceText("检查模型目录与运行组件"))
            item("clock.arrow.circlepath", interfaceText("任务恢复"), m.replay ? supported : unavailable, m.replay,
                 interfaceText("断流续读，已中断的任务不会自动重做"))
            item("globe", interfaceText("网页检索"), m.webTools.isEmpty ? unavailable : web ? conditional : needsWeb,
                 !m.webTools.isEmpty && web, m.webTools.map(ChatTransferRecord.Step.stepName).joined(separator: " · "))
            item("macwindow", interfaceText("浏览器自动化"), !m.browser ? unavailable : web ? conditional : needsWeb,
                 m.browser && web, m.browser ? interfaceText("仅限支持浏览器的任务") :
                    interfaceText("当前未连接浏览器执行器"))
            item("folder", interfaceText("项目文件与终端"), m.projects ? conditional : unavailable, m.projects,
                 interfaceText("需先选择项目目录。会话标签不授予文件访问权。"))
            item("envelope", interfaceText("发送邮件"), !m.mail ? unavailable : web ? conditional : needsWeb, m.mail && web,
                 interfaceText("需核验发件账号和收件人，发送前确认正文"))
            item("point.3.connected.trianglepath.dotted", interfaceText("机器人任务"),
                 !m.robots ? unavailable : web ? conditional : needsWeb, m.robots && web,
                 interfaceText("还需可用的设备连接与任务授权"))
            item("waveform.path.ecg", interfaceText("资源监测"),
                 m.resourceMonitor ? supported : unavailable, m.resourceMonitor,
                 interfaceText("仅查看本机上报的采样"))
        }
    }

    private func item(_ icon: String, _ name: String, _ status: String, _ ready: Bool, _ note: String) -> some View {
        VStack(spacing: 10) {
            Divider()
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon).foregroundStyle(.secondary).frame(width: 20)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).fontWeight(.medium)
                    if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                }
                Spacer()
                Text(status).font(.caption.weight(.medium)).foregroundStyle(ready ? Theme.accent : Color.secondary)
            }.accessibilityElement(children: .combine)
        }
    }
}
#endif
