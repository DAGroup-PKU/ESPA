// SPDX-License-Identifier: MIT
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
        guard PrivacyMasker.isPublicText(value) else { return nil }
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
        guard PrivacyMasker.isPublicText(text) else {
            notice = interfaceText("请只填写公开内容。涉及登录或验证码时，请在本机接管。")
            return
        }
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
        guard container.nativeWorkspace.privacyMaskingVersion == 1 || action == "preview" else {
            notice = interfaceText("请更新 Mac 服务以保护隐私。")
            return
        }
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
