// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import Testing
@testable import MobileLLMUI

struct NativeChatSearchTests {
    @Test func findsConversationAndExactMessageWithoutSearchingHiddenText() throws {
        let older = Message(role: .user, answer: String(repeating: "开头 ", count: 35) + "Café 资料\n下一行")
        let live = Message(role: .assistant, answer: "cafe live")
        let hidden = Message(role: .system, answer: "cafe system")
        let reply = Message(role: .assistant, answer: "已收到", reasoning: "cafe reasoning")
        let chat = Conversation(title: "Café 策划", modelID: "", variantID: "",
                                messages: [hidden, older, reply, live], projectTags: ["工作"])
        let otherChat = Conversation(title: "Café elsewhere", modelID: "", variantID: "", messages: [older])

        let results = NativeChatSearchResults.find(in: [chat, otherChat],
            term: NativeChatSearchResults.term(from: "  cafe\n"), project: "工作", liveMessageID: live.id)
        #expect(results.conversationIDs == [chat.id])
        let hit = try #require(results.messages.first)
        #expect(results.messages.count == 1)
        #expect(hit.location == NativeChatMessageLocation(conversationID: chat.id, messageID: older.id))
        #expect(hit.snippet.hasPrefix("…"))
        #expect(hit.snippet.contains("Café 资料 下一行"))
    }

    @Test func keepsNewestMessagesWhenMatchesExceedResultLimit() {
        let old = Date(timeIntervalSince1970: 1)
        let messages = (0..<65).map {
            Message(role: .user, createdAt: old.addingTimeInterval(Double($0)), answer: "marker")
        }
        let chat = Conversation(modelID: "", variantID: "", messages: messages)
        let results = NativeChatSearchResults.find(in: [chat], term: "marker", project: nil, liveMessageID: nil)
        #expect(results.messages.map(\.id) == Array(messages.suffix(60).reversed().map(\.id)))
    }
}
