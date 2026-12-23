// SPDX-License-Identifier: MIT
import XCTest
@testable import DAPACore

final class NativeHostHTTPFailureTests: XCTestCase {
    func test86ModelInterruptionHasSeparateFeedbackFromHostRestartAndTimeout() {
        for (code, phrase) in [("model_interrupted", "中断"), ("model_generation_failed", "生成失败"),
                               ("engine_unavailable", "引擎不可用"), ("runtime_timeout", "超时")] {
            XCTAssertTrue(NativeHostHTTPFailure.modelFailure(code: code)?.localizedDescription.contains(phrase) == true, code)
        }
        XCTAssertNil(NativeHostHTTPFailure.modelFailure(code: "run_interrupted"))
    }

    func testInferenceFailuresExplainRecoveryWithoutForwardingPrivateDetails() {
        for (code, phrase) in [("model_queue_timeout", "排队"), ("source_changed", "目录"),
                               ("weight_verification_failed", "校验"), ("runtime_not_installed", "组件"),
                               ("memory_limit", "内存"), ("model_load_timeout", "加载"),
                               ("runtime_timeout", "缩短"), ("model_mismatch", "所选模型"),
                               ("model_load_failed", "运行器"), ("runtime_incompatible", "版本"),
                               ("model_busy", "队列"), ("runtime_stopping", "重启")] {
            XCTAssertTrue(NativeHostHTTPFailure.modelFailure(code: code)?.localizedDescription.contains(phrase) == true, code)
        }
        XCTAssertNil(NativeHostHTTPFailure.modelFailure(code: "private exception"))
    }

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
