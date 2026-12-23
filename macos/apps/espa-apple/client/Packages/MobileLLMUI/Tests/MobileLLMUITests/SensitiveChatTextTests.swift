// SPDX-License-Identifier: MIT

import SwiftUI
import AgentContracts
#if os(macOS)
import AppKit
import LLMCore
#endif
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

    func testDraftInspectsAttachmentsAndQuoteSeparatelyAndRecordsGaps() {
        let owner = ChatAttachmentTarget(conversationID: UUID(), eraseEpoch: 1)
        let docs = [
            ChatDocument(name: "first@example.test", text: "public", pagesWithoutText: 2),
            ChatDocument(name: "next.md", text: "second@example.test")
        ]
        let input = PrivacyPreviewInput(draft: "密码：", quote: "432987", documents: docs, images: 2, owner: owner)
        let result = input.inspect()
        XCTAssertEqual(result.scans.map(\.source), [.draft, .quote, .attachmentName, .attachmentText, .attachmentName, .attachmentText])
        XCTAssertEqual(result.scans.filter { !$0.hits.isEmpty }.map(\.field), [2, 5])
        XCTAssertEqual(result.summary.categories, ["email": 2])
        XCTAssertEqual(result.summary.count, 2)
        XCTAssertEqual(result.summary.unchecked, 4)
        XCTAssertEqual(result.summary.coverage, .partial)
        let notice = PrivacySummaryLabel.description(result.summary)
        XCTAssertFalse(notice.contains("example.test"))
        XCTAssertFalse(notice.contains("next.md"))
        XCTAssertTrue(notice.contains("2"))
        XCTAssertTrue(notice.contains("4"))
        XCTAssertNotEqual(PrivacySummaryLabel.description(nil), PrivacySummaryLabel.description(.missing(.image)))
    }

    func testPreviewBudgetRemainsByteBasedAndDoesNotSplitScalar() {
        let limit = PrivacyPreviewInput.byteLimit
        let input = PrivacyPreviewInput([(.draft, String(repeating: " ", count: limit - 2) + "🧪"),
                                         (.quote, "tail@example.test")])
        let result = input.inspect()
        XCTAssertEqual(result.scans.map(\.coverage), [.partial, .unchecked])
        XCTAssertEqual(result.summary.unchecked, 2)
        XCTAssertTrue(result.needsNotice)
        XCTAssertEqual(result.summary.count, 0)
        let checked = PrivacyPreviewInput([(.draft, "plain")]).inspect()
        XCTAssertFalse(checked.needsNotice)
        XCTAssertNotEqual(PrivacySummaryLabel.description(checked.summary), PrivacySummaryLabel.description(result.summary))
    }

    func testPreviewIdentityTracksConversationAndOriginalUnicodeSpelling() async {
        let owner = ChatAttachmentTarget(conversationID: UUID(), eraseEpoch: 0)
        let before = PrivacyPreviewInput([(.draft, "é alice@example.test")], owner: owner)
        let edited = PrivacyPreviewInput([(.draft, "e\u{301} alice@example.test")], owner: owner)
        XCTAssertEqual(before.fields.first?.text, edited.fields.first?.text)
        XCTAssertNotEqual(before, edited)
        XCTAssertNotEqual(before, PrivacyPreviewInput([(.draft, "é alice@example.test")],
                                                       owner: ChatAttachmentTarget(conversationID: UUID(), eraseEpoch: 0)))
        XCTAssertEqual(before.inspect().scans.first?.hits.first?.start, 2)
        XCTAssertEqual(edited.inspect().scans.first?.hits.first?.start, 3)
        let pending = Task { await before.debounced() }
        pending.cancel()
        let stale = await pending.value
        XCTAssertNil(stale)
    }

    func testMonitorHidesCompleteValueAcrossPreviewCutAndKeepsOriginal() {
        let source = "🧪 e\u{301} alice@example.test"
        let hidden = TransferPreview.render(source, limit: 8, hideSensitive: true)
        XCTAssertFalse(String(hidden.characters).contains("ali"))
        XCTAssertTrue(String(hidden.characters).hasSuffix("…"))
        XCTAssertFalse(TransferPreview.canDisplay(source))
        let visible = TransferPreview.render(source, limit: 240, hideSensitive: false)
        XCTAssertTrue(String(visible.characters).hasPrefix(source))
        let value = "another@example.test"
        let overlapping = PrivacyPreviewInput([(.draft, "密码：" + value)]).inspect()
        XCTAssertEqual(overlapping.summary.count, 1)
        XCTAssertEqual(overlapping.summary.categories, ["credential": 1, "email": 1])
        XCTAssertFalse(PrivacySummaryLabel.description(overlapping.summary).contains(value))
    }

    func testWebsiteAndToolDetailsProtectTitlesAndPossiblyClippedValues() {
        let title = "A site title with title@example.test"
        XCTAssertFalse(TransferPreview.detail(title, hideSensitive: true).contains("title@"))
        XCTAssertEqual(TransferPreview.detail(title, hideSensitive: false), title)
        let query = String(repeating: "x ", count: 57) + "broken@example.test"
        XCTAssertFalse(TransferPreview.detail(query, hideSensitive: true).prefix(120).contains("broken"))
        for limit in [120, 140, 160, 400, 420, 600] {
            let fragment = String(repeating: "x", count: limit - 7) + " demo-a"
            XCTAssertFalse(TransferPreview.detail(fragment, hideSensitive: true, storedLimit: limit).contains("demo-a"))
            let content = TransferPreview.render(fragment, limit: limit, hideSensitive: true, storedLimit: limit)
            XCTAssertFalse(String(content.characters).contains("demo-a"))
        }
    }

    func testMonitorNeverRevealsSensitiveValuesWhileHidden() {
        for (label, value) in [
            ("锁屏口令 ", "Fake39#"),
            ("ＰＡＳＳＷＯＲＤ＝", "ＢＥＴＡ０４"),
            ("API key: ", "demo-key-only"),
            ("手机密码", "７３１９４６２８"),
            ("Authorization: Bearer ", "demo-token-only"),
            ("邮箱：", "user@example.test"),
            ("家庭住址为", "示例街道123号"),
            ("CVV：", "902"),
            ("银行帐号：", "7474747474"),
            ("联系 ", "+1 202 555 0106"),
            ("请加入 ", "https://example.test/invite/fake-only"),
        ] {
            let source = label + value
            let visible = String(TransferPreview.render(source, limit: 100, hideSensitive: false).characters)
            let hidden = String(TransferPreview.render(source, limit: 100, hideSensitive: true).characters)
            XCTAssertTrue(visible.contains(value), label)
            XCTAssertFalse(hidden.contains(value), label)
            XCTAssertFalse(TransferPreview.canDisplay(source), label)
        }
    }

    func testMarkdownPercentEscapedEmailHighlightsOnlyItsLabel() throws {
        let text = MarkdownInline.attributed("See [contact](https://example.test/?to=alice%40example.test) today")
        XCTAssertNotNil(try fragment("contact", in: text).underlineStyle)
        XCTAssertNil(try fragment("today", in: text).underlineStyle)
        XCTAssertEqual(String(text.characters), "See contact today")
    }

    #if os(macOS)
    @MainActor
    func testMacComposerCommitsCompositionThenHighlightsOnlyCurrentText() async throws {
        let suite = "mac-editor-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            try? FileManager.default.removeItem(at: base)
            defaults.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: defaults, keychain: nil, localOnly: true, unifiedSetup: true)
        let engine = MockLLMEngine()
        let models = ModelManager(engine: engine, downloadBase: base, downloader: { _, _, _, _ in XCTFail("Unexpected download") })
        let chat = ChatStore(engine: engine, store: ConversationStore(directory: base), settings: settings)
        let editor = Composer(chat: chat, models: models, settings: settings, thinkingCapable: false)
        func find(in root: NSView) -> NSTextView? {
            if let view = root as? NSTextView { return view }
            for child in root.subviews {
                if let view = find(in: child) { return view }
            }
            return nil
        }

        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 230),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: editor)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(find(in: host))
        let storage = try XCTUnwrap(view.textStorage)
        let marked = "拼音"
        view.setMarkedText(marked, selectedRange: NSRange(location: 2, length: 0),
                           replacementRange: NSRange(location: 0, length: 0))
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertEqual(view.string, marked)
        XCTAssertEqual(chat.draft, "")
        view.unmarkText()
        XCTAssertEqual(chat.draft, marked)

        let text = "🧪 e\u{301} 联系 live@example.test 和 info@example.test，验证码为 483761。"
        view.insertText(text, replacementRange: NSRange(location: 0, length: storage.length))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(chat.draft, text)
        let match = (text as NSString).range(of: "live@example.test")
        func highlighted(_ index: Int) -> Bool {
            guard index < storage.length else { return false }
            return storage.attribute(.underlineStyle, at: index, effectiveRange: nil) as? Int == NSUnderlineStyle.single.rawValue
        }
        for _ in 0..<100 where !highlighted(match.location) {
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(highlighted(match.location))
        XCTAssertFalse(highlighted(0))
        XCTAssertEqual(view.string, text)
        XCTAssertTrue(highlighted((text as NSString).range(of: "483761").location))
        XCTAssertFalse(highlighted((text as NSString).range(of: "验证码").location))
        view.insertText("clean", replacementRange: NSRange(location: 0, length: storage.length))
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertEqual(view.string, "clean")
        XCTAssertFalse(highlighted(0))
        XCTAssertEqual(chat.draft, "clean")
    }
    #endif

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
