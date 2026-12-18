// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(macOS)
import AppKit
import SwiftUI
import DAPACore
import AppUI

/// Local device-pairing controls for the host and its standalone pairing manager.
struct HostMobileConnectionView: View {
    let managementOnly: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var configured = false
    @State private var enabled = false
    @State private var endpoint: ServerEndpoint?
    @State private var devices: [HostMobileDevice] = []
    @State private var busy = false
    @State private var message = interfaceText("正在读取手机连接状态…")
    @State private var error: String?
    @State private var setupURL: URL?
    @State private var pairingCode: String?
    @State private var copiedCode = false
    @State private var expiresAt: Date?
    @State private var revoking: HostMobileDevice?
    @State private var grantingBotEditor: HostMobileDevice?
    @State private var task: Task<Void, Never>?
    private let runtime: BundledHostRuntime?

    init(managementOnly: Bool = false) {
        self.managementOnly = managementOnly
        let resources = Bundle.main.resourceURL
        runtime = managementOnly ? .findPairingManager(resources: resources) : .find(resources: resources)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Label(interfaceText("把这台 Mac 连接到 iPhone"), systemImage: "iphone").scaledFont(.title2, weight: .bold)
                    Text(interfaceText("通过 Tailscale 私网访问。首次连接需输入这台 Mac 生成的配对码；配对后的设备可以操作这个工作台，包括已经连接的应用。配对登录最长保留 30 天，可随时撤销。"))
                        .foregroundStyle(Theme.textSecondary)
                    Label(enabled ? interfaceText("手机入口已启用") : (configured ? interfaceText("手机入口等待 HTTPS 验证") : interfaceText("手机入口尚未启用")),
                          systemImage: enabled ? "checkmark.shield" : "lock.shield")
                        .scaledFont(.headline).foregroundStyle(Theme.accent)
                    Text(message).scaledFont(.callout).foregroundStyle(Theme.textSecondary)
                    if let error { Text(error).scaledFont(.callout).foregroundStyle(Theme.danger).textSelection(.enabled) }
                    if let setupURL {
                        Link(interfaceText("完成 Tailscale 设置"), destination: setupURL)
                        Text(configured ? interfaceText("在系统浏览器中完成 Tailscale 授权，然后返回重新检查连接状态。")
                             : interfaceText("在系统浏览器中完成 Tailscale 授权，然后返回重新点击启用。"))
                            .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                    }
                    if busy { ProgressView().controlSize(.small) }
                    Button(interfaceText("重新检查连接状态")) { run(.mobileStatus) }.disabled(busy || runtime == nil)
                        .accessibilityIdentifier("dapa.mobile-status")
                    if !configured && !enabled && !managementOnly {
                        Button(interfaceText("启用受配对保护的手机入口")) { run(.mobileEnable) }
                            .buttonStyle(.borderedProminent).disabled(busy || runtime == nil)
                            .accessibilityIdentifier("dapa.mobile-enable")
                        Text(interfaceText("此操作会使用这台 Mac 的 Tailscale HTTPS 端口 8443，不会把原始工作台直接公开到互联网。请先安装并登录 Tailscale。"))
                            .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                    } else if enabled, let endpoint {
                        Text(interfaceText("配对码")).scaledFont(.headline)
                        Text(interfaceText("为新设备生成一次性配对码。已配对的 iPhone 可以继续使用。"))
                            .scaledFont(.callout).foregroundStyle(Theme.textSecondary)
                        if let pairingCode, let expiresAt {
                            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                                let remaining = max(0, Int(ceil(expiresAt.timeIntervalSince(timeline.date))))
                                if remaining > 0 {
                                    HStack(spacing: 18) {
                                        Text(pairingCode).font(.system(size: 34, weight: .semibold, design: .monospaced))
                                            .textSelection(.enabled)
                                            .accessibilityLabel(interfaceText("配对码 \(pairingCode)"))
                                        Button(copiedCode ? interfaceText("已复制") : interfaceText("复制配对码")) {
                                            guard expiresAt > Date() else { return }
                                            NSPasteboard.general.clearContents()
                                            copiedCode = NSPasteboard.general.setString(pairingCode, forType: .string)
                                        }
                                        .accessibilityIdentifier("dapa.mobile-copy-code")
                                        Text(interfaceText("\(remaining) 秒后失效")).foregroundStyle(Theme.textSecondary)
                                    }
                                } else { Text(interfaceText("配对码已失效，请重新生成。")).foregroundStyle(Theme.textSecondary) }
                            }
                        }
                        Button(pairingCode == nil ? interfaceText("生成 2 分钟配对码") : interfaceText("重新生成配对码")) { run(.mobilePair) }
                            .buttonStyle(.borderedProminent).disabled(busy)
                            .accessibilityIdentifier("dapa.mobile-pair")
                        let invitation = WorkspaceInvitation(endpoint: endpoint)
                        HStack(alignment: .top, spacing: 24) {
                            WorkspaceInvitationQRCode(invitation: invitation)
                            VStack(alignment: .leading, spacing: 14) {
                                Text(interfaceText("1. 在 iPhone 安装 ESPA，确认手机上的 Tailscale 能访问这台 Mac。"))
                                Text(interfaceText("2. 用系统相机扫码，在 ESPA 核对地址并确认连接。"))
                                Text(interfaceText("3. 在 iPhone ESPA 的「连接 Mac」里输入上方的 6 位配对码。"))
                                Text(endpoint.displayName).scaledFont(.caption).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                                ShareLink(item: invitation.url) { Label(interfaceText("分享连接邀请"), systemImage: "square.and.arrow.up") }
                                Text(interfaceText("二维码只包含地址，不含配对码或登录凭据。")).scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                            }.scaledFont(.callout)
                        }
                    }
                    if enabled || !devices.isEmpty {
                        Divider()
                        HStack {
                            Text(interfaceText("已配对设备")).scaledFont(.headline)
                            Spacer()
                            Button(interfaceText("刷新")) { run(.mobileStatus) }.disabled(busy)
                        }
                        if devices.isEmpty { Text(interfaceText("还没有设备完成配对。")).foregroundStyle(Theme.textSecondary) }
                        ForEach(devices) { device in
                            HStack {
                                Image(systemName: "iphone").foregroundStyle(Theme.accent)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(deviceName(device)).scaledFont(.callout, weight: .medium)
                                    if let date = parsedDate(device.lastSeenAt) {
                                        Text(interfaceText("最近连接：\(date.formatted(date: .abbreviated, time: .shortened))"))
                                            .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                                    }
                                }
                                Spacer()
                                if let canEdit = device.botEditor {
                                    Button(canEdit ? interfaceText("关闭 Bot 编辑") : interfaceText("允许 Bot 编辑")) {
                                        if canEdit { run(.mobileDenyBotEditor, deviceID: device.id) }
                                        else { grantingBotEditor = device }
                                    }
                                    .disabled(busy)
                                    .accessibilityIdentifier("dapa.device.bot-editor." + device.id)
                                }
                                Button(interfaceText("撤销"), role: .destructive) { revoking = device }.disabled(busy)
                                    .accessibilityLabel(interfaceText("撤销 \(deviceName(device))"))
                            }.padding(12).background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                    Text(interfaceText("撤销后，设备需要重新输入配对码才能继续访问。"))
                        .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                }.padding(24)
            }
            .navigationTitle(interfaceText("手机配对"))
            .toolbar {
                if !managementOnly {
                    ToolbarItem(placement: .confirmationAction) { Button(interfaceText("完成")) { dismiss() } }
                }
            }
        }
        .frame(minWidth: 720, minHeight: 650).tint(Theme.accent)
        .onAppear {
            if runtime == nil { message = interfaceText("未找到配对管理组件，请重新安装此应用。") }
            else { run(.mobileStatus) }
        }
        .onChange(of: scenePhase) { _, phase in
            if managementOnly && phase == .active { run(.mobileStatus) }
        }
        .onDisappear { task?.cancel(); pairingCode = nil; expiresAt = nil }
        .task(id: expiresAt) {
            guard let expiresAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, expiresAt.timeIntervalSinceNow))) }
            catch { return }
            pairingCode = nil
        }
        .confirmationDialog(interfaceText("撤销这个设备的访问权限？"), isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }), titleVisibility: .visible) {
            Button(interfaceText("撤销设备"), role: .destructive) {
                if let device = revoking { run(.mobileRevoke, deviceID: device.id) }
                revoking = nil
            }
            Button(interfaceText("取消"), role: .cancel) { revoking = nil }
        } message: { Text(interfaceText("\(revoking.map(deviceName) ?? "这个设备") 将需要重新配对才能访问工作台。")) }
        .confirmationDialog(interfaceText("允许这台设备编辑原生 Bot？"), isPresented: Binding(
            get: { grantingBotEditor != nil }, set: { if !$0 { grantingBotEditor = nil } }
        ), titleVisibility: .visible) {
            Button(interfaceText("允许新建和编辑")) {
                if let device = grantingBotEditor { run(.mobileAllowBotEditor, deviceID: device.id) }
                grantingBotEditor = nil
            }
            Button(interfaceText("取消"), role: .cancel) { grantingBotEditor = nil }
        } message: {
            Text(interfaceText("\(grantingBotEditor.map(deviceName) ?? "这台设备") 将能新建 Bot，以及读取和修改头像、简介、指令与本机工具开关。可随时关闭，不影响配对或聊天。"))
        }
    }

    private func deviceName(_ device: HostMobileDevice) -> String {
        let name = device.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? interfaceText("已配对设备") : String(name.prefix(100))
    }

    private func parsedDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: value)
    }

    private func run(_ command: BundledHostRuntime.Command, deviceID: String? = nil) {
        guard !busy, let runtime else { return }
        if command == .mobilePair { pairingCode = nil; expiresAt = nil; copiedCode = false }
        busy = true; error = nil; setupURL = nil
        task = Task { @MainActor in
            defer { busy = false }
            do {
                for try await event in runtime.events(for: command, deviceID: deviceID) {
                    try Task.checkCancellation()
                    if event.ok == false {
                        let notice = event.message ?? interfaceText("手机连接操作未完成，请检查 Tailscale 后重试。")
                        if command == .mobilePair,
                           event.code == "mobile_https_unverified" || event.code == "mobile_not_enabled" {
                            configured = event.code == "mobile_https_unverified"
                            enabled = false
                            pairingCode = nil; expiresAt = nil
                            message = notice
                        } else {
                            error = notice
                        }
                        setupURL = event.tailscaleSetupURL
                    }
                    else if event.ok == true {
                        enabled = event.enabled == true
                        configured = event.configured ?? enabled
                        endpoint = BundledHostRuntime.mobileEndpoint(event.origin)
                        devices = event.devices ?? []
                        setupURL = enabled ? nil : event.tailscaleSetupURL
                        message = event.message ?? (enabled ? interfaceText("手机入口使用 HTTPS，并要求设备先配对。") : (setupURL == nil ? interfaceText("只有点击启用后才会配置手机入口。") : interfaceText("请先在系统浏览器完成 Tailscale HTTPS 设置，然后重新检查状态。")))
                        if managementOnly && !configured && !enabled && setupURL == nil {
                            message = event.message ?? interfaceText("请在这台 Mac 的 ESPA 主机上启用手机入口，然后重新检查连接状态。")
                        }
                        if command == .mobilePair { pairingCode = event.code; expiresAt = event.pairingExpiration }
                        if !enabled { pairingCode = nil; expiresAt = nil }
                    } else if let text = event.message {
                        message = text
                    }
                }
            } catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
}
#endif
