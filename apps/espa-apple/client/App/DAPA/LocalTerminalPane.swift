// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(macOS)
import AppKit
import Darwin
import Foundation
import Observation
import SwiftUI
import AppUI
import WebKit

struct LocalTerminalPane: View {
    @State private var terminal = LocalTerminalController()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(interfaceText("选择文件夹"), systemImage: "folder") { terminal.chooseDirectory() }
                    .disabled(terminal.running)
                Text(terminal.directory.lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(terminal.directory.path)
                    .foregroundStyle(.secondary)
                Spacer()
                if terminal.running {
                    Button(interfaceText("停止"), systemImage: "stop") { terminal.stop() }
                } else {
                    Button(interfaceText("启动本机终端"), systemImage: "terminal") { terminal.start() }
                        .disabled(!terminal.ready)
                        .accessibilityIdentifier("native.terminal.start")
                }
            }
            .padding(8)
            Divider()
            LocalTerminalSurface(terminal: terminal)
            if let status = terminal.status {
                Text(status)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
        }
        .accessibilityIdentifier("native.terminal.pane")
    }
}

private struct LocalTerminalSurface: NSViewRepresentable {
    let terminal: LocalTerminalController

    func makeCoordinator() -> LocalTerminalController { terminal }
    func makeNSView(context: Context) -> WKWebView { terminal.makeSurface() }
    func updateNSView(_ webView: WKWebView, context: Context) {}
    static func dismantleNSView(_ webView: WKWebView, coordinator: LocalTerminalController) {
        coordinator.closeSurface(webView)
    }
}

@MainActor
@Observable
private final class LocalTerminalController: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private static let world = WKContentWorld.world(name: "ESPALocalTerminal")
    private static let handler = "espaTerminal"
    private(set) var directory = FileManager.default.homeDirectoryForCurrentUser
    private(set) var status: String? = "命令在 ESPA 的 Mac 应用沙盒内运行。"
    private(set) var ready = false
    private(set) var running = false
    private weak var webView: WKWebView?
    private var session: LocalTerminalPTY?
    private var rows = 24
    private var columns = 80

    func makeSurface() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(self, contentWorld: Self.world, name: Self.handler)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        webView = view
        ready = false

        guard let bundle = Bundle.main.resourceURL?.appendingPathComponent("terminal-assets", isDirectory: true),
              let script = try? String(contentsOf: bundle.appendingPathComponent("xterm.js"), encoding: .utf8),
              let styles = try? String(contentsOf: bundle.appendingPathComponent("xterm.css"), encoding: .utf8) else {
            status = "缺少本机终端组件。"
            return view
        }
        configuration.userContentController.addUserScript(WKUserScript(
            source: script + "\n" + Self.bridge, injectionTime: .atDocumentEnd,
            forMainFrameOnly: true, in: Self.world
        ))
        view.loadHTMLString("""
          <!doctype html>
          <html lang="zh-CN"><head><meta charset="utf-8">
          <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
          <style>\(styles)
          html, body { margin: 0; height: 100%; background: #14171c; }
          #terminal { position: absolute; inset: 8px; }
          #cell { position: absolute; visibility: hidden; font: 13px Menlo, monospace; }
          </style></head>
          <body><main id="terminal" aria-label="Mac 本机终端"></main><span id="cell">M</span></body></html>
          """, baseURL: nil)
        return view
    }

    func closeSurface(_ view: WKWebView) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: Self.handler, contentWorld: Self.world)
        guard view === webView else { return }
        webView = nil
        ready = false
        stop()
    }

    func chooseDirectory() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.allowsMultipleSelection = false
        picker.directoryURL = directory
        picker.prompt = "选择"
        if picker.runModal() == .OK, let selection = picker.url { directory = selection }
    }

    func start() {
        guard let webView, ready, !running else { return }
        do {
            let terminal = try LocalTerminalPTY(directory: directory, rows: rows, columns: columns)
            session = terminal
            status = "命令在 ESPA 的 Mac 应用沙盒内运行。"
            running = true
            webView.window?.makeFirstResponder(webView)
            webView.callAsyncJavaScript("ESPAConsole.reset()", arguments: [:], in: nil, in: Self.world) {
                [weak self, weak terminal] result in
                guard let self, let terminal, session === terminal else { return }
                guard case .success = result else { surfaceFailed(); return }
                terminal.start(onOutput: { [weak self, weak terminal] bytes in
                    guard let self, let terminal, session === terminal, let webView = self.webView else { return }
                    webView.callAsyncJavaScript("await ESPAConsole.write(bytes)", arguments: [
                        "bytes": bytes.base64EncodedString(),
                    ], in: nil, in: Self.world) { [weak self, weak terminal] result in
                        guard let self, let terminal, session === terminal else { return }
                        if case .success = result { terminal.resumeOutput() }
                        else { surfaceFailed() }
                    }
                }, onExit: { [weak self, weak terminal] code in
                    guard let self, let terminal, session === terminal else { return }
                    session = nil
                    running = false
                    status = "会话结束（退出码 \(code)）。"
                })
            }
        } catch {
            status = "无法启动终端。\(error.localizedDescription)"
        }
    }

    func stop() {
        session?.stop()
        session = nil
        if running { status = "会话已停止。" }
        running = false
    }

    private func surfaceFailed() {
        stop()
        ready = false
        status = "终端显示已中断。请重新打开终端面板。"
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === self.webView { surfaceFailed() }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.handler, message.webView === webView, message.frameInfo.isMainFrame,
              let payload = message.body as? [String: Any], let kind = payload["kind"] as? String else { return }
        switch kind {
        case "ready", "resize":
            guard let rows = payload["rows"] as? Int, let columns = payload["columns"] as? Int,
                  (2...300).contains(rows), (2...500).contains(columns) else { return }
            self.rows = rows
            self.columns = columns
            session?.resize(rows: rows, columns: columns)
            if kind == "ready" { ready = true }
        case "input":
            guard let text = payload["text"] as? String else { return }
            if let session, !session.send(Data(text.utf8)) { NSSound.beep() }
        case "inputTooLarge":
            NSSound.beep()
        default:
            break
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        decisionHandler(webView === self.webView && !ready && action.request.url?.absoluteString == "about:blank"
                        ? .allow : .cancel)
    }

    private static let bridge = """
      const target = document.getElementById('terminal');
      const terminal = new Terminal({
        fontSize: 13, fontFamily: 'Menlo, monospace', cursorBlink: true, scrollback: 2000,
        theme: { background: '#14171c', foreground: '#e7e9ed', cursor: '#e7e9ed' }
      });
      const send = value => window.webkit.messageHandlers.espaTerminal.postMessage(value);
      terminal.open(target);
      terminal.onData(text => send(text.length <= 65536 ? { kind: 'input', text } : { kind: 'inputTooLarge' }));
      function resize(kind) {
        const cell = document.getElementById('cell').getBoundingClientRect();
        const columns = Math.min(500, Math.max(2, Math.floor((target.clientWidth - 16) / cell.width)));
        const rows = Math.min(300, Math.max(2, Math.floor(target.clientHeight / cell.height)));
        terminal.resize(columns, rows);
        send({ kind, columns, rows });
      }
      new ResizeObserver(() => resize('resize')).observe(target);
      globalThis.ESPAConsole = {
        reset() { terminal.reset(); terminal.clear(); terminal.focus(); },
        write(value) {
          const bytes = Uint8Array.from(atob(value), character => character.charCodeAt(0));
          return new Promise(resolve => terminal.write(bytes, resolve));
        }
      };
      resize('ready');
      """
}

@MainActor
private final class LocalTerminalPTY {
    private let pid: pid_t
    private var master: Int32
    private let directory: URL
    private let securedDirectory: Bool
    private var readSource: DispatchSourceRead?
    private var exitSource: DispatchSourceProcess?
    private var outputPaused = false
    private var pendingInput = Data()
    private var writer: Task<Void, Never>?
    private var exitCode: Int32?
    private var onOutput: ((Data) -> Void)?
    private var onExit: ((Int32) -> Void)?

    init(directory: URL, rows: Int, columns: Int) throws {
        self.directory = directory
        securedDirectory = directory.startAccessingSecurityScopedResource()
        do {
            (master, pid) = try Self.spawn(directory: directory, rows: rows, columns: columns)
        } catch {
            if securedDirectory { directory.stopAccessingSecurityScopedResource() }
            throw error
        }

        let watcher = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        watcher.setEventHandler { [self] in MainActor.assumeIsolated { childExited() } }
        exitSource = watcher
        watcher.resume()
    }

    func start(onOutput: @escaping (Data) -> Void, onExit: @escaping (Int32) -> Void) {
        self.onOutput = onOutput
        self.onExit = onExit
        let fd = master
        guard fd >= 0, readSource == nil else { return }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.readOutput() } }
        source.setCancelHandler { Darwin.close(fd) }
        readSource = source
        source.resume()
    }

    func resumeOutput() {
        guard outputPaused, let readSource else { return }
        outputPaused = false
        readSource.resume()
    }

    func resize(rows: Int, columns: Int) {
        guard master >= 0 else { return }
        var size = Self.windowSize(rows: rows, columns: columns)
        _ = ioctl(master, TIOCSWINSZ, &size)
    }

    func send(_ data: Data) -> Bool {
        guard master >= 0, exitCode == nil, data.count <= 65_536 - pendingInput.count else { return false }
        if data.count == 1, let byte = data.first { interruptIfUnassigned(byte) }
        pendingInput.append(data)
        if writer == nil {
            writer = Task { @MainActor [weak self] in
                while let self, master >= 0, !pendingInput.isEmpty, !Task.isCancelled {
                    let count = pendingInput.withUnsafeBytes { Darwin.write(master, $0.baseAddress, $0.count) }
                    if count > 0 { pendingInput.removeFirst(count) }
                    else if count < 0, errno == EINTR { continue }
                    else if count < 0, errno == EAGAIN {
                        try? await Task.sleep(for: .milliseconds(12))
                    } else {
                        pendingInput.removeAll()
                    }
                }
                self?.writer = nil
            }
        }
        return true
    }

    private func interruptIfUnassigned(_ byte: UInt8) {
        // The app sandbox can prevent assigning the PTY foreground process group.
        // Keep normal terminal and raw-mode handling when the PTY can deliver signals itself.
        var settings = termios()
        guard tcgetattr(master, &settings) == 0, settings.c_lflag & tcflag_t(ISIG) != 0,
              withUnsafeBytes(of: settings.c_cc, { $0[Int(VINTR)] }) == byte,
              tcgetpgrp(master) <= 0 else { return }
        signalSession(SIGINT)
    }

    func stop() {
        onOutput = nil
        onExit = nil
        closeIO()
        guard exitCode == nil else { return }
        signalSession(SIGHUP)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, exitCode == nil else { return }
            signalSession(SIGKILL)
        }
    }

    private func signalSession(_ signal: Int32) {
        if kill(-pid, signal) < 0 { kill(pid, signal) }
    }

    private func readOutput() {
        guard master >= 0, let readSource else { return }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let count = Darwin.read(master, &buffer, buffer.count)
        if count > 0 {
            outputPaused = true
            readSource.suspend()
            onOutput?(Data(buffer.prefix(count)))
        } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
            closeIO()
            notifyExit()
        }
    }

    private func childExited() {
        var status: Int32 = 0
        var waited: pid_t
        repeat { waited = waitpid(pid, &status, 0) } while waited < 0 && errno == EINTR
        let signal = status & 0x7f
        exitCode = waited != pid ? 1 : signal == 0 ? (status >> 8) & 0xff : 128 + signal
        exitSource?.cancel()
        exitSource = nil
        if securedDirectory { directory.stopAccessingSecurityScopedResource() }
        notifyExit()
        if master >= 0 {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.closeIO()
                self?.notifyExit()
            }
        }
    }

    private func notifyExit() {
        guard master < 0, let exitCode else { return }
        let notify = onExit
        onExit = nil
        onOutput = nil
        notify?(exitCode)
    }

    private func closeIO() {
        guard master >= 0 else { return }
        writer?.cancel()
        writer = nil
        pendingInput.removeAll()
        if let readSource {
            resumeOutput()
            readSource.cancel()
            self.readSource = nil
        } else {
            Darwin.close(master)
        }
        master = -1
    }

    private static func windowSize(rows: Int, columns: Int) -> winsize {
        winsize(ws_row: UInt16(rows), ws_col: UInt16(columns), ws_xpixel: 0, ws_ypixel: 0)
    }

    private static func spawn(directory: URL, rows: Int, columns: Int) throws -> (Int32, pid_t) {
        let folder = open(directory.resolvingSymlinksInPath().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw failure(errno) }
        defer { close(folder) }
        var master: Int32 = -1, slave: Int32 = -1
        var size = windowSize(rows: rows, columns: columns)
        guard openpty(&master, &slave, nil, nil, &size) == 0 else { throw failure(errno) }
        defer { close(slave) }
        do {
            var terminalModes = termios()
            guard tcgetattr(master, &terminalModes) == 0 else { throw failure(errno) }
            // Zsh's line editor renders input. Kernel echo can expose paste delimiters under App Sandbox.
            terminalModes.c_lflag &= ~tcflag_t(ECHO | ECHONL)
            guard tcsetattr(master, TCSANOW, &terminalModes) == 0 else { throw failure(errno) }
            guard fcntl(master, F_SETFL, O_NONBLOCK) >= 0, fcntl(master, F_SETFD, FD_CLOEXEC) >= 0 else {
                throw failure(errno)
            }
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            try check(ttyname_r(slave, &path, path.count))
            var actions: posix_spawn_file_actions_t?
            try check(posix_spawn_file_actions_init(&actions))
            defer { posix_spawn_file_actions_destroy(&actions) }
            if #available(macOS 26, *) {
                try check(posix_spawn_file_actions_addfchdir(&actions, folder))
            } else {
                try check(posix_spawn_file_actions_addfchdir_np(&actions, folder))
            }
            try path.withUnsafeBufferPointer { tty in
                try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, tty.baseAddress!, O_RDWR, 0))
            }
            try check(posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDOUT_FILENO))
            try check(posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDERR_FILENO))
            var attributes: posix_spawnattr_t?
            try check(posix_spawnattr_init(&attributes))
            defer { posix_spawnattr_destroy(&attributes) }
            try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)))
            let shell = "/bin/zsh"
            let argv = [shell, "-f", "-o", "nomonitor", "-i"]
            let env = [
                "HOME=" + NSHomeDirectory(), "USER=" + NSUserName(), "LOGNAME=" + NSUserName(),
                "SHELL=" + shell, "TERM=xterm-256color", "COLORTERM=truecolor", "LANG=en_US.UTF-8",
                "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR=" + NSTemporaryDirectory(),
            ]
            var arguments = argv.map { strdup($0) }
            var environment = env.map { strdup($0) }
            defer { (arguments + environment).forEach { free($0) } }
            guard !arguments.contains(nil), !environment.contains(nil) else { throw failure(ENOMEM) }
            arguments.append(nil)
            environment.append(nil)
            var pid: pid_t = 0
            try check(posix_spawn(&pid, shell, &actions, &attributes, &arguments, &environment))
            return (master, pid)
        } catch {
            close(master)
            throw error
        }
    }

    private static func check(_ code: Int32) throws {
        if code != 0 { throw failure(code) }
    }

    private static func failure(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
#endif
