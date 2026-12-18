// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation
import Testing
@testable import MobileLLMUI

struct NativeChatNavigationHistoryTests {
    @Test func replayPreservesForwardHistoryUntilAConversationIsOpened() {
        let first = UUID(), second = UUID(), third = UUID()
        var history = NativeChatNavigationHistory()
        history.record(first)
        history.record(second)

        #expect(history.move(.back, from: second, available: { _ in true }) == first)
        history.record(first) // The active selection observer runs after replay too.
        #expect(history.canMove(.forward, from: first, available: { _ in true }))
        #expect(history.move(.forward, from: first, available: { _ in true }) == second)
        #expect(history.move(.back, from: second, available: { _ in true }) == first)

        history.record(third)
        #expect(!history.canMove(.forward, from: third, available: { _ in true }))
        #expect(history.move(.back, from: third, available: { _ in true }) == first)
        #expect(history.move(.forward, from: first, available: { _ in true }) == third)
    }

    @Test func skipsMissingAndDuplicateDestinations() {
        let first = UUID(), second = UUID(), third = UUID()
        let available: (UUID) -> Bool = { $0 != third }
        var history = NativeChatNavigationHistory()
        [first, second, third, second].forEach { history.record($0) }

        #expect(history.move(.back, from: second, available: available) == first)
        #expect(history.move(.forward, from: first, available: available) == second)
        #expect(!history.canMove(.forward, from: second, available: available))
    }
}
