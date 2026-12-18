// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import XCTest
import LLMCore
@_spi(AgentRuntime) import AgentContracts
@testable import AgentRuntime

final class CloudProtocolSelectionTests: XCTestCase {
    func testClaudeGeminiQwenAndGLMStreamThroughRealProviderBoundary() async throws {
        for base in ["https://api.anthropic.com/v1", "https://generativelanguage.googleapis.com/v1beta/openai",
                     "https://dashscope.aliyuncs.com/compatible-mode/v1", "https://open.bigmodel.cn/api/paas/v4"] {
            let body = """
            data: {"choices":[{"delta":{"content":"Ready"}}]}

            data: {"choices":[{"finish_reason":"stop","delta":{}}],"usage":{"prompt_tokens":8,"completion_tokens":2}}

            data: [DONE]

            """
            MockResponsesURLProtocol.handler = { request in
                XCTAssertEqual(request.url?.absoluteString, base + "/chat/completions")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-key")
                let wire = MockResponsesURLProtocol.requestBodyString(request)
                XCTAssertTrue(wire.contains("\"messages\""))
                XCTAssertFalse(wire.contains("\"thinking\""))
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "text/event-stream"])!, Data(body.utf8))
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockResponsesURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel(); MockResponsesURLProtocol.handler = nil }
            let fixture = try ModelFixture(location: .remote, thinkingMode: .disabled,
                providerID: ResponsesAPIModelProvider.providerID,
                remoteDestination: "openai.responses:responses-api-key:fixture-model", modelID: "fixture-model")
            let provider = try ResponsesAPIModelProvider(configurationProvider: {
                ResponsesAPIConfiguration(baseURL: base, apiKey: "fixture-key", apiProtocol: .chatCompletions)
            }, session: session)
            let context = try ModelPreparationContext(conversationID: fixture.context.conversationID,
                modelPolicy: AgentModelPolicy(localOnly: false, allowedSelections: [fixture.request.selection],
                    strategy: .pinned, requiredCapabilities: AgentModelCapabilitySet([])),
                capabilityGrant: fixture.context.capabilityGrant, authorizationPayload: fixture.context.authorizationPayload,
                maximumRequestBytes: fixture.context.maximumRequestBytes,
                maximumResponseBytes: fixture.context.maximumResponseBytes, timeoutMilliseconds: fixture.context.timeoutMilliseconds)
            let prepared = try await AgentModelRequestPreparer().prepare(provider: provider, request: fixture.request, context: context)
            let policy = TestApprovalPolicyEngine()
            let authorization = try await policy.bindLocalPolicy(prepared: prepared.preparedRequest.externalOperation,
                approvalID: ApprovalID(rawValue: ModelFixture.uuid(5)), trustedRunAuthority: fixture.authority,
                at: AgentTimestamp(rawValue: 1_000))
            let authorized = AuthorizedAgentModelAttempt(preparedAttempt: prepared,
                request: try AuthorizedModelRequest(request: fixture.request, authorization: authorization,
                    clock: FixedAuthorizationClock(), policyValidator: policy, attemptLedger: TestAttemptLedger()))
            let result = try await AgentModelExecutor().execute(provider: provider, authorized: authorized)
            guard case .completed(let completion) = result.outcome, case .finalAnswer(let answer) = completion.action else {
                XCTFail("Expected cloud answer for \(base), received \(result.outcome)"); continue
            }
            XCTAssertEqual(answer.text, "Ready")
            XCTAssertEqual(completion.usage.inputTokens, 8)
            XCTAssertEqual(completion.usage.outputTokens, 2)
        }
    }

    func testGenericAndClaudeBodiesDoNotSendDeepSeekOnlyFields() throws {
        let fixture = try ModelFixture(location: .remote, thinkingMode: .enabled,
            providerID: ResponsesAPIModelProvider.providerID)
        for claude in [false, true] {
            let data = try ResponsesAPIModelProvider.chatCompletionsRequestBody(request: fixture.request,
                deepSeekDialect: false, claudeDialect: claude, stream: true)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNil(body["thinking"])
            XCTAssertNil(body["reasoning_effort"])
            XCTAssertNil(body["tools"])
            XCTAssertNil(body["tool_choice"])
            XCTAssertNotNil(body["messages"])
            if claude {
                XCTAssertNil(body["temperature"])
                XCTAssertNil(body["top_p"])
                XCTAssertNil(body["response_format"])
                XCTAssertNotNil(body["max_tokens"])
            }
        }
        let auto = try ModelFixture(location: .remote, outputBudgetMode: .auto,
            providerID: ResponsesAPIModelProvider.providerID)
        let automaticBody = try ResponsesAPIModelProvider.chatCompletionsRequestBody(request: auto.request,
            deepSeekDialect: false, claudeDialect: true)
        let automaticFields = try XCTUnwrap(JSONSerialization.jsonObject(with: automaticBody) as? [String: Any])
        XCTAssertNil(automaticFields["max_tokens"], "Claude's compatibility endpoint chooses its model default in auto mode")
    }

    func testExplicitChatProtocolDoesNotSilentlyCallResponses() {
        XCTAssertEqual(ResponsesAPIModelProvider.wireDialect(baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1", modelID: "chosen-model", apiProtocol: .chatCompletions), .chatCompletions)
        XCTAssertEqual(ResponsesAPIModelProvider.wireDialect(baseURL: "https://open.bigmodel.cn/api/paas/v4", modelID: "chosen-model", apiProtocol: .chatCompletions), .chatCompletions)
        XCTAssertEqual(ResponsesAPIModelProvider.wireDialect(baseURL: "https://api.deepseek.com", modelID: "deepseek-flash", apiProtocol: .chatCompletions), .deepSeekChatCompletions)
        XCTAssertEqual(ResponsesAPIModelProvider.wireDialect(baseURL: "https://gateway.example/v1", modelID: "chosen-model"), .responses)
    }

    func testConnectionProbeSendsOnlyOneFixedPromptAndAcceptsInferenceText() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockResponsesURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); MockResponsesURLProtocol.handler = nil }
        let requests = expectation(description: "one fixed probe")
        requests.assertForOverFulfill = true
        MockResponsesURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.siliconflow.cn/v1/chat/completions")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-key")
            let serialized = MockResponsesURLProtocol.requestBodyString(request)
            let body = try! JSONSerialization.jsonObject(with: Data(serialized.utf8)) as! [String: Any]
            XCTAssertEqual(body["model"] as? String, "fixture/qwen")
            XCTAssertEqual(body["stream"] as? Bool, false)
            XCTAssertEqual(body["messages"] as? [[String: String]], [["role": "user", "content": "Reply with OK."]])
            XCTAssertEqual(Set(body.keys), ["model", "stream", "max_tokens", "messages"])
            requests.fulfill()
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            return (response, Data(#"{"choices":[{"message":{"content":"OK"},"finish_reason":"stop"}]}"#.utf8))
        }
        try await OnlineModelConnectionTest.run(baseURL: "https://api.siliconflow.cn/v1", apiProtocol: .chatCompletions,
                                                modelID: "fixture/qwen", apiKey: "fixture-key", session: session)
        await fulfillment(of: [requests], timeout: 1)
    }

    func testConnectionProbeAcceptsResponsesAndDoesNotRevealServiceErrors() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockResponsesURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); MockResponsesURLProtocol.handler = nil }
        for status in [200, 401] {
            MockResponsesURLProtocol.handler = { request in
                XCTAssertEqual(request.url?.path, "/v1/responses")
                let wire = MockResponsesURLProtocol.requestBodyString(request)
                XCTAssertTrue(wire.contains("Reply with OK."))
                XCTAssertFalse(wire.contains("messages"))
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                               headerFields: ["Content-Type": "application/json"])!
                let reply = status == 200
                    ? #"{"output":[{"type":"message","content":[{"type":"output_text","text":"OK"}]}]}"#
                    : #"{"error":{"message":"secret echoed by provider"}}"#
                return (response, Data(reply.utf8))
            }
            do {
                try await OnlineModelConnectionTest.run(baseURL: "https://api.openai.com/v1", apiProtocol: .responses,
                                                        modelID: "fixture-model", apiKey: "fixture-key", session: session)
                XCTAssertEqual(status, 200)
            } catch let failure as OnlineModelConnectionTest.Failure {
                XCTAssertEqual(status, 401)
                XCTAssertTrue(failure.message.contains("401"))
                XCTAssertFalse(failure.message.contains("secret echoed"))
            }
        }
    }

    func testCloudEndpointsRejectEmbeddedCredentialsAndLegacyDestinations() {
        for url in ["https://user:key@api.example/v1", "https://api.example/v1?api_key=secret", "https://api.example/v1#secret", "http://api.example/v1", "https://rakazo.com", "https://API.RAKAZO.APP./v1"] {
            XCTAssertNil(DAPACloudEndpoint.normalized(url), url)
        }
        XCTAssertEqual(DAPACloudEndpoint.normalized(" https://api.example/v1/ "), "https://api.example/v1")
        XCTAssertEqual(DAPACloudEndpoint.normalized("https://not-rakazo.com/v1"), "https://not-rakazo.com/v1")
    }
}
