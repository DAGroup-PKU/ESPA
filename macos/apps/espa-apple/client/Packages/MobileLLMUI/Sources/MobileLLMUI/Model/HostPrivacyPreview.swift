// SPDX-License-Identifier: MIT
import AgentContracts
import Foundation

enum HostPrivacyPreview {
    static func inspect(_ turns: [NativeChatTurn], originals: [Message] = []) -> PrivacySummary {
        var parts: [PrivacySummary] = []
        func inspect(_ text: String, _ source: PrivacySource) {
            parts.append(PrivacyDetector.scan(text, source: source, field: parts.count).summary)
        }
        for (index, turn) in turns.enumerated() {
            let source: PrivacySource = index == turns.count - 1 ? .message : .history
            // A research pass can replace the entire history. Use only fields actually selected.
            if originals.count == turns.count, originals[index].role == .user,
               turn.content.utf8.starts(with: originals[index].generationText.utf8) {
                let original = originals[index]
                inspect(original.answer, source)
                if let quote = original.replyQuote { inspect(quote.excerpt, .quote) }
                for document in original.documents ?? [] {
                    inspect(document.name, .attachmentName)
                    if !document.text.isEmpty { inspect(document.text, .attachmentText) }
                    parts.append(contentsOf: repeatElement(.missing(.attachmentText), count: document.uncheckedTextCount))
                }
                let extra = turn.content.utf8.dropFirst(original.generationText.utf8.count)
                if !extra.isEmpty { inspect(String(decoding: extra, as: UTF8.self), .system) }
            } else {
                inspect(turn.content, source)
            }
            for _ in turn.jpegImages ?? [] { parts.append(.missing(.image)) }
        }
        return .combine(parts)
    }
}
