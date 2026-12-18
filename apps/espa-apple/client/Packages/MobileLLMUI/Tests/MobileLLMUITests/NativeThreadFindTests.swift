// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation
import Testing
@testable import MobileLLMUI

struct NativeThreadFindTests {
    @Test func findsEveryOccurrenceInRenderedMessageOrder() throws {
        let first = Message(role: .user, answer: "🧪 Café cafe")
        let assistant = Message(role: .assistant, answer: """
        # Café heading

        Drink **café** today. [Read more](https://fixture.invalid/cafe)

        - Café list

        | Drink | Notes |
        |-------|-------|
        | Café  | Yes   |

        ```text
        Café code
        ```
        """)
        let found = NativeThreadFindResults.find(in: [first, assistant], term: "cafe", liveMessageID: nil)
        try #require(found.ordered.count == 7)
        #expect(found.ordered.map(\.messageID) == [first.id, first.id] + Array(repeating: assistant.id, count: 5))
        #expect(found.ordered.prefix(2).map(\.range) == [3..<7, 8..<12])
        #expect(found.ordered.dropFirst(2).compactMap { $0.fragment?.block } == [0, 1, 2, 3, 4])
        #expect(found.ordered[5].fragment?.row == 1)
        #expect(found.ordered[6].blockAnchor == NativeFindBlockAnchor(messageID: assistant.id, block: 4))
    }

    @Test func preservesInlineFormattingAndIgnoresHiddenContext() throws {
        let system = Message(role: .system, answer: "Match hidden system")
        let assistant = Message(role: .assistant, answer: "Match **this** and [open](https://fixture.invalid/match)",
                                reasoning: "Match hidden reasoning")
        let live = Message(role: .assistant, answer: "Match still streaming")
        let found = NativeThreadFindResults.find(in: [system, assistant, live], term: "match this", liveMessageID: live.id)
        let selected = try #require(found.ordered.first)
        #expect(found.ordered.count == 1)
        let fragments = try #require(found.byMessage[assistant.id])
        let paint = NativeFindMarks(fragments: fragments, selected: selected)
        let raw = MarkdownInline.attributed(assistant.answer)
        let painted = paint.apply(to: raw, fragment: selected.fragment)
        #expect(String(raw.characters) == String(painted.characters))
        #expect(painted.runs.contains { $0.link == URL(string: "https://fixture.invalid/match") })
        #expect(painted.runs.contains { $0.backgroundColor != nil })

        let all = NativeThreadFindResults.find(in: [system, assistant, live], term: "match", liveMessageID: live.id)
        #expect(all.ordered.map(\.messageID) == [assistant.id])
    }
}
