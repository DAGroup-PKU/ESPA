// SPDX-License-Identifier: MIT
import XCTest
import AppRuntime
@testable import LLMCore

final class LocalModelInspectorTests: XCTestCase {
    func testGGUFUsesOriginalLocationWithoutCopying() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("model.gguf")
        let bytes = Data([0x47, 0x47, 0x55, 0x46, 3, 0, 0, 0] + Array(repeating: 0, count: 24))
        try bytes.write(to: file)
        let model = try LocalModelInspector.inspect(file, identity: "test")
        XCTAssertEqual(model.defaultVariantValue.engine, .llamaCpp)
        XCTAssertEqual(model.defaultVariantValue.source.localDirectory?.path, root.path)
        XCTAssertEqual(model.defaultVariantValue.source.fileName, "model.gguf")
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["model.gguf"])
        let restored = try JSONDecoder().decode(LLMModel.self, from: JSONEncoder().encode(model))
        XCTAssertEqual(restored, model)
    }

    func testRejectsInvalidGGUFAndNetworkLocations() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gguf")
        try Data(repeating: 0, count: 40).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertThrowsError(try LocalModelInspector.inspect(file))
        XCTAssertThrowsError(try LocalModelInspector.inspect(URL(string: "https://example.com/model.gguf")!))
    }

    func testMLXValidatesTokenizerAndAllIndexedShards() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"model_type":"qwen3","hidden_size":128,"num_hidden_layers":2,"num_attention_heads":2,"max_position_embeddings":8192}"#.utf8).write(to: root.appendingPathComponent("config.json"))
        try Data(repeating: 0, count: 32).write(to: root.appendingPathComponent("model-1.safetensors"))
        XCTAssertThrowsError(try LocalModelInspector.inspect(root))
        try Data("{}".utf8).write(to: root.appendingPathComponent("tokenizer.json"))
        let model = try LocalModelInspector.inspect(root)
        XCTAssertEqual(model.defaultVariantValue.engine, .mlx)
        XCTAssertEqual(model.architecture.nativeContext, 8192)
        try Data(#"{"weight_map":{"w":"model-2.safetensors"}}"#.utf8).write(to: root.appendingPathComponent("model.safetensors.index.json"))
        XCTAssertThrowsError(try LocalModelInspector.inspect(root))
        try Data(#"{"weight_map":{"w":"../outside.safetensors"}}"#.utf8).write(to: root.appendingPathComponent("model.safetensors.index.json"))
        XCTAssertThrowsError(try LocalModelInspector.inspect(root))
    }

    func testDeepSeekImportRequiresAllSixCompleteShards() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let files = DeepSeek41Checkpoint.files
        let first = root.appendingPathComponent(files[0].name)
        var header = Data([0x47, 0x47, 0x55, 0x46, 3, 0, 0, 0])
        header.append(Data("general.architecture".utf8))
        header.append(contentsOf: [8, 0, 0, 0, 10, 0, 0, 0, 0, 0, 0, 0])
        header.append(Data("deepseek41".utf8))
        header.append(Data("deepseek41.attention.kv_source_layers".utf8))
        try header.write(to: first)
        XCTAssertThrowsError(try DeepSeek41Checkpoint.inspect(root, isDirectory: true))
        for (index, shard) in files.enumerated() {
            let file = root.appendingPathComponent(shard.name)
            if index != 0 { try Data().write(to: file) }
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: UInt64(shard.size))
            try handle.close()
        }

        XCTAssertEqual(try DeepSeek41Checkpoint.inspect(root, isDirectory: true), first)
        let modes = DeepSeek41Checkpoint.variants(repository: "local/fixture",
            firstFile: first.lastPathComponent, directory: root)
        XCTAssertEqual(modes.compactMap(DeepSeek41Checkpoint.expertCount(for:)), [4, 2, 6])
        XCTAssertEqual(Set(modes.map(\.id)).count, 3)
        XCTAssertTrue(modes.allSatisfy { $0.requiredFileNames == files.map(\.name) })
        XCTAssertEqual(modes[1].source.revision, "deepseek41-iphone-gguf-fast-v1")
        XCTAssertEqual(modes[2].source.revision, "deepseek41-iphone-gguf-v1")
        let last = root.appendingPathComponent(files[5].name)
        XCTAssertEqual(try DeepSeek41Checkpoint.inspect(last, isDirectory: false), first)
        try Data("partial".utf8).write(to: last)
        XCTAssertThrowsError(try DeepSeek41Checkpoint.inspect(root, isDirectory: true))
    }

    func testQwen36PagerRecognizesPinnedGGUFFileAndFolderAndRestoresOldID() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(Qwen36GGUF.fileName)
        try Data([0x47, 0x47, 0x55, 0x46, 3, 0, 0, 0]).write(to: file)
        XCTAssertThrowsError(try LocalModelInspector.inspect(file))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(Qwen36GGUF.bytes))
        try handle.close()
        let model = try LocalModelInspector.inspect(file, identity: "q36")
        XCTAssertEqual(try LocalModelInspector.inspect(root, identity: "q36"), model)
        XCTAssertTrue(Qwen36GGUF.matches(model.defaultVariantValue))
        XCTAssertFalse(Qwen36FTW.matches(model.defaultVariantValue))
        let old = LLMVariant(quant: .other("本地权重"), backend: .llamaCppGGUF, onDiskBytes: Qwen36GGUF.bytes,
            source: ModelSource(huggingFaceRepo: "local/q36", fileName: Qwen36GGUF.fileName, localDirectory: root),
            identityScheme: .sourceArtifactV2)
        let restored = try LocalModelInspector.inspect(file, identity: "q36", restoring: old)
        XCTAssertEqual(restored.defaultVariantValue.id, old.id)
        XCTAssertTrue(Qwen36GGUF.matches(restored.defaultVariantValue))
    }

    func testLegacySourceDecodesWithoutLocalAccess() throws {
        let source = try JSONDecoder().decode(ModelSource.self, from: Data(#"{"huggingFaceRepo":"org/model"}"#.utf8))
        XCTAssertNil(source.localDirectory)
        XCTAssertEqual(source.revision, "main")
    }

    func testFlashImportRequiresBothPinnedShardsAndResolvesTheFirst() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (index, shard) in QwenFlashCheckpoint.phoneFiles.enumerated() {
            let url = root.appendingPathComponent(shard.name)
            try Data("GGUF".utf8).write(to: url)
            XCTAssertThrowsError(try LocalModelInspector.inspect(root))
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(shard.size))
            try handle.close()
            if index == 0 { XCTAssertThrowsError(try LocalModelInspector.inspect(url)) }
        }
        let second = root.appendingPathComponent(QwenFlashCheckpoint.shards[1].name)
        let model = try LocalModelInspector.inspect(second, identity: "fixture")
        let variant = try XCTUnwrap(model.variants.first)
        XCTAssertEqual(model.architecture.nativeContext, 262_144)
        let desktop = DeviceTier(physicalMemoryBytes: 64_000_000_000, isPhone: false)
        let phone = DeviceTier(physicalMemoryBytes: 12_000_000_000, isPhone: true)
        XCTAssertEqual(ContextPolicy.effective(requested: 0, model: model, variant: variant, device: desktop), 262_144)
        XCTAssertEqual(ContextPolicy.effective(requested: 131_072, model: model, variant: variant, device: phone), ContextPolicy.unifiedChatContext)
        XCTAssertEqual(variant.requiredFileNames, QwenFlashCheckpoint.phoneFiles.map(\.name))
        XCTAssertEqual(variant.source.fileName, QwenFlashCheckpoint.shards[0].name)
        XCTAssertEqual(variant.totalOnDiskBytes, 66_867_576_512)
        let stamp = QwenFlashCheckpoint.installationStamp(in: root, firstFile: variant.requiredFileNames[0])
        XCTAssertNotNil(stamp)
        try FileManager.default.removeItem(at: root.appendingPathComponent(QwenFlashCheckpoint.hcPack.name))
        XCTAssertNil(QwenFlashCheckpoint.installationStamp(in: root, firstFile: variant.requiredFileNames[0]))
    }

    func testFlashFTWImportRejectsIncompleteOrUnverifiedPackages() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manifest = root.appendingPathComponent(QwenFlashCheckpoint.ftwManifest)
        try Data("{}".utf8).write(to: manifest)
        XCTAssertThrowsError(try LocalModelInspector.inspect(root))
        XCTAssertNil(QwenFlashCheckpoint.installationStamp(in: root, firstFile: manifest.lastPathComponent))

        for file in QwenFlashCheckpoint.ftwFiles {
            let url = root.appendingPathComponent(file.name)
            try Data().write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(file.size))
            try handle.close()
        }
        XCTAssertNotNil(QwenFlashCheckpoint.installationStamp(in: root, firstFile: manifest.lastPathComponent))
        XCTAssertThrowsError(try LocalModelInspector.inspect(manifest))
    }
}
