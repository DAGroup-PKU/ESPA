// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation

struct NativeChatMessageLocation: Equatable, Sendable {
    let conversationID: UUID
    let messageID: UUID
}

struct NativeChatSearchResults: Sendable {
    struct Hit: Identifiable, Sendable {
        let location: NativeChatMessageLocation
        let title: String
        let snippet: String
        let role: Message.Role
        let createdAt: Date

        var id: UUID { location.messageID }
    }

    var conversationIDs: [UUID] = []
    var messages: [Hit] = []

    static func term(from input: String) -> String {
        String(input.trimmingCharacters(in: .whitespacesAndNewlines).prefix(256))
    }

    static func matchesProject(_ conversation: Conversation, tag: String?) -> Bool {
        guard let tag else { return true }
        return conversation.projectTagList.contains { $0.caseInsensitiveCompare(tag) == .orderedSame }
    }

    static func find(in conversations: [Conversation], term: String, project: String?, liveMessageID: UUID?) -> Self {
        guard !term.isEmpty else { return Self() }
        var result = Self()
        let limit = 60
        let ordered = conversations.filter { matchesProject($0, tag: project) }.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            return $0.updatedAt > $1.updatedAt
        }
        for conversation in ordered {
            if Task.isCancelled { break }
            let title = conversation.displayTitle == "New Chat" ? "新聊天" : conversation.displayTitle
            if result.conversationIDs.count < limit, title.localizedStandardContains(term) {
                result.conversationIDs.append(conversation.id)
            }
            for message in conversation.messages.reversed() {
                if Task.isCancelled { break }
                guard message.role != .system, message.id != liveMessageID else { continue }
                if result.messages.count >= limit, let oldest = result.messages.last,
                   message.createdAt <= oldest.createdAt { continue }
                guard let match = message.answer.localizedStandardRange(of: term) else { continue }
                let hit = Hit(location: .init(conversationID: conversation.id, messageID: message.id),
                              title: title, snippet: snippet(in: message.answer, around: match),
                              role: message.role, createdAt: message.createdAt)
                if let offset = result.messages.firstIndex(where: { $0.createdAt < message.createdAt }) {
                    result.messages.insert(hit, at: offset)
                } else {
                    result.messages.append(hit)
                }
                if result.messages.count > limit { result.messages.removeLast() }
            }
        }
        return result
    }

    private static func snippet(in text: String, around match: Range<String.Index>) -> String {
        let start = text.index(match.lowerBound, offsetBy: -26, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(match.upperBound, offsetBy: 54, limitedBy: text.endIndex) ?? text.endIndex
        let excerpt = text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (start == text.startIndex ? "" : "…") + excerpt + (end == text.endIndex ? "" : "…")
    }
}
