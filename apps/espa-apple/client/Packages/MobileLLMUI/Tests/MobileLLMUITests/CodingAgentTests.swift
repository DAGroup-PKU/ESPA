// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import XCTest
@testable import MobileLLMUI

final class CodingAgentTests: XCTestCase {
    func testParsesUnifiedDiffWithLineNumbers() {
        let patch = "Index: a.py\n===================================================================\n--- a.py\n+++ a.py\n@@ -3,2 +3,3 @@\n keep\n-old\n+new\n+more\n\\ No newline at end of file\n"
        let lines = DiffLine.parse(patch)
        XCTAssertEqual(lines.map(\.kind), [.hunk, .context, .removed, .added, .added, .note])
        XCTAssertEqual(lines[1].oldNumber, 3); XCTAssertEqual(lines[1].newNumber, 3)
        XCTAssertEqual(lines[2].text, "old"); XCTAssertEqual(lines[2].oldNumber, 4)
        XCTAssertEqual(lines[3].text, "new"); XCTAssertEqual(lines[3].newNumber, 4)
        XCTAssertEqual(lines[4].newNumber, 5)
    }

    func testOldTransferRecordsDecodeWithoutCodingFields() throws {
        let step = ChatTransferRecord.Step(name: "写入文件", status: "done")
        let data = try JSONEncoder().encode(step)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(json["callID"])
        json.removeValue(forKey: "kind")
        let decoded = try JSONDecoder().decode(ChatTransferRecord.Step.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertFalse(decoded.isCodingStep)
    }

    func testCodingStepRoundTripsAndUnknownKindsFallBack() throws {
        var step = ChatTransferRecord.Step(name: "编辑文件", status: "done")
        step.callID = "call_1"
        step.kind = .edit
        step.files = [CodeFileChange(path: "a.py", status: .modified, additions: 1, deletions: 1, patch: "@@ -1 +1 @@\n-a\n+b\n")]
        let decoded = try JSONDecoder().decode(ChatTransferRecord.Step.self, from: JSONEncoder().encode(step))
        XCTAssertTrue(decoded.isCodingStep)
        XCTAssertEqual(decoded.files?.first?.diffLines.count, 3)
        let kind = try JSONDecoder().decode(CodingStepKind.self, from: Data("\"telepathy\"".utf8))
        XCTAssertEqual(kind, .other)
        let status = try JSONDecoder().decode(CodeFileChange.Status.self, from: Data("\"renamed\"".utf8))
        XCTAssertEqual(status, .modified)
    }

    func testConversationCodingDefaultsAndDecodesOldConversations() throws {
        XCTAssertEqual(ConversationCoding().mode, .build)
        XCTAssertEqual(ConversationCoding(directory: "/Users/me/Projects/app").folderName, "app")
        let mode = try JSONDecoder().decode(ConversationCoding.Mode.self, from: Data("\"other\"".utf8))
        XCTAssertEqual(mode, .build)
    }
}
