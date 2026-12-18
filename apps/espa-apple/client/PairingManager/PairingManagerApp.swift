// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

@main
struct PairingManagerApp: App {
    @NSApplicationDelegateAdaptor(PairingManagerDelegate.self) private var delegate

    var body: some Scene {
        Window("手机配对", id: "pairing") {
            VStack(spacing: 0) {
                TabView {
                    NearbyPairingView().tabItem { Label("局域网和蓝牙", systemImage: "network") }
                    HostMobileConnectionView(managementOnly: true)
                        .tabItem { Label("已有 HTTPS 入口", systemImage: "lock.shield") }
                    WeixinBotTab().tabItem { Label("微信机器人", systemImage: "message") }
                }
                Divider()
                NativeHostControls()
            }
        }
        .defaultSize(width: 760, height: 860)
    }
}

private struct NativeHostControls: View {
    private enum Action { case start, importBots, installBrowser, installAppBridge }

    private struct BridgeStatus: Decodable {
        let available: Bool
        let writesEnabled: Bool
    }

    @State private var busy = false
    @State private var status = ""
    @State private var browserInstalled = Self.browserRuntimeInstalled()
    @State private var bridgeStatus: BridgeStatus?

    private var runtime: URL? { Bundle.main.resourceURL?.appendingPathComponent("NativeHostRuntime") }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Mac Bot 服务").font(.headline)
                Spacer()
                Button("启动或更新服务") { install(.start) }
                    .accessibilityIdentifier("dapa.native-host-install")
                Button("从工作台导入 Bot") { install(.importBots) }
                    .accessibilityIdentifier("dapa.native-host-import")
            }
            if browserInstalled {
                Label("Chromium 浏览器已安装", systemImage: "globe").font(.callout)
            } else {
                Button("安装并启用 Chromium 浏览器", systemImage: "arrow.down.circle") { install(.installBrowser) }
                    .accessibilityIdentifier("dapa.native-browser-install")
            }
            if let bridgeStatus {
                HStack {
                    if bridgeStatus.writesEnabled {
                        Label("Mac 应用控制服务已启用", systemImage: "macwindow").font(.callout)
                    } else {
                        Button(bridgeStatus.available ? "启用 Mac 应用控制" : "安装并启用 Mac 应用控制",
                               systemImage: "macwindow") { install(.installAppBridge) }
                            .accessibilityIdentifier("dapa.native-app-bridge-install")
                    }
                    if bridgeStatus.available {
                        Spacer()
                        Button("显示 Mac 控制组件", action: revealMacControl)
                        Link("辅助功能", destination: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                        Link("屏幕录制", destination: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                    }
                }
            }
            if !status.isEmpty { Text(status).font(.callout).textSelection(.enabled) }
        }
        .padding().disabled(busy)
        .task { await refreshAppBridge() }
    }

    private func install(_ action: Action) {
        guard let runtime else { return }
        busy = true
        status = switch action {
        case .start: "正在准备 Mac Bot 服务…"
        case .importBots: "正在导入此 Mac 工作区的 Bot…"
        case .installBrowser: "正在下载并校验 Chromium 浏览器…"
        case .installAppBridge: "正在校验并安装 Mac 应用控制组件…"
        }
        Task {
            if action == .installAppBridge {
                let data = await Task.detached {
                    Self.runPython("install.py", in: runtime, arguments: ["--install-app-bridge", "--allow-app-writes"])
                }.value
                await refreshAppBridge()
                busy = false
                status = data != nil && bridgeStatus?.writesEnabled == true
                    ? "Mac 应用控制服务已启用。首次使用桌面操作时，请在系统设置中为 DAPA Mac Control 授予权限。"
                    : "Mac 应用控制安装未完成。请检查配对管理 App 是否安装完整，然后重试。"
                return
            }
            let (browserFailed, count) = await Task.detached {
                if action == .installBrowser && Self.runPython("install-browser-runtime.py", in: runtime) == nil {
                    return (true, nil as Int?)
                }
                let arguments = action == .importBots ? ["--import-workspace"] : []
                let data = Self.runPython("install.py", in: runtime, arguments: arguments)
                let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
                return (false, object?["bots"] as? Int)
            }.value
            busy = false
            browserInstalled = Self.browserRuntimeInstalled()
            if browserFailed {
                status = "Chromium 安装失败。请检查网络和磁盘空间后重试。"
            } else if let count {
                status = action == .installBrowser ? "Chromium 浏览器已启用。请从 ESPA 聊天工具栏打开。" : "Mac Bot 服务已就绪，当前有 \(count) 个 Bot。"
            } else {
                status = action == .importBots ? "导入失败。请检查这台 Mac 的原工作台是否已启动，再试一次。" : "服务启动失败。请检查配对管理 App 是否安装完整，以及 8771 端口是否可用。"
            }
        }
    }

    private static func browserRuntimeInstalled() -> Bool {
        let files = FileManager.default
        let runtime = files.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/DAPA/BrowserRuntime")
        return files.isExecutableFile(atPath: runtime.appendingPathComponent("Chromium.app/Contents/MacOS/Chromium").path)
            && files.isReadableFile(atPath: runtime.appendingPathComponent("playwright-core/index.mjs").path)
    }

    private func refreshAppBridge() async {
        guard let runtime else { return }
        let data = await Task.detached {
            Self.runPython("install.py", in: runtime, arguments: ["--app-bridge-status"])
        }.value
        bridgeStatus = (data.flatMap { try? JSONDecoder().decode(BridgeStatus.self, from: $0) })
            ?? BridgeStatus(available: false, writesEnabled: false)
    }

    private func revealMacControl() {
        let helper = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DAPA/AppBridge/bin/DAPA Mac Control.app")
        NSWorkspace.shared.activateFileViewerSelecting([helper])
    }

    private nonisolated static func runPython(_ script: String, in runtime: URL, arguments: [String] = []) -> Data? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["--noprofile", "--norc", runtime.appendingPathComponent("launch-python.sh").path,
                             runtime.appendingPathComponent("native-host").appendingPathComponent(script).path] + arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? data : nil
        } catch { return nil }
    }
}

private final class PairingManagerDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !NearbyBluetoothHost.shared.enabled
    }
}

private struct WeixinBotTab: View {
    struct OptionItem: Decodable, Identifiable, Hashable {
        let id: String
        let name: String
    }

    struct QRState: Decodable {
        let status: String
        let qrcode: String
        let url: String
        let error: String?
    }

    struct AccountInfo: Decodable {
        let ilink_bot_id: String
        let ilink_user_id: String
        let baseurl: String
    }

    struct ConfigInfo: Decodable {
        let enabled: Bool
        let botId: String
        let modelId: String
        let ownerOnly: Bool
    }

    struct StatusPayload: Decodable {
        let connected: Bool
        let enabled: Bool
        let polling: Bool
        let lastError: String?
        let qr: QRState
        let account: AccountInfo
        let config: ConfigInfo
        let bots: [OptionItem]
        let models: [OptionItem]
        let sessionsCount: Int
    }

    @State private var status: StatusPayload?
    @State private var errorMessage: String?
    @State private var busy = false
    @State private var selectedBotId = ""
    @State private var selectedModelId = ""
    @State private var enabled = true
    @State private var ownerOnly = true
    @State private var syncingConfig = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("微信 iLink 个人助手").font(.title3.weight(.semibold))
                        Text("通过微信官方 ClawBot / iLink 协议将个人微信接入本机 Mac Agent，支持本地模型、联网搜索与多轮上下文自动压缩。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("刷新") { Task { await refresh() } }
                        .disabled(busy)
                }

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.red)
                }

                if let status {
                    connectionCard(status)
                    if status.connected {
                        settingsCard(status)
                    }
                    commandsCard
                } else if errorMessage == nil {
                    ProgressView("正在读取 Mac Bot 服务状态…")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(20)
        }
        .task { await pollLoop() }
    }

    @ViewBuilder
    private func connectionCard(_ payload: StatusPayload) -> some View {
        GroupBox("绑定状态") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Circle()
                        .fill(payload.connected ? (payload.polling ? Color.green : Color.orange) : Color.secondary)
                        .frame(width: 10, height: 10)
                    Text(statusLabel(payload)).font(.headline)
                    Spacer()
                    if payload.connected {
                        Button("重新扫码") { Task { await requestLogin() } }
                            .disabled(busy)
                        Button("解绑退出", role: .destructive) { Task { await requestLogout() } }
                            .disabled(busy)
                    } else {
                        Button(payload.qr.status == "wait" || payload.qr.status == "scaned" ? "刷新二维码" : "生成绑定二维码") {
                            Task { await requestLogin() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy)
                    }
                }

                if payload.connected {
                    VStack(alignment: .leading, spacing: 4) {
                        if !payload.account.ilink_bot_id.isEmpty {
                            Text("Bot ID: \(payload.account.ilink_bot_id)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        if !payload.account.ilink_user_id.isEmpty {
                            Text("绑定微信用户: \(payload.account.ilink_user_id)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Text("活跃会话数: \(payload.sessionsCount)").font(.caption).foregroundStyle(.secondary)
                    }
                }

                if let lastError = payload.lastError, !lastError.isEmpty {
                    Text("最近错误：\(lastError)").font(.caption).foregroundStyle(.orange)
                }

                if (payload.qr.status == "wait" || payload.qr.status == "scaned"),
                   !payload.qr.url.isEmpty,
                   let qrImage = makeQRCodeImage(payload.qr.url) {
                    HStack(spacing: 16) {
                        Image(nsImage: qrImage)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 180, height: 180)
                            .background(Color.white)
                            .cornerRadius(8)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(payload.qr.status == "scaned" ? "已扫码，请在手机微信上点击确认授权" : "请用手机微信扫一扫右侧二维码")
                                .font(.subheadline.weight(.medium))
                            Text("授权后本窗口会自动识别完成绑定，并开始接收微信消息。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 4)
                } else if payload.qr.status == "expired", let err = payload.qr.error {
                    Text(err).font(.caption).foregroundStyle(.orange)
                }
            }
            .padding(8)
        }
    }

    @ViewBuilder
    private func settingsCard(_ payload: StatusPayload) -> some View {
        GroupBox("通道与默认助手") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("启用微信消息自动回复", isOn: $enabled)
                    .onChange(of: enabled) { _, _ in pushConfig() }
                Toggle("仅允许绑定微信号本人对话", isOn: $ownerOnly)
                    .onChange(of: ownerOnly) { _, _ in pushConfig() }

                if !payload.bots.isEmpty {
                    Picker("默认助手", selection: $selectedBotId) {
                        ForEach(payload.bots) { bot in
                            Text(bot.name).tag(bot.id)
                        }
                    }
                    .onChange(of: selectedBotId) { _, _ in pushConfig() }
                }

                if !payload.models.isEmpty {
                    Picker("默认模型", selection: $selectedModelId) {
                        ForEach(payload.models) { model in
                            Text(model.name).tag(model.id)
                        }
                    }
                    .onChange(of: selectedModelId) { _, _ in pushConfig() }
                }
            }
            .padding(8)
        }
    }

    private var commandsCard: some View {
        GroupBox("微信内可用斜杠指令（管理上下文与助手）") {
            VStack(alignment: .leading, spacing: 6) {
                Text("/new — 清空当前上下文，开启全新对话")
                Text("/status — 查看当前助手、模型与上下文占用比例")
                Text("/compact — 立即把早期对话压缩成“前情提要”")
                Text("/bot / /bot 名称 — 查看或切换当前挂载的本地助手")
                Text("/model / /model 名称 — 查看或切换本地模型")
                Text("/help — 在微信内显示完整指令菜单")
            }
            .font(.callout.monospaced())
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private func statusLabel(_ payload: StatusPayload) -> String {
        if payload.connected {
            if !payload.enabled { return "已绑定（消息通道已暂停）" }
            return payload.polling ? "已连接 · 正在监听微信消息" : "已连接 · 准备就绪"
        }
        return switch payload.qr.status {
        case "wait": "等待微信扫码"
        case "scaned": "已扫码，等待手机确认"
        case "expired": "二维码已过期"
        default: "未绑定微信"
        }
    }

    private func pollLoop() async {
        await refresh()
        while !Task.isCancelled {
            let qrActive = status?.qr.status == "wait" || status?.qr.status == "scaned"
            try? await Task.sleep(nanoseconds: qrActive ? 1_200_000_000 : 4_000_000_000)
            if Task.isCancelled { break }
            await refresh()
        }
    }

    private func refresh() async {
        do {
            let payload = try await callHost(path: "weixin/status", method: "GET")
            applyStatus(payload)
            errorMessage = nil
        } catch {
            errorMessage = "无法连接 Mac Bot 服务（127.0.0.1:8771），请先点击下方“启动或更新服务”。"
        }
    }

    private func requestLogin() async {
        busy = true
        defer { busy = false }
        do {
            let payload = try await callHost(path: "weixin/login", method: "POST", body: [:])
            applyStatus(payload)
            errorMessage = nil
        } catch {
            errorMessage = "获取微信二维码失败：\(error.localizedDescription)"
        }
    }

    private func requestLogout() async {
        busy = true
        defer { busy = false }
        do {
            let payload = try await callHost(path: "weixin/logout", method: "POST", body: [:])
            applyStatus(payload)
            errorMessage = nil
        } catch {
            errorMessage = "解绑失败：\(error.localizedDescription)"
        }
    }

    private func pushConfig() {
        guard !syncingConfig, status != nil else { return }
        Task {
            do {
                let payload = try await callHost(
                    path: "weixin/config",
                    method: "POST",
                    body: [
                        "enabled": enabled,
                        "ownerOnly": ownerOnly,
                        "botId": selectedBotId,
                        "modelId": selectedModelId,
                    ]
                )
                applyStatus(payload)
                errorMessage = nil
            } catch {
                errorMessage = "保存配置失败：\(error.localizedDescription)"
            }
        }
    }

    private func applyStatus(_ payload: StatusPayload) {
        syncingConfig = true
        status = payload
        enabled = payload.config.enabled
        ownerOnly = payload.config.ownerOnly
        selectedBotId = payload.config.botId
        selectedModelId = payload.config.modelId
        syncingConfig = false
    }

    private func callHost(path: String, method: String, body: [String: Any]? = nil) async throws -> StatusPayload {
        let tokenURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DAPA/NativeHost/token")
        let token = try String(contentsOf: tokenURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var req = URLRequest(url: URL(string: "http://127.0.0.1:8771/__dapa/native/v1/\(path)")!)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(StatusPayload.self, from: data)
    }

    private func makeQRCodeImage(_ text: String) -> NSImage? {
        guard let data = text.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
