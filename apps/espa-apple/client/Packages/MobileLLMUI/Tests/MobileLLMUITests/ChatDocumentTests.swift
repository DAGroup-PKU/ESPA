// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import CoreGraphics
import CoreText
import XCTest
@testable import MobileLLMUI

final class ChatDocumentTests: XCTestCase {
    func testWorkspaceDraftIncludesOnlySelectedTextAndStagedAttachmentSnapshots() {
        let pdf = ChatDocument(name: "report.pdf", text: "[Page 1]\nFixture text", pagesWithoutText: 1)
        let image = PendingImage(data: Data([0xff, 0xd8, 0xff, 0xd9]))
        let draft = NativeWorkbenchComposerDraft(text: "Check this draft.", documents: [pdf], images: [image])

        XCTAssertEqual(draft.text, "Check this draft.")
        XCTAssertEqual(draft.attachments.map(\.id), [pdf.id, image.id])
        XCTAssertEqual(draft.attachments.map(\.filename), ["report.pdf.txt", "聊天图片-1.jpg"])
        XCTAssertEqual(draft.attachments.map(\.mimeType), ["text/plain", "image/jpeg"])
        XCTAssertEqual(draft.attachments.map(\.data), [Data(pdf.text.utf8), image.data])
        XCTAssertNotEqual(draft, NativeWorkbenchComposerDraft(text: draft.text, documents: [pdf], images: [image]))
    }

    func testReadsTextAndRejectsOversizedOrEmptyFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let csv = folder.appendingPathComponent("收据.csv")
        try XCTUnwrap("编号,金额\nA03,123".data(using: .utf16)).write(to: csv)
        let document = try ChatDocument.read(csv)
        XCTAssertEqual(document.name, "收据.csv")
        XCTAssertEqual(document.text, "编号,金额\nA03,123")
        XCTAssertTrue(document.modelContext.contains("> A03,123"))

        try Data(repeating: 0x41, count: ChatDocument.maxContentBytes + 1).write(to: csv)
        XCTAssertThrowsError(try ChatDocument.read(csv)) {
            XCTAssertEqual($0 as? ChatDocument.ImportError, .textTooLarge)
        }
        try Data().write(to: csv)
        XCTAssertThrowsError(try ChatDocument.read(csv)) {
            XCTAssertEqual($0 as? ChatDocument.ImportError, .unreadable)
        }
    }

    func testPDFExtractsPageTextAndMarksPagesWithoutText() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: file) }
        var bounds = CGRect(x: 0, y: 0, width: 300, height: 160)
        let pdf = try XCTUnwrap(CGContext(file as CFURL, mediaBox: &bounds, nil))
        pdf.beginPDFPage(nil)
        pdf.textPosition = CGPoint(x: 24, y: 90)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Invoice total 731"))
        CTLineDraw(line, pdf)
        pdf.endPDFPage()
        pdf.beginPDFPage(nil)
        pdf.endPDFPage()
        pdf.closePDF()

        let document = try ChatDocument.read(file)
        XCTAssertEqual(document.pagesWithoutText, 1)
        XCTAssertEqual(document.text, "[Page 1]\nInvoice total 731")
    }
}
