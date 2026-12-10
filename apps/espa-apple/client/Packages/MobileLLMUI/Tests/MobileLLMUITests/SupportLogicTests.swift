// SPDX-License-Identifier: MIT

import XCTest
import LLMCore
@testable import MobileLLMUI

/// Pure UI-support logic that had slipped through without tests: the markdown block splitter (incl.
/// mid-stream code fences), the compact number formatter, and the streaming "has content" gate.
final class SupportLogicTests: XCTestCase {

    // MARK: MarkdownBlock.parse

    func testParsesPlainProseAsOneBlock() {
        let blocks = MarkdownBlock.parse("Hello **world**, this is prose.")
        XCTAssertEqual(blocks.count, 1)
        guard case .prose(let s) = blocks[0].kind else { return XCTFail("expected prose") }
        XCTAssertTrue(s.contains("world"))
    }

    func testSplitsFencedCodeWithLanguage() {
        let blocks = MarkdownBlock.parse("Here:\n```swift\nlet x = 1\n```\nDone.")
        XCTAssertEqual(blocks.count, 3)   // prose, code, prose
        guard case .code(let lang, let code) = blocks[1].kind else { return XCTFail("expected code block") }
        XCTAssertEqual(lang, "swift")
        XCTAssertEqual(code, "let x = 1")
        XCTAssertEqual(blocks.map(\.id), [0, 1, 2], "block ids are stable position ids for view reuse")
    }

    func testUnterminatedFenceMidStreamRendersAsCode() {
        // While streaming, an opened-but-not-closed fence should still read as a code block.
        let blocks = MarkdownBlock.parse("```python\nprint(1)")
        XCTAssertEqual(blocks.count, 1)
        guard case .code(let lang, let code) = blocks[0].kind else { return XCTFail("expected code") }
        XCTAssertEqual(lang, "python")
        XCTAssertEqual(code, "print(1)")
    }

    func testEmptyTextYieldsNoBlocks() {
        XCTAssertTrue(MarkdownBlock.parse("").isEmpty)
        XCTAssertTrue(MarkdownBlock.parse("\n\n").isEmpty, "newline-only prose trims to nothing")
    }

    // MARK: Format.shortCount

    func testShortCount() {
        XCTAssertEqual(Format.shortCount(999), "999")
        XCTAssertEqual(Format.shortCount(1000), "1K")
        XCTAssertEqual(Format.shortCount(2048), "2K")
        XCTAssertEqual(Format.shortCount(363790), "363K")
    }

    func testBytesFormatsNonEmpty() {
        XCTAssertFalse(Format.bytes(2_740_937_888).isEmpty)   // platform-formatted, just not blank
    }

    // MARK: Format.statsFooter

    func testStatsFooterPreservesPositiveFractionalThroughput() {
        XCTAssertEqual(
            Format.statsFooter(stats(tokensPerSecond: 0.4), modelName: "Bonsai 8B"),
            "Bonsai 8B · 4 tok · 0.4 tok/s · stop: eos"
        )
    }

    func testStatsFooterUsesPositiveBoundForExtremelyLowThroughput() {
        XCTAssertEqual(
            Format.statsFooter(stats(tokensPerSecond: 0.004), modelName: "Bonsai 8B"),
            "Bonsai 8B · 4 tok · <0.1 tok/s · stop: eos"
        )
    }

    func testStatsFooterKeepsWholeNumberDisplayForNormalThroughput() {
        XCTAssertEqual(
            Format.statsFooter(stats(tokensPerSecond: 12.4), modelName: "Gemma 4 E2B"),
            "Gemma 4 E2B · 4 tok · 12 tok/s · stop: eos"
        )
    }

    func testStatsFooterOmitsArchivedRateWithoutDecodeTiming() throws {
        let json = """
        {"promptTokens":152,"genTokens":10,"promptTPS":0,"tokensPerSecond":0.1,
         "peakMemoryBytes":0,"stopReason":"eos"}
        """
        let archived = try JSONDecoder().decode(Stats.self, from: Data(json.utf8))
        XCTAssertEqual(
            Format.statsFooter(archived, modelName: "DeepSeek V4.1 Flash"),
            "DeepSeek V4.1 Flash · 10 tok · stop: eos"
        )
    }

    func testStatsFooterOmitsRateForSingleOutputToken() {
        var singleToken = stats(tokensPerSecond: 0.9)
        singleToken.genTokens = 1
        XCTAssertEqual(
            Format.statsFooter(singleToken, modelName: "DeepSeek V4.1 Flash"),
            "DeepSeek V4.1 Flash · 1 tok · stop: eos"
        )
    }

    private func stats(tokensPerSecond: Double) -> Stats {
        Stats(promptTokens: 8, genTokens: 4, promptTPS: 3,
              tokensPerSecond: tokensPerSecond, peakMemoryBytes: 0, stopReason: .eos)
    }

    func testDuplicatePhoneModelsUseMeasuredRouteAndKeepAvailableFallback() {
        let directory = URL(fileURLWithPath: "/models")
        let model = LLMCatalog.minicpmV47_35b
        let qwen36Direct = LLMVariant(
            quant: .other("UD-Q2_K_XL"), backend: .llamaCppGGUF, onDiskBytes: Qwen36GGUF.bytes,
            source: .init(huggingFaceRepo: "fixture/qwen36-direct", fileName: Qwen36GGUF.fileName,
                          localDirectory: directory)
        )
        let qwen36FTW = LLMVariant(
            quant: .other("2-bit"), backend: .llamaCppFTW, onDiskBytes: Qwen36FTW.bytes,
            source: .init(huggingFaceRepo: "fixture/qwen36-ftw", revision: Qwen36FTW.revision,
                          fileName: QwenFlashCheckpoint.ftwManifest, localDirectory: directory)
        )
        let qwen38Direct = LLMVariant(
            quant: .other("Q2_0"), backend: .llamaCppGGUF, onDiskBytes: 1,
            source: .init(huggingFaceRepo: "fixture/qwen38-direct", fileName: QwenFlashCheckpoint.shards[0].name,
                          localDirectory: directory)
        )
        let qwen38FTW = LLMVariant(
            quant: .other("2-bit"), backend: .llamaCppFTW, onDiskBytes: 1,
            source: .init(huggingFaceRepo: "fixture/qwen38-ftw", revision: QwenFlashCheckpoint.revision,
                          fileName: QwenFlashCheckpoint.ftwManifest, localDirectory: directory)
        )
        let choices = [qwen36FTW, qwen36Direct, qwen38Direct, qwen38FTW].map { (model, $0) }
        XCTAssertEqual(
            ModelDisplayLabel.preferredLocalChoices(choices, isReady: { _ in true }).map { $0.1.id },
            [qwen36Direct.id, qwen38FTW.id]
        )
        XCTAssertEqual(
            ModelDisplayLabel.preferredLocalChoices(choices, isReady: { $0 != qwen38FTW }).map { $0.1.id },
            [qwen36Direct.id, qwen38Direct.id]
        )
        XCTAssertEqual(ModelDisplayLabel.local(model, variant: qwen36FTW), "Qwen3.6 35B - 2-bit")
        XCTAssertEqual(ModelDisplayLabel.local(model, variant: model.defaultVariantValue), "MiniCPM-V 4.7 35B - 3-bit")
    }

    func testExpertPresetsShareModelTitleAndKeepDistinctChoices() {
        let model = LLMCatalog.minicpmV47_35b
        let directory = URL(fileURLWithPath: "/models/deepseek")
        let variants = DeepSeek41Checkpoint.variants(
            repository: "fixture/deepseek", firstFile: DeepSeek41Checkpoint.files[0].name, directory: directory
        )
        let choices = variants.map { (model, $0) }
        XCTAssertEqual(ModelDisplayLabel.preferredLocalChoices(choices + choices, isReady: { _ in true }).count, 3)
        XCTAssertEqual(Set(variants.map { ModelDisplayLabel.local(model, variant: $0) }), ["DeepSeek V4.1 Flash 763B - 2-bit"])
        XCTAssertEqual(Set(variants.compactMap(ModelDisplayLabel.expertDetail)), ["极速（2 专家）", "均衡（4 专家）", "完整（6 专家）"])
    }

    // MARK: StreamingState.hasAnyContent

    func testStreamingHasContentGate() {
        var s = StreamingState(messageID: UUID())
        XCTAssertFalse(s.hasAnyContent, "a fresh warming stream has nothing to show")
        s.answer = "hi"
        XCTAssertTrue(s.hasAnyContent)
        s.answer = ""; s.reasoning = "thinking"
        XCTAssertTrue(s.hasAnyContent)
        // A tool call before any text also counts as content (so we don't show the warming shimmer).
        s.reasoning = ""
        s.toolActivity = [ToolRun(name: "calculator", arguments: "{}")]
        XCTAssertTrue(s.hasAnyContent)
    }
}
