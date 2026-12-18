// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import XCTest
@testable import MobileLLMUI

final class NativeMessageProposalTests: XCTestCase {
    func testNaturalWhatsAppRequestsPreserveOneNumberAndExactMessage() throws {
        for text in [
            "帮我在 WhatsApp 里给 +1 2025550100 发消息说：你好？",
            "麻烦通过 WhatsApp 向 ＋1 2025550100 发一条信息，内容是「你好？」",
            "请给 +12025550100 这个号码发个 WhatsApp，正文：你好？",
            "能不能给 +12025550100 用 WhatsApp 发消息说你好？",
            "WhatsApp 发消息给 +12025550100：你好？",
            "Please send a WhatsApp message to +12025550100 saying 你好？",
        ] {
            let draft = try XCTUnwrap(NativeMessageProposal.directDraft(from: text), text)
            let proposal = try XCTUnwrap(NativeMessageProposal(reply: draft), text)
            XCTAssertEqual(proposal.channel, .whatsapp, text)
            XCTAssertEqual(proposal.recipient, "+12025550100", text)
            XCTAssertEqual(proposal.body, "你好？", text)
        }
    }

    func testWhatsAppRequestsCanUseTheContactPicker() throws {
        for (text, recipient, body) in [
            ("在whatsaap里给我通讯录中的好友发消息 发hifromeespa", "", "hifromeespa"),
            ("用WhatsApp给一位好友发消息，发你好", "", "你好"),
            ("请在WhatsApp里给我通讯录中的张三发消息，内容是：你好", "张三", "你好"),
        ] {
            let reply = try XCTUnwrap(NativeMessageProposal.directDraft(from: text), text)
            let proposal = try XCTUnwrap(NativeMessageProposal(reply: reply), text)
            XCTAssertEqual(proposal.channel, .whatsapp, text)
            XCTAssertEqual(proposal.recipient, recipient, text)
            XCTAssertEqual(proposal.body, body, text)
        }
    }

    func testOrdinaryQuestionsAndInvalidNumbersDoNotOpenADraft() {
        for text in [
            "别在 WhatsApp 里给 +12025550100 发消息说：你好",
            "怎么用 WhatsApp 给 +12025550100 发消息说：你好？",
            "帮我在 WhatsApp 里给 2025550100 发消息说：你好",
            "帮我在 WhatsApp 里给 +12025550100 和 +12025550101 发消息说：你好",
            "帮我在 WhatsApp 里给 +12025550100 发消息",
            "帮我给 +12025550100 发消息说：你好",
        ] { XCTAssertNil(NativeMessageProposal.directDraft(from: text), text) }
    }

    func testPreservesOneChannelRecipientAndExactBody() throws {
        let messages = try XCTUnwrap(NativeMessageProposal(reply: reply(
            channel: "messages", recipient: "+12025550123", body: " First line.\nSecond line. ")))
        XCTAssertEqual(messages.channel, .messages)
        XCTAssertEqual(messages.recipient, "+12025550123")
        XCTAssertEqual(messages.body, " First line.\nSecond line. ")

        let whatsApp = try XCTUnwrap(NativeMessageProposal(reply: reply(channel: "whatsapp", recipient: " 王小明 ")))
        XCTAssertEqual(whatsApp.channel, .whatsapp)
        XCTAssertEqual(whatsApp.recipient, "王小明")
    }

    #if os(macOS)
    func testMacGuidanceOffersWhatsAppAndRequestsAnInternationalNumber() {
        XCTAssertTrue(NativeMessageProposal.hostGuidance.contains("或 whatsapp"))
        XCTAssertTrue(NativeMessageProposal.hostGuidance.contains("只有姓名时先询问号码"))
    }
    #endif

    func testRejectsMalformedAndUnboundedProposals() {
        XCTAssertNil(NativeMessageProposal(reply: reply(channel: "email")))
        XCTAssertNil(NativeMessageProposal(reply: reply(recipient: "")))
        XCTAssertNil(NativeMessageProposal(reply: reply(recipient: "person\nother")))
        XCTAssertNil(NativeMessageProposal(reply: reply(recipient: String(repeating: "中", count: 54))))
        XCTAssertNil(NativeMessageProposal(reply: reply(body: "\n  ")))
        XCTAssertNil(NativeMessageProposal(reply: reply(body: "first\0second")))
        XCTAssertNil(NativeMessageProposal(reply: reply(body: String(repeating: "字", count: 1_334))))
        XCTAssertNil(NativeMessageProposal(reply: reply() + "\n" + reply()))
        XCTAssertNil(NativeMessageProposal(reply: reply().replacingOccurrences(of: "\"recipient\"", with: "\"recipients\"")))
        XCTAssertNil(NativeMessageProposal(reply: "Please message me tomorrow."))
    }

    private func reply(channel: String = "messages", recipient: String = "Fixture contact",
                       body: String = "Synthetic draft.") -> String {
        let payload = try! JSONEncoder().encode(["channel": channel, "recipient": recipient, "body": body])
        return "```message-draft\n\(String(decoding: payload, as: UTF8.self))\n```"
    }
}
