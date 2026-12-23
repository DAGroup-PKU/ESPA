// SPDX-License-Identifier: MIT
#if os(macOS)
import AppUI
import MobileLLMUI
import SwiftUI

@MainActor
struct MacChatViewProvider: MacChatViews {
    func runWebControl(_ options: MacRunWebOptions) -> AnyView {
        AnyView(MacRunWebControl(options: options))
    }

    func codingControls(coding: Binding<ConversationCoding>, isStreaming: Bool, exitProject: (() -> Void)?,
                        changes: @escaping () -> AnyView) -> AnyView {
        AnyView(CodingControls(coding: coding, isStreaming: isStreaming, exitProject: exitProject, changes: changes))
    }

    func approvalModePicker(selection: Binding<String>) -> AnyView {
        AnyView(Picker(selection: selection) {
            Text(interfaceText("自动执行")).tag("auto")
            Text(interfaceText("每步确认")).tag("ask")
        } label: {
            Label(interfaceText("执行方式"), systemImage: selection.wrappedValue == "ask" ? "hand.raised" : "bolt")
        }
        .pickerStyle(.menu)
        .fixedSize()
        .scaledFont(.callout)
        .accessibilityIdentifier("composer.approval-mode")
        .help(interfaceText("自动执行仅适用于已授权的低风险操作。每步确认会在每个独立操作前询问。两种方式都需确认对外发送和重要写入，登录、验证码和付款由你本人接管。更改从下一轮生效。")))
    }

    func chatShortcuts(perform: @escaping (NativeChatKeyboardShortcut) -> Bool) -> AnyView {
        AnyView(NativeChatKeyboardShortcuts(perform: perform))
    }

    func zoomShortcuts(perform: @escaping (MacInterfaceZoomAction) -> Void) -> AnyView {
        AnyView(MacInterfaceZoomShortcuts(perform: perform))
    }
}
#endif
