// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import SwiftUI
import XCTest
@testable import MobileLLMUI

final class SensitiveChatTextTests: XCTestCase {
    func testSensitiveLinkLabelKeepsLinkAndExistingEmphasis() throws {
        let text = MarkdownInline.attributed("Before *[demo@example.test](https://example.test/keep)* after.")
        XCTAssertEqual(String(text.characters), "Before demo@example.test after.")

        let marked = try fragment("demo@example.test", in: text)
        XCTAssertEqual(marked.link, URL(string: "https://example.test/keep"))
        XCTAssertNotNil(marked.foregroundColor)
        XCTAssertNotNil(marked.underlineStyle)
        XCTAssertTrue(marked.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
        XCTAssertTrue(marked.inlinePresentationIntent?.contains(.emphasized) == true)
        XCTAssertNil(try fragment("Before", in: text).foregroundColor)
        XCTAssertNil(try fragment("after.", in: text).underlineStyle)
    }

    func testOnlyValueIsMarkedWithoutChangingExistingSearchHighlight() throws {
        var plain = AttributedString("🔎 API key: synthetic-value ▌")
        let visible = String(plain.characters)
        let value = try indices("synthetic-value", in: plain, visible: visible)
        plain[value].backgroundColor = .yellow

        let text = SensitiveChatText.highlight(plain, color: SensitiveChatText.onAccent,
                                                background: SensitiveChatText.onAccentBackground)
        XCTAssertEqual(String(text.characters), visible)
        XCTAssertEqual(text[value].backgroundColor, .yellow)
        XCTAssertNotNil(text[value].underlineStyle)
        XCTAssertNil(try fragment("API key:", in: text).underlineStyle)
        XCTAssertNil(try fragment("▌", in: text).underlineStyle)
    }

    func testSensitiveDestinationMarksOnlyLinkLabel() throws {
        let text = MarkdownInline.attributed("Start [Join the team](https://example.test/invite/fictional) today.")
        let marked = try fragment("Join the team", in: text)
        XCTAssertNotNil(marked.underlineStyle)
        XCTAssertTrue(marked.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
        XCTAssertEqual(marked.link, URL(string: "https://example.test/invite/fictional"))
        XCTAssertNil(try fragment("Start", in: text).foregroundColor)
        XCTAssertNil(try fragment("today.", in: text).foregroundColor)
    }

    func testUserAndMarkdownReplyHighlightPasswordButLeaveAdviceUnmarked() throws {
        let user = SensitiveChatText.highlight(AttributedString("请记住手机密码73194628"),
                                               color: SensitiveChatText.onAccent,
                                               background: SensitiveChatText.onAccentBackground)
        XCTAssertNotNil(try fragment("73194628", in: user).backgroundColor)
        XCTAssertNil(try fragment("手机密码", in: user).underlineStyle)

        let reply = MarkdownInline.attributed("您提到的“手机密码**73194628**”。密码是账户安全的一道防线。")
        XCTAssertNotNil(try fragment("73194628", in: reply).underlineStyle)
        XCTAssertNil(try fragment("账户安全的一道防线", in: reply).foregroundColor)
    }

    private func fragment(_ literal: String, in text: AttributedString) throws -> AttributedSubstring {
        try text[indices(literal, in: text, visible: String(text.characters))]
    }

    private func indices(_ literal: String, in text: AttributedString, visible: String) throws -> Range<AttributedString.Index> {
        let range = try XCTUnwrap(visible.range(of: literal))
        let start = try XCTUnwrap(AttributedString.Index(range.lowerBound, within: text))
        let end = try XCTUnwrap(AttributedString.Index(range.upperBound, within: text))
        return start..<end
    }
}
