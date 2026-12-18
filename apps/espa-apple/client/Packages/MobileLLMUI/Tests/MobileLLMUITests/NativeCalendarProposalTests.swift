// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import XCTest
@testable import MobileLLMUI

final class NativeCalendarProposalTests: XCTestCase {
    func testProposalCarriesExactInstantsAcrossTimeZones() throws {
        let proposal = try XCTUnwrap(NativeCalendarProposal(reply: reply()))
        XCTAssertEqual(proposal.title, "Synthetic review")
        XCTAssertEqual(proposal.start.ISO8601Format(), "2026-11-23T06:00:00Z")
        XCTAssertEqual(proposal.end.ISO8601Format(), "2026-11-23T07:30:00Z")
        XCTAssertEqual(proposal.notes, "Discuss decisions.")
    }

    func testIncompleteOrAmbiguousRepliesDoNotPrefillTime() {
        for start in ["2026-11-23T14:00:00", "2026-02-30T14:00:00Z", "2026-11-23T24:00:00Z",
                      "2026-11-23T06:00:30Z", "2026-11-23T14:00:00+99:00", "tomorrow 14:00"] {
            XCTAssertNil(NativeCalendarProposal(reply: reply(start: start)), start)
        }
        XCTAssertNil(NativeCalendarProposal(reply: reply(end: "2026-11-23T05:59:00Z")))
        XCTAssertNil(NativeCalendarProposal(reply: reply(end: "2026-11-23T06:00:00Z")))
        XCTAssertNil(NativeCalendarProposal(reply: "Meeting tomorrow at 14:00"))
        XCTAssertNil(NativeCalendarProposal(reply: reply() + "\n" + reply()))
        XCTAssertNil(NativeCalendarProposal(reply: reply().replacingOccurrences(of: "calendar-draft", with: "json")))
        XCTAssertNil(NativeCalendarProposal(reply: reply().replacingOccurrences(of: "\"notes\"", with: "\"attendees\"")))
    }

    func testCalendarCommandUsesTheLocalDayAndExtractsTitle() throws {
        let shanghai = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = shanghai
        let now = try Date("2026-11-22T08:00:00Z", strategy: .iso8601)
        let command = try XCTUnwrap(NativeCalendarCommand(text: "订一个后天下午两点的日程，某项目例会", now: now, calendar: calendar))
        XCTAssertEqual(command.title, "某项目例会")
        XCTAssertEqual(command.start?.ISO8601Format(), "2026-11-24T06:00:00Z")
        XCTAssertEqual(command.automaticDraft?.title, "某项目例会")
        XCTAssertEqual(command.automaticDraft?.start, command.start)
        XCTAssertEqual(command.automaticDraft?.end?.ISO8601Format(), "2026-11-24T07:00:00Z")
        let nextMorning = try XCTUnwrap(NativeCalendarCommand(text: "请帮我安排明天上午十点半的会议，设计评审", now: now, calendar: calendar))
        XCTAssertEqual(nextMorning.start?.ISO8601Format(), "2026-11-23T02:30:00Z")
        let beforeNoon = try XCTUnwrap(NativeCalendarCommand(text: "安排明天中午十一点的会议，设计评审", now: now, calendar: calendar))
        XCTAssertEqual(beforeNoon.automaticDraft?.start.ISO8601Format(), "2026-11-23T03:00:00Z")
    }

    func testOnlyUnambiguousSingleCalendarCommandsCanWriteWithoutReview() throws {
        for text in [
            "安排明天两点的会议，下午还是上午",
            "安排明天晚上十二点的会议，午夜待核对",
            "安排明天早上十二点的会议，正午待核对",
            "安排下周的日程，日期待定",
            "订一个后天下午两点的日程草稿，某项目例会",
            "订一个后天下午两点的日程，某项目例会，邀请小张",
            "订一个后天下午两点的日程，保存到 Google Calendar",
            "安排后天下午两点的日程，某项目例会并且通知团队",
            "安排后天下午两点的日程，某项目例会每周重复",
        ] {
            XCTAssertNil(try XCTUnwrap(NativeCalendarCommand(text: text)).automaticDraft, text)
        }
    }

    func testCalendarCommandDoesNotTreatQuestionsAndOnlineBookingsAsLocalEvents() throws {
        for text in ["为什么没有定会议？", "我说‘订一个后天下午两点的日程’", "订一个后天下午两点的腾讯会议，测试",
                     "安排明天14:00的Zoom会议，测试", "预订明天下午的会议室", "安排日程需要什么？"] {
            XCTAssertNil(NativeCalendarCommand(text: text), text)
        }
        for text in ["安排下周的日程，日期待定", "订一个后天晚上29点的日程，时间不合法",
                     "订一个后天14:00到14:20的日程，显式结束时间", "安排明天下午3点 UTC 的日程，时区待核对"] {
            XCTAssertNil(try XCTUnwrap(NativeCalendarCommand(text: text)).start, text)
        }
    }

    private func reply(start: String = "2026-11-23T14:00:00+08:00",
                       end: String = "2026-11-23T07:30:00Z") -> String {
        """
        ```calendar-draft
        {"title":"Synthetic review","start":"\(start)","end":"\(end)","notes":"Discuss decisions."}
        ```
        """
    }
}
