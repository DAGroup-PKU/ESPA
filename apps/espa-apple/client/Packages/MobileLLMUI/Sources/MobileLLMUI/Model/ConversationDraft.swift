// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation

struct ConversationDraft: Codable, Equatable, Sendable {
    let conversationID: UUID?
    var text: String
    var replyMessageID: UUID?
    var documents: [ChatDocument]?
    /// A send retains its draft until the matching user message reaches the conversation record.
    var submittedUserMessageID: UUID?

    var isEmpty: Bool { text.isEmpty && replyMessageID == nil && (documents?.isEmpty ?? true) }
}

struct ConversationDraftChange: Sendable {
    let conversationID: UUID?
    let draft: ConversationDraft?
}
