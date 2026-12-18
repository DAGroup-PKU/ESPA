// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import XCTest
@testable import DAPACore

final class WhatsAppDraftTests: XCTestCase {
    func testDraftValidatesUTF8LimitsAndPreservesTheMessage() throws {
        let body = " 你好 + hello 🦊\n\tsecond line "
        let draft = try XCTUnwrap(WhatsAppDraft(recipient: " Réagan Wu ", message: body))
        XCTAssertEqual(draft.recipient, "Réagan Wu")
        XCTAssertEqual(draft.message, body)
        XCTAssertNil(WhatsAppDraft(recipient: "", message: body))
        XCTAssertNil(WhatsAppDraft(recipient: "Recipient\nName", message: body))
        XCTAssertNil(WhatsAppDraft(recipient: "Recipient", message: " \n"))
        XCTAssertNil(WhatsAppDraft(recipient: "Recipient", message: "bad\0message"))
        XCTAssertNotNil(WhatsAppDraft(recipient: String(repeating: "é", count: 80),
                                      message: String(repeating: "🦊", count: 1_000)))
        XCTAssertNil(WhatsAppDraft(recipient: String(repeating: "é", count: 81), message: body))
        XCTAssertNil(WhatsAppDraft(recipient: "Recipient", message: String(repeating: "🦊", count: 1_001)))
    }

    func testPhoneNumberRequiresAnExplicitInternationalPrefixAndNoExtensions() {
        XCTAssertEqual(WhatsAppDraft.internationalNumber(" +1 (202) 555-0123 "), "+12025550123")
        XCTAssertEqual(WhatsAppDraft.internationalNumber("+86\u{00a0}138.0000.0000"), "+8613800000000")
        for rejected in ["2025550123", "008613800000000", "+0 1202 555 0123",
                         "+1 202 555 0123 ext. 9", "+44 ( 0 ) 20 7946 0958", "+(1 202 555 0123",
                         "+1 () 202 555 0123", "+1 202 555 0123\n", "+1234567890123456", "+１２３"] {
            XCTAssertNil(WhatsAppDraft.internationalNumber(rejected), rejected)
        }
    }

    func testURLHasAConstantDestinationAndEncodesTheEntireMessage() throws {
        let body = "你好 🦊 + & # ? % /\nline"
        let draft = try XCTUnwrap(WhatsAppDraft(recipient: "Fixture Recipient", message: body))
        let url = try XCTUnwrap(draft.link(to: "+1 (202) 555-0123"))
        let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.scheme, "https")
        XCTAssertEqual(parts.host, "wa.me")
        XCTAssertEqual(parts.path, "/12025550123")
        XCTAssertEqual(parts.queryItems, [URLQueryItem(name: "text", value: body)])
        XCTAssertNil(parts.fragment)
        XCTAssertTrue(url.absoluteString.contains("%2B"))
        XCTAssertNil(draft.link(to: "+12025550123?text=injected"))
    }

    func testNameMatchingNormalizesCaseDiacriticsAndOrderSeparators() {
        XCTAssertEqual(WhatsAppDraft.contactNameKey(" Wú,\u{00a0}RÉAGAN "), "wu reagan")
        XCTAssertNotEqual(WhatsAppDraft.contactNameKey("Reagan Wu"), WhatsAppDraft.contactNameKey("Rea Gan Wu"))
    }

    func testShortcutLinkEncodesTheConfiguredActionAndLocalInput() throws {
        let message = " hello + / # & %\n你好 🦊 "
        let draft = try XCTUnwrap(WhatsAppDraft(recipient: "Fixture Recipient", message: message))
        let nonce = UUID()
        let name = WhatsAppDraft.newShortcutName()
        let url = try XCTUnwrap(draft.shortcutLink(to: "+1 (202) 555-0123", name: name, nonce: nonce))
        let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let parameters = try XCTUnwrap(parts.queryItems)
        XCTAssertEqual(parts.scheme, "shortcuts")
        XCTAssertEqual(parts.host, "x-callback-url")
        XCTAssertEqual(parts.path, "/run-shortcut")
        XCTAssertEqual(parameters.first(where: { $0.name == "name" })?.value, name)
        XCTAssertEqual(parameters.first(where: { $0.name == "input" })?.value, "text")
        let text = try XCTUnwrap(parameters.first(where: { $0.name == "text" })?.value)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(text.utf8)), [
            "recipient": "+12025550123", "message": message,
        ])
        let outcomes: [WhatsAppShortcutCallback.Outcome] = [.success, .cancel, .error]
        for outcome in outcomes {
            let address = try XCTUnwrap(parameters.first(where: { $0.name == "x-" + outcome.rawValue })?.value)
            let output = outcome == .success ? "&result=" + WhatsAppShortcutCallback.completionMarker : ""
            let callback = try XCTUnwrap(WhatsAppShortcutCallback(url: XCTUnwrap(URL(string: address + output))))
            XCTAssertEqual(callback.nonce, nonce)
            XCTAssertEqual(callback.outcome, outcome)
            XCTAssertEqual(URLComponents(string: address)?.queryItems, [URLQueryItem(name: "nonce", value: nonce.uuidString)])
        }
        XCTAssertNil(draft.shortcutLink(to: "+12025550123", name: "DAPA WhatsApp", nonce: nonce))
        XCTAssertNil(WhatsAppDraft.validatedShortcutName("DAPA WhatsApp bogus-uuid"))
        XCTAssertEqual(WhatsAppDraft.validatedShortcutName(name), name)
    }

    func testShortcutCallbacksRequireTheReservedRouteAndOneCurrentNonce() throws {
        let nonce = UUID()
        let prefix = "dapa://whatsapp-shortcut"
        let success = try XCTUnwrap(URL(string: "\(prefix)/success?nonce=\(nonce.uuidString)&result=\(WhatsAppShortcutCallback.completionMarker)"))
        let error = try XCTUnwrap(URL(string: "\(prefix)/error?nonce=\(nonce.uuidString)&errorMessage=not-retained"))
        let decoded = try XCTUnwrap(WhatsAppShortcutCallback(url: success))
        var run = WhatsAppShortcutRun(nonce: nonce)
        var otherRun = WhatsAppShortcutRun()
        XCTAssertFalse(otherRun.accept(decoded))
        XCTAssertNil(otherRun.outcome)
        XCTAssertTrue(run.accept(decoded))
        XCTAssertEqual(run.outcome, .success)
        XCTAssertFalse(run.accept(decoded))
        XCTAssertFalse(run.accept(try XCTUnwrap(WhatsAppShortcutCallback(url: error))))
        XCTAssertEqual(run.outcome, .success)
        for missingMarker in ["", "&result=not-retained",
                              "&result=\(WhatsAppShortcutCallback.completionMarker)&result=duplicate"] {
            let address = try XCTUnwrap(URL(string: "\(prefix)/success?nonce=\(nonce.uuidString)\(missingMarker)"))
            XCTAssertEqual(WhatsAppShortcutCallback(url: address)?.outcome, .unconfirmed)
        }
        for rejected in ["\(prefix)/success", "\(prefix)/other?nonce=\(nonce.uuidString)",
                         "\(prefix)/success?nonce=\(nonce.uuidString)&nonce=\(nonce.uuidString)",
                         "\(prefix)/%73uccess?nonce=\(nonce.uuidString)",
                         "dapa://whatsapp-shortcut:443/success?nonce=\(nonce.uuidString)",
                         "https://whatsapp-shortcut/success?nonce=\(nonce.uuidString)"] {
            XCTAssertNil(WhatsAppShortcutCallback(url: try XCTUnwrap(URL(string: rejected))), rejected)
        }
        XCTAssertFalse(WhatsAppShortcutCallback.isCallbackURL(try XCTUnwrap(URL(string: "dapa://workspace/v1"))))
    }

    func testEndingWaitingPreservesALateReceiptForTheSameRun() throws {
        var run = WhatsAppShortcutRun()
        XCTAssertTrue(run.isWaitingForResult)
        XCTAssertFalse(run.requiresSendCheck)

        run.endWaiting()
        XCTAssertFalse(run.isWaitingForResult)
        XCTAssertTrue(run.requiresSendCheck)
        XCTAssertNil(run.outcome)

        let completion = "&result=" + WhatsAppShortcutCallback.completionMarker
        let unrelated = try callback(nonce: UUID(), route: "success", suffix: completion)
        XCTAssertFalse(run.accept(unrelated))
        XCTAssertTrue(run.requiresSendCheck)

        let late = try callback(nonce: run.nonce, route: "success", suffix: completion)
        XCTAssertTrue(run.accept(late))
        XCTAssertEqual(run.outcome, .success)
        XCTAssertFalse(run.requiresSendCheck)
        XCTAssertFalse(run.isWaitingForResult)
        XCTAssertFalse(run.accept(late))
    }

    func testIncompleteShortcutOutcomesRequireCheckingWhetherTheMessageWasSent() throws {
        let answers: [(String, WhatsAppShortcutCallback.Outcome)] = [
            ("cancel", .cancel), ("error", .error), ("success", .unconfirmed),
        ]
        for (route, outcome) in answers {
            var run = WhatsAppShortcutRun()
            let incomplete = try callback(nonce: run.nonce, route: route)
            XCTAssertTrue(run.accept(incomplete))
            XCTAssertEqual(run.outcome, outcome)
            XCTAssertFalse(run.isWaitingForResult)
            XCTAssertTrue(run.requiresSendCheck)
            XCTAssertFalse(run.accept(incomplete))
        }
    }

    private func callback(nonce: UUID, route: String, suffix: String = "") throws -> WhatsAppShortcutCallback {
        let address = "dapa://whatsapp-shortcut/\(route)?nonce=\(nonce.uuidString)\(suffix)"
        return try XCTUnwrap(WhatsAppShortcutCallback(url: XCTUnwrap(URL(string: address))))
    }
}
