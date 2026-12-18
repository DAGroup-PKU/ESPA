// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import XCTest
@testable import MobileLLMUI

final class NativeModelCatalogTests: XCTestCase {
    func testOrdinaryMacCatalogRequiresBoundedTextCapabilityAndPreservesOldCatalogs() throws {
        let old = try JSONDecoder().decode(NativeHostModel.self, from: Data("""
        {"id":"old","name":"Existing model"}
        """.utf8))
        XCTAssertNil(old.ordinaryMacChatOnly)
        XCTAssertTrue(old.supportsConversation(isBot: true))

        let bounded = try JSONDecoder().decode(NativeHostModel.self, from: Data("""
        {"id":"lumi-managed:dapa/fixture","name":"Fixture","imageLimit":0,"location":"local","source":"lumi",
         "weightFormat":"FTW","availability":"prepared","ordinaryMacChatOnly":true,
         "turnLimits":{"maxInputBytes":65536,"maxMessages":64,"maxOutputTokens":128,"maxContextTokens":512}}
        """.utf8))
        XCTAssertTrue(bounded.supportsConversation(isBot: true))
        XCTAssertTrue(bounded.supportsConversation(isBot: false))
        XCTAssertEqual(bounded.catalogDetail, "就绪")

        let incomplete = try JSONDecoder().decode(NativeHostModel.self, from: Data("""
        {"id":"lumi-managed:dapa/incomplete","name":"Incomplete","imageLimit":0,"location":"local",
         "source":"lumi","weightFormat":"LUMI","availability":"prepared","ordinaryMacChatOnly":false}
        """.utf8))
        XCTAssertTrue(incomplete.supportsConversation(isBot: false))
        XCTAssertTrue(incomplete.supportsConversation(isBot: true))
    }

    func testModelCatalogKeepsPreparedIdentityAndOnlyPinnedPublisherLinks() throws {
        let data = Data("""
        {
          "models": [
            {"id":"dapa/qwen","name":"Qwen","description":"fixture","format":"FTW","approxBytes":100,
             "installed":true,"sourceURL":"https://huggingface.co/mlx-community/Qwen/tree/abc"},
            {"id":"dapa/other","name":"Other","description":"fixture","format":"FTW","approxBytes":200,
             "installed":false,"sourceURL":"https://huggingface.co/mlx-community/Qwen?token=fixture"}
          ],
          "installedModels": [
            {"id":"dapa/qwen","name":"Qwen","format":"FTW","availability":"prepared","sizeBytes":100,
             "sourceFormat":"SafeTensors","sourceURL":"https://huggingface.co.example.invalid/Qwen"}
          ],
          "localCheckpoints": [
            {"id":"local-glm","name":"GLM-5.3-Flash","format":"GGUF","sizeBytes":96505816384,
             "reason":"当前 LUMI Apple 后端暂不支持"}
          ]
        }
        """.utf8)
        let catalog = try JSONDecoder().decode(NativeModelDownloadResponse.self, from: data)
        XCTAssertEqual(catalog.models?.first?.sourceURL?.absoluteString,
                       "https://huggingface.co/mlx-community/Qwen/tree/abc")
        XCTAssertNil(catalog.models?.last?.sourceURL)
        XCTAssertEqual(catalog.installedModels?.first?.chatModelID, "lumi-managed:dapa/qwen")
        XCTAssertEqual(catalog.installedModels?.first?.sizeBytes, 100)
        XCTAssertNil(catalog.installedModels?.first?.sourceURL)
        XCTAssertEqual(catalog.localCheckpoints?.first?.id, "local-glm")
        XCTAssertEqual(catalog.localCheckpoints?.first?.sizeBytes, 96_505_816_384)
        XCTAssertEqual(catalog.installedModels?.map(\.id), ["dapa/qwen"])
    }

    func testOldDownloadCatalogStillDecodesWithoutInstalledOrPublisherMetadata() throws {
        let catalog = try JSONDecoder().decode(NativeModelDownloadResponse.self, from: Data("""
        {"models":[{"id":"dapa/qwen","name":"Qwen","description":"fixture","format":"FTW",
        "approxBytes":100,"installed":false}],"currentJob":null}
        """.utf8))
        XCTAssertNil(catalog.installedModels)
        XCTAssertNil(catalog.localCheckpoints)
        XCTAssertEqual(catalog.models?.first?.id, "dapa/qwen")
        XCTAssertNil(catalog.models?.first?.sourceURL)
    }

    func testOnlyMacFTWTrialsWithBoundedPromptsAppearInTrialInventory() throws {
        let catalog = try JSONDecoder().decode(NativeModelTrialResponse.self, from: Data("""
        {"models":[
          {"id":"dapa/qwen3.8-flash-next","name":"Qwen Flash-Next","format":"FTW",
           "location":"local","device":"mac","maxPromptBytes":96},
          {"id":"dapa/phone","name":"Phone only","format":"FTW",
           "location":"local","device":"iphone","maxPromptBytes":96},
          {"id":"dapa/unbounded","name":"Unbounded","format":"FTW",
           "location":"local","device":"mac","maxPromptBytes":1500}
        ]}
        """.utf8))
        XCTAssertEqual(catalog.models?.filter(\.canRunOnMac).map(\.id), ["dapa/qwen3.8-flash-next"])
    }
}
