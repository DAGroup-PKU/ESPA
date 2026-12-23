// SPDX-License-Identifier: MIT
#if os(macOS)
import AppUI
import SwiftUI

struct RobotConnectionsView: View {
    static let windowID = "robot-connections"
    let workspaceID: String?

    private enum Page { case list, edit, enable }
    @State private var page = Page.list
    @State private var snapshot: RobotConnections?
    @State private var item = RobotConnection()
    @State private var credential = ""
    @State private var deleting: RobotConnection?
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.title2.bold())
                Spacer()
                if working { ProgressView().controlSize(.small) }
                if page == .list {
                    Button(interfaceText("刷新")) { run() }
                    Button(interfaceText("添加机器人"), systemImage: "plus") { open(.edit, RobotConnection()) }
                        .disabled(snapshot == nil || (snapshot?.connections.count ?? 0) >= 16)
                        .accessibilityIdentifier("robot.add")
                }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
            switch page {
            case .list: list
            case .edit: editor
            case .enable: activation
            }
        }
        .padding(20)
        .frame(minWidth: 560, minHeight: 410)
        .disabled(working)
        .task { await perform(nil) }
        .onDisappear { credential = "" }
    }

    private var title: String {
        switch page {
        case .list: interfaceText("机器人 API 连接")
        case .edit: item.id == nil ? interfaceText("添加机器人") : interfaceText("编辑机器人")
        case .enable: interfaceText("启用机器人连接")
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(interfaceText("在 Mac 的本机聊天中开启联网，告诉助手要使用的机器人和任务。每次调用都需要你确认。"))
                .foregroundStyle(.secondary)
            List {
                ForEach(snapshot?.connections ?? []) { connection in
                    if let id = connection.id {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(connection.name).font(.headline)
                                Text(connection.enabled ? interfaceText("已启用") : interfaceText("已停用"))
                                    .foregroundStyle(connection.enabled ? Color.green : .secondary)
                                Spacer()
                                if connection.enabled {
                                    Button(interfaceText("停用")) { run(.disable(id)) }
                                } else {
                                    Button(interfaceText("启用…")) { open(.enable, connection) }
                                    Button(interfaceText("编辑")) { open(.edit, connection) }
                                    Button(interfaceText("移除"), role: .destructive) { deleting = connection }
                                }
                            }
                            .buttonStyle(.bordered)
                            details(connection)
                        }
                        .padding(.vertical, 8)
                    }
                }
            }
            .listStyle(.inset)
            .overlay {
                if !working, snapshot?.connections.isEmpty == true {
                    ContentUnavailableView(interfaceText("尚未添加机器人"), systemImage: "cable.connector",
                                           description: Text(interfaceText("添加支持 /tasks 协议的机器人服务。")))
                }
            }
            Text(interfaceText("停用连接不会取消已提交的任务。编辑和移除前请先停用。"))
                .font(.callout).foregroundStyle(.secondary)
        }
        .alert(interfaceText("移除机器人连接？"), isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { connection in
            Button(interfaceText("取消"), role: .cancel) {}
            Button(interfaceText("移除"), role: .destructive) {
                if let id = connection.id { run(.remove(id)) }
            }
        } message: { connection in
            Text(verbatim: connection.name + "\n" + connection.baseUrl)
        }
    }

    private func details(_ connection: RobotConnection) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: connection.baseUrl).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            Text(connection.allowBots ? interfaceText("普通聊天和 Bot 聊天") : interfaceText("仅普通聊天"))
            Text(verbatim: connection.capabilities.map(\.id).joined(separator: " · "))
        }
        .foregroundStyle(.secondary)
    }

    private var editor: some View {
        VStack(spacing: 10) {
            Form {
                Section {
                    TextField(interfaceText("名称"), text: $item.name)
                    TextField(interfaceText("API 基础地址"), text: $item.baseUrl, prompt: Text(verbatim: "https://robot.example/api"))
                    Picker(interfaceText("认证方式"), selection: $item.auth.type) {
                        Text(interfaceText("无认证")).tag(RobotConnection.Authentication.Kind.none)
                        Text("Bearer Token").tag(RobotConnection.Authentication.Kind.bearer)
                        Text(interfaceText("API 密钥请求头")).tag(RobotConnection.Authentication.Kind.header)
                    }
                    if item.auth.type == .header {
                        TextField(interfaceText("请求头名称"), text: Binding(get: { item.auth.name ?? "" },
                                  set: { item.auth.name = $0 }), prompt: Text(verbatim: "X-API-Key"))
                    }
                    Toggle(interfaceText("允许连接本机或私网地址"), isOn: $item.allowPrivate)
                    Toggle(interfaceText("允许本机 Bot 聊天使用"), isOn: $item.allowBots)
                } footer: {
                    Text(interfaceText("请填写 /tasks 之前的地址。凭据在启用时单独输入，请勿写入地址或任务说明。"))
                }
                Section {
                    ForEach($item.capabilities, id: \.rowID) { $capability in
                        HStack {
                            TextField(interfaceText("任务标识"), text: $capability.id,
                                      prompt: Text(verbatim: "lights.set"))
                                .frame(width: 170)
                            TextField(interfaceText("说明"), text: $capability.description,
                                      prompt: Text(interfaceText("例如，设置工作灯开关")))
                            Button(interfaceText("删除任务类型"), systemImage: "minus.circle") {
                                let row = capability.rowID
                                item.capabilities.removeAll { $0.rowID == row }
                            }
                            .labelStyle(.iconOnly)
                            .disabled(item.capabilities.count == 1)
                        }
                        .labelsHidden()
                    }
                    Button(interfaceText("添加任务类型"), systemImage: "plus") { item.capabilities.append(.init()) }
                        .disabled(item.capabilities.count >= 40)
                } header: {
                    Text(interfaceText("允许的任务类型"))
                } footer: {
                    Text(interfaceText("标识须唯一，使用小写字母开头，可含数字、点、下划线和连字符，最多 64 个字符。"))
                }
            }
            .formStyle(.grouped)
            HStack {
                Text(interfaceText("保存后默认停用，不会向机器人发送请求。")).foregroundStyle(.secondary)
                Spacer()
                cancel
                Button(interfaceText("保存")) { run(.save(item)) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!item.validAddress || !item.validCapabilities ||
                              item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || item.name.utf16.count > 120 ||
                              item.auth.type == .header && (item.auth.name ?? "").isEmpty)
            }
        }
    }

    private var activation: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(item.name).font(.headline)
                    details(item)
                    Text(interfaceText("本机直接连接机器人，不经过网页搜索代理。"))
                    if item.allowPrivate {
                        Label(interfaceText("此连接允许访问本机或私网。HTTP 会明文传输任务和凭据，请仅使用可信网络。"),
                              systemImage: "exclamationmark.triangle")
                    }
                    if item.auth.type != .none {
                        SecureField(item.auth.name ?? "Bearer Token", text: $credential)
                            .accessibilityIdentifier("robot.credential")
                    }
                    Text(interfaceText("启用状态和凭据仅保留在本机服务内存中。服务重启或切换工作区后需要重新启用。"))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                cancel
                Button(interfaceText("确认启用")) {
                    guard let id = item.id else { return }
                    run(.enable(id, credential: credential))
                    credential = ""
                }
                .buttonStyle(.borderedProminent)
                .disabled(item.auth.type != .none && credential.isEmpty)
            }
        }
    }

    private var cancel: some View {
        Button(interfaceText("取消")) { open(.list, RobotConnection()) }
            .keyboardShortcut(.cancelAction)
    }

    private func open(_ destination: Page, _ connection: RobotConnection) {
        credential = ""
        error = nil
        item = connection
        page = destination
    }

    private func run(_ command: RobotConnections.Command? = nil) {
        Task { await perform(command) }
    }

    private func perform(_ command: RobotConnections.Command?) async {
        guard !working else { return }
        working = true
        defer { working = false }
        do {
            guard let workspaceID else { throw RobotConnections.Failure.unconfirmed }
            let request: RobotConnections.Request
            if let command {
                guard let snapshot, snapshot.workspaceId == workspaceID else { throw RobotConnections.Failure.changed }
                request = try snapshot.request(command)
            } else {
                request = .init(workspaceId: workspaceID, action: "list")
            }
            snapshot = try await RobotConnections.send(request)
            open(.list, RobotConnection())
        } catch {
            let failure = error as? RobotConnections.Failure ?? .unconfirmed
            switch failure {
            case .invalid, .credential, .duplicate, .limit: break
            default:
                snapshot = nil
                open(.list, RobotConnection())
            }
            self.error = failure.localizedDescription
        }
    }
}
#endif
