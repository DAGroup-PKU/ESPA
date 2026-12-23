// SPDX-License-Identifier: MIT
#if os(macOS)
import SwiftUI

@MainActor
public protocol MacChatViews: Sendable {
    func runWebControl(_ options: MacRunWebOptions) -> AnyView
    func codingControls(coding: Binding<ConversationCoding>, isStreaming: Bool, exitProject: (() -> Void)?,
                        changes: @escaping () -> AnyView) -> AnyView
    func approvalModePicker(selection: Binding<String>) -> AnyView
    func chatShortcuts(perform: @escaping (NativeChatKeyboardShortcut) -> Bool) -> AnyView
    func zoomShortcuts(perform: @escaping (MacInterfaceZoomAction) -> Void) -> AnyView
}

private struct MacChatViewsKey: EnvironmentKey {
    static let defaultValue: (any MacChatViews)? = nil
}

public extension EnvironmentValues {
    var macChatViews: (any MacChatViews)? {
        get { self[MacChatViewsKey.self] }
        set { self[MacChatViewsKey.self] = newValue }
    }
}

/// The shared toggle owns the explicit opt-in and revocation path.
@MainActor
public struct MacRunWebOptions {
    private let settings: AppSettings
    public let chat: ChatStore?
    public let supportsWebPolicy: Bool
    public let supportsParallel: Bool
    public let supportsMultiSource: Bool

    public init(settings: AppSettings, supportsWebPolicy: Bool, supportsParallel: Bool, supportsMultiSource: Bool = false, chat: ChatStore? = nil) {
        self.settings = settings
        self.chat = chat
        self.supportsWebPolicy = supportsWebPolicy
        self.supportsParallel = supportsWebPolicy && supportsParallel
        self.supportsMultiSource = supportsWebPolicy && supportsMultiSource
    }

    public var isEnabled: Bool { settings.macRunWebEnabled }
    public var parallelAllowed: Bool { settings.macParallelSearchAllowed && (!settings.macMultiSourceSearchAllowed || supportsMultiSource) }
    public var multiSourceAllowed: Bool { supportsMultiSource && settings.macMultiSourceSearchAllowed }

    public var toggle: SharedWebAccessControl {
        SharedWebAccessControl(settings: settings, macRun: true, supportsParallel: supportsParallel, supportsMultiSource: supportsMultiSource)
    }

    public var sequentialDisclosure: some View { WebSearchDisclosure() }
}
#endif
