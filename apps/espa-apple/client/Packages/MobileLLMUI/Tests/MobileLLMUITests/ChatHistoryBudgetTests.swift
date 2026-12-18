// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import XCTest
@testable import MobileLLMUI
@testable import LLMCore

/// History replay bounds for ordinary local chat: reply room is reserved, automatic context keeps a
/// working set instead of filling the KV window, and older long replies are excerpted, not dropped.
@MainActor
final class ChatHistoryBudgetTests: XCTestCase {
    func testAutomaticPhoneBudgetReservesReplyAndStaysBelowWindow() {
        XCTAssertEqual(ChatStore.historyBudget(window: 32_768, maxOutput: 2_048, automatic: true, phone: true), 6_144)
        XCTAssertEqual(ChatStore.historyBudget(window: 4_096, maxOutput: 1_024, automatic: true, phone: true), 3_072)
        XCTAssertEqual(ChatStore.historyBudget(window: 102_400, maxOutput: 4_096, automatic: true, phone: false), 24_576)
        // An explicit context setting gets the whole window minus the reply.
        XCTAssertEqual(ChatStore.historyBudget(window: 32_768, maxOutput: 2_048, automatic: false, phone: true), 30_720)
        // Unbounded output still leaves room; a reply can never claim more than half the window.
        XCTAssertEqual(ChatStore.historyBudget(window: 2_048, maxOutput: 0, automatic: true, phone: true), 1_024)
        XCTAssertEqual(ChatStore.historyBudget(window: 2_048, maxOutput: 8_000, automatic: true, phone: true), 1_024)
    }

    func testOlderLongRepliesAreExcerptedSoEarlierQuestionsSurvive() {
        let longReply = String(repeating: "论文标题与摘要 [链接](https://huggingface.co/papers/2611.00001) ", count: 100)
        var messages: [Message] = []
        for index in 0..<6 {
            let user = Message(role: .user, answer: "问题 \(index)")
            messages.append(user)
            messages.append(Message(role: .assistant, answer: longReply, parentID: user.id))
        }
        // Without excerpting, six verbatim replies overflow this budget and drop "问题 0".
        let turns = ChatStore.chatTurns(messages: messages, systemPrompt: nil, cap: 12_000)
        let verbatim = ChatStore.chatTurns(messages: messages, systemPrompt: nil, cap: 12_000,
                                           recentVerbatimTurns: .max)
        XCTAssertNotEqual(verbatim.first { $0.role == .user }?.content, "问题 0")
        let users = turns.filter { $0.role == .user }.map(\.content)
        XCTAssertEqual(users.first, "问题 0", "Excerpting older replies keeps the first question in the window")
        let assistants = turns.filter { $0.role == .assistant }
        // The two most recent replies stay verbatim; older ones are bounded and lose raw URLs.
        XCTAssertEqual(assistants.last?.content, longReply)
        XCTAssertEqual(assistants.dropLast().last?.content, longReply)
        let older = assistants.dropLast(2)
        XCTAssertFalse(older.isEmpty)
        for turn in older {
            XCTAssertLessThanOrEqual(turn.content.count, ChatStore.clippedHistoryCharacters + 12)
            XCTAssertFalse(turn.content.contains("https://"))
            XCTAssertTrue(turn.content.hasSuffix("［较早回复已截断］"))
        }
    }

    func testShortHistoryIsReplayedUnchanged() {
        let user = Message(role: .user, answer: "hugging face今天的daily paper")
        let reply = Message(role: .assistant, answer: "暂未查到今天的榜单。", parentID: user.id)
        let next = Message(role: .user, answer: "那就看一下 2026-11-30的")
        let turns = ChatStore.chatTurns(messages: [user, reply, next], systemPrompt: "sys", cap: 6_144)
        XCTAssertEqual(turns.map(\.content), ["sys", user.answer, reply.answer, next.answer])
    }
}
