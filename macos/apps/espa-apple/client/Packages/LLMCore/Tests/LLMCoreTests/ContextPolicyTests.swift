// SPDX-License-Identifier: MIT

import XCTest
@testable import LLMCore
import AppRuntime

/// The context ladder is bounded by two different ceilings — the checkpoint's training length and the
/// device's RAM — and the bug worth guarding is conflating them.
final class ContextPolicyTests: XCTestCase {

    func testAutomaticContextUsesModelCapacity() {
        let checkpoint = model(native: 262_144)
        let desktop = DeviceTier(physicalMemoryBytes: 64_000_000_000, isPhone: false)
        XCTAssertEqual(ContextPolicy.effective(requested: 0, model: checkpoint, device: desktop), 262_144)
        let variant = checkpoint.variants[0]
        XCTAssertEqual(ContextPolicy.effective(requested: 0, model: checkpoint, variant: variant, device: desktop),
                       ContextPolicy.taskCapacity(for: checkpoint, variant: variant, device: desktop))
    }

    func testDeepSeekPagedCheckpointUsesItsPhoneContextLimit() {
        let checkpoint = model(native: 131_072)
        let variant = DeepSeek41Checkpoint.variants(
            repository: "local/deepseek-context-test",
            firstFile: DeepSeek41Checkpoint.files[0].name,
            directory: FileManager.default.temporaryDirectory
        )[0]
        let phone = DeviceTier(physicalMemoryBytes: 12_000_000_000, isPhone: true)
        XCTAssertEqual(ContextPolicy.chatWindow(requested: 0, model: checkpoint, variant: variant, device: phone), 32_768)
        // A smaller saved request is raised to the unified window, which this engine caps at its 32K.
        XCTAssertEqual(ContextPolicy.chatWindow(requested: 8_192, model: checkpoint, variant: variant, device: phone), 32_768)
        XCTAssertEqual(ContextPolicy.largestFitting(model: checkpoint, variant: variant, device: phone), 32_768)
        XCTAssertTrue(ContextPolicy.fits(model: checkpoint, variant: variant, device: phone, context: 32_768))
        XCTAssertFalse(ContextPolicy.fits(model: checkpoint, variant: variant, device: phone, context: 32_769))
    }

    func testPagedPhoneModelsUseTheirOperationalContextWindows() {
        let phone = DeviceTier(physicalMemoryBytes: 12_000_000_000, isPhone: true)
        let qwen = model(native: QwenFlashCheckpoint.nativeContext)
        let qwenGGUF = LLMVariant(
            quant: .other("Q2_0"), backend: .llamaCppGGUF, onDiskBytes: 1,
            source: .init(huggingFaceRepo: "local/qwen38", fileName: QwenFlashCheckpoint.shards[0].name)
        )
        let qwenFTW = LLMVariant(
            quant: .other("2-bit"), backend: .llamaCppFTW, onDiskBytes: 1,
            source: .init(huggingFaceRepo: "local/qwen38-ftw", revision: QwenFlashCheckpoint.revision,
                          fileName: QwenFlashCheckpoint.ftwManifest,
                          localDirectory: FileManager.default.temporaryDirectory)
        )
        let mini = LLMCatalog.minicpmV47_35b
        for (model, variant, limit) in [
            (qwen, qwenGGUF, ContextPolicy.unifiedChatContext),
            (qwen, qwenFTW, ContextPolicy.unifiedChatContext),
            (mini, mini.defaultVariantValue, ContextPolicy.unifiedChatContext),
            (LLMCatalog.qwen35_4b, LLMCatalog.qwen35_4b.defaultVariantValue, ContextPolicy.unifiedChatContext),
        ] {
            XCTAssertEqual(ContextPolicy.chatWindow(requested: 0, model: model, variant: variant, device: phone), limit)
            XCTAssertEqual(ContextPolicy.chatWindow(requested: 131_072, model: model, variant: variant, device: phone), limit)
            // Large and small models share one window: a smaller saved request is raised to it.
            XCTAssertEqual(ContextPolicy.chatWindow(requested: 4_096, model: model, variant: variant, device: phone), limit)
            XCTAssertEqual(ContextPolicy.options(for: model, device: phone).last, limit)
            XCTAssertEqual(ContextPolicy.taskCapacity(for: model, variant: variant, device: phone), limit)
            XCTAssertTrue(ContextPolicy.fits(model: model, variant: variant, device: phone, context: limit))
            XCTAssertFalse(ContextPolicy.fits(model: model, variant: variant, device: phone, context: limit + 1))
        }
    }

    func testPhoneWindowRespectsSystemAndNativeModelLimits() {
        let phone = DeviceTier(physicalMemoryBytes: 12_000_000_000, isPhone: true)
        let apple = LLMCatalog.appleSystem
        XCTAssertEqual(ContextPolicy.chatWindow(requested: 0, model: apple, variant: apple.defaultVariantValue,
                                                device: phone), 4_096)
        XCTAssertEqual(ContextPolicy.options(for: apple, device: phone).last, 4_096)
        let desktop = DeviceTier(physicalMemoryBytes: 64_000_000_000, isPhone: false)
        XCTAssertEqual(ContextPolicy.options(for: model(native: 262_144), device: desktop).last, 262_144)
    }

    /// A dense 8B-ish model with a settable native context.
    private func model(native: Int) -> LLMModel {
        LLMModel(id: "t", displayName: "T", family: .qwen, publisher: "p", summary: "s", license: .apache2,
                 architecture: LLMArchitecture(
                    modelType: "qwen3", swiftModelClass: "Qwen3Model", hidden: 4096, layers: 36,
                    vocab: 151_669, tieWordEmbeddings: false,
                    attention: .fullAttention(kvHeads: 8, headDim: 128, layers: 36),
                    nativeContext: native, thinkingCapable: false, eos: "<|im_end|>",
                    chatTemplate: .repoFile("chat_template.jinja")),
                 variants: [LLMVariant(quant: .ternary2bit, backend: .mlxStock, onDiskBytes: 4_500_000_000,
                                       source: ModelSource(huggingFaceRepo: "r"))],
                 defaultVariant: .ternary2bit)
    }

    func testOptionsStopAtTheModelsNativeContext() {
        XCTAssertEqual(ContextPolicy.options(for: model(native: 8192)), [2048, 4096, 8192])
        let desktop = DeviceTier(physicalMemoryBytes: 64_000_000_000, isPhone: false)
        // Models trained past the unified window offer only rungs from it upward.
        XCTAssertEqual(ContextPolicy.options(for: model(native: 262_144), device: desktop), [65_536, 102_400, 131_072, 262_144])
    }

    func testOptionsIncludeANonPowerOfTwoNativeMax() {
        // A 40K model should still be able to ask for all 40K.
        let desktop = DeviceTier(physicalMemoryBytes: 64_000_000_000, isPhone: false)
        let options = ContextPolicy.options(for: model(native: 40_000), device: desktop)
        XCTAssertEqual(options.last, 40_000)
        XCTAssertEqual(options.dropLast(), [2048, 4096, 8192, 16_384, 32_768])
    }

    func testEffectiveClampsToTheModelNotThroughIt() {
        // The live case: a global 32K setting aimed at a 4K community checkpoint.
        XCTAssertEqual(ContextPolicy.effective(requested: 32_768, model: model(native: 4096)), 4096)
        // A request above the unified window stands; one below it is raised to it.
        XCTAssertEqual(ContextPolicy.effective(requested: 131_072, model: model(native: 262_144)), 131_072)
        XCTAssertEqual(ContextPolicy.effective(requested: 8192, model: model(native: 262_144)), ContextPolicy.unifiedChatContext)
        XCTAssertEqual(ContextPolicy.effective(requested: 1, model: model(native: 262_144)), ContextPolicy.unifiedChatContext)
    }

    func testLargestFittingIsBoundedByRAMNotTheCheckpoint() {
        let m = model(native: 262_144)          // trained to 256K…
        let phone = DeviceTier(physicalMemoryBytes: 8_000_000_000, isPhone: true)
        let onPhone = ContextPolicy.largestFitting(model: m, variant: m.variants[0], device: phone)
        XCTAssertLessThan(onPhone, 262_144, "…but an 8 GB phone can't hold 256K of KV for a 4.5 GB model")
        // A Mac with room holds strictly more than the phone does.
        let mac = DeviceTier(physicalMemoryBytes: 64_000_000_000, isPhone: false)
        let onMac = ContextPolicy.largestFitting(model: m, variant: m.variants[0], device: mac)
        XCTAssertGreaterThan(onMac, onPhone)
        XCTAssertTrue(ContextPolicy.fits(model: m, variant: m.variants[0], device: mac, context: onMac))
    }

    /// `.tight(maxContext:)` is `isSupported == true` even when the requested context is far past
    /// `maxContext` — "the weights fit", not "this context fits". Reading it as the latter is what makes a
    /// 256K rung look fine on a phone, so `fits` must consult `maxContext`.
    func testFitsIsNotTheSameQuestionAsIsSupported() {
        let m = model(native: 262_144)
        let phone = DeviceTier(physicalMemoryBytes: 8_000_000_000, isPhone: true)
        let plan = LLMMemoryGovernor.plan(model: m, variant: m.variants[0], device: phone, context: 262_144)
        XCTAssertTrue(plan.isSupported, "the governor says the weights fit…")
        XCTAssertFalse(ContextPolicy.fits(model: m, variant: m.variants[0], device: phone, context: 262_144),
                       "…but 256K of KV does not, and that's the question the ladder asks")
    }
}
