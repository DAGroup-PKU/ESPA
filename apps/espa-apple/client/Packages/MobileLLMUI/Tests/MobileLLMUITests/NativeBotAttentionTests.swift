// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import XCTest
@testable import MobileLLMUI

@MainActor
final class NativeBotAttentionTests: XCTestCase {
    func testPersistenceWakeAndReadAreScopedByWorkspace() throws {
        let suite = "native-bot-attention-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1000)
        let wake = now.addingTimeInterval(60)
        let store = NativeBotAttentionStore(defaults: defaults)
        store.setUnread(true, workspaceID: "first", botID: "bot")
        store.setSnoozed(until: wake, workspaceID: "first", botID: "bot")
        store.setSnoozed(until: now.addingTimeInterval(10), workspaceID: "first", botID: "archived")
        store.setSnoozed(until: now.addingTimeInterval(20), workspaceID: "second", botID: "bot")

        let reopened = NativeBotAttentionStore(defaults: defaults)
        XCTAssertTrue(reopened.status(workspaceID: "first", botID: "bot").unread)
        XCTAssertFalse(reopened.status(workspaceID: "second", botID: "bot").unread)
        XCTAssertEqual(reopened.nextWake(workspaceID: "first", botIDs: ["bot"], after: now), wake)
        reopened.viewed(workspaceID: "first", botID: "bot", at: now)
        XCTAssertEqual(reopened.status(workspaceID: "first", botID: "bot"), .init(snoozedUntil: wake))
        XCTAssertNil(reopened.nextWake(workspaceID: "first", botIDs: ["bot"], after: wake))
        XCTAssertTrue(reopened.status(workspaceID: "first", botID: "bot").hasWoken(at: wake))
        reopened.viewed(workspaceID: "first", botID: "bot", at: wake)
        XCTAssertEqual(reopened.status(workspaceID: "first", botID: "bot"), .init())
        XCTAssertNotNil(reopened.status(workspaceID: "second", botID: "bot").snoozedUntil)

        reopened.reset()
        XCTAssertEqual(NativeBotAttentionStore(defaults: defaults).status(workspaceID: "second", botID: "bot"), .init())
    }

    func testPresetsUseElapsedHoursAndLocalMorningAcrossDaylightSaving() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        func localDate(_ day: Int, hour: Int) throws -> Date {
            try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: day, hour: hour)))
        }
        let saturday = try localDate(7, hour: 12)
        let monday = try localDate(9, hour: 9)
        XCTAssertEqual(NativeBotSnoozePreset.hour.wakeTime(from: saturday, calendar: calendar), saturday + 3600)
        XCTAssertEqual(NativeBotSnoozePreset.threeHours.wakeTime(from: saturday, calendar: calendar), saturday + 10800)
        XCTAssertEqual(NativeBotSnoozePreset.tomorrow.wakeTime(from: saturday, calendar: calendar), try localDate(8, hour: 9))
        XCTAssertEqual(NativeBotSnoozePreset.nextWeek.wakeTime(from: saturday, calendar: calendar), monday)
        XCTAssertEqual(NativeBotSnoozePreset.nextWeek.wakeTime(from: monday, calendar: calendar), try localDate(16, hour: 9))
    }

    func testReadAndDeleteAffectOnlyTheCorrespondingSavedConversation() throws {
        let suite = "native-bot-unread-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = NativeChatMessageLocation(conversationID: UUID(), messageID: UUID())
        let second = NativeChatMessageLocation(conversationID: UUID(), messageID: UUID())
        let store = NativeBotAttentionStore(defaults: defaults)
        store.markUnread(first, workspaceID: "space", botID: "bot")
        store.markUnread(second, workspaceID: "space", botID: "bot")
        store.markUnread(first, workspaceID: "other", botID: "bot")

        let reopened = NativeBotAttentionStore(defaults: defaults)
        XCTAssertEqual(reopened.status(workspaceID: "space", botID: "bot").unreadMessages,
                       [first.conversationID: first.messageID, second.conversationID: second.messageID])
        reopened.viewed(workspaceID: "space", botID: "bot", conversationID: first.conversationID)
        XCTAssertTrue(reopened.status(workspaceID: "space", botID: "bot").unread)
        XCTAssertEqual(reopened.status(workspaceID: "space", botID: "bot").unreadMessages,
                       [second.conversationID: second.messageID])
        reopened.discardUnread(conversationID: second.conversationID, workspaceID: "space", botID: "bot")
        XCTAssertEqual(reopened.status(workspaceID: "space", botID: "bot"), .init())
        XCTAssertEqual(reopened.status(workspaceID: "other", botID: "bot").unreadMessages,
                       [first.conversationID: first.messageID])
    }

    func testReplyPreferencesHaveTheirOwnWorkspaceAndSurviveClearingHistory() throws {
        let suite = "native-bot-feedback-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = NativeBotAttentionStore(defaults: defaults)
        let preferences = NativeBotReplyPreferences(notifyOnFinish: true, autoSpeak: true, voiceID: "voice")
        store.setReplyPreferences(preferences, workspaceID: "one", botID: "bot")
        store.setUnread(true, workspaceID: "one", botID: "bot")
        store.setSnoozed(until: Date().addingTimeInterval(60), workspaceID: "one", botID: "bot")
        let reopened = NativeBotAttentionStore(defaults: defaults)
        XCTAssertEqual(reopened.status(workspaceID: "one", botID: "bot").replyPreferences, preferences)
        XCTAssertNil(reopened.status(workspaceID: "two", botID: "bot").replyPreferences)
        XCTAssertNil(reopened.status(workspaceID: "one", botID: "other").replyPreferences)
        reopened.reset(keepingReplyPreferences: true)
        XCTAssertEqual(NativeBotAttentionStore(defaults: defaults).status(workspaceID: "one", botID: "bot"),
                       .init(replyPreferences: preferences))
        reopened.reset()
        XCTAssertEqual(NativeBotAttentionStore(defaults: defaults).status(workspaceID: "one", botID: "bot"), .init())
    }

    nonisolated func testSpeechUsesVisibleProseAndSkipsCodeFences() {
        let markdown = """
        ## 进度

        **已完成**。参考[记录](https://example.test/private-path)。

        ```bash
        implementation detail
        ```

        - 收据
        - 附件
        """
        XCTAssertEqual(BotReplySpeech.speechText(markdown), "进度\n\n已完成。参考记录。\n\n收据\n附件")
        XCTAssertTrue(BotReplySpeech.speechText("```swift\nlet value = 1\n```").isEmpty)
    }
}
