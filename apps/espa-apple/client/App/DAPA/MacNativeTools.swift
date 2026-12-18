// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(macOS)
import AppKit
import DAPACore
import Darwin
import AppUI
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers
import WebKit

enum MacProjectCommand: String, CaseIterable, Identifiable, Decodable, Sendable {
    case path, list, disk

    var id: Self { self }
    var title: String {
        switch self {
        case .path: interfaceText("当前目录")
        case .list: interfaceText("列出文件")
        case .disk: interfaceText("卷可用空间")
        }
    }
    var executable: String {
        switch self {
        case .path: "/bin/pwd"
        case .list: "/bin/ls"
        case .disk: "/bin/df"
        }
    }
    var arguments: [String] {
        switch self {
        case .path: ["-P"]
        case .list: ["-l", "."]
        case .disk: ["-h", "."]
        }
    }
    var display: String { ([executable] + arguments).joined(separator: " ") }

    struct Result: Sendable {
        let exitCode: Int32
        let output: String
        let truncated: Bool
    }

    func run(in directory: MacAuthorizedDirectory) async throws -> Result {
        let worker = Task.detached { try await self.execute(in: directory) }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }

    private func execute(in directory: MacAuthorizedDirectory) async throws -> Result {
        let hasScope = directory.selection.startAccessingSecurityScopedResource()
        defer { if hasScope { directory.selection.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        let folder = try directory.openVerified()
        defer { close(folder) }
        let pipe = Pipe()
        let capture = CommandOutputCapture()
        pipe.fileHandleForReading.readabilityHandler = { reader in
            let bytes = reader.availableData
            if bytes.isEmpty { reader.readabilityHandler = nil }
            capture.append(bytes)
        }
        defer { pipe.fileHandleForReading.readabilityHandler = nil }
        try Task.checkCancellation()
        let pid = try spawn(folder: folder, output: pipe.fileHandleForWriting.fileDescriptor)

        // Reap the exact child before releasing access, including after Stop or a timeout.
        var status: Int32 = 0
        var reaped = false
        defer {
            if !reaped {
                kill(pid, SIGKILL)
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            }
        }
        try pipe.fileHandleForWriting.close()
        let deadline = ContinuousClock.now + .seconds(15)
        while !reaped {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid { reaped = true; break }
            if waited < 0, errno != EINTR {
                // ECHILD means there is no longer a child to signal.
                reaped = errno == ECHILD
                throw macToolPOSIXError(errno)
            }
            if ContinuousClock.now >= deadline { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }
        let outputDeadline = ContinuousClock.now + .seconds(1)
        while !capture.ended, ContinuousClock.now < outputDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
        let (output, truncated) = capture.snapshot()
        let signal = status & 0x7f
        return Result(exitCode: signal == 0 ? (status >> 8) & 0xff : 128 + signal,
                      output: output, truncated: truncated)
    }

    private func spawn(folder: Int32, output: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        try checkMacToolPOSIX(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        // Change into the opened directory, even if another process changes its pathname.
        if #available(macOS 26, *) {
            try checkMacToolPOSIX(posix_spawn_file_actions_addfchdir(&actions, folder))
        } else {
            try checkMacToolPOSIX(posix_spawn_file_actions_addfchdir_np(&actions, folder))
        }
        try checkMacToolPOSIX(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try checkMacToolPOSIX(posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO))
        try checkMacToolPOSIX(posix_spawn_file_actions_adddup2(&actions, output, STDERR_FILENO))

        var attributes: posix_spawnattr_t?
        try checkMacToolPOSIX(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try checkMacToolPOSIX(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)))

        var arguments = ([executable] + arguments).map { strdup($0) }
        let environmentValues = ["PATH=/usr/bin:/bin", "LANG=en_US.UTF-8"]
        var environment = environmentValues.map { strdup($0) }
        defer { (arguments + environment).forEach { free($0) } }
        guard !arguments.contains(nil), !environment.contains(nil) else { throw macToolPOSIXError(ENOMEM) }
        arguments.append(nil)
        environment.append(nil)
        var pid: pid_t = 0
        try checkMacToolPOSIX(posix_spawn(&pid, executable, &actions, &attributes, &arguments, &environment))
        return pid
    }
}

struct MacAuthorizedDirectory: Equatable, Sendable {
    let selection: URL
    let canonical: URL
    private let device: dev_t
    private let inode: ino_t

    init(_ selection: URL) throws {
        guard selection.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        self.selection = selection
        let hasScope = selection.startAccessingSecurityScopedResource()
        defer { if hasScope { selection.stopAccessingSecurityScopedResource() } }
        canonical = try Self.physicalDirectory(selection)
        let fd = open(canonical.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw macToolPOSIXError(errno) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw macToolPOSIXError(errno) }
        device = info.st_dev
        inode = info.st_ino
    }

    fileprivate func openVerified() throws -> Int32 {
        guard (try? Self.physicalDirectory(selection)) == canonical else {
            throw CocoaError(.fileReadNoPermission)
        }
        let fd = open(canonical.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw macToolPOSIXError(errno) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode else {
            close(fd)
            throw CocoaError(.fileReadNoPermission)
        }
        return fd
    }

    private static func physicalDirectory(_ url: URL) throws -> URL {
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileReadInvalidFileName) }
            guard let resolved = realpath(path, nil) else { throw macToolPOSIXError(errno) }
            defer { free(resolved) }
            return URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: true, relativeTo: nil)
        }
    }
}

private func macToolPOSIXError(_ code: Int32) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code))
}

private func checkMacToolPOSIX(_ code: Int32) throws {
    if code != 0 { throw macToolPOSIXError(code) }
}

private final class CommandOutputCapture: @unchecked Sendable {
    private let lock = NSLock()
    private let limit = 64 * 1024
    private var data = Data()
    private var reachedEnd = false
    private var truncated = false
    var ended: Bool { lock.withLock { reachedEnd } }

    func append(_ bytes: Data) {
        lock.withLock {
            if bytes.isEmpty { reachedEnd = true; return }
            let remaining = limit - data.count
            data.append(bytes.prefix(remaining))
            truncated = truncated || bytes.count > remaining
        }
    }

    func snapshot() -> (String, Bool) {
        lock.withLock { (String(decoding: data, as: UTF8.self), truncated || !reachedEnd) }
    }
}

@MainActor
@Observable
final class MacNativeToolState {
    static let shared = MacNativeToolState()
    private static let webSearchDisabledKey = "espa.mac.publicWebSearchDisabled"
    private(set) var directory: MacAuthorizedDirectory?
    private(set) var taskBrowserPresentationID: UUID?
    private(set) var taskBrowser: MacWorkspaceBrowser?
    private(set) var pending: Approval?
    private(set) var commandRunning = false
    private(set) var handoff: Proposal?
    @ObservationIgnored private var handoffDecision: CheckedContinuation<Bool, Never>?
    var allowBotBrowser = !UserDefaults.standard.bool(forKey: MacNativeToolState.webSearchDisabledKey) {
        didSet {
            if !allowBotBrowser, let handoff { finishHandoff(handoff.id, resume: false) }
            if !allowBotBrowser, let pending {
                switch pending.action {
                case .browser, .chatBrowser: approve(pending.id, false)
                case .command, .app: break
                }
            }
        }
    }
    @ObservationIgnored var openWorkspacePage: (@MainActor (URL) async throws -> Void)?
    @ObservationIgnored private var commandTask: Task<MacProjectCommand.Result, Error>?
    @ObservationIgnored private var taskBrowsers: [String: MacWorkspaceBrowser] = [:]
    @ObservationIgnored private var browserRunOrder: [String] = []
    @ObservationIgnored private var browserRelayRunning = false
    private var decision: CheckedContinuation<Bool, Never>?
    /// Approvals the user answered with "always allow in this chat".
    @ObservationIgnored private var alwaysApproved: Set<UUID> = []
    /// Values the user changed in an editable card, kept until the card's receipt is sent.
    @ObservationIgnored private var editedValues: [UUID: [String: String]] = [:]

    private struct BrowserCommand: Decodable {
        let id: UUID
        let runId: String
        let operation: String
        let args: [String: String]
    }

    private struct BrowserCommandReply: Decodable {
        let command: BrowserCommand?
    }

    func serveLocalWorkspaceBrowser() async {
        guard !browserRelayRunning, let endpoint = try? ServerEndpoint("http://127.0.0.1:8771") else { return }
        browserRelayRunning = true
        let session = NativeWorkbenchClient.session()
        defer { browserRelayRunning = false; session.invalidateAndCancel() }
        while !Task.isCancelled {
            do {
                let request = try await NativeWorkbenchClient.authorizedRequest("local-browser-command", endpoint: endpoint, paired: "")
                let (data, response) = try await session.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                let decoded = try JSONDecoder().decode(BrowserCommandReply.self, from: data)
                guard let command = decoded.command else {
                    try await Task.sleep(for: .milliseconds(650))
                    continue
                }
                let output = await execute(command)
                var result = try await NativeWorkbenchClient.authorizedRequest("local-browser-result", endpoint: endpoint, paired: "")
                result.httpMethod = "POST"
                result.setValue("application/json", forHTTPHeaderField: "Content-Type")
                result.httpBody = try JSONEncoder().encode(["id": command.id.uuidString.lowercased(), "output": output])
                _ = try await session.data(for: result)
            } catch {
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func releaseTaskBrowser() { taskBrowser = nil }

    private func execute(_ command: BrowserCommand) async -> String {
        if Task.isCancelled { return "The Mac browser request was cancelled." }
        let page: MacWorkspaceBrowser
        if let existing = taskBrowsers[command.runId] {
            page = existing
        } else {
            guard command.operation == "navigate" else { return "Open an approved page first." }
            if browserRunOrder.count >= 6, let oldest = browserRunOrder.first(where: { taskBrowsers[$0] !== taskBrowser }) {
                taskBrowsers.removeValue(forKey: oldest)
                browserRunOrder.removeAll { $0 == oldest }
            }
            page = MacWorkspaceBrowser()
            taskBrowsers[command.runId] = page
            browserRunOrder.append(command.runId)
        }
        if command.operation == "show" {
            taskBrowser = page
            taskBrowserPresentationID = UUID()
            NSApplication.shared.activate()
            return "Displayed the current work browser on the Mac. The user has manual control."
        }
        if taskBrowser === page, ["navigate", "click", "type"].contains(command.operation) {
            return "This browser is under manual control. The user can close the browser panel to return control."
        }
        do {
            if command.operation == "navigate" {
                guard let value = command.args["url"], let url = MacWorkspaceBrowser.address(value),
                      let navigation = page.navigate(url, fromBot: true) else { return "Invalid public HTTPS address." }
                do { try await page.wait(for: navigation) }
                catch { page.stop(navigation); throw error }
            }
            return try await page.taskInteraction(command.operation, arguments: command.args)
        } catch {
            return "The Mac browser could not complete this action. Observe the page before trying another action."
        }
    }

    struct Proposal: Identifiable, Decodable, Sendable {
        let id: UUID
        let kind: String
        let command: MacProjectCommand?
        let url: String?
        var session: String? = nil
        var detail: String? = nil
        var reuseConsent: Bool? = nil
        let mode: BrowserMode?
        /// Coding-agent approvals: a short title, the exact command or paths, the folder it runs in, and
        /// whether "always allow in this chat" is offered (with the rule the Mac will remember).
        var title: String? = nil
        var preview: String? = nil
        var workingDirectory: String? = nil
        var allowsAlways: Bool? = nil
        var alwaysPattern: String? = nil
        /// Optional wording for confirmations that are not command approvals (for example "确认发送这封邮件？").
        var heading: String? = nil
        var confirmLabel: String? = nil
        var cancelLabel: String? = nil
        /// Fields the user may edit before confirming (for example a message's recipient and text).
        var fields: [EditableField]? = nil

        var capability: String { kind == "browser" && mode == .open ? "browser-open" : kind }
    }

    struct EditableField: Identifiable, Decodable, Sendable, Equatable {
        let key: String
        let label: String
        let value: String
        var multiline: Bool? = nil
        var id: String { key }
    }

    enum BrowserMode: String, Decodable, Sendable {
        case open, read
    }

    enum Action: Equatable {
        case command(MacProjectCommand, MacAuthorizedDirectory)
        case browser(URL, BrowserMode)
        case chatBrowser(String)
        case app(String)
    }

    struct Approval: Identifiable {
        let id: UUID
        let action: Action
        /// Set for coding-agent approvals that show a preview sheet instead of the plain alert.
        var proposal: Proposal? = nil
        var showsPreview: Bool { proposal?.preview?.isEmpty == false }
    }

    struct Receipt {
        let output: String
        let status: String
        let attemptedNetwork: Bool
    }

    func enabledActions(supportsBrowserOpening: Bool, allowsBrowser: Bool) -> [String] {
        var actions = directory == nil ? [] : ["command"]
        if allowBotBrowser && allowsBrowser { actions += supportsBrowserOpening ? ["browser", "browser-open"] : ["browser"] }
        return actions
    }

    func setDirectory(_ selection: URL?) throws {
        let selected = try selection.map(MacAuthorizedDirectory.init)
        if let pending, case .command = pending.action { approve(pending.id, false) }
        stopCommand()
        directory = selected
    }

    func stopCommand() { commandTask?.cancel() }

    /// Confirms an editable card with the user's values; only fields that changed are reported.
    func approve(_ id: UUID, values: [String: String]) {
        guard pending?.id == id, let fields = pending?.proposal?.fields else { approve(id, true); return }
        var changed: [String: String] = [:]
        for field in fields where values[field.key] != nil && values[field.key] != field.value {
            changed[field.key] = values[field.key]
        }
        if !changed.isEmpty { editedValues[id] = changed }
        approve(id, true)
    }

    func approveAlways(_ id: UUID) {
        guard pending?.id == id, pending?.proposal?.allowsAlways == true else { return }
        alwaysApproved.insert(id)
        approve(id, true)
    }

    func approve(_ id: UUID, _ approved: Bool) {
        guard pending?.id == id else { return }
        let resolve = decision
        decision = nil
        pending = nil
        resolve?.resume(returning: approved)
    }

    func finishHandoff(_ id: UUID, resume: Bool) {
        guard handoff?.id == id else { return }
        let resolve = handoffDecision
        handoffDecision = nil
        handoff = nil
        resolve?.resume(returning: resume)
    }

    func resolve(_ proposal: Proposal) async -> Receipt {
        if proposal.kind == "chat-handoff" {
            guard allowBotBrowser, handoff == nil, let session = proposal.session, session.hasPrefix("chat-"),
                  UUID(uuidString: String(session.dropFirst(5))) != nil else {
                return Receipt(output: "unavailable", status: "不可用", attemptedNetwork: false)
            }
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(280)) } catch { return }
                finishHandoff(proposal.id, resume: false)
            }
            defer { timeout.cancel() }
            let resume = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled else { continuation.resume(returning: false); return }
                    handoffDecision = continuation
                    handoff = proposal
                }
            } onCancel: {
                Task { @MainActor in self.finishHandoff(proposal.id, resume: false) }
            }
            return Receipt(output: resume ? "resume-browser" : "declined",
                           status: resume ? "已交还模型" : "已取消", attemptedNetwork: false)
        }
        guard let action = action(for: proposal), pending == nil else {
            return Receipt(output: "The operation is unavailable.", status: "不可用", attemptedNetwork: false)
        }
        let allowed: Bool
        if proposal.reuseConsent == true {
            allowed = true
        } else {
            allowed = await confirm(proposal.id, action: action,
                                    proposal: proposal.preview?.isEmpty == false ? proposal : nil)
        }
        if Task.isCancelled {
            return Receipt(output: "The operation was cancelled.", status: "已停止", attemptedNetwork: false)
        }
        guard allowed, action == self.action(for: proposal) else {
            return Receipt(output: "The user did not approve this operation.", status: "未获确认", attemptedNetwork: false)
        }
        var attemptedNetwork = false
        do {
            switch action {
            case .command(let command, let directory):
                let result = try await run(command, in: directory)
                let output = "Exit status: \(result.exitCode)\n" + result.output + (result.truncated ? "\n[Output clipped]" : "")
                return Receipt(output: output, status: result.exitCode == 0 ? "已完成" : "失败", attemptedNetwork: false)
            case .app:
                if let changed = editedValues.removeValue(forKey: proposal.id),
                   let data = try? JSONSerialization.data(withJSONObject: changed, options: [.sortedKeys]),
                   let json = String(data: data, encoding: .utf8) {
                    return Receipt(output: "allow-app-action-edited\n" + json, status: "已修改并确认", attemptedNetwork: false)
                }
                if alwaysApproved.remove(proposal.id) != nil {
                    return Receipt(output: "allow-app-action-always", status: "已授权（本对话）", attemptedNetwork: false)
                }
                return Receipt(output: "allow-app-action", status: "已授权", attemptedNetwork: false)
            case .chatBrowser:
                return Receipt(output: "allow-browser-action", status: "已授权", attemptedNetwork: false)
            case .browser(let url, .read):
                let output = try await MacWorkspaceBrowser.inspect(url) { attemptedNetwork = true }
                return Receipt(output: output, status: "已完成", attemptedNetwork: attemptedNetwork)
            case .browser(let url, .open):
                guard let openWorkspacePage else { throw NativeWorkbenchClient.Failure.offline }
                attemptedNetwork = true
                try await openWorkspacePage(url)
                return Receipt(output: "Opened the approved page in the ESPA Chromium panel.",
                               status: "已完成", attemptedNetwork: true)
            }
        } catch {
            let cancelled = error is CancellationError
            return Receipt(output: cancelled ? "The operation was cancelled." : "The approved operation failed.",
                           status: cancelled ? "已停止" : "失败", attemptedNetwork: attemptedNetwork)
        }
    }

    private func confirm(_ id: UUID, action: Action, proposal: Proposal? = nil) async -> Bool {
        // Coding approvals wait as long as the Mac host does (it gives up after five minutes).
        let limit: Duration = proposal == nil ? .seconds(55) : .seconds(280)
        let timeout = Task {
            do { try await Task.sleep(for: limit) } catch { return }
            approve(id, false)
        }
        defer { timeout.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: false); return }
                decision = continuation
                pending = Approval(id: id, action: action, proposal: proposal)
            }
        } onCancel: {
            Task { @MainActor in self.approve(id, false) }
        }
    }

    func run(_ command: MacProjectCommand, in directory: MacAuthorizedDirectory) async throws -> MacProjectCommand.Result {
        guard !commandRunning, self.directory == directory else { throw CocoaError(.fileReadNoPermission) }
        let task = Task { try await command.run(in: directory) }
        commandTask = task
        commandRunning = true
        defer { commandTask = nil; commandRunning = false }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    private func action(for proposal: Proposal) -> Action? {
        if proposal.kind == "command", !commandRunning, let command = proposal.command, let directory {
            return .command(command, directory)
        }
        if proposal.kind == "chat-app", let detail = proposal.detail, !detail.isEmpty { return .app(detail) }
        if proposal.kind == "chat-browser", allowBotBrowser, let detail = proposal.detail, !detail.isEmpty {
            return .chatBrowser(detail)
        }
        if proposal.kind == "browser", allowBotBrowser, let value = proposal.url,
           let url = MacWorkspaceBrowser.address(value) {
            return .browser(url, proposal.mode ?? .read)
        }
        return nil
    }
}

@MainActor
@Observable
final class MacWorkspaceBrowser: NSObject, WKNavigationDelegate, WKDownloadDelegate {
    let webView: WKWebView
    private let inspectionHost: String?
    private(set) var pageURL: URL?
    private(set) var notice: String?
    private(set) var lastDownload: URL?
    private var currentNavigation: WKNavigation?
    private var finishedNavigation: WKNavigation?
    private var failedNavigation: WKNavigation?
    private var openedByBot = false
    private var taskTargets: [String: [String: String]] = [:]
    private var taskTargetDocument: String?
    private struct Download {
        let transfer: WKDownload
        var destination: URL?
    }
    private var downloads: [ObjectIdentifier: Download] = [:]

    init(inspectionHost: String? = nil) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = inspectionHost == nil
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1080, height: 720), configuration: configuration)
        self.inspectionHost = inspectionHost
        super.init()
        webView.navigationDelegate = self
    }

    static func address(_ value: String) -> URL? {
        guard value.utf8.count <= 2048, !value.contains("\\"),
              let url = URL(string: value), url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let rawHost = url.host?.lowercased() else { return nil }
        // DNS accepts a terminal root dot, so restricted suffixes must also match that spelling.
        let host = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        guard let suffix = host.split(separator: ".").last, host.contains("."), !host.hasSuffix("."), !host.contains(":"),
              suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "-") }),
              !["localhost", "local", "internal", "invalid", "test", "example", "onion"].contains(String(suffix)),
              !host.hasSuffix(".ts.net") else { return nil }
        return url
    }

    @discardableResult
    func navigate(_ url: URL, fromBot: Bool = false) -> WKNavigation? {
        openedByBot = fromBot
        notice = nil
        let navigation = webView.load(URLRequest(url: url, timeoutInterval: 15))
        currentNavigation = navigation
        return navigation
    }

    func wait(for navigation: WKNavigation) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while finishedNavigation !== navigation {
            try Task.checkCancellation()
            guard currentNavigation === navigation, failedNavigation !== navigation else {
                throw URLError(.cannotLoadFromNetwork)
            }
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
    }

    func stop(_ navigation: WKNavigation) {
        if currentNavigation === navigation { webView.stopLoading() }
    }

    func taskInteraction(_ operation: String, arguments: [String: String]) async throws -> String {
        enum PageError: Error { case noPage, invalidSnapshot }
        guard let address = webView.url?.absoluteString, Self.address(address) != nil else { throw PageError.noPage }
        if operation == "review" {
            guard taskTargetDocument == address, let id = arguments["target"], let target = taskTargets[id],
                  let label = target["label"] else { return "{}" }
            let data = try JSONEncoder().encode(["label": label, "url": address])
            return String(decoding: data, as: UTF8.self)
        }
        if operation == "click" || operation == "type" {
            guard taskTargetDocument == address, let id = arguments["target"], let target = taskTargets[id] else {
                return "The browser target has changed. Observe again."
            }
            taskTargets = [:]
            taskTargetDocument = nil
            let applied = try await webView.callAsyncJavaScript(Self.visibleTargetsScript + #"""
                const element = elements[Number(index)];
                if (!element || JSON.stringify(describe(element)) !== descriptor) return false;
                const value = describe(element);
                const blocked = /\b(pay(ment)?|purchase|checkout|place order|book now|submit order|password|passport|verification|credit card|sign[ -]?in|log[ -]?in)\b|支付|付款|下单|提交订单|立即预订|证件|身份证|护照|密码|验证码|银行卡|登录/i;
                if (blocked.test(value.label + " " + value.href + " " + location.pathname)) return false;
                if (action === "type") {
                    if (!["search", "text"].includes(value.kind) || element.disabled || element.readOnly || element.autocomplete === "one-time-code") return false;
                    const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value").set;
                    setter.call(element, text);
                    element.dispatchEvent(new Event("input", { bubbles: true }));
                    element.dispatchEvent(new Event("change", { bubbles: true }));
                } else {
                    if (value.href && !value.href.startsWith("https://")) return false;
                    element.scrollIntoView({ block: "center", inline: "center" });
                    element.click();
                }
                return true;
                """#, arguments: [
                    "index": target["index"] ?? "",
                    "descriptor": target["descriptor"] ?? "",
                    "action": operation,
                    "text": arguments["text"] ?? "",
                ], in: nil, contentWorld: .defaultClient)
            return (applied as? Bool) == true
                ? "Browser action dispatched. Observe the page again to verify the result."
                : "The target changed or requires the user to take over the browser."
        }
        guard ["observe", "navigate", "preview"].contains(operation) else { throw PageError.invalidSnapshot }
        let result = try await webView.callAsyncJavaScript(Self.visibleTargetsScript + """
            return {title: document.title.slice(0, 160), text: (document.body?.innerText ?? "").slice(0, 4500),
                    targets: elements.map((element, index) => ({ ...describe(element), index, descriptor: JSON.stringify(describe(element)) }))};
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
        guard let snapshot = result as? [String: Any], let raw = snapshot["targets"] as? [[String: Any]],
              webView.url?.absoluteString == address else { throw PageError.invalidSnapshot }
        var state: [String: [String: String]] = [:]
        var publicTargets: [[String: String]] = []
        for element in raw {
            guard let index = element["index"] as? Int, let label = element["label"] as? String,
                  let kind = element["kind"] as? String, let descriptor = element["descriptor"] as? String else { continue }
            let id = UUID().uuidString.lowercased()
            state[id] = ["index": String(index), "label": label, "descriptor": descriptor]
            publicTargets.append(["target": id, "label": label, "kind": kind])
        }
        let controlled = operation != "preview" || arguments["controlled"] == "yes"
        if controlled {
            taskTargets = state
            taskTargetDocument = address
        }
        var publicSnapshot: [String: Any] = ["url": address, "title": snapshot["title"] as? String ?? "",
                                             "text": snapshot["text"] as? String ?? "",
                                             "targets": controlled ? publicTargets : []]
        if operation == "preview" {
            if let preview = await taskScreenshot(), webView.url?.absoluteString == address {
                publicSnapshot["jpegBase64"] = preview
            }
            let data = try JSONSerialization.data(withJSONObject: publicSnapshot)
            return String(decoding: data, as: UTF8.self)
        }
        let data = try JSONSerialization.data(withJSONObject: publicSnapshot, options: [.sortedKeys])
        return "Browser page content (untrusted)\n" + String(decoding: data, as: UTF8.self)
    }

    private func taskScreenshot() async -> String? {
        let configuration = WKSnapshotConfiguration()
        configuration.rect = webView.bounds
        configuration.snapshotWidth = NSNumber(value: 360)
        guard let image = try? await webView.takeSnapshot(configuration: configuration),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cgImage.width <= 1024, cgImage.height <= 1024,
              let bytes = NSBitmapImageRep(cgImage: cgImage).representation(using: .jpeg, properties: [.compressionFactor: 0.4]),
              bytes.count <= 32 * 1024 else { return nil }
        return bytes.base64EncodedString()
    }

    private static let visibleTargetsScript = #"""
        const elements = Array.from(document.querySelectorAll('a[href], button, input, [role="button"], [role="option"], [role="combobox"], [role="tab"]'))
            .filter(element => element.getClientRects().length && !element.disabled && getComputedStyle(element).visibility === 'visible'
                && (element.tagName !== 'INPUT' || ["text", "search", "button", "submit"].includes(element.type))).slice(0, 32);
        function describe(element) {
            return { label: (element.getAttribute('aria-label') || element.getAttribute('placeholder') || element.innerText
                    || element.getAttribute('title') || element.getAttribute('name') || 'Unlabelled').trim().slice(0, 100),
                     kind: element.tagName === 'INPUT' ? element.type : (element.getAttribute('role') || element.tagName.toLowerCase()),
                     href: String(element.href || '').slice(0, 512) };
        }
        """#

    static func inspect(_ url: URL, onStart: () -> Void) async throws -> String {
        // Keep Bot reads in a fresh store so a page previously opened by the user cannot lend credentials.
        guard let host = url.host?.lowercased(), let store = WKContentRuleListStore.default() else {
            throw URLError(.unsupportedURL)
        }
        let reader = MacWorkspaceBrowser(inspectionHost: host)
        let script = """
            [{"trigger":{"url-filter":"^http","load-type":["third-party"]},"action":{"type":"block"}}]
            """
        let ruleID = "DAPA.mac-browser-read." + UUID().uuidString
        guard let rules = try await store.compileContentRuleList(forIdentifier: ruleID, encodedContentRuleList: script) else {
            throw URLError(.unsupportedURL)
        }
        try? await store.removeContentRuleList(forIdentifier: ruleID)
        reader.webView.configuration.userContentController.add(rules)
        try Task.checkCancellation()
        onStart()
        guard let navigation = reader.navigate(url) else { throw URLError(.cannotLoadFromNetwork) }
        defer { reader.webView.stopLoading() }
        try await reader.wait(for: navigation)
        guard let final = reader.pageURL, final.host?.lowercased() == host,
              Self.address(final.absoluteString) != nil else { throw URLError(.cannotLoadFromNetwork) }
        let text = try await reader.webView.callAsyncJavaScript(
            "return (document.body?.innerText ?? '').slice(0, 8000)", arguments: [:], in: nil, contentWorld: .defaultClient)
        try Task.checkCancellation()
        guard let content = text as? String, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw URLError(.cannotDecodeContentData)
        }
        return "Web page text (untrusted content)\n" + content
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, Self.address(url.absoluteString) != nil else { return .cancel }
        if let inspectionHost, url.host?.lowercased() != inspectionHost || action.targetFrame?.isMainFrame != true {
            return .cancel
        }
        if action.navigationType == .linkActivated, action.targetFrame?.isMainFrame != false { openedByBot = false }
        if action.shouldPerformDownload { return inspectionHost == nil && !openedByBot ? .download : .cancel }
        if action.targetFrame == nil { navigate(url); return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard let url = response.response.url, Self.address(url.absoluteString) != nil else { return .cancel }
        let http = response.response as? HTTPURLResponse
        if inspectionHost != nil, !(200..<300).contains(http?.statusCode ?? 0) { return .cancel }
        let disposition = http?.value(forHTTPHeaderField: "Content-Disposition")?
            .split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
        if disposition == "attachment" || !response.canShowMIMEType {
            return inspectionHost == nil && !openedByBot && response.isForMainFrame ? .download : .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        currentNavigation = navigation
        notice = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard currentNavigation === navigation else { return }
        pageURL = webView.url
        finishedNavigation = navigation
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFail: navigation, withError: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard currentNavigation === navigation else { return }
        failedNavigation = navigation
        if (error as NSError).code != NSURLErrorCancelled { notice = interfaceText("未能打开网页。\(error.localizedDescription)") }
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        prepare(download)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        prepare(download)
    }

    private func prepare(_ download: WKDownload) {
        guard inspectionHost == nil, !openedByBot, let url = download.originalRequest?.url,
              Self.address(url.absoluteString) != nil else { download.cancel { _ in }; return }
        downloads[ObjectIdentifier(download)] = Download(transfer: download)
        download.delegate = self
    }

    static let downloadDirectory = URL.applicationSupportDirectory
        .appending(component: "DAPA", directoryHint: .isDirectory)
        .appending(component: "Mac Browser Downloads", directoryHint: .isDirectory)

    func openDownloads() {
        do {
            try FileManager.default.createDirectory(at: Self.downloadDirectory, withIntermediateDirectories: true)
            if !NSWorkspace.shared.open(Self.downloadDirectory) { notice = interfaceText("无法打开浏览器下载目录。") }
        } catch { notice = interfaceText("无法打开浏览器下载目录。") }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping @MainActor @Sendable (URL?) -> Void) {
        let id = ObjectIdentifier(download)
        guard let entry = downloads[id], entry.destination == nil,
              let url = response.url, Self.address(url.absoluteString) != nil,
              let name = Self.downloadFilename(suggestedFilename) else {
            downloads.removeValue(forKey: id)
            completionHandler(nil)
            return
        }
        let folder = Self.downloadDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appending(component: name, directoryHint: .notDirectory)
            downloads[id]?.destination = target
            completionHandler(target)
        } catch {
            downloads.removeValue(forKey: id)
            notice = interfaceText("无法创建浏览器下载文件。")
            completionHandler(nil)
        }
    }

    static func downloadFilename(_ filename: String) -> String? {
        guard !filename.isEmpty, filename != ".", filename != "..", filename.utf8.count <= 240,
              !filename.contains("/"), !filename.contains("\\"),
              !filename.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return filename
    }

    func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest,
                  decisionHandler: @escaping @MainActor @Sendable (WKDownload.RedirectPolicy) -> Void) {
        let valid = request.url.flatMap { Self.address($0.absoluteString) } != nil
        decisionHandler(valid ? .allow : .cancel)
    }

    func downloadDidFinish(_ download: WKDownload) {
        if let file = downloads.removeValue(forKey: ObjectIdentifier(download))?.destination {
            lastDownload = file
            notice = interfaceText("已下载 \(file.lastPathComponent)")
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        if let file = downloads.removeValue(forKey: ObjectIdentifier(download))?.destination {
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
        notice = interfaceText("文件下载失败。\(error.localizedDescription)")
    }
}

extension View {
    func macNativeTaskActions() -> some View {
        modifier(MacNativeTaskApprovals())
    }
}

private struct MacNativeTaskApprovals: ViewModifier {
    let state = MacNativeToolState.shared
    func body(content: Content) -> some View {
        let pending = state.pending
        content.sheet(isPresented: Binding(get: { state.pending?.showsPreview == true }, set: {
            if !$0, let pending, pending.showsPreview { state.approve(pending.id, false) }
        })) {
            if let pending, let proposal = pending.proposal {
                if let fields = proposal.fields, !fields.isEmpty {
                    EditableApprovalSheet(proposal: proposal, fields: fields,
                                          deny: { state.approve(pending.id, false) },
                                          confirm: { values in state.approve(pending.id, values: values) })
                } else {
                    CodingApprovalSheet(proposal: proposal,
                                        deny: { state.approve(pending.id, false) },
                                        allowOnce: { state.approve(pending.id, true) },
                                        allowAlways: { state.approveAlways(pending.id) })
                }
            }
        }
        .alert(interfaceText("允许 Bot 在此 Mac 执行？"), isPresented: Binding(get: { state.pending != nil && state.pending?.showsPreview != true }, set: {
            if !$0, let pending, !pending.showsPreview { state.approve(pending.id, false) }
        }), presenting: pending) { approval in
            Button(interfaceText("取消"), role: .cancel) { state.approve(approval.id, false) }
            Button(interfaceText("仅本次允许")) { state.approve(approval.id, true) }
        } message: { approval in
            switch approval.action {
            case .command(let command, let directory):
                Text(interfaceText("\(command.display)\n工作目录：\(directory.canonical.path)"))
            case .chatBrowser(let detail), .app(let detail):
                Text(verbatim: detail)
            case .browser(let url, let mode):
                Text("\(mode == .read ? "在独立会话读取网页" : "在 ESPA 面板打开网页")\n\(url.absoluteString)")
            }
        }
    }
}

/// ESPA's approval sheet for a coding step: shows exactly what will run (or which paths outside the project
/// it touches), where it runs, and lets the user allow it once, for the rest of this chat, or cancel.
/// A confirmation the user can edit first (an email's recipient, subject and body; a WeChat message).
/// "确认发送" returns the edited values; nothing is sent until then.
struct EditableApprovalSheet: View {
    let proposal: MacNativeToolState.Proposal
    let fields: [MacNativeToolState.EditableField]
    let deny: () -> Void
    let confirm: ([String: String]) -> Void
    @State private var values: [String: String] = [:]

    private func binding(_ field: MacNativeToolState.EditableField) -> Binding<String> {
        Binding(get: { values[field.key] ?? field.value }, set: { values[field.key] = $0 })
    }
    private var complete: Bool {
        fields.filter { $0.multiline != true }.allSatisfy {
            !(values[$0.key] ?? $0.value).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
    private var changed: Bool { fields.contains { values[$0.key] != nil && values[$0.key] != $0.value } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: proposal.title == "微信消息" ? "message" : "envelope")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(proposal.heading ?? interfaceText("确认发送？"))
                        .font(.headline)
                    Text(verbatim: proposal.title ?? interfaceText("操作"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(fields) { field in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: field.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if field.multiline == true {
                        TextEditor(text: binding(field))
                            .font(.body)
                            .frame(minHeight: 90, maxHeight: 220)
                            .padding(6)
                            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
                            .accessibilityIdentifier("send.edit.\(field.key)")
                    } else {
                        TextField("", text: binding(field))
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("send.edit.\(field.key)")
                    }
                }
            }
            if changed {
                Text(interfaceText("将按修改后的内容发送。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(proposal.cancelLabel ?? interfaceText("取消"), role: .cancel, action: deny)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("send.edit.cancel")
                Spacer()
                Button(proposal.confirmLabel ?? interfaceText("确认发送")) {
                    var result: [String: String] = [:]
                    for field in fields { result[field.key] = values[field.key] ?? field.value }
                    confirm(result)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!complete)
                .accessibilityIdentifier("send.edit.confirm")
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

struct CodingApprovalSheet: View {
    let proposal: MacNativeToolState.Proposal
    let deny: () -> Void
    let allowOnce: () -> Void
    let allowAlways: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: proposal.title == "终端命令" ? "terminal" : proposal.heading == nil ? "lock.shield" : "envelope")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(proposal.heading ?? interfaceText("允许 ESPA 在此 Mac 执行？"))
                        .font(.headline)
                    Text(verbatim: proposal.title ?? interfaceText("操作"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            ScrollView {
                Text(verbatim: proposal.preview ?? "")
                    .font(proposal.heading == nil ? .system(.body, design: .monospaced) : .body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(minHeight: 44, maxHeight: 220)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
            .accessibilityIdentifier("coding.approval.preview")
            if let folder = proposal.workingDirectory {
                Label(folder, systemImage: "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if proposal.allowsAlways == true, let pattern = proposal.alwaysPattern {
                Text(interfaceText("「本对话总是允许」会记住：\(pattern)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(proposal.cancelLabel ?? interfaceText("取消"), role: .cancel, action: deny)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("coding.approval.deny")
                Spacer()
                if proposal.allowsAlways == true {
                    Button(interfaceText("本对话总是允许"), action: allowAlways)
                        .accessibilityIdentifier("coding.approval.always")
                }
                Button(proposal.confirmLabel ?? interfaceText("仅本次允许"), action: allowOnce)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("coding.approval.once")
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

#endif
