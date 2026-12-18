// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation
import XCTest
@testable import MobileLLMUI

final class NativeChatActivityTests: XCTestCase {
    func testGroupsByActionAndKeepsUnreadAndSnoozeWithinTheCorrectBotScope() {
        let now = Date()
        let waiting = thread("Waiting", reply: "Paused in the existing chat", at: now)
        let running = thread("Working", reply: "", at: now, transfer: .generating)
        let unread = thread("Unread", reply: "A committed answer", at: now, botID: "reply-bot")
        let snoozed = thread("Snoozed", reply: "An invisible answer", at: now, workspaceID: "other")
        let old = thread("Old", reply: "A cached incomplete transfer", at: now, workspaceID: "third", transfer: .generating)
        let replyID = unread.messages[1].id
        let snapshot = NativeChatActivity.Snapshot(
            conversations: [old, snoozed, running, unread, waiting], workspaceID: "current",
            bots: [.init(id: "bot", name: "Current Bot")], attention: [
                "other": ["bot": .init(snoozedUntil: now.addingTimeInterval(60))],
                "current": ["reply-bot": .init(unread: true, unreadMessages: [unread.id: replyID])]
            ], activeMessageID: running.messages[1].id, agentRuns: [
                waiting.id: .init(messageID: waiting.messages[1].id, state: .waitingForApproval, updatedAt: now)
            ]
        )

        let rows = snapshot.rows(matching: .init(), now: now)
        XCTAssertEqual(rows.map(\.conversationID), [waiting.id, running.id, unread.id, old.id])
        XCTAssertEqual(rows.map(\.status), [.approval, .working, .unread, .interrupted])
        XCTAssertEqual(rows.map(\.section), [.attention, .working, .unread, .recent])
        XCTAssertEqual(rows[2].messageID, replyID)
        XCTAssertEqual(rows[0].botName, "Current Bot")
        XCTAssertNil(rows[3].bot)
        XCTAssertEqual(rows[3].botName, "Archived display name")
        XCTAssertTrue(snapshot.rows(matching: .init(), now: now.addingTimeInterval(61)).contains { $0.id == snoozed.id })
    }

    func testFindsEarlierActivityByPromptAndDateAndRoutesToThatReply() {
        let now = Date()
        let older = now.addingTimeInterval(-5 * 86_400)
        var conversation = thread("One conversation", prompt: "Trade confirmation", reply: "Original response", at: older)
        let earlierReply = conversation.messages[1].id
        let later = thread("Same conversation", prompt: "Receipt follow-up", reply: "Latest response", at: now)
        conversation.messages.append(contentsOf: later.messages)
        let snapshot = NativeChatActivity.Snapshot(conversations: [conversation], workspaceID: nil, bots: [], attention: [:],
                                                   activeMessageID: nil, agentRuns: [:])

        XCTAssertEqual(snapshot.rows(matching: .init(), now: now).first?.messageID, later.messages[1].id)
        let query = NativeChatActivity.Filter(query: "trade", status: .completed, days: 7)
        let filtered = snapshot.rows(matching: query, now: now)
        XCTAssertEqual(filtered.map(\.messageID), [earlierReply])
        XCTAssertEqual(filtered.map(\.preview), ["Trade confirmation"])
        XCTAssertTrue(snapshot.rows(matching: .init(query: "trade", days: 1), now: now).isEmpty)
        XCTAssertTrue(snapshot.rows(matching: .init(query: "trade", status: .failed), now: now).isEmpty)
    }

    private func thread(_ title: String, prompt: String = "A visible request", reply: String,
                        at date: Date, workspaceID: String = "current", botID: String = "bot",
                        transfer: ChatTransferRecord.State? = nil) -> Conversation {
        let request = Message(role: .user, createdAt: date, answer: prompt)
        var response = Message(role: .assistant, createdAt: date, answer: reply, parentID: request.id)
        if let transfer {
            var receipt = ChatTransferRecord(id: response.id)
            receipt.state = transfer
            receipt.updatedAt = date
            response.transfer = receipt
        }
        var conversation = Conversation(title: title, createdAt: date, updatedAt: date, modelID: "", variantID: "",
            messages: [request, response])
        conversation.hostWorkspaceID = workspaceID
        conversation.botID = botID
        conversation.botName = "Archived display name"
        return conversation
    }
}
