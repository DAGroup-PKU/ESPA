// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import XCTest
@testable import AgentRuntime

final class OnlineModelConnectionTestTests: XCTestCase {
    func testFixedSiliconFlowQwenProbeDisablesThinkingOnlyOnOfficialEndpoint() async throws {
        let session = mockSession()
        defer { session.invalidateAndCancel(); MockResponsesURLProtocol.handler = nil }

        for base in ["https://api.siliconflow.cn/v1", "https://gateway.example/v1"] {
            let requests = expectation(description: "one fixed prompt to the selected endpoint")
            requests.assertForOverFulfill = true
            MockResponsesURLProtocol.handler = { request in
                XCTAssertEqual(request.url?.absoluteString, base + "/chat/completions")
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-key")
                let wire = Data(MockResponsesURLProtocol.requestBodyString(request).utf8)
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: wire) as? [String: Any])
                XCTAssertEqual(payload["model"] as? String, "Qwen/Qwen3.6-27B")
                XCTAssertEqual(payload["messages"] as? [[String: String]], [["role": "user", "content": "Reply with OK."]])
                XCTAssertEqual(payload["stream"] as? Bool, false)
                XCTAssertEqual(payload["max_tokens"] as? Int, 256)
                if base == "https://api.siliconflow.cn/v1" {
                    XCTAssertEqual(payload["enable_thinking"] as? Bool, false)
                } else {
                    XCTAssertNil(payload["enable_thinking"])
                }
                requests.fulfill()
                return Self.response(request, status: 200, body: #"{"choices":[{"message":{"content":"OK"}}]}"#)
            }
            try await OnlineModelConnectionTest.run(baseURL: base, apiProtocol: .chatCompletions,
                                                    modelID: "Qwen/Qwen3.6-27B", apiKey: "fixture-key", session: session)
            await fulfillment(of: [requests], timeout: 1)
        }
    }

    func testFailuresDistinguishRequestCredentialPermissionAndReasoningWithoutExposingText() async throws {
        let session = mockSession()
        defer { session.invalidateAndCancel(); MockResponsesURLProtocol.handler = nil }

        let reasoningBody = #"{"choices":[{"message":{"content":null,"reasoning_content":"private fixture text"},"finish_reason":"length"}]}"#
        let errorBody = #"{"error":{"message":"private fixture text"}}"#
        for (status, responseBody, guidance) in [
            (400, errorBody, "服务拒绝了测试请求"),
            (401, errorBody, "服务未接受 API 凭据"),
            (403, errorBody, "服务拒绝访问"),
            (200, reasoningBody, "模型只返回了推理过程"),
        ] {
            MockResponsesURLProtocol.handler = { request in
                Self.response(request, status: status, body: responseBody)
            }
            do {
                try await OnlineModelConnectionTest.run(baseURL: "https://api.siliconflow.cn/v1", apiProtocol: .chatCompletions,
                                                        modelID: "Qwen/Qwen3.6-27B", apiKey: "fixture-key", session: session)
                XCTFail("Expected a test failure for HTTP \(status)")
            } catch let failure as OnlineModelConnectionTest.Failure {
                XCTAssertTrue(failure.message.contains(guidance))
                XCTAssertEqual(failure.message.contains("HTTP \(status)"), status != 200)
                XCTAssertFalse(failure.message.contains("private fixture text"))
                XCTAssertFalse(failure.message.contains("fixture-key"))
            }
        }
    }

    private func mockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockResponsesURLProtocol.self]
        return URLSession(configuration: config)
    }

    private static func response(_ request: URLRequest, status: Int, body: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                         headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
    }
}
