// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(macOS)
import SwiftUI
import DAPACore
import AppUI

struct HostRuntimeSetupView: View {
    let ready: (ServerEndpoint, Bool) -> Void
    @State private var task: Task<Void, Never>?
    @State private var busy = false
    @State private var message: String?
    @State private var progress: Double?
    @State private var failureCode: String?
    @State private var showingPermissions = false
    private var runtime: BundledHostRuntime? { BundledHostRuntime.find(resources: Bundle.main.resourceURL) }

    var body: some View {
        if let runtime {
            VStack(alignment: .leading, spacing: 12) {
                Label(interfaceText("这台 Mac 可以作为 ESPA 主机"), systemImage: "desktopcomputer").scaledFont(.headline)
                Text(interfaceText("首次启动会检查 Docker、加载随安装包提供的服务，并在本机保存工作台数据。模型权重按需下载；首次应用操作仍需在这台 Mac 上授权。"))
                    .scaledFont(.callout).foregroundStyle(Theme.textSecondary)
                HStack {
                    Button { run(runtime, command: .start) } label: {
                        Label(busy ? interfaceText("正在准备工作台…") : interfaceText("启动本机工作台"), systemImage: "play.circle")
                    }.buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("dapa.start-local-workspace")
                    Button(interfaceText("检查主机状态")) { run(runtime, command: .status) }
                        .accessibilityIdentifier("dapa.check-host-status")
                }.disabled(busy)
                if busy {
                    if let progress { ProgressView(value: progress) }
                    else { ProgressView().controlSize(.small) }
                }
                if let message { Text(message).scaledFont(.callout).foregroundStyle(Theme.textSecondary).textSelection(.enabled) }
                if failureCode == "docker_missing" {
                    Link(interfaceText("从 Docker 官方网站安装"), destination: URL(string: "https://docs.docker.com/desktop/setup/install/mac-install/")!)
                    Text(interfaceText("安装及服务条款由你确认。安装后打开 Docker，待它就绪，再点击启动。"))
                        .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                }
                Button(interfaceText("配置 Mac 应用权限")) { showingPermissions = true }
                    .accessibilityIdentifier("dapa.host-app-permissions")
            }.padding(16).background(Theme.surface, in: RoundedRectangle(cornerRadius: 16))
                .onDisappear { task?.cancel() }
                .sheet(isPresented: $showingPermissions) { HostAppPermissionsView() }
        } else {
            Text(interfaceText("当前是轻量客户端，连接已有 ESPA 主机即可使用工作台。要在这台 Mac 上创建主机，请安装包含 HostRuntime 的完整主机版。"))
                .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
        }
    }

    private func run(_ runtime: BundledHostRuntime, command: BundledHostRuntime.Command) {
        guard !busy else { return }
        busy = true; message = interfaceText("正在检查本机环境…"); progress = nil; failureCode = nil
        task = Task { @MainActor in
            defer { busy = false; progress = nil }
            do {
                var identified: ServerEndpoint?
                for try await event in runtime.events(for: command) {
                    try Task.checkCancellation()
                    if let text = event.message { message = text }
                    progress = event.progress
                    if event.ok == false {
                        failureCode = event.code
                        if event.message == nil { message = HostRuntimeError.failed.localizedDescription }
                    } else if event.ok == true {
                        // Even the bundled helper's final URL must identify a real ESPA instance.
                        let found = try await WorkspaceDiscovery.findLocal()
                        message = interfaceText("ESPA \(found.version) 已就绪。")
                        identified = found.endpoint
                    }
                }
                if let identified { ready(identified, command == .start) }
            } catch is CancellationError { }
            catch { message = error.localizedDescription; failureCode = "failed" }
        }
    }
}
#endif
