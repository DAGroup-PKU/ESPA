// SPDX-License-Identifier: MIT
import Foundation

public enum ESPAMode: String, Codable, Sendable, CaseIterable {
    case chat, work, epsa

    public var title: String {
        switch self {
        case .chat: "ESPA-Chat"
        case .work: "ESPA-Work"
        case .epsa: "EPSA"
        }
    }

    var symbol: String {
        switch self {
        case .chat: "bubble.left"
        case .work: "folder"
        case .epsa: "square.grid.2x2"
        }
    }
}

extension Conversation {
    public var resolvedMode: ESPAMode {
        #if os(macOS)
        if botID != nil { return .epsa }
        // Existing untagged threads can contain pending actions. Keep their original execution contract.
        return workspaceMode ?? (coding == nil ? .epsa : .work)
        #else
        return .epsa
        #endif
    }

    var requestMode: ESPAMode? {
        #if os(macOS)
        resolvedMode
        #else
        nil
        #endif
    }
}
