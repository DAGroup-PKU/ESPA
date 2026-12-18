// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation

#if os(macOS)
public struct HostRuntimeEvent: Decodable, Sendable, Equatable {
    public let phase: String?
    public let message: String?
    public let progress: Double?
    public let ok: Bool?
    public let origin: String?
    public let code: String?
    public let configured: Bool?
    public let enabled: Bool?
    public let devices: [HostMobileDevice]?
    public let expiresAt: String?
    public let setupURL: String?
    public let apps: [HostAppPermission]?
    public let busy: Bool?
    public let requestId: String?
    public var tailscaleSetupURL: URL? {
        guard let setupURL, setupURL.utf8.count <= 4096,
              let parts = URLComponents(string: setupURL), parts.scheme == "https",
              parts.host?.lowercased() == "login.tailscale.com", parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443, parts.fragment == nil else { return nil }
        return parts.url
    }
    public var pairingExpiration: Date? {
        guard let expiresAt else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: expiresAt) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: expiresAt)
    }
}

public struct HostAppPermission: Decodable, Sendable, Equatable, Identifiable {
    public enum App: String, Decodable, Sendable, CaseIterable { case calendar, reminders, mail }
    public enum Status: String, Decodable, Sendable { case allowed, denied, notDetermined = "not_determined", pending, error }
    public let id: App
    public let status: Status
    public let message: String?
}

public struct HostMobileDevice: Decodable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String?
    public let pairedAt: String?
    public let lastSeenAt: String?
    public let botEditor: Bool?
}

public enum HostRuntimeError: Error, LocalizedError, Sendable {
    case unavailable, invalidResponse, failed
    public var errorDescription: String? {
        switch self {
        case .unavailable: "这个安装包没有包含主机运行组件。请连接已有工作台，或安装 ESPA 完整主机版。"
        case .invalidResponse: "主机组件返回了无法识别的状态。请重试或检查安装包。"
        case .failed: "主机组件未能完成操作。请检查本机服务状态后重试。"
        }
    }
}

private final class HostProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    func attach(_ process: Process) { lock.lock(); self.process = process; lock.unlock() }
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        if let process, process.isRunning { process.terminate() }
    }
}

public struct BundledHostRuntime: Sendable {
    public enum Command: String, Sendable {
        case start, status
        case mobileStatus = "mobile-status", mobileEnable = "mobile-enable"
        case mobilePair = "mobile-pair", mobileDevices = "mobile-devices", mobileRevoke = "mobile-revoke"
        case mobileAllowBotEditor = "mobile-allow-bot-editor", mobileDenyBotEditor = "mobile-deny-bot-editor"
        case permissionsStatus = "permissions-status", permissionsRequest = "permissions-request"
        case helpersUpdate = "helpers-update"
    }
    let python: URL
    let script: URL
    private let pairingManager: Bool
    private let pythonLauncher: URL?

    init(python: URL, script: URL, pairingManager: Bool = false, pythonLauncher: URL? = nil) {
        self.python = python
        self.script = script
        self.pairingManager = pairingManager
        self.pythonLauncher = pythonLauncher
    }

    public static func find(resources: URL?) -> Self? {
        guard let resources else { return nil }
        let root = resources.appendingPathComponent("HostRuntime", isDirectory: true)
        let python = root.appendingPathComponent("python/bin/python3")
        let script = root.appendingPathComponent("host.py")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.isReadableFile(atPath: script.path) else { return nil }
        return Self(python: python, script: script)
    }

    /// The separately installed Mac pairing utility manages an existing gateway.
    public static func findPairingManager(resources: URL?) -> Self? {
        guard let resources else { return nil }
        let files = FileManager.default
        let script = resources.appendingPathComponent("mobile.py")
        guard files.isReadableFile(atPath: script.path) else { return nil }
        let launcher = resources.appendingPathComponent("NativeHostRuntime/launch-python.sh")
        if files.isReadableFile(atPath: launcher.path) {
            return Self(python: URL(fileURLWithPath: "/bin/bash"), script: script,
                        pairingManager: true, pythonLauncher: launcher)
        }
        let python = resources.appendingPathComponent("HostRuntime/python/bin/python3")
        guard files.isExecutableFile(atPath: python.path) else { return nil }
        return Self(python: python, script: script, pairingManager: true)
    }

    public static func mobileEndpoint(_ origin: String?) -> ServerEndpoint? {
        guard let origin, let endpoint = try? ServerEndpoint(origin), endpoint.url.scheme == "https",
              endpoint.url.host?.lowercased().hasSuffix(".ts.net") == true,
              endpoint.url.port == 8443 else { return nil }
        return endpoint
    }

    private static func validDeviceID(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix("-") && value.utf8.count <= 128 && value.unicodeScalars.allSatisfy {
            (48...57).contains($0.value) || (65...90).contains($0.value) || (97...122).contains($0.value) || $0 == "-" || $0 == "_"
        }
    }

    public func events(for command: Command, deviceID: String? = nil, permissionApp: HostAppPermission.App? = nil) -> AsyncThrowingStream<HostRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            let deviceActions: [Command] = [.mobileRevoke, .mobileAllowBotEditor, .mobileDenyBotEditor]
            let needsDevice = deviceActions.contains(command)
            if pairingManager && !([Command.mobileStatus, .mobilePair, .mobileDevices] + deviceActions).contains(command) {
                continuation.finish(throwing: HostRuntimeError.unavailable)
                return
            }
            guard needsDevice ? deviceID.map(Self.validDeviceID) == true : deviceID == nil,
                  command == .mobileRevoke || deviceID != "all",
                  (command == .permissionsRequest) == (permissionApp != nil) else {
                continuation.finish(throwing: HostRuntimeError.invalidResponse)
                return
            }
            let box = HostProcess()
            let worker = Task.detached(priority: .utility) {
                let process = Process()
                process.executableURL = python
                let options = pythonLauncher.map { [$0.path] } ?? (pairingManager ? ["-I", "-B"] : ["-B"])
                process.arguments = options + [script.path, command.rawValue]
                if let deviceID { process.arguments?.append(contentsOf: ["--id", deviceID]) }
                if let permissionApp { process.arguments?.append(contentsOf: ["--app", permissionApp.rawValue]) }
                process.currentDirectoryURL = script.deletingLastPathComponent()
                process.environment = ["HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(),
                    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin",
                    "LANG": "en_US.UTF-8", "PYTHONNOUSERSITE": "1", "PYTHONUNBUFFERED": "1",
                    "PYTHONDONTWRITEBYTECODE": "1"]
                let output = Pipe()
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice
                box.attach(process)
                do {
                    try Task.checkCancellation()
                    try process.run()
                    if Task.isCancelled { box.cancel() }
                    var buffered = Data()
                    var terminal: HostRuntimeEvent?
                    var count = 0
                    func accept(_ line: Data) throws {
                        guard !line.isEmpty else { return }
                        guard line.count <= 65_536, terminal == nil,
                              let event = try? JSONDecoder().decode(HostRuntimeEvent.self, from: line),
                              event.phase != nil || event.ok != nil,
                              (event.message?.utf8.count ?? 0) <= 4096,
                              event.progress.map({ $0.isFinite && (0...1).contains($0) }) ?? true,
                              count < 10_000 else { throw HostRuntimeError.invalidResponse }
                        if event.ok == true {
                            switch command {
                            case .helpersUpdate:
                                // This action updates only ESPA's owned local components; it never navigates.
                                guard event.origin == nil else { throw HostRuntimeError.invalidResponse }
                            case .start, .status:
                                // Host startup never accepts an arbitrary browser destination.
                                guard event.origin == "http://127.0.0.1:5173" else { throw HostRuntimeError.invalidResponse }
                            case .permissionsStatus, .permissionsRequest:
                                guard let apps = event.apps, !apps.isEmpty, apps.count <= 3,
                                      Set(apps.map(\.id)).count == apps.count,
                                      apps.allSatisfy({ ($0.message?.utf8.count ?? 0) <= 4096 }),
                                      command != .permissionsStatus || Set(apps.map(\.id)) == Set(HostAppPermission.App.allCases),
                                      command != .permissionsRequest || apps.contains(where: { $0.id == permissionApp }) || (
                                        event.busy == true && apps.count == 1 && apps.first?.status == .pending &&
                                        event.requestId?.utf8.count == 32 && event.requestId?.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) == true)
                                else { throw HostRuntimeError.invalidResponse }
                            case .mobileStatus, .mobileEnable, .mobilePair, .mobileDevices, .mobileRevoke,
                                 .mobileAllowBotEditor, .mobileDenyBotEditor:
                                guard let enabled = event.enabled,
                                      !enabled || event.configured != false,
                                      (!enabled && event.configured != true && event.origin == nil) || Self.mobileEndpoint(event.origin) != nil,
                                      let devices = event.devices, devices.count <= 1000,
                                      Set(devices.map(\.id)).count == devices.count,
                                      devices.allSatisfy({ $0.id != "all" && Self.validDeviceID($0.id) && ($0.name?.utf8.count ?? 0) <= 512 })
                                else { throw HostRuntimeError.invalidResponse }
                                if command == .mobilePair {
                                    guard enabled, let code = event.code, code.utf8.count == 6,
                                          code.utf8.allSatisfy({ (48...57).contains($0) }),
                                          let expiry = event.pairingExpiration,
                                          (0...150).contains(expiry.timeIntervalSinceNow)
                                    else { throw HostRuntimeError.invalidResponse }
                                }
                            }
                        }
                        count += 1
                        if event.ok != nil { terminal = event }
                        continuation.yield(event)
                    }
                    while let chunk = try output.fileHandleForReading.read(upToCount: 4096), !chunk.isEmpty {
                        try Task.checkCancellation()
                        buffered.append(chunk)
                        while let end = buffered.firstIndex(of: 10) {
                            try accept(buffered.prefix(upTo: end))
                            buffered.removeSubrange(...end)
                        }
                        guard buffered.count <= 65_536 else { throw HostRuntimeError.invalidResponse }
                    }
                    if !buffered.isEmpty { try accept(buffered) }
                    process.waitUntilExit()
                    guard let terminal else { throw HostRuntimeError.invalidResponse }
                    if process.terminationStatus != 0 && terminal.ok == true { throw HostRuntimeError.failed }
                    continuation.finish()
                } catch {
                    box.cancel()
                    continuation.finish(throwing: error is CancellationError ? CancellationError() : (error as? HostRuntimeError ?? .failed))
                }
                try? output.fileHandleForReading.close()
            }
            continuation.onTermination = { _ in worker.cancel(); box.cancel() }
        }
    }
}
#endif
