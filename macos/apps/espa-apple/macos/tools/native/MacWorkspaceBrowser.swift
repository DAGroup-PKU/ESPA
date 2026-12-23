// SPDX-License-Identifier: MIT
#if os(macOS)
import AppKit
import AppUI
import Foundation
import Observation
import WebKit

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
        .appending(component: "ESPA2-Dev", directoryHint: .isDirectory)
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
#endif
