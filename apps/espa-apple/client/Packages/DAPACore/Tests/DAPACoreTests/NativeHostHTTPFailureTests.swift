// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import XCTest
@testable import DAPACore

final class NativeHostHTTPFailureTests: XCTestCase {
    func testOnlyTheGatewayCanReportDeviceRevocation() {
        func result(_ status: Int, _ code: String) -> NativeHostHTTPFailure? {
            .classify(status: status, mime: "application/json", body: Data("{\"error\":\"\(code)\"}".utf8))
        }
        XCTAssertEqual(result(401, "device_pairing_required"), .revoked)
        XCTAssertEqual(result(401, "host_auth_required"), .authorization)
        XCTAssertEqual(result(403, "device_pairing_required"), .authorization)
        XCTAssertEqual(result(403, "request_origin_or_path_rejected"), .invalid)
        XCTAssertEqual(NativeHostHTTPFailure.classify(status: 403, mime: "text/html", body: Data()), .authorization)
        XCTAssertEqual(result(409, "workspace_changed"), .workspaceChanged)
        XCTAssertEqual(result(409, "bot_archived"), .botArchived)
        XCTAssertEqual(result(409, "model_busy"), .modelBusy)
        XCTAssertEqual(result(409, "model_unavailable"), .modelUnavailable)
        XCTAssertEqual(result(502, "dapa_unavailable"), .offline)
        XCTAssertEqual(result(400, "invalid_mac_actions"), .incompatibleRequest)
    }

    func testBoundedModelFailuresHaveActionableTransportIndependentMessages() {
        let body = Data(#"{"error":"context_limit","text":"private reply fragment"}"#.utf8)
        let failure = NativeHostHTTPFailure.classify(status: 413, mime: "application/json", body: body)
        XCTAssertEqual(failure, .contextLimit)
        XCTAssertEqual(failure, NativeHostHTTPFailure.modelFailure(code: "context_limit"))
        XCTAssertEqual(NativeHostHTTPFailure.modelFailure(code: "memory_headroom"), .memoryHeadroom)
        XCTAssertTrue(failure?.localizedDescription.contains("上下文") == true)
        XCTAssertFalse(failure?.localizedDescription.contains("private reply") == true)
    }

    func testUnverifiedModelFormatIsReportedAsAnActionableSelectionError() {
        let body = Data(#"{"error":"model_format_unverified"}"#.utf8)
        let failure = NativeHostHTTPFailure.classify(status: 409, mime: "application/json", body: body)

        XCTAssertEqual(failure, .modelFormatUnverified)
        XCTAssertTrue(failure?.localizedDescription.contains("LUMI") == true)
        XCTAssertEqual(NativeHostHTTPFailure.classify(status: 409, mime: "text/html", body: body), .offline)
    }
}
