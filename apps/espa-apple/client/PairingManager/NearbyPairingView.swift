// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AppKit
import DAPACore
import Foundation
import SwiftUI
import SystemConfiguration

struct NearbyPairingView: View {
    @AppStorage("dapa.nearby.bluetooth.enabled") private var bluetoothEnabled = false
    @State private var invite: NearbyInvitation?
    @State private var pairing: NearbyGatewayCommand.Receipt?
    @State private var devices: [NearbyGatewayCommand.Device] = []
    @State private var available = false
    @State private var busy = false
    @State private var failure: String?
    @State private var revoke: NearbyGatewayCommand.Device?

    var body: some View {
        Form {
            Section("局域网、蓝牙和 Tailscale") {
                Text("iPhone 可以通过同一局域网、蓝牙或 Tailscale 连接这台 Mac。局域网和蓝牙可以离线使用。")
                Label(available ? "Mac 连接入口已开启" : "Mac 连接入口已关闭",
                      systemImage: available ? "checkmark.shield" : "lock.shield")
                Button(available ? "关闭连接入口" : "开启连接入口") {
                    perform {
                        if available { try await NearbyGatewayCommand.stop() }
                        else { try await NearbyGatewayCommand.start() }
                    }
                }
                if available {
                    Toggle("允许蓝牙连接", isOn: $bluetoothEnabled)
                    if bluetoothEnabled {
                        Text(NearbyBluetoothHost.shared.status)
                            .foregroundStyle(.secondary)
                        Text("仅在此 Mac 的 ESPA 手机配对 App 运行时可用。关闭窗口后，配对 App 会继续运行。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if available, let invite {
                Section("配对 iPhone") {
                    Button("刷新连接地址") { perform {} }
                    Button("生成六位配对码") {
                        perform { pairing = try await NearbyGatewayCommand.run(["pair"]) }
                    }
                    if let code = pairing?.code, let expiresAt = pairing?.expiresAt {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let seconds = max(0, Int(ceil(expiresAt / 1000 - context.date.timeIntervalSince1970)))
                            if seconds > 0 {
                                HStack {
                                    Text(code).font(.title.monospacedDigit()).textSelection(.enabled)
                                    Text("\(seconds) 秒后失效").foregroundStyle(.secondary)
                                }
                            } else {
                                Text("配对码已失效。").foregroundStyle(.secondary)
                            }
                        }
                    }
                    HStack(alignment: .top, spacing: 18) {
                        WorkspaceInvitationQRCode(url: invite.url)
                        VStack(alignment: .leading, spacing: 10) {
                            Text("用 iPhone 扫码，或将邀请粘贴到 ESPA 的「连接 Mac」，再输入六位配对码。")
                            Button("复制邀请") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(invite.url.absoluteString, forType: .string)
                            }
                            if !invite.hosts.isEmpty {
                                Text(invite.hosts.joined(separator: "\n")).font(.caption).textSelection(.enabled)
                            }
                        }
                    }
                }
                Section("已配对设备") {
                    Button("刷新设备") { perform {} }
                    if devices.isEmpty { Text("还没有设备完成配对。").foregroundStyle(.secondary) }
                    ForEach(devices) { device in
                        HStack {
                            Text(device.name)
                            Spacer()
                            Toggle("允许编辑 Bot", isOn: Binding(get: { device.botEditor }, set: { allowed in
                                perform {
                                    _ = try await NearbyGatewayCommand.run([
                                        allowed ? "allow-bot-editor" : "deny-bot-editor", "--id", device.id
                                    ])
                                }
                            })).toggleStyle(.checkbox)
                            Button("撤销", role: .destructive) { revoke = device }
                        }
                    }
                }
            }
            if let failure { Text(failure).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .disabled(busy)
        .task { await refresh() }
        .onChange(of: bluetoothEnabled) { _, _ in updateBluetooth() }
        .confirmationDialog("撤销这台 iPhone 的配对？", isPresented: Binding(
            get: { revoke != nil }, set: { if !$0 { revoke = nil } }
        )) {
            Button("撤销配对", role: .destructive) {
                guard let id = revoke?.id else { return }
                revoke = nil
                perform { _ = try await NearbyGatewayCommand.run(["revoke", "--id", id]) }
            }
        } message: { Text(revoke?.name ?? "") }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        failure = nil
        Task {
            defer { busy = false }
            do { try await operation() }
            catch { failure = error.localizedDescription }
            await refresh()
        }
    }

    private func refresh() async {
        do {
            let status = try await NearbyGatewayCommand.run(["status"])
            let candidate = try status.fingerprint.map { try NearbyInvitation(fingerprint: $0, hosts: NearbyGatewayCommand.hosts()) }
            let url = URL(string: "https://127.0.0.1:\(NearbyInvitation.port)")!
            let live: Bool
            if let candidate { live = await NearbyTLS.probe(url, fingerprint: candidate.fingerprint, timeout: 2) }
            else { live = false }
            available = live
            invite = live ? candidate : nil
            if live {
                let receipt = try await NearbyGatewayCommand.run(["devices"])
                devices = (receipt.devices ?? []).filter { $0.revokedAt == nil && $0.expiresAt > Date().timeIntervalSince1970 * 1000 }
            } else {
                devices = []
                pairing = nil
            }
            updateBluetooth()
        } catch {
            available = false
            invite = nil
            updateBluetooth()
            failure = error.localizedDescription
        }
    }

    private func updateBluetooth() {
        if available, bluetoothEnabled, let invite {
            NearbyBluetoothHost.shared.start(fingerprint: invite.fingerprint)
        } else {
            NearbyBluetoothHost.shared.stop()
        }
    }
}

enum NearbyGatewayCommand {
    struct Receipt: Decodable, Sendable {
        let fingerprint: String?
        let code: String?
        let expiresAt: Double?
        let devices: [Device]?
        let error: String?
    }

    struct Device: Identifiable, Decodable, Sendable {
        let id, name: String
        let botEditor: Bool
        let expiresAt: Double
        let revokedAt: Double?
    }

    enum Failure: LocalizedError {
        case hostMissing, gateway, pairing(String)
        var errorDescription: String? {
            switch self {
            case .hostMissing: "请先在下方启动或更新 Mac Bot 服务。"
            case .gateway: "Mac 连接入口启动失败。请更新 Mac Bot 服务后重试。"
            case .pairing("pairing_rate_limited"): "尝试过于频繁，请稍后再生成配对码。"
            case .pairing("device_limit_reached"): "已达到配对设备上限，请先撤销旧设备。"
            case .pairing: "未能完成配对管理操作，请刷新设备列表后重试。"
            }
        }
    }

    private static let label = "org.dapa.nearby-gateway"
    private static let support = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/DAPA")
    private static let node = support.appendingPathComponent("NativeHost/bin/node")
    private static let runtime = support.appendingPathComponent("MobileGateway/Nearby/runtime")
    private static let plist = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    private static let target = "gui/\(getuid())"

    private static var bundleModules: URL? { Bundle.main.resourceURL?.appendingPathComponent("NativeHostRuntime/mobile-gateway") }

    static func run(_ args: [String]) async throws -> Receipt {
        guard let bundleModules, FileManager.default.isExecutableFile(atPath: node.path) else { throw Failure.hostMissing }
        return try await Task.detached {
            try result(args, modules: bundleModules)
        }.value
    }

    static func start() async throws {
        guard let bundleModules, FileManager.default.isExecutableFile(atPath: node.path) else { throw Failure.hostMissing }
        let pin = try await Task.detached {
            let initialized = try result(["init-nearby"], modules: bundleModules)
            guard let pin = initialized.fingerprint else { throw Failure.gateway }
            try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            for name in ["gateway.mjs", "store.mjs", "pairing-page.mjs"] {
                let bytes = try Data(contentsOf: bundleModules.appendingPathComponent(name))
                let destination = runtime.appendingPathComponent(name)
                try bytes.write(to: destination, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            }
            let state = runtime.deletingLastPathComponent()
            let spec: [String: Any] = [
                "Label": label,
                "ProgramArguments": [node.path, runtime.appendingPathComponent("gateway.mjs").path, "serve"],
                "EnvironmentVariables": ["DAPA_GATEWAY_PROFILE": "nearby", "NODE_OPTIONS": ""],
                "Umask": 0o077,
                "RunAtLoad": true,
                "KeepAlive": true,
                "StandardOutPath": state.appendingPathComponent("service.log").path,
                "StandardErrorPath": state.appendingPathComponent("service-error.log").path
            ]
            try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            let bytes = try PropertyListSerialization.data(fromPropertyList: spec, format: .xml, options: 0)
            try bytes.write(to: plist, options: .atomic)
            _ = try launch(["bootout", target + "/" + label])
            guard try launch(["bootstrap", target, plist.path]) == 0 else { throw Failure.gateway }
            return pin
        }.value
        let url = URL(string: "https://127.0.0.1:\(NearbyInvitation.port)")!
        for _ in 0..<7 {
            if await NearbyTLS.probe(url, fingerprint: pin, timeout: 1) { return }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw Failure.gateway
    }

    static func stop() async throws {
        try await Task.detached {
            _ = try launch(["bootout", target + "/" + label])
            guard try launch(["print", target + "/" + label]) != 0 else { throw Failure.gateway }
            if FileManager.default.fileExists(atPath: plist.path) { try FileManager.default.removeItem(at: plist) }
        }.value
    }

    private static func result(_ args: [String], modules: URL) throws -> Receipt {
        let output = Pipe()
        let process = Process()
        process.executableURL = node
        process.arguments = [modules.appendingPathComponent("gateway.mjs").path] + args
        process.environment = ["DAPA_GATEWAY_PROFILE": "nearby"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let receipt = try? JSONDecoder().decode(Receipt.self, from: bytes) else {
            throw Failure.gateway
        }
        if let error = receipt.error { throw Failure.pairing(error) }
        return receipt
    }

    private static func launch(_ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    static func hosts() -> [String] {
        var names: [String] = []
        if let localName = SCDynamicStoreCopyLocalHostName(nil) as String? { names.append(localName + ".local") }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return NearbyInvitation.discoveredHosts(names) }
        defer { freeifaddrs(list) }
        for interface in sequence(first: list, next: { $0.pointee.ifa_next }) {
            let item = interface.pointee
            guard let address = item.ifa_addr, item.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let name = String(cString: item.ifa_name)
            guard ["en", "bridge", "bond", "vlan", "utun"].contains(where: name.hasPrefix),
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let addressName = String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if !addressName.contains("%") {
                names.append(addressName)
            } else if !name.hasPrefix("utun"), NearbyInvitation.isIPv6LinkLocal(addressName) {
                names.append(String(addressName.prefix { $0 != "%" }))
            }
        }
        return NearbyInvitation.discoveredHosts(names)
    }
}
