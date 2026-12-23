// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import MobileLLMUI

final class NativeModelCatalogTests: XCTestCase {
    #if os(macOS)
    func testMacManagedPrecisionComesFromMetadataOnly() throws {
        let rows = try JSONDecoder().decode([NativeHostModel].self, from: Data("""
        [
          {"id":"lumi-managed:dapa/qwen3.8-flash-next-12345678","name":"Qwen3.8 Flash-Next","precision":"BF16",
           "location":"local","source":"lumi","weightFormat":"SafeTensors","availability":"prepared"},
          {"id":"lumi-managed:dapa/glm-5.3-flash","name":"GLM-5.3 Flash 2-bit","precision":"FP8",
           "location":"local","source":"lumi","weightFormat":"SafeTensors","availability":"prepared"},
          {"id":"lumi-managed:dapa/glm-5.3-flash-12345678","name":"GLM-5.3 Flash",
           "location":"local","source":"lumi","weightFormat":"SafeTensors","availability":"prepared"},
          {"id":"lumi-managed:dapa/custom-4bit","name":"Custom 35B","precision":"Q2_0",
           "location":"local","source":"lumi","weightFormat":"GGUF","availability":"loaded"}
        ]
        """.utf8))
        XCTAssertEqual(rows.map(\.displayLabel), ["Qwen3.8 Flash-Next - BF16", "GLM-5.3 Flash - FP8",
                                                   "GLM-5.3 Flash", "Custom 35B - Q2_0"])
        let labels = ModelDisplayLabel.hostPickerLabels(rows)
        XCTAssertEqual(labels[rows[0].id], "Qwen3.8 Flash-Next - BF16 · SafeTensors")
        XCTAssertEqual(labels[rows[3].id], "Custom 35B - Q2_0 · GGUF")
        XCTAssertEqual(ModelDisplayLabel.pickerLabels(rows.map { ($0.id, $0.displayLabel) })[rows[0].id],
                       rows[0].displayLabel)
        XCTAssertEqual(ModelDisplayLabel.managed("Test 7B BF16", precision: "not a trusted format"), "Test 7B")
        XCTAssertEqual(ModelDisplayLabel.managed("Example", precision: "4/8-bit"), "Example - 4/8-bit")
    }

    func testMacCatalogKeepsJobAndAvailabilityFailuresSeparate() throws {
        let catalog = try JSONDecoder().decode(NativeModelDownloadResponse.self, from: Data("""
        {"installedModels":[
          {"id":"dapa/source","name":"Source","format":"SafeTensors","sizeBytes":12,"precision":"FP8",
           "availability":"runtime-unavailable","code":"MEMORY_LIMIT","issue":"budget"}],
         "job":{"id":"fixture","model":"dapa/other","status":"failed","message":"incomplete",
                "code":"missing_shard","completed":0,"total":0}}
        """.utf8))
        let row = try XCTUnwrap(catalog.installedModels?.first)
        XCTAssertEqual(row.chatModelID, "lumi-managed:dapa/source")
        XCTAssertEqual(row.displayLabel, "Source - FP8")
        XCTAssertEqual(row.code, "MEMORY_LIMIT")
        XCTAssertEqual(row.issue, "budget")
        XCTAssertEqual(catalog.job?.code, "missing_shard")
        XCTAssertEqual(catalog.job?.message, "incomplete")
        XCTAssertEqual(catalog.job?.active, false)
    }
    #endif

    func testRuntimeStagesOnlyMeasureVerifiedBytes() {
        XCTAssertNil(ModelRuntimeProgress(api: 2, phase: "loading"))
        XCTAssertNil(ModelRuntimeProgress(api: 1, phase: "unknown"))
        XCTAssertNil(ModelRuntimeProgress(api: 1, phase: "queued", position: 0))
        XCTAssertNil(ModelRuntimeProgress(api: 1, phase: "verifying", completed: 5, total: 4))
        XCTAssertNil(ModelRuntimeProgress(api: 1, phase: "loading")?.fraction)
        XCTAssertEqual(ModelRuntimeProgress(api: 1, phase: "verifying", completed: 3, total: 4)?.fraction, 0.75)
        XCTAssertTrue(ModelRuntimeProgress(api: 1, phase: "queued", position: 2)?.title.contains("2") == true)
    }

    func testRegisteredSourceWithoutRunnerIsVisibleButNotSelectable() throws {
        let response = try JSONDecoder().decode(NativeModelDownloadResponse.self, from: Data("""
        {"sourceAPI":1,"checksPending":true,"registryWarning":"warning","installedModels":[
          {"id":"dapa/source","name":"Source","sizeBytes":16,"availability":"runtime-unavailable",
           "format":"SafeTensors","issue":"missing runner"}]}
        """.utf8))
        XCTAssertEqual(response.sourceAPI, 1)
        XCTAssertEqual(response.checksPending, true)
        XCTAssertEqual(response.registryWarning, "warning")
        let item = try XCTUnwrap(response.installedModels?.first)
        XCTAssertNil(item.code)
        XCTAssertNil(item.precision)
        XCTAssertEqual(item.issue, "missing runner")
        for status in [item.availability, "stale"] {
            let model = NativeHostModel(id: item.chatModelID, name: item.name, location: "local", source: "lumi",
                                        weightFormat: item.format, availability: status)
            XCTAssertTrue(model.hasVerifiedLocalWeights)
            XCTAssertFalse(model.supportsConversation(isBot: false))
            XCTAssertFalse(model.supportsConversation(isBot: true))
        }
    }

    func testOnlyTheObservedJobCanReportItsFailure() throws {
        func reply(_ id: String, _ status: String) throws -> NativeModelDownloadResponse {
            try JSONDecoder().decode(NativeModelDownloadResponse.self, from: Data("""
            {"currentJob":{"id":"\(id)","model":"fixture","status":"\(status)","message":"state","completed":0,"total":0}}
            """.utf8))
        }
        let active = try reply("a", "importing").visibleJob(following: nil)
        XCTAssertTrue(active?.active == true)
        let failed = try reply("a", "failed")
        XCTAssertNil(failed.visibleJob(following: nil))
        XCTAssertEqual(failed.visibleJob(following: active)?.status, "failed")
        XCTAssertNil(try reply("b", "failed").visibleJob(following: active))
    }

    func testOrdinaryMacCatalogRequiresBoundedTextCapabilityAndPreservesOldCatalogs() throws {
        let old = try JSONDecoder().decode(NativeHostModel.self, from: Data("""
        {"id":"old","name":"Existing model"}
        """.utf8))
        XCTAssertNil(old.ordinaryMacChatOnly)
        XCTAssertTrue(old.supportsConversation(isBot: true))

        let bounded = try JSONDecoder().decode(NativeHostModel.self, from: Data("""
        {"id":"lumi-managed:dapa/fixture","name":"Fixture","imageLimit":0,"location":"local","source":"lumi",
         "weightFormat":"SafeTensors","availability":"prepared","ordinaryMacChatOnly":true,
         "turnLimits":{"maxInputBytes":65536,"maxMessages":64,"maxOutputTokens":128,"maxContextTokens":512}}
        """.utf8))
        XCTAssertTrue(bounded.supportsConversation(isBot: true))
        XCTAssertTrue(bounded.supportsConversation(isBot: false))
        XCTAssertEqual(bounded.catalogDetail, "就绪")

        let incomplete = try JSONDecoder().decode(NativeHostModel.self, from: Data("""
        {"id":"lumi-managed:dapa/incomplete","name":"Incomplete","imageLimit":0,"location":"local",
         "source":"lumi","weightFormat":"LUMI","availability":"prepared","ordinaryMacChatOnly":false}
        """.utf8))
        XCTAssertFalse(incomplete.supportsConversation(isBot: false))
        XCTAssertFalse(incomplete.supportsConversation(isBot: true))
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

    func testRetiredMacTrialsDoNotAppearInTrialInventory() throws {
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
        XCTAssertEqual(catalog.models?.filter(\.canRunOnMac).map(\.id), [])
    }
}
