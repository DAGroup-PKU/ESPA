// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import XCTest
import AgentRuntime
@testable import MobileLLMUI

private final class ModelListProtocol: URLProtocol {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var payload = Data()
    nonisolated(unsafe) static var received: URLRequest?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.received = request
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: Self.status,
            httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.payload)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class CloudModelDiscoveryTests: XCTestCase {
    func testSavedFullChatCompletionAddressResolvesForSiliconFlowWithoutResaving() async throws {
        let endpoint = try APIModelEndpoint.resolve("https://api.siliconflow.cn/v1/chat/completions/",
                                                    apiProtocol: .automatic, preserveLegacyAutomatic: true)
        XCTAssertEqual(endpoint.baseURL, "https://api.siliconflow.cn/v1")
        XCTAssertEqual(endpoint.apiProtocol, .chatCompletions)
        XCTAssertEqual(try APIModelEndpoint.resolve(endpoint.baseURL, apiProtocol: .automatic,
                                                     preserveLegacyAutomatic: true), endpoint)
        XCTAssertEqual(try APIModelEndpoint.resolve(endpoint.baseURL, apiProtocol: .responses,
                                                     preserveLegacyAutomatic: true).apiProtocol, .responses)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelListProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); ModelListProtocol.received = nil }
        ModelListProtocol.status = 200
        ModelListProtocol.payload = Data(#"{"data":[{"id":"fixture/qwen"}]}"#.utf8)
        let result = try await CloudModelDiscovery.models(baseURL: endpoint.baseURL, apiKey: "fixture-key", session: session)
        XCTAssertEqual(result, ["fixture/qwen"])
        XCTAssertEqual(ModelListProtocol.received?.url?.absoluteString, "https://api.siliconflow.cn/v1/models")
    }

    func testAPIAddressPreservesExplicitResponsesAndRequiresMatchingFullPath() throws {
        let base = "https://provider.example.test/v1"
        let responses = try APIModelEndpoint.resolve(base + "/responses", apiProtocol: .automatic)
        XCTAssertEqual(responses.baseURL, base)
        XCTAssertEqual(responses.apiProtocol, .responses)
        XCTAssertEqual(try APIModelEndpoint.resolve(base, apiProtocol: .responses), responses)
        XCTAssertEqual(try APIModelEndpoint.resolve(base, apiProtocol: .automatic).apiProtocol, .chatCompletions)
        XCTAssertEqual(try APIModelEndpoint.resolve(base, apiProtocol: .automatic, preserveLegacyAutomatic: true).apiProtocol, .automatic)
        XCTAssertEqual(try APIModelEndpoint.resolve(CloudProviderPreset.openAI.baseURL, apiProtocol: .automatic).apiProtocol, .responses)
        XCTAssertThrowsError(try APIModelEndpoint.resolve(base + "/responses", apiProtocol: .chatCompletions))
        XCTAssertThrowsError(try APIModelEndpoint.resolve(base + "/chat/completions?token=fixture", apiProtocol: .automatic))
    }

    func testDefaultSelectionSkipsNonChatEndpointsWithoutInventingModelIDs() {
        XCTAssertEqual(CloudProviderPreset.gemini.defaultChatModel(in: ["embedding-001", "models/gemini-text"]), "models/gemini-text")
        XCTAssertEqual(CloudProviderPreset.openAI.defaultChatModel(in: ["gpt-image-test", "gpt-text-test"]), "gpt-text-test")
        XCTAssertEqual(CloudProviderPreset.zhipu.defaultChatModel(in: ["cogview-test", "glm-text"]), "glm-text")
        XCTAssertNil(CloudProviderPreset.gemini.defaultChatModel(in: ["embedding-001", "imagen-test"]))
        XCTAssertEqual(CloudProviderPreset.custom.defaultChatModel(in: ["vendor-text"]), "vendor-text")
        XCTAssertEqual(CloudProviderPreset.siliconFlow.defaultChatModel(in: ["BAAI/bge-m3", "Qwen/Qwen3-4B"]), "Qwen/Qwen3-4B")
        XCTAssertEqual(CloudProviderPreset.openRouter.defaultChatModel(in: ["nomic-embed-text", "provider/chat"]), "provider/chat")
    }

    func testModelDiscoveryUsesEachSelectedOfficialEndpointWithoutChatPayload() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelListProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); ModelListProtocol.received = nil }
        ModelListProtocol.status = 200
        ModelListProtocol.payload = Data(#"{"data":[{"id":"model-b"},{"id":"model-a"},{"id":"model-a"},{"id":""}]}"#.utf8)
        for preset in CloudProviderPreset.allCases where preset != .custom {
            let ids = try await CloudModelDiscovery.models(baseURL: preset.baseURL, apiKey: " fake-key ", session: session)
            XCTAssertEqual(ids, ["model-a", "model-b"])
            let request = try XCTUnwrap(ModelListProtocol.received)
            XCTAssertEqual(request.url?.absoluteString, preset.baseURL + "/models")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fake-key")
            XCTAssertNil(request.httpBody)
            if preset == .claude { XCTAssertNotNil(request.value(forHTTPHeaderField: "anthropic-version")) }
            if preset == .gemini { XCTAssertNotNil(request.value(forHTTPHeaderField: "x-goog-api-client")) }
        }
    }

    func testErrorsDoNotDisplayEchoedSecretsAndMissingListAllowsManualID() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelListProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        ModelListProtocol.payload = Data("echoed-private-api-key".utf8)
        for status in [401, 403, 404, 405, 429, 302, 500] {
            ModelListProtocol.status = status
            do {
                _ = try await CloudModelDiscovery.models(baseURL: CloudProviderPreset.claude.baseURL, apiKey: "fake", session: session)
                XCTFail("HTTP \(status) must not be treated as successful setup")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains("echoed-private-api-key"))
                if status == 404 || status == 405 { XCTAssertTrue(error.localizedDescription.contains("模型 ID")) }
            }
        }
    }
}
