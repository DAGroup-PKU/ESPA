// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import XCTest
@testable import MobileLLMUI

final class AgentTopicIsolationTests: XCTestCase {
    func testServerRulesKeepFollowUps() {
        XCTAssertEqual(AgentTopicIsolation.quickRelation(previous: "搜一下 IANA", current: "好的"), true)
        XCTAssertEqual(AgentTopicIsolation.quickRelation(previous: "搜一下 IANA", current: "第三条详细说说"), true)
        XCTAssertEqual(AgentTopicIsolation.quickRelation(previous: "搜一下 IANA", current: "换成英文来源"), true)
        XCTAssertEqual(AgentTopicIsolation.quickRelation(previous: "find IANA", current: "do it again"), true)
        XCTAssertNil(AgentTopicIsolation.quickRelation(previous: "搜一下 IANA", current: "明天北京天气怎么样"))
    }

    func testUnrelatedRequestStartsClean() {
        XCTAssertFalse(AgentTopicIsolation.related(previous: "帮我查一下 Swift 6 迁移指南", current: "明天北京天气怎么样"))
        XCTAssertTrue(AgentTopicIsolation.related(previous: "帮我查一下 Swift 6 迁移指南", current: "Swift 6 的并发检查有哪些变化"))
        // Too short to judge: keep the context.
        XCTAssertTrue(AgentTopicIsolation.related(previous: "帮我查一下 Swift 6 迁移指南", current: "为何"))
    }

    func testHistoryDropsEarlierTurnsOnlyForANewRequest() {
        let first = Message(role: .user, answer: "帮我查一下 Swift 6 迁移指南")
        let reply = Message(role: .assistant, answer: "迁移指南在 swift.org。", parentID: first.id)
        let unrelated = Message(role: .user, answer: "明天北京天气怎么样")
        let messages = [first, reply, unrelated]
        XCTAssertEqual(AgentTopicIsolation.history(messages, userTurnID: unrelated.id).map(\.id), [unrelated.id])
        let followUp = Message(role: .user, answer: "上面那个指南的第二部分讲什么")
        XCTAssertEqual(AgentTopicIsolation.history([first, reply, followUp], userTurnID: followUp.id).count, 3)
        XCTAssertEqual(AgentTopicIsolation.history([first], userTurnID: first.id).map(\.id), [first.id])
    }

    func testFoundSourcesAnswerListsLinks() {
        let text = ChatStore.foundSourcesAnswer([(title: "IANA [官网]", url: "https://www.iana.org/"),
                                                 (title: "RFC 2606", url: "https://www.rfc-editor.org/rfc/rfc2606")])
        XCTAssertEqual(text, "模型没有完成回答。联网搜索已找到这些来源：\n1. [IANA （官网）](https://www.iana.org/)\n2. [RFC 2606](https://www.rfc-editor.org/rfc/rfc2606)")
    }
}
