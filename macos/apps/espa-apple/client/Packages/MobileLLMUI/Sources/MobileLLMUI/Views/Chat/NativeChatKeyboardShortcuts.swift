// SPDX-License-Identifier: MIT

public enum NativeChatKeyboardShortcut: Equatable {
    public enum BotSelection: Equatable {
        case index(Int)
        case cycle(NativeChatNavigationDirection)
    }

    case find
    case toggleSidebar
    case history(NativeChatNavigationDirection)
    case bot(BotSelection)
}

#if os(macOS)
public enum MacInterfaceZoomAction {
    case zoomIn
    case zoomOut
    case reset
}
#endif
