// SPDX-License-Identifier: MIT
import XCTest
@testable import MobileLLMUI

final class ChatCitationTests: XCTestCase {
    private let page = NativeWebCitation(url: "https://docs.example/intro", kind: "page")
    private let snippet = NativeWebCitation(url: "https://article.example/one", kind: "snippet")

    private func response() -> Message {
        var message = Message(role: .assistant, answer: "合成回答")
        var record = ChatTransferRecord(id: message.id)
        record.state = .completed
        record.executedOn = .mac
        for (operation, host) in [("web_fetch", "docs.example"), ("web_search", "article.example")] {
            var step = ChatTransferRecord.Step(name: operation, status: "done")
            step.callID = operation
            step.webProgress = NativeWebProgress(version: 1, sourceSites: [host], transfers: 1)
            record.steps.append(step)
        }
        message.transfer = record
        return message
    }

    func testOnlyReceiptedPublicLinksOfCorrectKindAppearOnce() {
        var message = response()
        let invalid = ["file:///tmp/example", "javascript:alert(1)", "https://127.0.0.1/test",
                       "https://user@docs.example/", "https://docs.example:8090/",
                       "https://docs.example/one\n", "https://evil.example/", "https://article.example/two"]
        message.webCitations = [page, snippet, page] + invalid.map { .init(url: $0, kind: "page") }
        XCTAssertEqual(message.visibleWebCitations, [page, snippet])
        message.transfer?.steps[0].status = "failed"
        XCTAssertEqual(message.visibleWebCitations, [snippet])
        message.transfer?.state = .interrupted
        XCTAssertTrue(message.visibleWebCitations.isEmpty)
        message.transfer = response().transfer
        XCTAssertTrue(message.visibleWebCitations.isEmpty)
    }

    func testCitationDetailsStayOnTheCorrectParagraphAfterRestore() throws {
        var message = response()
        message.answer = "综合两页得出的结论。\n\n第二页的限制条件。"
        let details: [NativeWebCitation.Detail] = [
            .init(paragraphs: [0], title: "概览", excerpt: "第一篇资料", icon: nil),
            .init(paragraphs: [0, 1], title: "限制", excerpt: "第二篇资料", icon: nil),
        ]
        message.webCitations = NativeWebCitation.attaching(details, to: [page, snippet])
        let saved = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(message))
        let groups = try XCTUnwrap(NativeWebCitation.grouped(saved.visibleWebCitations, answer: saved.answer))
        XCTAssertEqual(groups.map(\.text), ["综合两页得出的结论。", "第二页的限制条件。"])
        XCTAssertEqual(groups[0].sources.map(\.url), [page.url, snippet.url])
        XCTAssertEqual(groups[1].sources.map(\.url), [snippet.url])
        XCTAssertEqual(groups[1].sources.first?.detail?.title, "限制")
        XCTAssertFalse(saved.answer.contains("https://"))
        message.transfer?.steps[0].status = "failed"
        XCTAssertEqual(message.visibleWebCitations, [snippet])
    }

    func testInvalidLayoutsFallBackToVerifiedFooterWithoutAnyNetwork() {
        var message = response()
        for indices in [[-1], [1], [0, 0], []] {
            let candidate = NativeWebCitation.Detail(paragraphs: indices, title: nil, excerpt: nil, icon: nil)
            message.webCitations = NativeWebCitation.attaching([candidate], to: [page])
            XCTAssertEqual(message.visibleWebCitations, [page])
            XCTAssertNil(NativeWebCitation.grouped(message.visibleWebCitations, answer: message.answer))
        }
        let malformed = NativeWebCitation.Detail(paragraphs: [0], title: "a\nb", excerpt: nil, icon: nil)
        message.webCitations = NativeWebCitation.attaching([malformed], to: [page])
        XCTAssertEqual(message.visibleWebCitations, [page])
        XCTAssertEqual(NativeWebCitation.attaching([], to: [page]), [page])
        XCTAssertEqual(NativeWebCitation.attaching([malformed], to: nil), nil)
    }

    func testLegacyMessagesKeepTextAndCannotForgeIcons() throws {
        var message = response()
        message.answer = "旧回答（来源 1）\n\n来源 1  " + page.url
        let saved = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(message))
        XCTAssertEqual(saved.answer, message.answer)
        XCTAssertTrue(saved.visibleWebCitations.isEmpty)
    }
}
