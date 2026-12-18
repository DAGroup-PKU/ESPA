// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation
import Observation
import XCTest
@testable import AppUI

final class InterfaceLanguageTests: XCTestCase {
    func testLanguageChangesAreObservedAndPersistWithoutChangingInsertedText() throws {
        let suite = "espa.interface-language.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localization = InterfaceLocalization(defaults: defaults)
        let name = "中文模型 {1}"
        let phrase: InterfacePhrase = "给 \(name) 发消息…"

        XCTAssertEqual(localization.language, .chinese)
        let changed = expectation(description: "Language changes invalidate interface text")
        withObservationTracking {
            XCTAssertEqual(localization.resolve(phrase), "给 中文模型 {1} 发消息…")
        } onChange: {
            changed.fulfill()
        }

        localization.language = .english
        wait(for: [changed], timeout: 1)
        XCTAssertEqual(InterfaceLocalization(defaults: defaults).resolve(phrase), "Message 中文模型 {1}…")

        localization.language = .chinese
        XCTAssertEqual(localization.resolve(phrase), "给 中文模型 {1} 发消息…")
    }
}
