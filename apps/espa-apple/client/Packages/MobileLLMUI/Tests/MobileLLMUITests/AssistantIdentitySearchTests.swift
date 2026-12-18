// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import XCTest
@testable import MobileLLMUI
import LLMCore

final class AssistantIdentitySearchTests: XCTestCase {
    func testQuestionsAboutTheAssistantSkipWebSearch() {
        for text in ["你是谁？用一句话介绍一下自己", "你是谁", "您叫什么", "你是什么模型？", "介绍一下你自己",
                     "做个自我介绍", "Who are you?", "what's your name", "Introduce yourself in one sentence"] {
            XCTAssertTrue(ConversationWebSearch.asksAboutAssistant(text), text)
            XCTAssertNil(ConversationWebSearch.request(for: text, after: []), text)
        }
    }

    func testQuestionsAboutOtherPeopleStillSearch() {
        for text in ["马斯克是谁", "你知道黄仁勋是谁吗", "他是谁", "北京大学guodong lv的成果有哪些", "Who is the CEO of Nvidia?"] {
            XCTAssertFalse(ConversationWebSearch.asksAboutAssistant(text), text)
        }
        XCTAssertNotNil(ConversationWebSearch.request(for: "马斯克是谁", after: []))
    }

    func testOldDAPAStockPromptBecomesESPA() {
        let old = """
        You are DAPA, a private on-device personal assistant.

        You are a helpful assistant running entirely on the user's device.

        - Always reply in the user's language.
        """
        XCTAssertEqual(SystemPrompt.updatingStockPrompt(old), SystemPrompt.standard)
        XCTAssertEqual(SystemPrompt.updatingStockPrompt("我的助手叫 DAPA，用中文回答"), "我的助手叫 ESPA，用中文回答")
        XCTAssertEqual(SystemPrompt.updatingStockPrompt("Be brief."), "Be brief.")
        XCTAssertTrue(SystemPrompt.standard.contains("You are ESPA"))
    }
}
