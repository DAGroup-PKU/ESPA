// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import AgentContracts
import ImageIO
import MobileLLMUI
import SwiftUI
import AppUI
import UniformTypeIdentifiers

enum NativeBrowserAddress {
    static func destination(_ input: String) -> URL? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 2048, !value.contains("\\"),
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        if let address = publicHTTPS(value) { return address }
        if !value.contains(where: \.isWhitespace),
           let address = publicHTTPS("https://" + value) { return address }
        guard !value.hasPrefix("/"), !value.contains("://"),
              URLComponents(string: value)?.scheme == nil,
              value.contains(where: \.isWhitespace) || !value.contains(".") else { return nil }
        var search = URLComponents()
        search.scheme = "https"
        search.host = "www.bing.com"
        search.path = "/search"
        search.queryItems = [URLQueryItem(name: "q", value: value)]
        search.percentEncodedQuery = search.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return search.url
    }

    static func publicHTTPS(_ value: String) -> URL? {
        guard value.utf8.count <= 2048, !value.contains("\\"), !value.contains(where: \.isWhitespace),
              let url = URL(string: value), url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let rawHost = url.host?.lowercased() else { return nil }
        let host = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        guard let suffix = host.split(separator: ".").last, host.contains("."), !host.hasSuffix("."), !host.contains(":"),
              suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "-") }),
              !["localhost", "local", "internal", "invalid", "test", "example", "onion"].contains(String(suffix)),
              !host.hasSuffix(".ts.net") else { return nil }
        return url
    }
}

struct NativeChromiumBrowser: View {
    private struct BrowserState: Decodable {
        struct Tab: Decodable, Identifiable {
            let id: String
            let title: String
            let url: String

            var label: String {
                if !title.isEmpty { return title }
                return URL(string: url)?.host ?? interfaceText("新标签页")
            }
        }

        struct Page: Decodable {
            let title: String
            let url: String
            let jpeg: String
            let viewportWidth: Int
            let viewportHeight: Int
            let canGoBack: Bool
            let canGoForward: Bool
            let frameId: String
        }

        let engine: String
        let tabs: [Tab]
        let activeTabId: String?
        let page: Page?
    }

    let container: AppContainer
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editingAddress: Bool
    @State private var state: BrowserState?
    @State private var image: CGImage?
    @State private var address = ""
    @State private var text = ""
    @State private var notice: String?
    @State private var activeRequest: UUID?
    @State private var command: Task<Void, Never>?
    @State private var pageRefresh: Task<Void, Never>?

    private var workspaceID: String? {
        container.nativeWorkspace.online ? container.nativeWorkspace.workspaceID : nil
    }

    private var busy: Bool { activeRequest != nil }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(interfaceText("Chromium 浏览器"), systemImage: "globe").scaledFont(.headline)
                #if os(iOS)
                Text(interfaceText("Mac 主机")).scaledFont(.caption).foregroundStyle(.secondary)
                #endif
                Spacer()
                Button(interfaceText("完成")) { dismiss() }
            }
            .padding(12)

            tabBar
            addressBar
            Divider()

            if busy { ProgressView().progressViewStyle(.linear) }
            if let notice {
                Text(notice)
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .accessibilityIdentifier("chromium-browser.notice")
            }

            if let page = state?.page, let tabID = state?.activeTabId, let image {
                viewport(page, tabID: tabID, image: image)
                inputBar
            } else if workspaceID == nil {
                ContentUnavailableView(interfaceText("Mac 主机未连接"), systemImage: "wifi.slash")
                    .frame(maxHeight: .infinity)
            } else {
                ContentUnavailableView(interfaceText("打开网页或开始搜索"), systemImage: "globe")
                    .frame(maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .frame(minWidth: 760, minHeight: 540)
        #endif
        .accessibilityIdentifier("chromium-browser.workspace")
        .task(id: workspaceID) {
            command?.cancel()
            pageRefresh?.cancel()
            command = nil
            state = nil
            image = nil
            address = ""
            text = ""
            notice = nil
            activeRequest = nil
            guard let workspaceID else { return }
            let id = UUID()
            activeRequest = id
            await request("preview", workspaceID: workspaceID, id: id)
        }
        .onDisappear {
            command?.cancel()
            pageRefresh?.cancel()
        }
    }

    private var tabBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(state?.tabs ?? []) { tab in
                        HStack(spacing: 5) {
                            Button { perform("selectTab", tabID: tab.id) } label: {
                                Text(verbatim: tab.label).lineLimit(1).frame(maxWidth: 145)
                            }
                            .accessibilityAddTraits(state?.activeTabId == tab.id ? .isSelected : [])
                            .disabled(state?.activeTabId == tab.id)
                            Button { perform("closeTab", tabID: tab.id) } label: {
                                Image(systemName: "xmark").scaledFont(.caption)
                            }
                            .accessibilityLabel(interfaceText("关闭标签页"))
                        }
                        .buttonStyle(.borderless)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(state?.activeTabId == tab.id ? Color.accentColor.opacity(0.12) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
            .scrollIndicators(.hidden)
            Button { perform("newTab") } label: { Image(systemName: "plus") }
                .accessibilityLabel(interfaceText("新标签页"))
                .accessibilityIdentifier("chromium-browser.new-tab")
        }
        .padding(.horizontal, 10)
        .disabled(busy || workspaceID == nil)
    }

    private var addressBar: some View {
        let page = state?.page
        return HStack(spacing: 9) {
            Button { perform("back", tabID: state?.activeTabId) } label: { Image(systemName: "chevron.backward") }
                .accessibilityLabel(interfaceText("返回"))
                .disabled(page?.canGoBack != true)
            Button { perform("forward", tabID: state?.activeTabId) } label: { Image(systemName: "chevron.forward") }
                .accessibilityLabel(interfaceText("前进"))
                .disabled(page?.canGoForward != true)
            Button {
                if page != nil { perform("reload", tabID: state?.activeTabId) }
                else { perform("preview") }
            } label: { Image(systemName: "arrow.clockwise") }
            .accessibilityLabel(page == nil ? interfaceText("重试连接") : interfaceText("重新加载"))
            TextField(interfaceText("搜索或输入 HTTPS 地址"), text: $address)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.webSearch)
                #endif
                .autocorrectionDisabled()
                .focused($editingAddress)
                .onSubmit(openAddress)
                .accessibilityIdentifier("chromium-browser.address")
            Button(interfaceText("前往"), action: openAddress)
                .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("chromium-browser.go")
        }
        .buttonStyle(.borderless)
        .padding(10)
        .disabled(busy || workspaceID == nil)
    }

    private var inputBar: some View {
        HStack(spacing: 9) {
            TextField(interfaceText("向页面中选中的输入框输入文本"), text: $text)
                .textFieldStyle(.roundedBorder)
                .onSubmit(sendText)
                .accessibilityIdentifier("chromium-browser.text")
            Button(interfaceText("输入"), action: sendText).disabled(text.isEmpty)
            Button { interact("key", ["key": .string("Enter")]) } label: { Image(systemName: "return") }
                .accessibilityLabel(interfaceText("发送回车"))
            Button { interact("scroll", ["delta": .number(450)]) } label: { Image(systemName: "arrow.down") }
                .accessibilityLabel(interfaceText("向下滚动"))
            Button { interact("scroll", ["delta": .number(-450)]) } label: { Image(systemName: "arrow.up") }
                .accessibilityLabel(interfaceText("向上滚动"))
            Menu {
                Button(interfaceText("刷新画面"), systemImage: "viewfinder") { perform("preview", tabID: state?.activeTabId) }
                Divider()
                Button("Tab") { interact("key", ["key": .string("Tab")]) }
                Button(interfaceText("退格")) { interact("key", ["key": .string("Backspace")]) }
                Button("Esc") { interact("key", ["key": .string("Escape")]) }
            } label: { Image(systemName: "ellipsis.circle") }
            .accessibilityLabel(interfaceText("浏览器操作"))
        }
        .buttonStyle(.borderless)
        .padding(10)
        .disabled(busy || workspaceID == nil)
    }

    private func viewport(_ page: BrowserState.Page, tabID: String, image: CGImage) -> some View {
        GeometryReader { geometry in
            let scale = min(geometry.size.width / CGFloat(page.viewportWidth),
                            geometry.size.height / CGFloat(page.viewportHeight))
            if scale > 0 {
                Image(image, scale: 1, label: Text(verbatim: page.title.isEmpty ? page.url : page.title))
                    .resizable()
                    .frame(width: CGFloat(page.viewportWidth) * scale, height: CGFloat(page.viewportHeight) * scale)
                    .contentShape(.rect)
                    .gesture(SpatialTapGesture().onEnded { tap in
                        let x = Double(tap.location.x / scale)
                        let y = Double(tap.location.y / scale)
                        guard x >= 0, y >= 0, x < Double(page.viewportWidth), y < Double(page.viewportHeight) else { return }
                        perform("click", tabID: tabID, input: ["frameId": .string(page.frameId), "x": .number(x), "y": .number(y)])
                    })
                    .simultaneousGesture(DragGesture(minimumDistance: 18).onEnded { drag in
                        let delta = min(900, max(-900, Double(-drag.translation.height / scale)))
                        if abs(delta) > 20 {
                            perform("scroll", tabID: tabID, input: ["frameId": .string(page.frameId), "delta": .number(delta)])
                        }
                    })
                    .accessibilityIdentifier("chromium-browser.page")
                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
            }
        }
        .background(.quaternary.opacity(0.15))
        .allowsHitTesting(!busy)
    }

    private func openAddress() {
        guard let url = NativeBrowserAddress.destination(address) else {
            notice = interfaceText("请输入搜索词或有效的公开 HTTPS 地址。")
            return
        }
        editingAddress = false
        perform("navigate", tabID: state?.activeTabId, input: ["url": .string(url.absoluteString)])
    }

    private func sendText() {
        guard !text.isEmpty else { return }
        interact("type", ["text": .string(text)])
    }

    private func interact(_ action: String, _ input: [String: JSONValue]) {
        guard let frameID = state?.page?.frameId, let tabID = state?.activeTabId else { return }
        var arguments = input
        arguments["frameId"] = .string(frameID)
        perform(action, tabID: tabID, input: arguments)
    }

    private func perform(_ action: String, tabID: String? = nil, input: [String: JSONValue] = [:]) {
        guard !busy, let workspaceID else { return }
        pageRefresh?.cancel()
        let id = UUID()
        activeRequest = id
        command?.cancel()
        command = Task {
            await request(action, tabID: tabID, input: input, workspaceID: workspaceID, id: id)
        }
    }

    private func request(_ action: String, tabID: String? = nil, input: [String: JSONValue] = [:],
                         workspaceID: String, id: UUID) async {
        defer { if activeRequest == id { activeRequest = nil } }
        guard !Task.isCancelled, activeRequest == id, self.workspaceID == workspaceID else { return }
        notice = nil
        var arguments = input
        arguments["action"] = .string(action)
        if let tabID { arguments["tabId"] = .string(tabID) }
        let client = NativeWorkbenchClient()
        do {
            let receipt: BrowserState
            var reapplyAction = false
            do {
                receipt = try await client.call("browser.manual", workspaceID: workspaceID,
                                                botID: "native-browser", input: arguments)
            } catch NativeWorkbenchClient.Failure.rejected("native_browser_frame_changed") where input["frameId"] != nil {
                guard !Task.isCancelled, activeRequest == id, self.workspaceID == workspaceID else { return }
                // The active tab can also change in the full Chromium window. Fetch its current
                // frame without resending the rejected input.
                receipt = try await client.call("browser.manual", workspaceID: workspaceID, botID: "native-browser",
                                                input: ["action": .string("preview")])
                reapplyAction = true
            }
            guard !Task.isCancelled, activeRequest == id, self.workspaceID == workspaceID else { return }
            guard receipt.engine == "Chromium" else { throw NativeWorkbenchClient.Failure.invalid }
            let preview = try receipt.page.map(decodeImage)
            state = receipt
            image = preview
            if !editingAddress, let url = receipt.page?.url, url != "about:blank" { address = url }
            else if !editingAddress && (reapplyAction || action != "type") { address = "" }
            if reapplyAction {
                notice = interfaceText("网页画面已更新。请确认页面后重新操作。")
                return
            }
            if action == "type", case .string(let submitted) = input["text"], text == submitted { text = "" }
            if ["navigate", "back", "forward", "reload"].contains(action), let activeTab = receipt.activeTabId {
                // Capture one follow-up frame for pages that build the controls after navigation commits.
                pageRefresh = Task {
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    guard !Task.isCancelled, !editingAddress, self.workspaceID == workspaceID,
                          state?.activeTabId == activeTab else { return }
                    perform("preview", tabID: activeTab)
                }
            }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, activeRequest == id, self.workspaceID == workspaceID else { return }
            notice = error.localizedDescription
        }
    }

    private func decodeImage(_ page: BrowserState.Page) throws -> CGImage {
        guard (1...4096).contains(page.viewportWidth), (1...4096).contains(page.viewportHeight),
              page.jpeg.utf8.count <= 120_000, let data = Data(base64Encoded: page.jpeg),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...2048).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...2048).contains(height),
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw NativeWorkbenchClient.Failure.invalid
        }
        return decoded
    }
}

#if os(iOS)
import WebKit

struct NativePhoneBrowser: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editingAddress: Bool
    @State private var address = SharedPhoneBrowser.shared.webView.url?.absoluteString ?? ""
    @State private var browser = NativePhoneBrowserSession.shared

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    TextField(interfaceText("搜索或输入 HTTPS 地址"), text: $address)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.webSearch)
                        .submitLabel(.go)
                        .focused($editingAddress)
                        .onSubmit(openAddress)
                        .accessibilityIdentifier("native-browser.address")
                    Button(interfaceText("前往"), action: openAddress)
                        .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("native-browser.go")
                }
                .padding(.horizontal)
                .padding(.vertical, 8)

                if browser.loading { ProgressView().progressViewStyle(.linear) }
                if let notice = browser.notice {
                    Text(notice)
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                        .accessibilityIdentifier("native-browser.error")
                }

                NativePhoneBrowserSurface(browser: browser)
                    .overlay {
                        if browser.page == nil && !browser.loading && browser.notice == nil {
                            ContentUnavailableView(interfaceText("搜索或输入网址"), systemImage: "globe")
                                .allowsHitTesting(false)
                        }
                    }

                HStack {
                    Button(action: browser.back) { Image(systemName: "chevron.backward") }
                        .accessibilityLabel(interfaceText("返回"))
                        .disabled(!browser.canGoBack)
                    Spacer()
                    Button(action: browser.forward) { Image(systemName: "chevron.forward") }
                        .accessibilityLabel(interfaceText("前进"))
                        .disabled(!browser.canGoForward)
                    Spacer()
                    if browser.loading {
                        Button(action: browser.stop) { Image(systemName: "xmark") }
                            .accessibilityLabel(interfaceText("停止加载"))
                    } else {
                        Button(action: browser.reload) { Image(systemName: "arrow.clockwise") }
                            .accessibilityLabel(interfaceText("重新加载"))
                            .disabled(browser.page == nil)
                    }
                }
                .scaledFont(.body, weight: .semibold)
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .background(.bar)
            }
            .navigationTitle(interfaceText("内置浏览器"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(interfaceText("完成")) { dismiss() }
                }
            }
            .onAppear {
                browser.bind()
                if let url = browser.page ?? browser.webView.url, !editingAddress {
                    address = url.absoluteString
                }
            }
            .onChange(of: browser.page) { _, page in
                if let page, !editingAddress { address = page.absoluteString }
            }
        }
    }

    private func openAddress() {
        guard let url = NativeBrowserAddress.destination(address) else {
            browser.notice = interfaceText("请输入搜索词或有效的公开 HTTPS 地址。")
            return
        }
        editingAddress = false
        browser.open(url)
    }
}

@MainActor
@Observable
private final class NativePhoneBrowserSession: NSObject, WKNavigationDelegate {
    static let shared = NativePhoneBrowserSession()
    let webView: WKWebView
    private var currentNavigation: WKNavigation?
    private(set) var page: URL?
    private(set) var loading = false
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    var notice: String?

    override init() {
        webView = SharedPhoneBrowser.shared.webView
        page = webView.url
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        super.init()
        webView.navigationDelegate = self
    }

    func bind() {
        webView.navigationDelegate = self
        page = webView.url
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }

    func open(_ url: URL) { begin(webView.load(URLRequest(url: url, timeoutInterval: 20))) }
    func back() { begin(webView.goBack()) }
    func forward() { begin(webView.goForward()) }
    func reload() { begin(webView.reload()) }

    func stop() {
        webView.stopLoading()
        currentNavigation = nil
        loading = false
    }

    private func begin(_ navigation: WKNavigation?) {
        guard let navigation else { return }
        currentNavigation = navigation
        notice = nil
        loading = true
    }

    private func finish(_ navigation: WKNavigation?) -> Bool {
        guard currentNavigation === navigation else { return false }
        currentNavigation = nil
        page = webView.url
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        loading = false
        return true
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, NativeBrowserAddress.publicHTTPS(url.absoluteString) != nil else {
            if action.targetFrame?.isMainFrame != false { notice = interfaceText("此浏览器只打开公开 HTTPS 网页。") }
            return .cancel
        }
        if action.shouldPerformDownload { return .cancel }
        if action.targetFrame == nil {
            if action.navigationType == .linkActivated { begin(webView.load(action.request)) }
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard let address = response.response.url?.absoluteString, NativeBrowserAddress.publicHTTPS(address) != nil,
              response.canShowMIMEType else {
            if response.isForMainFrame { notice = interfaceText("此网页内容无法显示。") }
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { begin(navigation) }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { _ = finish(navigation) }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFail: navigation, withError: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if finish(navigation), (error as NSError).code != NSURLErrorCancelled {
            notice = interfaceText("未能打开网页。\(error.localizedDescription)")
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        stop()
        notice = interfaceText("网页已停止运行，请重新加载。")
    }
}

private struct NativePhoneBrowserSurface: UIViewRepresentable {
    let browser: NativePhoneBrowserSession

    func makeUIView(context: Context) -> WKWebView { browser.webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#endif

#if os(macOS)
import AppKit

struct NativeMacBrowserPanel: View {
    let container: AppContainer
    var runID: String? = nil
    var botID: String? = nil
    var workspaceControls: AnyView? = nil
    var workspaceActions: AnyView? = nil
    var initialAddress: String? = nil

    private struct Route: Hashable {
        let workspaceID: String
        let runID: String?
        let botID: String
        let initialAddress: String?
        var isTask: Bool { runID != nil }
        var operation: String { isTask ? "task.browserEmbedded" : "browser.manual" }
    }

    private struct Frame: Decodable {
        struct Tab: Decodable, Identifiable {
            let id: String
            let title: String
            let url: String
            var label: String { title.isEmpty ? URL(string: url)?.host ?? interfaceText("新标签页") : title }
        }

        struct Page: Decodable {
            let title: String
            let url: String
            let jpeg: String
            let viewportWidth: Int
            let viewportHeight: Int
            let canGoBack: Bool
            let canGoForward: Bool
            let frameId: String
            let sequence: Int?
            let surfaceWidth: Int?
            let surfaceHeight: Int?
        }

        let engine: String
        let unchanged: Bool?
        let controlled: Bool?
        let tabs: [Tab]?
        let activeTabId: String?
        let page: Page?
    }

    private struct Size: Equatable, Sendable {
        let width: Int
        let height: Int

        init(_ size: CGSize) {
            let width = size.width.isFinite && size.width > 0 ? size.width : 960
            let height = size.height.isFinite && size.height > 0 ? size.height : 640
            self.width = Int(min(1440, max(320, width.rounded())))
            self.height = Int(min(1000, max(240, height.rounded())))
        }

        var input: [String: JSONValue] { ["width": .integer(Int64(width)), "height": .integer(Int64(height))] }

        func matches(_ page: Frame.Page) -> Bool {
            width == (page.surfaceWidth ?? page.viewportWidth) && height == (page.surfaceHeight ?? page.viewportHeight)
        }
    }

    private struct Command {
        let action: String
        var input: [String: JSONValue] = [:]
        var pointer: Bool { ["move", "scroll", "click", "key", "type", "down", "up"].contains(action) }
        var navigation: Bool { ["navigate", "back", "forward", "reload", "selectTab", "newTab", "closeTab"].contains(action) }
    }

    private struct Acknowledgment: Decodable { let ok: Bool }
    private enum AddressField: Hashable { case toolbar, start }

    @FocusState private var addressFocus: AddressField?
    @State private var frame: Frame?
    @State private var image: NSImage?
    @State private var address = ""
    @State private var notice: String?
    @State private var working = false
    @State private var controlsTask = false
    @State private var acquiringControl = false
    @State private var taskLeases: Set<Route> = []
    @State private var queue: [Command] = []
    @State private var awaitingFrame = false
    @State private var viewport = Size(CGSize(width: 960, height: 640))
    @State private var viewportChangedAt = ContinuousClock.now
    @State private var drivenRoute: Route?

    private var route: Route? {
        let workspace = container.nativeWorkspace
        guard workspace.online, let id = workspace.workspaceID else { return nil }
        guard runID == nil || botID != nil else { return nil }
        return Route(workspaceID: id, runID: runID, botID: botID ?? "native-browser",
                     initialAddress: initialAddress)
    }

    private var canInteract: Bool { route != nil && (runID == nil || controlsTask) }
    private var waitingForViewport: Bool {
        canInteract && frame?.page.map { !viewport.matches($0) } == true
    }
    private var activeTabs: [Frame.Tab] { frame?.tabs ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            chrome
                .layoutPriority(1)
                .zIndex(1)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .onGeometryChange(for: Size.self) { Size($0.size) } action: { size in
                    guard viewport != size else { return }
                    viewport = size
                    viewportChangedAt = ContinuousClock.now
                    queue.removeAll(where: \.pointer)
                }
                .overlay(alignment: .top) {
                    if working || awaitingFrame {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                            .accessibilityLabel(interfaceText("正在加载网页"))
                    }
                }
        }
        .background(.background)
        .accessibilityIdentifier("chromium-browser.mac-panel")
        .task(id: route) {
            guard let route else {
                frame = nil
                image = nil
                return
            }
            await drive(route)
        }
    }

    private var chrome: some View {
        VStack(spacing: 0) {
            tabStrip
            toolbar
            Divider()
            if let notice {
                Label(notice, systemImage: "info.circle")
                    .scaledFont(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .accessibilityIdentifier("chromium-browser.notice")
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var tabStrip: some View {
        HStack(spacing: 8) {
            workspaceControls
            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    ForEach(activeTabs) { tab in
                        let selected = tab.id == frame?.activeTabId
                        HStack(spacing: 6) {
                            Button {
                                enqueue("selectTab", tabID: tab.id)
                            } label: {
                                Label { Text(verbatim: tab.label).lineLimit(1) } icon: {
                                    Image(systemName: tab.url == "about:blank" ? "plus.square" : "globe")
                                }
                                .scaledFont(.callout)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .disabled(selected || !canInteract || working)
                            Button {
                                enqueue("closeTab", tabID: tab.id)
                            } label: {
                                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                            }
                            .accessibilityLabel(interfaceText("关闭标签页"))
                            .disabled(!canInteract || working)
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: 184)
                        .background(selected ? Color(nsColor: .controlBackgroundColor) : Color.clear,
                                    in: .rect(cornerRadius: 7))
                        .overlay {
                            if selected {
                                RoundedRectangle(cornerRadius: 7).strokeBorder(Color(nsColor: .separatorColor).opacity(0.6))
                            }
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
            icon("plus", name: interfaceText("新标签页"), disabled: !canInteract || working) { enqueue("newTab") }
                .accessibilityIdentifier("chromium-browser.new-tab")
            workspaceActions
        }
        .padding(.horizontal, 9)
        .frame(minHeight: 37)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chromium-browser.tab-strip")
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            icon("chevron.left", name: interfaceText("返回"), disabled: !canInteract || working || frame?.page?.canGoBack != true) {
                enqueue("back", tabID: frame?.activeTabId)
            }
            icon("chevron.right", name: interfaceText("前进"), disabled: !canInteract || working || frame?.page?.canGoForward != true) {
                enqueue("forward", tabID: frame?.activeTabId)
            }
            icon("arrow.clockwise", name: interfaceText("重新加载"), disabled: !canInteract || working) {
                if frame?.page?.url == "about:blank" || frame?.page == nil { enqueue("preview") }
                else { enqueue("reload", tabID: frame?.activeTabId) }
            }
            addressField(.toolbar)
            if runID != nil {
                Button(controlsTask ? interfaceText("归还控制") : interfaceText("接管浏览器"), systemImage: controlsTask ? "arrow.uturn.backward" : "cursorarrow") {
                    enqueue(controlsTask ? "releaseControl" : "takeControl")
                }
                .controlSize(.small)
                .disabled(route == nil || working || acquiringControl || frame?.page == nil)
                .accessibilityIdentifier("chromium-browser.task-control")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chromium-browser.toolbar")
    }

    @ViewBuilder private var content: some View {
        if let image, let page = frame?.page, let tabID = frame?.activeTabId, page.url != "about:blank" {
            let frameID = page.frameId
            GeometryReader { geometry in
                let pageSize = CGSize(width: page.viewportWidth, height: page.viewportHeight)
                let scale = max(0, min(1, geometry.size.width / pageSize.width, geometry.size.height / pageSize.height))
                let displayed = CGSize(width: pageSize.width * scale, height: pageSize.height * scale)
                let targetMatches = Size(geometry.size).matches(page)
                let ready = canInteract && !working && !awaitingFrame && targetMatches
                ZStack {
                    Image(nsImage: image)
                        .resizable()
                        .accessibilityHidden(true)
                    NativeMacBrowserViewport(pageSize: pageSize,
                                             name: page.title.isEmpty ? page.url : page.title, enabled: ready) { action, input in
                        sendInput(action, input, tabID: tabID, frameID: frameID)
                    }
                    .clipped()
                }
                .frame(width: displayed.width, height: displayed.height)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(Color(nsColor: .underPageBackgroundColor))
                .overlay(alignment: .bottomTrailing) {
                    if canInteract && !targetMatches {
                        ProgressView().controlSize(.small)
                            .padding(7).background(.regularMaterial, in: Circle()).padding(8)
                            .accessibilityLabel(interfaceText("正在重新排版网页"))
                            .allowsHitTesting(false)
                    }
                }
            }
        } else if route == nil {
            ContentUnavailableView(interfaceText("Mac 浏览器未连接"), systemImage: "wifi.slash")
        } else if runID != nil {
            ContentUnavailableView(interfaceText("等待任务打开网页"), systemImage: "globe")
        } else {
            ViewThatFits(in: .vertical) {
                VStack(spacing: 17) {
                    Image(systemName: "globe.americas")
                        .font(.system(size: 30, weight: .light)).foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    addressField(.start).frame(maxWidth: 440)
                    HStack(spacing: 10) {
                        shortcut("携程", icon: "airplane", address: "https://www.ctrip.com/")
                        shortcut("Airbnb", icon: "house", address: "https://www.airbnb.com/")
                    }
                }
                addressField(.start).frame(maxWidth: 440)
            }
            .padding(22)
        }
    }

    private func addressField(_ field: AddressField) -> some View {
        HStack(spacing: 7) {
            Image(systemName: field == .start ? "magnifyingglass" : "globe")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(interfaceText("搜索或输入网址"), text: $address)
                .textFieldStyle(.plain)
                .focused($addressFocus, equals: field)
                .onSubmit { open(address) }
                .accessibilityIdentifier(field == .toolbar ? "chromium-browser.address" : "chromium-browser.start-address")
            if field == .start {
                icon("arrow.right", name: interfaceText("打开网页"), disabled: !canInteract || working ||
                     address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) { open(address) }
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: field == .start ? 38 : 26)
        .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(Color(nsColor: .separatorColor).opacity(0.65)) }
        .disabled(!canInteract || working)
    }

    private func icon(_ image: String, name: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: image).font(.system(size: 12, weight: .medium)).frame(width: 25, height: 25)
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
        .accessibilityLabel(name)
        .help(name)
    }

    private func shortcut(_ title: String, icon: String, address: String) -> some View {
        Button(title, systemImage: icon) { open(address) }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(working)
    }

    private func open(_ input: String) {
        guard canInteract, let url = NativeBrowserAddress.destination(input) else {
            notice = interfaceText("请输入搜索词或公开 HTTPS 网址。")
            return
        }
        addressFocus = nil
        enqueue("navigate", tabID: frame?.activeTabId, input: ["url": .string(url.absoluteString)])
    }

    private func enqueue(_ action: String, tabID: String? = nil, input: [String: JSONValue] = [:]) {
        guard route != nil else { return }
        var values = input
        if let tabID { values["tabId"] = .string(tabID) }
        if action == "move" {
            queue.removeAll { $0.action == "move" }
        } else if action == "scroll", let last = queue.last, last.action == "scroll",
                  last.input["tabId"] == values["tabId"], last.input["frameId"] == values["frameId"],
                  case .number(let previous) = last.input["delta"], case .number(let delta) = values["delta"] {
            values["delta"] = .number(min(1_200, max(-1_200, previous + delta)))
            queue.removeLast()
        }
        guard queue.count < 96 else { return }
        queue.append(Command(action: action, input: values))
    }

    private func sendInput(_ action: String, _ input: [String: JSONValue], tabID: String, frameID: String) {
        // Drags (moves, release) and scrolling keep flowing while the panel waits for the next frame; dropping them made
        // scrolling stall and leak to the window behind. Consecutive scrolls are merged into one request by enqueue.
        let continuesDrag = action == "move" || action == "up" || action == "scroll"
        guard canInteract, continuesDrag || (!working && !waitingForViewport && !awaitingFrame),
              frame?.activeTabId == tabID, continuesDrag || frame?.page?.frameId == frameID else { return }
        var values = input
        values["frameId"] = .string(continuesDrag ? frame?.page?.frameId ?? frameID : frameID)
        enqueue(action, tabID: tabID, input: values)
    }

    private func drive(_ route: Route) async {
        if drivenRoute != route {
            drivenRoute = route
            frame = nil
            image = nil
            address = ""
            notice = nil
            queue.removeAll()
            awaitingFrame = false
            controlsTask = false
            acquiringControl = false
        }
        let clock = ContinuousClock()
        var nextFrame = clock.now
        var resizeAttempt: (tabID: String, size: Size, retryAt: ContinuousClock.Instant)?
        defer {
            let release = taskLeases.remove(route) != nil
            if route.isTask { closeTaskSurface(route, release: release) }
            if drivenRoute == route {
                working = false
                controlsTask = false
                acquiringControl = false
            }
        }
        await process(Command(action: "preview"), route: route)
        if !route.isTask, let requested = route.initialAddress, let url = NativeBrowserAddress.destination(requested) {
            address = requested
            await prepareViewport(route)
            await process(Command(action: "navigate", input: ["url": .string(url.absoluteString)]), route: route)
        }
        while !Task.isCancelled && self.route == route {
            if let first = queue.first, !first.pointer {
                let command = queue.removeFirst()
                if command.action == "navigate" || command.action == "reload" { await prepareViewport(route) }
                await process(command, route: route)
                nextFrame = clock.now + .milliseconds(160)
            } else if waitingForViewport, let tabID = frame?.activeTabId,
                      viewportChangedAt.duration(to: clock.now) >= .milliseconds(110),
                      resizeAttempt?.tabID != tabID || resizeAttempt?.size != viewport ||
                        resizeAttempt.map({ clock.now >= $0.retryAt }) == true {
                let requestedSize = viewport
                await prepareViewport(route)
                resizeAttempt = (tabID, requestedSize, clock.now + .seconds(2))
                nextFrame = clock.now + .milliseconds(160)
            } else if !queue.isEmpty && !waitingForViewport {
                await process(queue.removeFirst(), route: route)
                nextFrame = clock.now + .milliseconds(160)
            } else if clock.now >= nextFrame && (frame?.activeTabId != nil || route.isTask || awaitingFrame) {
                let data = frame?.page?.sequence.map { ["after": JSONValue.integer(Int64($0))] } ?? [:]
                await process(Command(action: "frame", input: data), route: route)
                nextFrame = clock.now + .milliseconds(awaitingFrame ? 650 : 420)
            } else {
                do { try await Task.sleep(for: .milliseconds(45)) } catch { return }
            }
        }
    }

    private func prepareViewport(_ route: Route) async {
        guard waitingForViewport, let tabID = frame?.activeTabId else { return }
        var input = viewport.input
        input["tabId"] = .string(tabID)
        await process(Command(action: "resize", input: input), route: route)
    }

    private func process(_ command: Command, route: Route) async {
        guard !Task.isCancelled, self.route == route else { return }
        let action = command.action
        if command.pointer, !canInteract || waitingForViewport || awaitingFrame { return }
        working = command.navigation
        if command.navigation || action == "preview" { notice = nil }
        defer { if self.route == route { working = false } }
        do {
            if action == "takeControl" || action == "releaseControl" {
                guard let runID = route.runID else { return }
                let acquire = action == "takeControl"
                acquiringControl = acquire
                if acquire { taskLeases.insert(route) }
                defer { if self.route == route { acquiringControl = false } }
                let ack: Acknowledgment = try await NativeWorkbenchClient().call(acquire ? "task.browserTakeover" : "task.browserRelease",
                    workspaceID: route.workspaceID, botID: route.botID, input: ["runId": .string(runID)])
                guard ack.ok else { throw NativeWorkbenchClient.Failure.invalid }
                if !acquire { taskLeases.remove(route) }
                guard !Task.isCancelled, self.route == route else { return }
                controlsTask = acquire
                notice = nil
                return
            }
            let result = try await request(command, route: route)
            guard !Task.isCancelled, self.route == route else { return }
            guard result.engine == "Chromium" else { throw NativeWorkbenchClient.Failure.invalid }
            if route.isTask, result.controlled == false { controlsTask = false }
            if result.unchanged == true {
                awaitingFrame = false
                return
            }
            let preview: NSImage?
            if let page = result.page, let sequence = page.sequence,
               page.frameId == frame?.page?.frameId, sequence == frame?.page?.sequence {
                preview = image
            } else {
                preview = try result.page.map(makeImage)
            }
            awaitingFrame = false
            frame = result
            image = preview
            if addressFocus == nil {
                address = result.page?.url == "about:blank" ? "" : result.page?.url ?? ""
            }
        } catch is CancellationError {
        } catch NativeWorkbenchClient.Failure.rejected("native_browser_frame_changed") {
            guard !Task.isCancelled, self.route == route else { return }
            awaitingFrame = true
            if command.pointer && action != "move" {
                notice = interfaceText("网页画面已更新，请重新操作。")
            }
        } catch NativeWorkbenchClient.Failure.rejected("native_control_in_use") where action == "frame" {
            // The task can briefly hold the browser while the preview is open.
        } catch NativeWorkbenchClient.Failure.rejected("native_control_required") {
            controlsTask = false
            if action != "frame" { notice = interfaceText("浏览器控制权已归还。请重新接管后操作。") }
        } catch {
            guard !Task.isCancelled, self.route == route else { return }
            if action != "move" { notice = error.localizedDescription }
        }
    }

    private func request(_ command: Command, route: Route) async throws -> Frame {
        var arguments = command.input
        arguments["action"] = .string(command.action)
        arguments["surface"] = .bool(true)
        if let runID = route.runID { arguments["runId"] = .string(runID) }
        return try await NativeWorkbenchClient().call(route.operation, workspaceID: route.workspaceID,
                                                      botID: route.botID, input: arguments)
    }

    private func closeTaskSurface(_ route: Route, release: Bool) {
        guard let runID = route.runID else { return }
        Task {
            if release {
                let _: Acknowledgment? = try? await NativeWorkbenchClient().call("task.browserRelease",
                    workspaceID: route.workspaceID, botID: route.botID, input: ["runId": .string(runID)])
            }
            _ = try? await request(Command(action: "close"), route: route)
        }
    }

    private func makeImage(_ page: Frame.Page) throws -> NSImage {
        guard (1...4096).contains(page.viewportWidth), (1...4096).contains(page.viewportHeight),
              page.jpeg.utf8.count <= 200_000, let data = Data(base64Encoded: page.jpeg),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...2048).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...2048).contains(height),
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw NativeWorkbenchClient.Failure.invalid
        }
        let mismatch = abs(width * page.viewportHeight - height * page.viewportWidth)
        guard mismatch <= page.viewportWidth + page.viewportHeight else {
            throw NativeWorkbenchClient.Failure.rejected("native_browser_frame_changed")
        }
        return NSImage(cgImage: decoded, size: NSSize(width: width, height: height))
    }
}

private struct NativeMacBrowserViewport: NSViewRepresentable {
    let pageSize: CGSize
    let name: String
    let enabled: Bool
    let action: (String, [String: JSONValue]) -> Void

    func makeNSView(context: Context) -> NativeMacBrowserInputView {
        let view = NativeMacBrowserInputView()
        view.clipsToBounds = true
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        view.layerContentsRedrawPolicy = .onSetNeedsDisplay
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.image)
        view.setAccessibilityIdentifier("chromium-browser.page")
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeMacBrowserInputView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height, width.isFinite, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }

    func updateNSView(_ view: NativeMacBrowserInputView, context: Context) {
        view.configure(size: pageSize, name: name, enabled: enabled, action: action)
    }
}

private final class NativeMacBrowserInputView: NSView, @preconcurrency NSTextInputClient {
    private var pageSize: CGSize = .zero
    private var inputEnabled = false
    private var perform: ((String, [String: JSONValue]) -> Void)?
    private var pointerTracking: NSTrackingArea?
    private var lastPointer = CGPoint.zero
    private var clickStart: CGPoint?
    private var pressStart: CGPoint?
    private var dragging = false
    private var composition = NSAttributedString(string: "")
    private var compositionSelection = NSRange(location: NSNotFound, length: 0)
    private var lastMove = ContinuousClock.now

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { inputEnabled }

    private var compositionRect: CGRect {
        CGRect(x: min(max(5, lastPointer.x), max(5, bounds.width - 220)),
               y: min(max(5, lastPointer.y + 13), max(5, bounds.height - 26)),
               width: max(0, min(220, bounds.width - 10)), height: 22)
    }

    func configure(size: CGSize, name: String, enabled: Bool, action: @escaping (String, [String: JSONValue]) -> Void) {
        pageSize = size
        inputEnabled = enabled
        perform = action
        setAccessibilityLabel(name)
        if !enabled, hasMarkedText() { unmarkText() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let dirty = dirtyRect.intersection(bounds)
        guard !dirty.isEmpty, let graphics = NSGraphicsContext.current?.cgContext else { return }
        graphics.saveGState()
        defer { graphics.restoreGState() }
        graphics.clip(to: dirty)
        graphics.clear(dirty)
        guard hasMarkedText(), compositionRect.intersects(dirty) else { return }
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath(rect: compositionRect).fill()
        let value = NSAttributedString(string: composition.string,
            attributes: [.foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: 13), .underlineStyle: NSUnderlineStyle.single.rawValue])
        value.draw(in: compositionRect.insetBy(dx: 4, dy: 2))
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    override func updateTrackingAreas() {
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        let tracking = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved], owner: self)
        addTrackingArea(tracking)
        pointerTracking = tracking
        super.updateTrackingAreas()
    }

    private func point(_ event: NSEvent) -> CGPoint? {
        let location = convert(event.locationInWindow, from: nil)
        guard bounds.width > 0, bounds.height > 0, pageSize.width > 0, pageSize.height > 0,
              bounds.contains(location) else { return nil }
        lastPointer = location
        return CGPoint(x: min(pageSize.width.nextDown, (location.x - bounds.minX) * pageSize.width / bounds.width),
                       y: min(pageSize.height.nextDown, (location.y - bounds.minY) * pageSize.height / bounds.height))
    }

    override func mouseDown(with event: NSEvent) {
        guard inputEnabled, let point = point(event) else { return }
        window?.makeFirstResponder(self)
        clickStart = lastPointer
        pressStart = point
        dragging = false
    }

    // Press, drag, release on the page itself: slider captchas and drag-to-verify in the takeover panel.
    override func mouseDragged(with event: NSEvent) {
        guard inputEnabled || dragging, let start = clickStart, let origin = pressStart, let point = point(event) else { return }
        if !dragging {
            guard hypot(lastPointer.x - start.x, lastPointer.y - start.y) >= 8 else { return }
            dragging = true
            perform?("down", ["x": .number(origin.x), "y": .number(origin.y)])
        }
        let now = ContinuousClock.now
        guard lastMove.duration(to: now) >= .milliseconds(40) else { return }
        lastMove = now
        perform?("move", ["x": .number(point.x), "y": .number(point.y)])
    }

    override func mouseUp(with event: NSEvent) {
        defer { clickStart = nil; pressStart = nil; dragging = false }
        if dragging {
            // Always release, even outside the page or while the panel is busy, so the page's mouse is never left down.
            let location = convert(event.locationInWindow, from: nil)
            let x = min(max(0, (location.x - bounds.minX) * pageSize.width / max(1, bounds.width)), pageSize.width.nextDown)
            let y = min(max(0, (location.y - bounds.minY) * pageSize.height / max(1, bounds.height)), pageSize.height.nextDown)
            perform?("up", ["x": .number(x), "y": .number(y)])
            return
        }
        guard inputEnabled, let start = clickStart, let point = point(event) else { return }
        guard hypot(lastPointer.x - start.x, lastPointer.y - start.y) < 8 else { return }
        perform?("click", ["x": .number(point.x), "y": .number(point.y)])
    }

    override func mouseMoved(with event: NSEvent) {
        let now = ContinuousClock.now
        guard inputEnabled, lastMove.duration(to: now) >= .milliseconds(90), let point = point(event) else { return }
        lastMove = now
        perform?("move", ["x": .number(point.x), "y": .number(point.y)])
    }

    override func scrollWheel(with event: NSEvent) {
        // The page scrolls, never the sheet or chat behind it, even while the panel is busy.
        guard perform != nil, let point = point(event) else { return }
        let factor = event.hasPreciseScrollingDeltas ? 1.0 : 22.0
        let delta = min(1200, max(-1200, -event.scrollingDeltaY * factor * pageSize.height / bounds.height))
        if delta != 0 {
            perform?("scroll", ["delta": .number(delta), "x": .number(point.x), "y": .number(point.y)])
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard inputEnabled, window?.firstResponder === self,
              let key = event.charactersIgnoringModifiers?.lowercased(),
              event.modifierFlags.contains(.command) else { return super.performKeyEquivalent(with: event) }
        switch key {
        case "v": paste(nil)
        case "a": sendKey("Meta+A")
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard inputEnabled else { return }
        let key = event.charactersIgnoringModifiers?.lowercased()
        if event.modifierFlags.contains(.control), key == "a" { sendKey("Control+A"); return }
        if event.keyCode == 48 && event.modifierFlags.contains(.shift) { sendKey("Shift+Tab"); return }
        interpretKeyEvents([event])
    }

    @objc func paste(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func sendKey(_ key: String) {
        guard inputEnabled else { return }
        perform?("key", ["key": .string(key)])
    }

    override func doCommand(by selector: Selector) {
        let commands = [
            "insertNewline:": "Enter", "insertLineBreak:": "Enter", "insertTab:": "Tab", "insertBacktab:": "Shift+Tab",
            "cancelOperation:": "Escape", "deleteBackward:": "Backspace", "deleteForward:": "Delete",
            "moveLeft:": "ArrowLeft", "moveRight:": "ArrowRight", "moveUp:": "ArrowUp", "moveDown:": "ArrowDown",
            "moveToBeginningOfLine:": "Home", "moveToEndOfLine:": "End", "moveToBeginningOfDocument:": "Home",
            "moveToEndOfDocument:": "End", "pageUp:": "PageUp", "pageDown:": "PageDown", "selectAll:": "Meta+A",
        ]
        if let key = commands[NSStringFromSelector(selector)] { sendKey(key) }
    }

    func insertText(_ value: Any, replacementRange: NSRange) {
        unmarkText()
        guard inputEnabled, let input = (value as? NSAttributedString)?.string ?? value as? String else { return }
        let text = input.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\\p{Cc}|\\p{Bidi_Control}", with: " ", options: .regularExpression)
        var chunk = ""
        var bytes = 0
        for character in text.prefix(4096) {
            let count = character.utf8.count
            if count > 2048 { continue }
            if bytes + count > 2048 {
                perform?("type", ["text": .string(chunk)])
                chunk = ""
                bytes = 0
            }
            chunk.append(character)
            bytes += count
        }
        if !chunk.isEmpty { perform?("type", ["text": .string(chunk)]) }
    }

    func setMarkedText(_ value: Any, selectedRange: NSRange, replacementRange: NSRange) {
        composition = (value as? NSAttributedString) ?? NSAttributedString(string: value as? String ?? "")
        compositionSelection = selectedRange
        needsDisplay = true
    }

    func unmarkText() {
        composition = NSAttributedString(string: "")
        compositionSelection = NSRange(location: NSNotFound, length: 0)
        needsDisplay = true
    }

    func hasMarkedText() -> Bool { composition.length > 0 }
    func markedRange() -> NSRange { NSRange(location: hasMarkedText() ? 0 : NSNotFound, length: composition.length) }
    func selectedRange() -> NSRange { compositionSelection }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [.underlineStyle] }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard range.location != NSNotFound, range.location <= composition.length,
              range.length <= composition.length - range.location else { return nil }
        actualRange?.pointee = range
        return composition.attributedSubstring(from: range)
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        actualRange?.pointee = markedRange()
        return window.convertToScreen(convert(compositionRect, to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
}
#endif
