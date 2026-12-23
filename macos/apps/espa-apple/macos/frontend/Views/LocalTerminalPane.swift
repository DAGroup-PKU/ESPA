// SPDX-License-Identifier: MIT
#if os(macOS)
import AppKit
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
#endif
