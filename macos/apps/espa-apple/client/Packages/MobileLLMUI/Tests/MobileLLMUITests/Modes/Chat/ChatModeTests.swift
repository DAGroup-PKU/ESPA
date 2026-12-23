// SPDX-License-Identifier: MIT
#if os(macOS)
import XCTest
@testable import MobileLLMUI

final class ChatModeTests: XCTestCase {
    private func message(_ state: ChatTransferRecord.State = .completed) -> Message {
        var message = Message(role: .assistant, answer: "合成回复")
        var record = ChatTransferRecord(id: message.id)
        var step = ChatTransferRecord.Step(name: "web_search", status: "failed")
        step.callID = "test"
        step.webProgress = NativeWebProgress(version: 1, sourceSites: [], transfers: 1, searchSteps: [
            .init(provider: "tavily", state: .rateLimited, sent: true)
        ])
        record.steps = [step]
        record.state = state
        message.transfer = record
        return message
    }

    func testRequiresFinalProgressBelongingToThisResponse() {
        XCTAssertNil(ChatSearchReceipt(message: nil))
        XCTAssertNil(ChatSearchReceipt(message: Message(role: .assistant, answer: "搜索已完成")))
        for state in [ChatTransferRecord.State.pending, .generating, .cancelled, .interrupted] {
            XCTAssertNil(ChatSearchReceipt(message: message(state)))
        }
        var stale = Message(role: .assistant, answer: "另一条回复")
        stale.transfer = message().transfer
        XCTAssertNil(ChatSearchReceipt(message: stale))
        var approval = message()
        approval.transfer?.steps[0].isApprovalProgress = true
        XCTAssertNil(ChatSearchReceipt(message: approval))
        var invalid = message()
        invalid.transfer?.steps[0].webProgress?.searchSteps?[0] = .init(provider: "unknown", state: .hit, sent: true)
        XCTAssertNil(ChatSearchReceipt(message: invalid))
    }

    func testFailedSearchAndSuccessfulPageAreDistinct() throws {
        var turn = message(.failed)
        let failure = try XCTUnwrap(ChatSearchReceipt(message: turn))
        XCTAssertFalse(failure.hasPage)
        XCTAssertEqual(failure.label, NativeWebProgress.SearchStep.State.rateLimited.label)
        var read = ChatTransferRecord.Step(name: "web_fetch", status: "done")
        read.callID = "read"
        read.webProgress = NativeWebProgress(version: 1, sourceSites: [], transfers: 1)
        turn.transfer?.steps.append(read)
        let loaded = try XCTUnwrap(ChatSearchReceipt(message: turn))
        XCTAssertTrue(loaded.hasPage)
        XCTAssertEqual(loaded.searches.count, 1)
    }
}
#endif
