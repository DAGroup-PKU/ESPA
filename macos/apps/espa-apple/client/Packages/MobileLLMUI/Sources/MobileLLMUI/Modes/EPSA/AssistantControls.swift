// SPDX-License-Identifier: MIT
#if os(macOS)
import SwiftUI

struct AssistantControls: View {
    @Environment(\.macChatViews) private var macChatViews
    let chat: ChatStore
    let settings: AppSettings

    var body: some View {
        if chat.offersMacRunWebControl {
            macChatViews?.runWebControl(.init(settings: settings, supportsWebPolicy: chat.supportsMacRunWeb,
                                              supportsParallel: chat.nativeWorkspace.supportsMacParallelSearch,
                                              supportsMultiSource: chat.nativeWorkspace.supportsMacMultiSourceSearch, chat: chat))
        }
        if chat.offersCoding && chat.conversationCoding != nil {
            SharedWebAccessControl(settings: settings, requiresExplicitConsent: true)
        } else if chat.activeConversation?.botID != nil &&
            (chat.canRevokeMacRunWeb || !chat.nativeWorkspace.supportsCoding || chat.conversationCoding == nil) {
            BotWebAccessControl(settings: settings, supportsWebPolicy: chat.nativeWorkspace.supportsBotWebPolicy &&
                                (!chat.nativeWorkspace.supportsCoding || chat.conversationCoding == nil))
        }
    }
}
#endif
