// SPDX-License-Identifier: MIT
import SwiftUI
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#else
import WebKit
#endif
import MobileLLMUI
import DAPACore
import AppUI

#if os(macOS)
// The old pairing app manages the installed Mac services.
private func currentPairingApplication() -> URL? { nil }

enum MacWorkspaceTab: Hashable {
    case browser
    case taskBrowser(botID: String, runID: String)
    case terminal
}

struct MacWorkspaceLayout {
    static let preferredMinimumPanelWidth: CGFloat = 320
    static let minimumChatWidth: CGFloat = 510
    static let dividerWidth: CGFloat = 1

    let panelWidth: CGFloat
    let minimumPanelWidth: CGFloat
    let maximumPanelWidth: CGFloat

    init(width: CGFloat, preferredPanelWidth: CGFloat) {
        let available = max(0, width)
        let half = max(0, floor((available - Self.dividerWidth) / 2))
        minimumPanelWidth = min(half, Self.preferredMinimumPanelWidth)
        maximumPanelWidth = min(half, max(minimumPanelWidth, available - Self.minimumChatWidth - Self.dividerWidth))
        panelWidth = min(maximumPanelWidth, max(minimumPanelWidth, preferredPanelWidth))
    }
}

private struct MacWorkspaceRouteKey: EnvironmentKey {
    static let defaultValue: (@MainActor (MacWorkspaceTab) -> Void)? = nil
}

extension EnvironmentValues {
    var openMacWorkspaceTab: (@MainActor (MacWorkspaceTab) -> Void)? {
        get { self[MacWorkspaceRouteKey.self] }
        set { self[MacWorkspaceRouteKey.self] = newValue }
    }
}
#endif

struct DAPARootView: View {
    let container: AppContainer
    @State private var showWorkbench = false
    @State private var showPhoneControl = false
    @State private var showBrowser = false
    @State private var incomingInvitation: WorkspaceInvitation?
    @State private var calendarDraft: CalendarDraftRequest?
    @State private var phoneMessageDraft: PhoneMessageDraft?
    #if os(iOS)
    @State private var pairingInvitation: WorkspaceInvitation?
    @State private var nearbyInvitation: NearbyInvitation?
    #endif
    @State private var entryError: String?
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @State private var showPairing = false
    @State private var workspaceTab: MacWorkspaceTab?
    @State private var recentTaskTab: MacWorkspaceTab?
    @State private var terminalCreated = false
    @State private var workspaceWindowWidth: CGFloat = 740
    @State private var workspaceWidth: CGFloat = 540
    @State private var resizeStart: CGFloat?
    @State private var browserIdentity = UUID()
    @State private var choosingBotDirectory = false
    #endif

    private var chatObscured: Bool {
        #if os(macOS)
        showWorkbench || showPairing || phoneMessageDraft != nil || calendarDraft != nil
        #else
        showWorkbench || showBrowser || pairingInvitation != nil || nearbyInvitation != nil || phoneMessageDraft != nil || calendarDraft != nil
        #endif
    }

    private func chat() -> some View {
        RootView(container: container, workspaceControls: AnyView(connectionControls),
                 botWorkbenchContent: { request, closePanel in
            AnyView(NativeBotWorkbenchView(container: container, request: request, closePanel: closePanel))
        }, onOpenWorkbench: { showWorkbench = true }, onOpenBrowser: openBrowser,
           chatLinkAction: chatLinkAction, chatObscured: chatObscured)
            #if os(macOS)
            .environment(\.macServiceAccounts, { workspace, id in
                AnyView(MacServiceAccountsView(actions: .init(workspace: workspace, workspaceID: id)))
            })
            #endif
    }

    var body: some View {
        content
            #if os(iOS)
            .task {
                for await _ in PhoneControlView.pendingRequests() {
                    if PhoneControlView.hasPendingRequest { showPhoneControl = true }
                }
            }
            .sheet(isPresented: $showPhoneControl) {
                PhoneControlView(models: container.models, chat: container.chat, initialTask: "")
            }
            .sheet(isPresented: $showBrowser) {
                NativePhoneBrowser()
            }
            #endif
            .sheet(isPresented: $showWorkbench) {
                VStack(spacing: 0) {
                    HStack { Spacer(); Button(interfaceText("返回聊天")) { showWorkbench = false } }.padding(8)
                    DAPAWorkbenchView(container: container, initialInvitation: incomingInvitation)
                        #if os(macOS)
                        .environment(\.openMacWorkspaceTab, showWorkspace)
                        #endif
                }
                #if os(macOS)
                .frame(minWidth: 630, minHeight: 480)
                #endif
            }
            .onChange(of: showWorkbench) { _, visible in if !visible { incomingInvitation = nil } }
            .onOpenURL { url in
                #if os(iOS)
                if url.absoluteString == "dapa://phone-control" {
                    showPhoneControl = true
                    return
                }
                if WhatsAppShortcutCallback.isCallbackURL(url) {
                    WhatsAppShortcutCoordinator.shared.accept(url)
                    return
                }
                if url.scheme == "dapa", url.host == "nearby" {
                    do {
                        let invitation = try NearbyInvitation(url: url)
                        showWorkbench = false
                        nearbyInvitation = invitation
                    } catch { entryError = interfaceText("这个 Mac 配对邀请无效。") }
                    return
                }
                #endif
                do {
                    let invitation = try WorkspaceInvitation(url: url)
                    #if os(iOS)
                    if invitation.protectsPairing || WorkspaceSessionPolicy.persistentStoreID(for: invitation.endpoint) != nil {
                        pairingInvitation = invitation
                        return
                    }
                    #endif
                    incomingInvitation = invitation
                    showWorkbench = true
                } catch { entryError = error.localizedDescription }
            }
            .alert(interfaceText("连接设备"), isPresented: Binding(get: { entryError != nil },
                                                  set: { if !$0 { entryError = nil } })) {
                Button(interfaceText("好")) { entryError = nil }
            } message: { Text(entryError ?? "") }
            .sheet(item: $calendarDraft) { request in
                if let store = container.toolEventStore {
                    CalendarDraftView(request: request, store: store) {
                        container.chat.showToast(Toast(interfaceText("已保存到日历"), kind: .success, autoDismiss: 5))
                    }
                }
            }
            .onAppear {
                guard let store = container.toolEventStore else { return }
                let presentation = $calendarDraft
                container.nativeWorkspace.openCalendarDraft = { text in
                    guard presentation.wrappedValue == nil else { return }
                    presentation.wrappedValue = CalendarDraftRequest(source: text)
                }
                container.nativeWorkspace.createCalendarEvent = { draft in
                    _ = try await store.createEvent(draft)
                }
            }
            .onDisappear {
                container.nativeWorkspace.openCalendarDraft = nil
                container.nativeWorkspace.createCalendarEvent = nil
            }
            #if os(macOS)
            .onChange(of: container.chat.workspaceMode) { _, mode in
                if mode != .epsa {
                    workspaceTab = nil
                    showWorkbench = false
                }
            }
            .onChange(of: container.chat.hostBrowserFrameCount) { previous, current in
                if previous == 0, current > 0, workspaceTab == nil {
                    showWorkspace(.browser)
                }
            }
            .sheet(isPresented: $showPairing) { HostMobileConnectionView() }
            .onChange(of: container.settings.publicWebSearchEnabled, initial: true) { _, enabled in
                MacNativeToolState.shared.allowBotBrowser = enabled
            }
            .onAppear { MacNativeToolState.shared.openWorkspacePage = { try await openApprovedPage($0) } }
            .onDisappear { MacNativeToolState.shared.openWorkspacePage = nil }
            .sheet(item: Binding(get: { MacNativeToolState.shared.handoff }, set: { next in
                if next == nil, let current = MacNativeToolState.shared.handoff {
                    MacNativeToolState.shared.finishHandoff(current.id, resume: false)
                }
            })) { proposal in
                VStack(spacing: 0) {
                    HStack {
                        // The agent says exactly what is needed (for example "complete the slider check").
                        Text(proposal.detail.flatMap { $0.isEmpty ? nil : $0 } ?? interfaceText("在当前网页完成操作后，可交还给模型继续任务。"))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 520, alignment: .leading)
                        Spacer()
                        Button(interfaceText("取消接管")) { MacNativeToolState.shared.finishHandoff(proposal.id, resume: false) }
                        Button(interfaceText("交还并允许读取当前页")) { MacNativeToolState.shared.finishHandoff(proposal.id, resume: true) }
                    }.padding()
                    NativeMacBrowserPanel(container: container, botID: proposal.session, handoffConversation: proposal.handoffConversation)
                }.frame(minWidth: 760, minHeight: 500)
            }
            .macNativeTaskActions()
            .fileImporter(isPresented: $choosingBotDirectory, allowedContentTypes: [.folder]) { result in
                do { try MacNativeToolState.shared.setDirectory(result.get()) }
                catch {
                    guard (error as? CocoaError)?.code != .userCancelled else { return }
                    container.chat.showToast(Toast(interfaceText("无法授权所选目录。"), kind: .error, autoDismiss: 5))
                }
            }
            #else
            .sheet(item: $pairingInvitation) { NativeMacPairingView(initialAddress: $0.endpoint.displayName) }
            .sheet(item: $nearbyInvitation) { NativeMacPairingView(initialAddress: $0.url.absoluteString) }
            #endif
            .sheet(item: $phoneMessageDraft) { draft in
                PhoneMessageDraftView(draft: draft) { notice in
                    container.chat.showToast(Toast(notice, kind: .success, autoDismiss: 5))
                }
            }
            .onAppear {
                let presentation = $phoneMessageDraft
                container.nativeWorkspace.openPhoneMessageDraft = { text in
                    guard presentation.wrappedValue == nil else { return }
                    presentation.wrappedValue = PhoneMessageDraft(text: text)
                }
            }
            .onDisappear { container.nativeWorkspace.openPhoneMessageDraft = nil }
    }

    private var chatLinkAction: OpenURLAction? {
        #if os(macOS)
        OpenURLAction { url in
            guard container.chat.workspaceMode == .epsa else { return .systemAction }
            guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return .systemAction }
            guard let page = NativeBrowserAddress.publicHTTPS(url.absoluteString) else {
                container.chat.showToast(Toast(interfaceText("此链接无法在内置浏览器打开。"), kind: .error, autoDismiss: 5))
                return .discarded
            }
            Task {
                do { try await openApprovedPage(page, inNewTab: true) }
                catch {
                    container.chat.showToast(Toast(error.localizedDescription, kind: .error, autoDismiss: 5))
                }
            }
            return .handled
        }
        #else
        nil
        #endif
    }

    private func openBrowser() {
        #if os(macOS)
        showWorkspace(.browser)
        #else
        showBrowser = true
        #endif
    }

    @ViewBuilder private var content: some View {
        #if os(macOS)
        let showsPanel = workspaceTab != nil
        let layout = MacWorkspaceLayout(width: workspaceWindowWidth, preferredPanelWidth: workspaceWidth)
        HStack(spacing: 0) {
            chat()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if showsPanel {
                workspaceDivider(layout).zIndex(1)
            }
            if showsPanel || terminalCreated {
                workspacePane
                    .frame(width: layout.panelWidth)
                    .frame(width: showsPanel ? layout.panelWidth : 0, alignment: .trailing)
                    .clipped()
                    .opacity(showsPanel ? 1 : 0)
                    .accessibilityHidden(!showsPanel)
                    .allowsHitTesting(showsPanel)
            }
        }
        .frame(minWidth: 740, minHeight: 420)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { workspaceWindowWidth = $0 }
        .environment(\.openMacWorkspaceTab, showWorkspace)
        #else
        chat()
        #endif
    }

    #if os(macOS)
    private func showWorkspace(_ tab: MacWorkspaceTab) {
        guard container.chat.workspaceMode == .epsa else { return }
        showWorkbench = false
        if case .taskBrowser = tab { recentTaskTab = tab }
        if tab == .terminal { terminalCreated = true }
        workspaceTab = tab
    }

    private func openApprovedPage(_ url: URL, inNewTab: Bool = false) async throws {
        guard container.nativeWorkspace.online, let workspaceID = container.nativeWorkspace.workspaceID else {
            throw NativeWorkbenchClient.Failure.offline
        }
        struct Receipt: Decodable { let engine: String; let activeTabId: String? }
        let receipt: Receipt = try await NativeWorkbenchClient().call("browser.manual", workspaceID: workspaceID,
            botID: "native-browser", input: ["action": .string(inNewTab ? "newTab" : "navigate"),
                                              "url": .string(url.absoluteString)])
        guard receipt.engine == "Chromium", receipt.activeTabId != nil else { throw NativeWorkbenchClient.Failure.invalid }
        showWorkspace(.browser)
        browserIdentity = UUID()
    }

    private var workspaceTabMenu: some View {
        Menu {
            Button(interfaceText("浏览器"), systemImage: "globe") { showWorkspace(.browser) }
            if let recentTaskTab {
                Button(interfaceText("任务网页"), systemImage: "doc.text.magnifyingglass") { showWorkspace(recentTaskTab) }
            }
            Button(interfaceText("终端"), systemImage: "terminal") { showWorkspace(.terminal) }
            Divider()
            if workspaceTab == .terminal {
                Button(interfaceText("授权 Bot 工作目录…"), systemImage: "folder.badge.plus") { choosingBotDirectory = true }
                if MacNativeToolState.shared.directory != nil {
                    Button(interfaceText("撤销 Bot 目录授权"), systemImage: "folder.badge.minus") {
                        try? MacNativeToolState.shared.setDirectory(nil)
                    }
                }
            }
        } label: {
            Label(interfaceText("显示标签页"), systemImage: "rectangle.on.rectangle").labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .accessibilityLabel(interfaceText("显示标签页"))
        .accessibilityIdentifier("dapa.workspace.show-tabs")
        .help(interfaceText("显示标签页"))
    }

    private func workspaceDivider(_ layout: MacWorkspaceLayout) -> some View {
        Rectangle().fill(Color(nsColor: .separatorColor))
            .frame(width: MacWorkspaceLayout.dividerWidth)
            .frame(width: 11)
            .contentShape(Rectangle())
            .gesture(DragGesture(coordinateSpace: .global).onChanged { value in
                if resizeStart == nil { resizeStart = layout.panelWidth }
                workspaceWidth = min(layout.maximumPanelWidth,
                    max(layout.minimumPanelWidth, (resizeStart ?? layout.panelWidth) - value.translation.width))
            }.onEnded { _ in resizeStart = nil })
            .frame(width: MacWorkspaceLayout.dividerWidth)
            .accessibilityLabel(interfaceText("调整工作区面板宽度"))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: workspaceWidth = min(layout.maximumPanelWidth, layout.panelWidth + 32)
                case .decrement: workspaceWidth = max(layout.minimumPanelWidth, layout.panelWidth - 32)
                @unknown default: break
                }
            }
    }

    private var workspaceActions: some View {
        Button { workspaceTab = nil } label: { Image(systemName: "xmark") }
            .accessibilityLabel(interfaceText("收起面板"))
            .help(interfaceText("收起面板"))
            .buttonStyle(.borderless)
    }

    private var workspacePane: some View {
        ZStack {
            if terminalCreated {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        workspaceTabMenu
                        Label(interfaceText("终端"), systemImage: "terminal").font(.system(size: 12, weight: .semibold))
                        Spacer()
                        workspaceActions
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    Divider()
                    LocalTerminalPane()
                }
                .opacity(workspaceTab == .terminal ? 1 : 0)
                .allowsHitTesting(workspaceTab == .terminal)
                .accessibilityHidden(workspaceTab != .terminal)
            }
            if let workspaceTab, workspaceTab != .terminal {
                switch workspaceTab {
                case .browser:
                    NativeMacBrowserPanel(container: container, workspaceControls: AnyView(workspaceTabMenu),
                                          workspaceActions: AnyView(workspaceActions))
                        .id(browserIdentity)
                case let .taskBrowser(botID, runID):
                    NativeMacBrowserPanel(container: container, runID: runID, botID: botID,
                                          workspaceControls: AnyView(workspaceTabMenu), workspaceActions: AnyView(workspaceActions))
                        .id(runID)
                case .terminal: EmptyView()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("dapa.workspace.side-panel")
    }
    #endif

    @ViewBuilder private var connectionControls: some View {
        #if os(iOS)
        NativePhoneConnectionControls(container: container)
        #else
        HStack {
            #if os(macOS)
            Button(interfaceText("手机配对"), systemImage: "iphone.and.arrow.forward") {
                if let url = currentPairingApplication() {
                    Task {
                        do { _ = try await NSWorkspace.shared.openApplication(at: url, configuration: .init()) }
                        catch { entryError = error.localizedDescription }
                    }
                } else if BundledHostRuntime.find(resources: Bundle.main.resourceURL) != nil {
                    showPairing = true
                } else {
                    entryError = interfaceText("请用同版安装包中的 DAPA Pairing.app 安装或替换「应用程序」中的配对助手。")
                }
            }
            .accessibilityIdentifier("dapa.phone-pairing")
            #endif
            if workspaceTab == nil { workspaceTabMenu }
            Menu {
                Button(interfaceText("机器人 API 连接…"), systemImage: "cable.connector") {
                    openWindow(id: RobotConnectionsView.windowID)
                }
                Button(interfaceText("Franka 机械臂绘图…"), systemImage: "paintbrush") {
                    openWindow(id: FrankaDrawingView.windowID)
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .accessibilityLabel(interfaceText("连接与工作台"))
        }
        #endif
    }
}

#if os(iOS)
private struct NativePhoneConnectionControls: View {
    let container: AppContainer
    @State private var showPairing = false
    @State private var showWorkbench = false
    @State private var showMacBrowser = false
    @State private var showFranka = false
    @State private var showWeixin = false

    var body: some View {
        HStack {
            Button(interfaceText("连接 Mac"), systemImage: "desktopcomputer") { showPairing = true }
                .accessibilityIdentifier("dapa.pair-mac")
            Menu {
                Button(interfaceText("Mac 上的 Chromium"), systemImage: "globe") { showMacBrowser = true }
                Button(interfaceText("Franka 机械臂绘图"), systemImage: "paintbrush") { showFranka = true }
                    .accessibilityIdentifier("franka.open")
                Button(interfaceText("微信连接"), systemImage: "message") { showWeixin = true }
                    .accessibilityIdentifier("weixin.open")
                Button(interfaceText("连接旧工作台")) { showWorkbench = true }
            } label: { Image(systemName: "ellipsis.circle") }
            .accessibilityLabel(interfaceText("连接与工作台"))
        }
        .sheet(isPresented: $showPairing) { NativeMacPairingView() }
        .sheet(isPresented: $showMacBrowser) { NativeChromiumBrowser(container: container) }
        .sheet(isPresented: $showFranka) {
            NavigationStack {
                FrankaDrawingView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(interfaceText("完成")) { showFranka = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showWeixin) {
            NavigationStack {
                WeixinPhoneSettings(container: container)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(interfaceText("完成")) { showWeixin = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showWorkbench) {
            VStack(spacing: 0) {
                HStack { Spacer(); Button(interfaceText("返回聊天")) { showWorkbench = false } }.padding(8)
                DAPAWorkbenchView(container: container, initialInvitation: nil)
            }
        }
    }
}
#endif

private struct DAPAWorkbenchView: View {
    let container: AppContainer
    @AppStorage("dapa.serverOrigin") private var savedOrigin = ""
    @AppStorage("dapa.pairedOrigin.v1") private var pairedOrigin = ""
    @State private var endpoint: ServerEndpoint?
    @State private var openingWorkspace = true
    @State private var disconnecting = false
    @State private var connectionID = UUID()
    @State private var webSession: RakazoWebSession?
    @State private var invitation: WorkspaceInvitation?
    @State private var invitationError: String?

    init(container: AppContainer, initialInvitation: WorkspaceInvitation?) {
        self.container = container
        self._invitation = State(initialValue: initialInvitation)
    }

    #if os(iOS)
    @State private var showingModelSetup = false
    #else
    @State private var pairingError: String?
    @State private var showingPhoneConnection = false
    @State private var showingAppPermissions = false
    @State private var sharingInvitation: WorkspaceInvitation?
    #endif

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label(interfaceText("个人助手"), systemImage: "sparkles")
                    .scaledFont(.headline)
                    .accessibilityIdentifier("dapa.personal-assistant")
                Spacer()
                #if os(iOS)
                assistantMenu
                #else
                if endpoint?.isLoopback != false {
                    Button(interfaceText("手机配对"), systemImage: "iphone.and.arrow.forward", action: openPhonePairing)
                        .accessibilityIdentifier("dapa.phone-pairing")
                }
                if endpoint != nil { assistantMenu }
                #endif
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
            Divider()

            if let endpoint {
                workspace(endpoint)
                    .id(connectionID)
            } else if openingWorkspace || disconnecting {
                ProgressView(disconnecting ? interfaceText("正在断开工作台…") : interfaceText("正在打开工作台…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                DAPAConnectView(initialOrigin: legacySavedOrigin, connect: connect)
            }
        }
        .tint(Theme.accent)
        .background(Theme.bg)
        .task { await openWorkspace() }
        .onOpenURL { url in
            #if os(iOS)
            if WhatsAppShortcutCallback.isCallbackURL(url) {
                WhatsAppShortcutCoordinator.shared.accept(url)
                return
            }
            #endif
            do { invitation = try WorkspaceInvitation(url: url) }
            catch { invitationError = error.localizedDescription }
        }
        .alert(interfaceText("无法打开连接邀请"), isPresented: Binding(
            get: { invitationError != nil },
            set: { if !$0 { invitationError = nil } }
        )) {
            Button(interfaceText("好")) { invitationError = nil }
        } message: {
            Text(invitationError ?? "")
        }
        .sheet(item: $invitation) { invite in
            WorkspaceInvitationConfirmation(invitation: invite, busy: disconnecting) {
                connect(invite.endpoint, explicitlyPaired: invite.protectsPairing)
                invitation = nil
            }
        }
        #if os(iOS)
        .sheet(isPresented: $showingModelSetup) {
            NavigationStack {
                DAPASetupView(container: container,
                    initialModelID: container.models.active?.model.id, phoneComputeOnly: true) {
                    showingModelSetup = false
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(interfaceText("完成")) { showingModelSetup = false }
                    }
                }
            }
        }
        #else
        .alert(interfaceText("手机配对"), isPresented: Binding(
            get: { pairingError != nil }, set: { if !$0 { pairingError = nil } }
        )) {
            Button(interfaceText("好")) { pairingError = nil }
        } message: {
            Text(pairingError ?? "")
        }
        .sheet(item: $sharingInvitation) { WorkspaceInvitationShare(invitation: $0) }
        .sheet(isPresented: $showingPhoneConnection) { HostMobileConnectionView() }
        .sheet(isPresented: $showingAppPermissions) { HostAppPermissionsView() }
        #endif
    }

    private var assistantMenu: some View {
        Menu {
            #if os(iOS)
            Button(interfaceText("管理 iPhone 模型"), systemImage: "cpu", action: showPhoneModelSetup)
                .accessibilityIdentifier("dapa.model-settings")
            #else
            SettingsLink { Label(interfaceText("LUMI 内存设置"), systemImage: "memorychip") }
            let hasHostControls = BundledHostRuntime.find(resources: Bundle.main.resourceURL) != nil
            if hasHostControls || endpoint?.isLoopback != false {
                Button(interfaceText("Mac 应用控制"), systemImage: "lock.shield") {
                    if hasHostControls && !container.nativeWorkspace.supportsLocalTaskEngine {
                        showingAppPermissions = true
                    } else {
                        openPhonePairing()
                    }
                }
                    .accessibilityIdentifier("dapa.host-app-permissions")
            }
            if hasHostControls || endpoint?.isLoopback != false {
                Button(interfaceText("连接 iPhone"), systemImage: "iphone.and.arrow.forward", action: openPhonePairing)
                    .accessibilityIdentifier("dapa.pair-iphone")
            } else if let endpoint {
                Button(interfaceText("连接 iPhone"), systemImage: "qrcode") {
                    sharingInvitation = WorkspaceInvitation(endpoint: endpoint,
                        protectsPairing: pairedOrigin == endpoint.displayName)
                }
                .accessibilityIdentifier("dapa.share-workspace")
            }
            #endif
            if endpoint != nil {
                Button(interfaceText("断开工作台"), systemImage: "link.badge.minus", action: disconnect)
                    .accessibilityIdentifier("dapa.disconnect")
            }
        } label: {
            Image(systemName: "ellipsis.circle").imageScale(.large)
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        #endif
        .fixedSize()
        .accessibilityLabel(interfaceText("助手设置"))
        .accessibilityIdentifier("dapa.assistant-menu")
        .disabled(disconnecting)
    }

    #if os(macOS)
    private func openPhonePairing() {
        guard let manager = currentPairingApplication() else {
            if BundledHostRuntime.find(resources: Bundle.main.resourceURL) != nil {
                showingPhoneConnection = true
            } else {
                pairingError = interfaceText("请用同版安装包中的 DAPA Pairing.app 安装或替换「应用程序」中的配对助手。")
            }
            return
        }
        Task {
            do {
                _ = try await NSWorkspace.shared.openApplication(at: manager, configuration: .init())
            } catch {
                pairingError = interfaceText("打开配对窗口失败。请在「应用程序」中打开 DAPA Pairing。")
            }
        }
    }
    #endif

    private func workspace(_ endpoint: ServerEndpoint) -> some View {
        #if os(iOS)
        RakazoSessionView(
            endpoint: endpoint, explicitlyPaired: pairedOrigin == endpoint.displayName,
            phoneContainer: container, phoneAvailable: !showingModelSetup,
            onPhoneModelSetup: showPhoneModelSetup
        ) { webSession = $0 }
        #else
        RakazoSessionView(endpoint: endpoint, explicitlyPaired: pairedOrigin == endpoint.displayName,
            onReady: { webSession = $0 })
        #endif
    }

    #if os(iOS)
    private func showPhoneModelSetup() {
        webSession?.pausePhoneCompute()
        showingModelSetup = true
    }
    #endif

    private var legacySavedOrigin: String {
        #if os(iOS)
        if let endpoint = try? ServerEndpoint(savedOrigin), NearbyTransport.isNearby(endpoint) { return "" }
        #endif
        return savedOrigin
    }

    private func openWorkspace() async {
        guard openingWorkspace, endpoint == nil else { return }
        defer { if !Task.isCancelled { openingWorkspace = false } }
        if let saved = try? ServerEndpoint(legacySavedOrigin) {
            endpoint = saved
            return
        }
        #if os(macOS)
        if savedOrigin.isEmpty, let found = try? await WorkspaceDiscovery.findLocal(),
           !Task.isCancelled, openingWorkspace, endpoint == nil {
            endpoint = found.endpoint
        }
        #endif
    }

    private func connect(_ server: ServerEndpoint, explicitlyPaired: Bool) {
        guard !disconnecting else { return }
        #if os(iOS)
        guard !NearbyTransport.isNearby(server) else { return }
        #endif
        let newPairing = explicitlyPaired || (endpoint == server && pairedOrigin == server.displayName)
        if endpoint != server || (pairedOrigin == server.displayName) != newPairing {
            webSession?.close()
            webSession = nil
            connectionID = UUID()
        }
        savedOrigin = server.displayName
        pairedOrigin = newPairing ? server.displayName : ""
        endpoint = server
        openingWorkspace = false
    }

    private func disconnect() {
        guard !disconnecting, let endpoint else { return }
        disconnecting = true
        let oldSession = webSession
        let wasPaired = pairedOrigin == endpoint.displayName
        oldSession?.close()
        webSession = nil
        self.endpoint = nil
        savedOrigin = ""
        pairedOrigin = ""
        Task {
            if let oldSession {
                await oldSession.forgetPairedWorkspace()
            } else {
                await RakazoWebSession.forgetPairedWorkspace(at: endpoint, explicitlyPaired: wasPaired)
            }
            disconnecting = false
        }
    }
}

private struct DAPAConnectView: View {
    let connect: (ServerEndpoint, Bool) -> Void
    @State private var origin: String
    @State private var error: String?
    #if os(macOS)
    @State private var discovering = false
    @State private var discoveredVersion: String?
    #else
    @State private var explicitlyPaired = false
    #endif

    init(initialOrigin: String, connect: @escaping (ServerEndpoint, Bool) -> Void) {
        _origin = State(initialValue: initialOrigin)
        self.connect = connect
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Image(systemName: "server.rack").font(.system(size: 36)).foregroundStyle(.tint)
                Text(interfaceText("连接个人助手")).scaledFont(.title2, weight: .bold)
                #if os(macOS)
                HostRuntimeSetupView { server, shouldConnect in
                    origin = server.displayName
                    if shouldConnect { connectNow() }
                }
                Button {
                    guard !discovering else { return }
                    discovering = true
                    error = nil
                    discoveredVersion = nil
                    Task {
                        defer { discovering = false }
                        do {
                            let found = try await WorkspaceDiscovery.findLocal()
                            origin = found.endpoint.displayName
                            discoveredVersion = found.version
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                } label: {
                    Label(discovering ? interfaceText("正在检测…") : interfaceText("检测这台 Mac 上的工作台"), systemImage: "desktopcomputer")
                }
                .disabled(discovering)
                .accessibilityIdentifier("dapa.detect-local-workspace")
                if let discoveredVersion {
                    Text(interfaceText("找到 ESPA \(discoveredVersion)。核对下方地址后点击连接。"))
                        .scaledFont(.caption).foregroundStyle(Theme.accent)
                }
                #else
                Text(interfaceText("在 Mac 上打开助手菜单并点“连接 iPhone”，用系统相机扫描二维码。确认地址后，在工作台输入配对码。"))
                    .scaledFont(.callout).foregroundStyle(Theme.textSecondary)
                #endif
                TextField("https://pa.example.com", text: $origin)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
                    .onSubmit { connectNow() }
                    .accessibilityLabel(interfaceText("ESPA 个人助手地址"))
                    .accessibilityIdentifier("dapa.workspace-origin")
                #if os(iOS)
                if let endpoint = try? ServerEndpoint(origin),
                   WorkspaceSessionPolicy.canUseDevicePairing(for: endpoint),
                   WorkspaceSessionPolicy.persistentStoreID(for: endpoint) == nil {
                    Toggle(interfaceText("此地址使用 ESPA 设备配对"), isOn: $explicitlyPaired)
                        .accessibilityIdentifier("dapa.protected-workspace")
                }
                #endif
                if let error { Text(error).scaledFont(.callout).foregroundStyle(Theme.danger) }
                Button(action: connectNow) { Label(interfaceText("连接工作台"), systemImage: "link") }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("dapa.connect-workspace")
                Text(interfaceText("外网连接请使用配置好的 HTTPS 配对地址。多用户工作台需要在两台设备登录同一个账户。"))
                    .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
            }
            .padding(24)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
    }

    private func connectNow() {
        do {
            let endpoint = try ServerEndpoint(origin)
            error = nil
            #if os(iOS)
            connect(endpoint, explicitlyPaired && WorkspaceSessionPolicy.canUseDevicePairing(for: endpoint))
            #else
            connect(endpoint, false)
            #endif
        } catch {
            self.error = error.localizedDescription
        }
    }
}
