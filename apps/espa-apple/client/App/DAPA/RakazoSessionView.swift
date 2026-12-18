// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import SwiftUI
import AppUI
import Combine
import WebKit
import DAPACore
import MobileLLMUI
#if os(iOS)
import QuickLook
import SafariServices
import UIKit
#else
import AppKit
#endif

struct RakazoSessionView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var session: RakazoWebSession
    private let onReady: (RakazoWebSession) -> Void
    private let phoneAvailable: Bool
    private let onPhoneModelSetup: (() -> Void)?

    init(endpoint: ServerEndpoint, explicitlyPaired: Bool = false, initialURL: URL? = nil,
         phoneContainer: AppContainer? = nil, phoneAvailable: Bool = true,
         onPhoneModelSetup: (() -> Void)? = nil,
         onReady: @escaping (RakazoWebSession) -> Void = { _ in }) {
        _session = StateObject(wrappedValue: RakazoWebSession(endpoint: endpoint,
            explicitlyPaired: explicitlyPaired, initialURL: initialURL, phoneContainer: phoneContainer))
        self.phoneAvailable = phoneAvailable
        self.onPhoneModelSetup = onPhoneModelSetup
        self.onReady = onReady
    }

    var body: some View {
        VStack(spacing: 0) {
            if session.loading { ProgressView().padding(8) }
            if let error = session.error {
                HStack {
                    Text(error).scaledFont(.caption)
                    Spacer()
                    if session.errorIsConnection { Button(interfaceText("重新加载")) { session.reload() } }
                    else { Button(interfaceText("关闭提示")) { session.dismissNotice() } }
                }
                .padding(12).background(.orange.opacity(0.12))
            }
            if let external = session.offeredExternalURL {
                HStack {
                    Text(interfaceText("继续访问 \(external.host ?? "外部网站")")).scaledFont(.caption)
                    Spacer()
                    Button(interfaceText("在浏览器中打开")) { session.openOfferedExternalURL() }
                    Button(interfaceText("取消")) { session.offeredExternalURL = nil }
                }.padding(12)
            }
            if session.hasPopup {
                HStack {
                    Text(interfaceText("工作台新窗口")).scaledFont(.caption)
                    Spacer()
                    Button(interfaceText("返回工作台")) { session.closePopupWindows() }
                }.padding(10)
            }
            RakazoWebSurface(session: session)
        }
        #if os(iOS)
        .sheet(item: Binding(
            get: { session.downloadedFile },
            set: { if $0 == nil { session.clearDownloadedFile() } }
        )) { file in
            WorkspaceDownloadedFileView(file: file)
        }
        .sheet(item: Binding(
            get: { session.whatsAppRequest },
            set: { if $0 == nil { session.finishWhatsAppRequest(.cancelled) } }
        )) { request in
            WhatsAppDraftView(draft: request.draft) { result in
                session.finishWhatsAppRequest(result, id: request.id)
            }
        }
        .onReceive(session.phoneModelSetupRequests) { _ in
            onPhoneModelSetup?()
        }
        .task(id: phoneAvailable && scenePhase == .active) {
            guard phoneAvailable && scenePhase == .active else {
                session.pausePhoneCompute()
                return
            }
            while !Task.isCancelled {
                await session.refreshPhoneCompute()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        #endif
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                if scenePhase == .active { session.retryIfNeeded() }
            }
        }
        .onAppear { onReady(session) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                session.returnedFromSystemBrowser()
                session.retryIfNeeded()
            }
        }
        .onDisappear {
            // A presented Safari controller may temporarily cover this view.
            if !session.browserPresented { session.close() }
        }
    }
}

@MainActor
final class RakazoWebSession: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    private static var pairedDataStores: [UUID: WKWebsiteDataStore] = [:]

    static func pairedDataStore(for identifier: UUID) -> WKWebsiteDataStore {
        if let store = pairedDataStores[identifier] { return store }
        // Retain the named store while native requests and WebKit use the same pairing.
        let store = WKWebsiteDataStore(forIdentifier: identifier)
        pairedDataStores[identifier] = store
        return store
    }

    @Published var loading = true
    @Published var error: String?
    @Published private(set) var errorIsConnection = false
    @Published var offeredExternalURL: URL?
    @Published private(set) var hasPopup = false
    private(set) var browserPresented = false
    private var authorizationReturnPending = false
    private var popupViews: [ObjectIdentifier: WKWebView] = [:]
    #if os(iOS)
    private var safariController: SFSafariViewController?
    @Published private(set) var whatsAppRequest: WorkspaceWhatsAppRequest?
    private var whatsAppReply: ((WhatsAppDraftResult) -> Void)?
    private var phoneCompute: PairedPhoneCompute?
    private var readingPhoneProcessMetrics = false
    let phoneModelSetupRequests = PassthroughSubject<Void, Never>()
    @Published fileprivate var downloadedFile: WorkspaceDownloadedFile?
    fileprivate var download: WKDownload?
    fileprivate var downloadDestination: WorkspaceDownloadedFile?
    private var cloudflareTeam: String?
    #endif
    let webView: WKWebView
    private let endpoint: ServerEndpoint
    private let initialURL: URL
    private let explicitlyPaired: Bool
    private let hasPairedStore: Bool
    private var closed = false

    init(endpoint: ServerEndpoint, explicitlyPaired: Bool = false, initialURL: URL? = nil,
         phoneContainer: AppContainer? = nil) {
        self.endpoint = endpoint
        self.initialURL = initialURL.flatMap { endpoint.contains($0) ? $0 : nil } ?? endpoint.url
        self.explicitlyPaired = explicitlyPaired
        let persistentStore = WorkspaceSessionPolicy.persistentStoreID(for: endpoint, explicitlyPaired: explicitlyPaired)
        hasPairedStore = persistentStore != nil
        let configuration = WKWebViewConfiguration()
        // A UI capability marker only; the server never uses it for authentication.
        configuration.applicationNameForUserAgent = "DAPA-Native/1"
        #if os(iOS)
        if phoneContainer != nil, hasPairedStore {
            configuration.applicationNameForUserAgent = "DAPA-Native/1 DAPA-Phone/1"
        }
        #endif
        if let identifier = persistentStore {
            configuration.websiteDataStore = Self.pairedDataStore(for: identifier)
        } else { configuration.websiteDataStore = .nonPersistent() }
        // Subscription OAuth opens a blank window after awaiting its start response.
        // Every new-window navigation still passes the same HTTPS-only policy below.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        // Native credentials, local file access and local chat history stay outside WebKit.
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        #if os(iOS)
        if WorkspaceSessionPolicy.persistentStoreID(for: endpoint) != nil {
            configuration.userContentController.addScriptMessageHandler(
                WorkspaceWhatsAppHandler(session: self), contentWorld: .page,
                name: WorkspaceWhatsAppHandler.name
            )
        }
        if hasPairedStore, let phoneContainer {
            phoneCompute = PairedPhoneCompute.forWorkbench(endpoint: endpoint, container: phoneContainer,
                cookieStore: configuration.websiteDataStore.httpCookieStore)
            configuration.userContentController.add(
                WorkspacePhoneModelSetupHandler(session: self), contentWorld: .page,
                name: WorkspacePhoneModelSetupHandler.name
            )
            configuration.userContentController.addScriptMessageHandler(
                WorkspacePhoneProcessMetricsHandler(session: self), contentWorld: .page,
                name: WorkspacePhoneProcessMetricsHandler.name
            )
        }
        #endif
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.load(URLRequest(url: self.initialURL))
    }

    func reload() {
        guard !closed else { return }
        error = nil
        errorIsConnection = false
        loading = true
        webView.load(URLRequest(url: initialURL))
    }

    func retryIfNeeded() {
        guard error != nil, errorIsConnection, !loading, !closed else { return }
        reload()
    }

    func dismissNotice() { error = nil; errorIsConnection = false }

    #if os(iOS)
    func refreshPhoneCompute() async {
        guard !closed, !browserPresented, !loading, !errorIsConnection,
              let document = webView.url, endpoint.contains(document)
        else { pausePhoneCompute(); return }
        await phoneCompute?.refresh()
    }

    func pausePhoneCompute() {
        if phoneCompute !== PairedPhoneCompute.nativeOwner { phoneCompute?.disconnect() }
    }
    #endif

    func close() {
        guard !closed else { return }
        closed = true
        #if os(iOS)
        if phoneCompute !== PairedPhoneCompute.nativeOwner { phoneCompute?.close() }
        phoneCompute = nil
        download?.cancel { _ in }
        download = nil
        if let destination = downloadDestination { try? FileManager.default.removeItem(at: destination.directory) }
        downloadDestination = nil
        clearDownloadedFile()
        finishWhatsAppRequest(.cancelled)
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: WorkspaceWhatsAppHandler.name, contentWorld: .page
        )
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: WorkspacePhoneModelSetupHandler.name, contentWorld: .page
        )
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: WorkspacePhoneProcessMetricsHandler.name, contentWorld: .page
        )
        #endif
        webView.stopLoading()
        closePopupWindows()
        #if os(iOS)
        safariController?.dismiss(animated: false)
        safariController = nil
        #endif
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        // Clear the live document. Only the paired gateway retains its isolated WebKit login.
        webView.loadHTMLString("", baseURL: nil)
    }

    func forgetPairedWorkspace() async {
        guard hasPairedStore else { return }
        await webView.configuration.websiteDataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    static func forgetPairedWorkspace(at endpoint: ServerEndpoint, explicitlyPaired: Bool) async {
        guard let identifier = WorkspaceSessionPolicy.persistentStoreID(for: endpoint, explicitlyPaired: explicitlyPaired)
        else { return }
        await pairedDataStore(for: identifier)
            .removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        pairedDataStores.removeValue(forKey: identifier)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard !closed, let url = action.request.url else { decisionHandler(.cancel); return }
        let popup = popupViews[ObjectIdentifier(webView)] != nil
        let target: WorkspaceNavigationPolicy.Target = popup || action.targetFrame == nil
            ? .newWindow : (action.targetFrame?.isMainFrame == true ? .mainFrame : .subframe)
        #if os(iOS)
        if !popup, action.shouldPerformDownload, action.sourceFrame.isMainFrame,
           let source = action.sourceFrame.request.url, endpoint.contains(source),
           WorkspaceNavigationPolicy.decide(url, endpoint: endpoint, target: .mainFrame) == .allow {
            decisionHandler(.download)
            return
        }
        if hasPairedStore, explicitlyPaired, webView === self.webView, target == .mainFrame,
           let team = WorkspaceSessionPolicy.cloudflareAccessTeam(for: url) {
            let fromWorkspace = webView.url == nil || (action.sourceFrame.request.url.map(endpoint.contains) ?? false)
            if cloudflareTeam == team ||
                (cloudflareTeam == nil && fromWorkspace && (action.request.httpMethod ?? "GET") == "GET"
                 && url.path.hasPrefix("/cdn-cgi/access/login/")) {
                cloudflareTeam = team
                decisionHandler(.allow)
                return
            }
        }
        #endif
        let decision = WorkspaceNavigationPolicy.decide(url, endpoint: endpoint, target: target,
            userActivated: action.navigationType == .linkActivated, method: action.request.httpMethod ?? "GET")
        switch decision {
        case .allow:
            decisionHandler(.allow)
        case .external(let destination, let authorization):
            decisionHandler(.cancel)
            openExternal(destination, authorization: authorization)
            if popup {
                webView.stopLoading()
                webView.evaluateJavaScript("window.close()", completionHandler: nil)
                releasePopup(webView)
            }
        case .offerExternal(let destination):
            decisionHandler(.cancel)
            offeredExternalURL = destination
        case .block:
            decisionHandler(.cancel)
            errorIsConnection = false
            error = "这个链接不能在工作台中打开。请使用安全的 HTTPS 链接。"
            if webView === self.webView { loading = false }
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard !closed, let url = action.request.url else { return nil }
        let decision = WorkspaceNavigationPolicy.decide(url, endpoint: endpoint, target: .newWindow,
            userActivated: action.navigationType == .linkActivated, method: action.request.httpMethod ?? "GET")
        switch decision {
        case .allow:
            // WebKit's synchronous blank WindowProxy cannot reliably hand its later link back
            // to the native delegate. ESPA's native OAuth branch opens the HTTPS URL directly;
            // older pages get a null result and can show their normal manual-link fallback.
            guard url.absoluteString != "about:blank" else { return nil }
            // A real visible child window preserves its WindowProxy and receives later navigation.
            // It never replaces the main document, so a popup cannot discard an unsent draft.
            guard popupViews.count < 4 else { return nil }
            let popup = WKWebView(frame: self.webView.bounds, configuration: configuration)
            popup.navigationDelegate = self; popup.uiDelegate = self
            #if os(iOS)
            popup.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            #else
            popup.autoresizingMask = [.width, .height]
            #endif
            self.webView.addSubview(popup)
            popupViews[ObjectIdentifier(popup)] = popup
            hasPopup = true
            return popup
        case .external(let destination, let authorization):
            openExternal(destination, authorization: authorization)
        case .offerExternal(let destination):
            offeredExternalURL = destination
        case .block:
            errorIsConnection = false
            error = "这个外部窗口使用了不支持的链接。"
        }
        return nil
    }

    func webViewDidClose(_ webView: WKWebView) { releasePopup(webView) }

    private func releasePopup(_ popup: WKWebView) {
        popup.stopLoading()
        // JS may still hold its WindowProxy; every late navigation remains denied after detaching.
        popup.navigationDelegate = ClosedWorkspacePopup.shared
        popup.uiDelegate = ClosedWorkspacePopup.shared
        popup.removeFromSuperview()
        popupViews.removeValue(forKey: ObjectIdentifier(popup))
        hasPopup = !popupViews.isEmpty
    }

    func closePopupWindows() {
        for popup in Array(popupViews.values) { releasePopup(popup) }
    }

    func openOfferedExternalURL() {
        guard let url = offeredExternalURL else { return }
        offeredExternalURL = nil
        openExternal(url, authorization: WorkspaceNavigationPolicy.isAuthorizationURL(url))
    }

    private func openExternal(_ url: URL, authorization: Bool) {
        guard !closed, !browserPresented else { return }
        // Only a URL is handed off. No native headers, cookies, files or Keychain data are copied.
        #if os(iOS)
        guard var presenter = webView.window?.rootViewController else {
            offeredExternalURL = url
            return
        }
        while let presented = presenter.presentedViewController { presenter = presented }
        let safari = SFSafariViewController(url: url)
        safari.dismissButtonStyle = .done
        safari.modalPresentationStyle = .fullScreen
        safari.delegate = self
        safariController = safari
        browserPresented = true
        authorizationReturnPending = authorization
        presenter.present(safari, animated: true)
        #else
        if NSWorkspace.shared.open(url) {
            browserPresented = true
            authorizationReturnPending = authorization
        } else { errorIsConnection = false; error = "系统浏览器未能打开此链接，请稍后重试。" }
        #endif
    }

    func returnedFromSystemBrowser() {
        #if os(iOS)
        // The Safari delegate owns the return while its modal controller is visible.
        guard safariController == nil else { return }
        #endif
        guard browserPresented, !closed else { return }
        browserPresented = false
        if authorizationReturnPending {
            authorizationReturnPending = false
            // Existing OAuth polling and query focus handlers update connection state.
            // A document reload would lose unsent drafts and open settings panels.
            webView.evaluateJavaScript("window.dispatchEvent(new Event('focus'))", completionHandler: nil)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        #if os(iOS)
        pausePhoneCompute()
        finishWhatsAppRequest(.cancelled)
        #endif
        loading = true
        error = nil
        errorIsConnection = false
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === self.webView { loading = false }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if webView === self.webView { failed(error) }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if webView === self.webView { failed(error) }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        #if os(iOS)
        if webView === self.webView { pausePhoneCompute(); finishWhatsAppRequest(.cancelled) }
        #endif
        loading = false
        errorIsConnection = true
        error = "网页进程已退出，正在自动恢复。"
    }
    private func failed(_ failure: Error) {
        guard !closed, (failure as NSError).code != NSURLErrorCancelled else { return }
        #if os(iOS)
        pausePhoneCompute()
        #endif
        loading = false
        errorIsConnection = true
        error = "暂时无法连接，将自动重试：\(failure.localizedDescription)"
    }
}

@MainActor
private final class ClosedWorkspacePopup: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = ClosedWorkspacePopup()
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) { decisionHandler(.cancel) }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
}

#if os(iOS)
private struct WorkspaceDownloadedFile: Identifiable {
    let id = UUID()
    let directory: URL
    let url: URL
}

private struct WorkspaceDownloadedFileView: View {
    let file: WorkspaceDownloadedFile
    @State private var preview: URL?

    var body: some View {
        VStack(spacing: 16) {
            Label(file.url.lastPathComponent, systemImage: "doc").scaledFont(.headline)
            Button(interfaceText("查看文件")) { preview = file.url }
                .buttonStyle(.borderedProminent)
            ShareLink(item: file.url) { Label(interfaceText("分享或存储文件"), systemImage: "square.and.arrow.up") }
        }
        .padding(24)
        .presentationDetents([.medium, .large])
        .quickLookPreview($preview)
    }
}

extension RakazoWebSession: WKDownloadDelegate {
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        guard !closed, self.download == nil, downloadedFile == nil,
              let url = navigationAction.request.url,
              WorkspaceNavigationPolicy.decide(url, endpoint: endpoint, target: .mainFrame) == .allow
        else { download.cancel { _ in }; return }
        self.download = download
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping @MainActor @Sendable (URL?) -> Void) {
        guard !closed, self.download === download,
              let responseURL = response.url,
              WorkspaceNavigationPolicy.decide(responseURL, endpoint: endpoint, target: .mainFrame) == .allow
        else { completionHandler(nil); return }
        let filename = (suggestedFilename as NSString).lastPathComponent
        guard !filename.isEmpty, filename != ".", filename != "..", !filename.contains("\\"),
              !filename.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { completionHandler(nil); return }
        let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let file = WorkspaceDownloadedFile(directory: directory, url: directory.appending(component: filename))
            downloadDestination = file
            completionHandler(file.url)
        } catch {
            completionHandler(nil)
        }
    }

    func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest,
                  decisionHandler: @escaping @MainActor @Sendable (WKDownload.RedirectPolicy) -> Void) {
        guard !closed, self.download === download,
              let url = request.url, endpoint.contains(url)
        else { decisionHandler(.cancel); return }
        decisionHandler(.allow)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard self.download === download else { return }
        self.download = nil
        downloadedFile = downloadDestination
        downloadDestination = nil
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard self.download === download else { return }
        self.download = nil
        if let destination = downloadDestination { try? FileManager.default.removeItem(at: destination.directory) }
        downloadDestination = nil
        self.error = "文件下载失败，请从对话中重试。"
        errorIsConnection = false
    }

    fileprivate func clearDownloadedFile() {
        if let file = downloadedFile { try? FileManager.default.removeItem(at: file.directory) }
        downloadedFile = nil
    }
}

struct WorkspaceWhatsAppRequest: Identifiable {
    let id = UUID()
    let draft: WhatsAppDraft
}

@MainActor
private final class WorkspaceWhatsAppHandler: NSObject, WKScriptMessageHandlerWithReply {
    static let name = "dapaWhatsAppDraft"
    weak var session: RakazoWebSession?

    init(session: RakazoWebSession) { self.session = session }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        let reply: (WhatsAppDraftResult) -> Void = { result in replyHandler(["status": result.rawValue], nil) }
        guard let session else { reply(.unavailable); return }
        session.receiveWhatsAppRequest(message, reply: reply)
    }
}

@MainActor
private final class WorkspacePhoneModelSetupHandler: NSObject, WKScriptMessageHandler {
    static let name = "dapaPhoneModelSetup"
    weak var session: RakazoWebSession?

    init(session: RakazoWebSession) { self.session = session }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        session?.receivePhoneModelSetupRequest(message)
    }
}

@MainActor
private final class WorkspacePhoneProcessMetricsHandler: NSObject, WKScriptMessageHandlerWithReply {
    static let name = "dapaPhoneProcessMetrics"
    weak var session: RakazoWebSession?

    init(session: RakazoWebSession) { self.session = session }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        Task { @MainActor [weak session] in
            guard let metrics = await session?.receivePhoneProcessMetricsRequest(message) else {
                replyHandler(nil, "Phone process metrics unavailable")
                return
            }
            replyHandler(metrics, nil)
        }
    }
}

extension RakazoWebSession {
    fileprivate func receivePhoneProcessMetricsRequest(_ message: WKScriptMessage) async -> [String: Any]? {
        let frame = message.frameInfo
        let origin = frame.securityOrigin
        func availableDocument() -> URL? {
            guard !closed, !loading, !errorIsConnection, !browserPresented, !hasPopup,
                  webView.window?.windowScene?.activationState == .foregroundActive,
                  let document = webView.url, let source = frame.request.url,
                  WorkspaceSessionPolicy.permitsPhoneProcessMetrics(on: document, from: source,
                      endpoint: endpoint, explicitlyPaired: explicitlyPaired)
            else { return nil }
            return document
        }

        guard !readingPhoneProcessMetrics, message.webView === webView, frame.isMainFrame,
              origin.protocol == "https", origin.host.lowercased() == endpoint.url.host?.lowercased(),
              (origin.port == 0 ? 443 : origin.port) == (endpoint.url.port ?? 443),
              let payload = message.body as? [String: Any], payload.isEmpty,
              let document = availableDocument(), let phoneCompute
        else { return nil }
        readingPhoneProcessMetrics = true
        defer { readingPhoneProcessMetrics = false }
        guard await phoneCompute.hasPairedSession(), availableDocument() == document,
              let data = try? JSONEncoder().encode(phoneCompute.foregroundProcessStatus())
        else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    fileprivate func receivePhoneModelSetupRequest(_ message: WKScriptMessage) {
        let frame = message.frameInfo
        let origin = frame.securityOrigin
        guard !closed, !browserPresented, !hasPopup, message.webView === webView, frame.isMainFrame,
              webView.window?.windowScene?.activationState == .foregroundActive,
              let document = webView.url, let source = frame.request.url,
              WorkspaceSessionPolicy.permitsDeviceChatAction(on: document, from: source,
                  endpoint: endpoint, explicitlyPaired: explicitlyPaired),
              origin.protocol == "https", origin.host.lowercased() == endpoint.url.host?.lowercased(),
              (origin.port == 0 ? 443 : origin.port) == (endpoint.url.port ?? 443),
              let payload = message.body as? [String: Any], payload.isEmpty
        else { return }
        webView.endEditing(true)
        phoneModelSetupRequests.send(())
    }

    fileprivate func receiveWhatsAppRequest(_ message: WKScriptMessage,
                                            reply: @escaping (WhatsAppDraftResult) -> Void) {
        let frame = message.frameInfo
        let origin = frame.securityOrigin
        guard !closed, !browserPresented, !hasPopup, message.webView === webView, frame.isMainFrame,
              webView.window?.windowScene?.activationState == .foregroundActive,
              let document = webView.url, let source = frame.request.url,
              WorkspaceSessionPolicy.permitsDeviceChatAction(on: document, from: source, endpoint: endpoint),
              origin.protocol == "https", origin.host.lowercased() == endpoint.url.host?.lowercased(),
              origin.port == endpoint.url.port,
              let payload = message.body as? [String: Any], payload.count == 2,
              let recipient = payload["recipient"] as? String, let text = payload["message"] as? String,
              let draft = WhatsAppDraft(recipient: recipient, message: text) else {
            reply(.unavailable)
            return
        }
        guard whatsAppRequest == nil else { reply(.busy); return }
        // Keep hardware keyboard input in the native sheet instead of the chat editor.
        webView.endEditing(true)
        whatsAppReply = reply
        whatsAppRequest = WorkspaceWhatsAppRequest(draft: draft)
    }

    func finishWhatsAppRequest(_ result: WhatsAppDraftResult, id: UUID? = nil) {
        guard let request = whatsAppRequest, id == nil || id == request.id else { return }
        let reply = whatsAppReply
        whatsAppReply = nil
        whatsAppRequest = nil
        reply?(result)
    }
}

// Safari presents and dismisses its UI on the main thread; the SDK protocol still lacks that annotation.
extension RakazoWebSession: @preconcurrency SFSafariViewControllerDelegate {
    func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        controller.dismiss(animated: true)
        safariController = nil
        returnedFromSystemBrowser()
    }
}

private struct RakazoWebSurface: UIViewRepresentable {
    let session: RakazoWebSession
    func makeUIView(context: Context) -> WKWebView { session.webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#else
private struct RakazoWebSurface: NSViewRepresentable {
    let session: RakazoWebSession
    func makeNSView(context: Context) -> WKWebView { session.webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif
