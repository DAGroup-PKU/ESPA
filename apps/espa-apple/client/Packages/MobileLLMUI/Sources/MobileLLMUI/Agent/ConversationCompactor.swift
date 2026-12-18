// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import LLMCore

/// A conversation's compacted history: a summary of every message up to and including `throughMessageID`.
/// Turns after it are sent verbatim; the summary rides the system prompt. Saved with the conversation so the
/// next turns reuse it, as an OpenCode session keeps its compaction.
public struct ConversationCompaction: Codable, Sendable, Equatable {
    public var summary: String
    public var throughMessageID: UUID
    public var createdAt: Date
    /// True when the summary was written by the model; false for the extractive fallback.
    public var modelWritten: Bool

    public init(summary: String, throughMessageID: UUID, createdAt: Date = Date(), modelWritten: Bool) {
        self.summary = summary
        self.throughMessageID = throughMessageID
        self.createdAt = createdAt
        self.modelWritten = modelWritten
    }
}

/// OpenCode-style compaction for the iPhone's agent turns (server/espa/harness.mjs COMPACTION): when what a turn
/// would send passes 75% of the context window (after the reply's reserve), the older history is summarized and
/// only the summary plus the recent turns are sent.
public enum ConversationCompactor {
    /// Compact once the next send would fill more than this share of the window left after the reply reserve.
    public static let threshold = 0.75
    /// Recent turns kept verbatim after compaction take at most this share of that window.
    public static let recentShare = 0.30

    public struct Plan: Equatable {
        /// Messages to fold into the summary (oldest first), after any earlier compaction boundary.
        public let older: [Message]
        /// The last message the new summary covers.
        public let throughMessageID: UUID
    }

    /// The messages a turn sends: everything after the saved compaction boundary (all of them without one).
    public static func liveHistory(_ messages: [Message], compaction: ConversationCompaction?) -> [Message] {
        guard let compaction, let boundary = messages.firstIndex(where: { $0.id == compaction.throughMessageID })
        else { return messages }
        return Array(messages[(boundary + 1)...])
    }

    /// The system-prompt note that carries a summary.
    public static func note(_ summary: String) -> String {
        "## Summary of the earlier conversation\nEarlier turns of this conversation were compacted to save context. "
            + "Continue from this summary; it is what was asked, found and decided before the turns below.\n\n" + summary
    }

    /// Nil when the turn fits, or when there is nothing old enough to fold.
    /// - Parameters:
    ///   - messages: the conversation, ending with the current user turn (an empty reply placeholder may follow).
    ///   - fixedTokens: system prompt, tool descriptions and other per-turn overhead.
    public static func plan(messages: [Message], compaction: ConversationCompaction?, window: Int, reserve: Int,
                            fixedTokens: Int) -> Plan? {
        guard window > 0 else { return nil }
        var history = liveHistory(messages, compaction: compaction).filter { $0.role != .system && $0.hasVisibleContent }
        guard let currentUser = history.lastIndex(where: { $0.role == .user }) else { return nil }
        let current = history[currentUser]
        history = Array(history[..<currentUser])
        let available = max(1, window - min(max(reserve, 256), window / 2))
        let summaryTokens = compaction.map { TokenEstimate.tokens(in: note($0.summary)) } ?? 0
        let total = fixedTokens + summaryTokens + current.approximateTokens + history.reduce(0) { $0 + $1.approximateTokens }
        guard Double(total) > Double(available) * threshold else { return nil }
        // Keep the newest turns that fit the recent share (at least the last exchange), fold the rest.
        let recentBudget = Int(Double(available) * recentShare)
        var kept = 0
        var keptTokens = 0
        for message in history.reversed() {
            let tokens = message.approximateTokens
            if kept >= 2 && keptTokens + tokens > recentBudget { break }
            kept += 1
            keptTokens += tokens
        }
        let older = Array(history.dropLast(kept))
        guard let last = older.last else { return nil }
        return Plan(older: older, throughMessageID: last.id)
    }

    /// The model request that writes the summary, bounded to fit `window` with room for the summary itself.
    public static func summaryTurns(older: [Message], previous: String?, window: Int, summaryTokens: Int) -> [ChatTurn] {
        let instruction = """
        Summarize the conversation below so it can be continued without it. Keep: what the user asked and still \
        wants, facts and results found (with their source URLs), decisions made, and open questions. Be concise \
        and specific, no preamble. Write in the language the user writes in.
        """
        let budget = max(512, window - summaryTokens - TokenEstimate.tokens(in: instruction) - 256)
        var lines: [String] = []
        var used = 0
        if let previous, !previous.isEmpty {
            let text = "[Earlier summary]\n" + previous
            lines.append(text)
            used += TokenEstimate.tokens(in: text)
        }
        // Newest first so the most recent of the folded turns survive when the budget is tight.
        var transcript: [String] = []
        for message in older.reversed() {
            let role = message.role == .user ? "User" : "Assistant"
            var text = message.generationText
            if text.count > 4_000 { text = String(text.prefix(4_000)) + "…" }
            let line = "\(role): \(text)"
            let tokens = TokenEstimate.tokens(in: line)
            if used + tokens > budget { break }
            transcript.append(line)
            used += tokens
        }
        lines.append(contentsOf: transcript.reversed())
        return [ChatTurn(role: .system, content: instruction),
                ChatTurn(role: .user, content: lines.joined(separator: "\n\n"))]
    }

    /// Without a model: the earlier summary plus each folded user request and the start of each reply.
    public static func extractiveSummary(older: [Message], previous: String?) -> String {
        var lines: [String] = []
        if let previous, !previous.isEmpty { lines.append(previous) }
        for message in older {
            let text = message.generationText.replacingOccurrences(of: "\n", with: " ")
            guard !text.isEmpty else { continue }
            let limit = message.role == .user ? 300 : 200
            let clipped = text.count > limit ? String(text.prefix(limit)) + "…" : text
            lines.append((message.role == .user ? "- 用户：" : "  助手：") + clipped)
        }
        return lines.joined(separator: "\n")
    }
}
