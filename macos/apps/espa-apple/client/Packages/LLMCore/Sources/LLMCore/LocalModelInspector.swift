// SPDX-License-Identifier: MIT
import Foundation

public enum LocalModelImportError: Error, LocalizedError {
    case invalid(String)
    public var errorDescription: String? {
        switch self { case .invalid(let message): message }
    }
}

/// Inspect only the location selected by the user. No copying, discovery outside that
/// location, conversion, downloads or inference happens here.
public enum LocalModelInspector {
    /// Coordinate provider URLs on a worker thread and read the URL returned by the provider.
    public static func coordinatedRead<Value>(at url: URL, _ read: (URL) throws -> Value) throws -> Value {
        #if canImport(Darwin)
        var coordinationError: NSError?
        var result: Result<Value, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinatedURL in
            result = Result { try read(coordinatedURL) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw LocalModelImportError.invalid("无法读取所选模型，请重新选择文件夹。") }
        return try result.get()
        #else
        return try read(url)
        #endif
    }

    public static func inspect(_ selectedURL: URL, identity: String = UUID().uuidString,
                               restoring previous: LLMVariant? = nil) throws -> LLMModel {
        guard selectedURL.isFileURL else { throw LocalModelImportError.invalid("请选择电脑上的模型文件或文件夹。") }
        let selected = selectedURL.standardizedFileURL
        let values = try selected.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        let flashFolder = values.isDirectory == true ? selected : selected.deletingLastPathComponent()
        let ftwIndex = QwenFlashCheckpoint.ftwManifest
        if selected.lastPathComponent == ftwIndex || (values.isDirectory == true &&
            FileManager.default.fileExists(atPath: selected.appendingPathComponent(ftwIndex).path)) {
            if try Qwen36FTW.recognizes(flashFolder) {
                let quant = QuantSpec.other("Q2_K_XL")
                let variant = LLMVariant(quant: quant, backend: .llamaCppFTW, onDiskBytes: Qwen36FTW.bytes,
                    source: ModelSource(huggingFaceRepo: "local/" + identity, revision: Qwen36FTW.revision,
                                        fileName: ftwIndex, localDirectory: flashFolder), identityScheme: .sourceArtifactV2)
                return LLMModel(id: "local-" + identity, displayName: "Qwen3.6-35B-A3B", family: .qwen,
                    publisher: "LUMI · Qwen", summary: "在 iPhone 上通过 LUMI 引擎运行本机 35B 权重。", license: .unknown,
                    architecture: unknownArchitecture(engine: .llamaCpp, context: 32768), variants: [variant], defaultVariant: quant)
            }
            throw LocalModelImportError.invalid("此格式需要独立的 LUMI 组件。")
        }
        let qwen36 = flashFolder.appendingPathComponent(Qwen36GGUF.fileName)
        if selected.lastPathComponent == Qwen36GGUF.fileName ||
            (values.isDirectory == true && FileManager.default.fileExists(atPath: qwen36.path)) {
            guard Qwen36GGUF.isComplete(in: flashFolder) else {
                throw LocalModelImportError.invalid("Qwen3.6 UD-Q2_K_XL GGUF 权重缺失或不完整。")
            }
            // Preserve selections made when this exact file was registered as generic GGUF.
            let prior = previous.flatMap { Qwen36GGUF.matches($0) ? $0 : nil }
            let quant = prior?.quant ?? .other("UD-Q2_K_XL")
            let variant = LLMVariant(quant: quant, backend: .llamaCppGGUF, onDiskBytes: Qwen36GGUF.bytes,
                source: ModelSource(huggingFaceRepo: "local/" + identity, revision: prior?.source.revision ?? Qwen36GGUF.revision,
                                    fileName: Qwen36GGUF.fileName, localDirectory: flashFolder), identityScheme: .sourceArtifactV2)
            return LLMModel(id: "local-" + identity, displayName: "Qwen3.6-35B-A3B", family: .qwen,
                publisher: "LUMI · Qwen", summary: "使用原始 UD-Q2_K_XL GGUF 在本机按需读取专家权重。", license: .unknown,
                architecture: unknownArchitecture(engine: .llamaCpp, context: 32768), variants: [variant], defaultVariant: quant)
        }
        let isFlashShard = QwenFlashCheckpoint.shards.contains { $0.name == selected.lastPathComponent }
        let hasFlashShards = values.isDirectory == true && QwenFlashCheckpoint.shards.contains {
            FileManager.default.fileExists(atPath: selected.appendingPathComponent($0.name).path)
        }
        if isFlashShard || hasFlashShards {
            let first = QwenFlashCheckpoint.shards[0].name
            guard QwenFlashCheckpoint.installationStamp(in: flashFolder, firstFile: first) != nil else {
                throw LocalModelImportError.invalid("请选择包含两片完整 Q2_0 GGUF 和 hc-Q5_0.gguf 的文件夹。")
            }
            let quant = QuantSpec.other("Q2_0")
            let variant = LLMVariant(quant: quant, backend: .llamaCppGGUF,
                onDiskBytes: QwenFlashCheckpoint.phoneFiles.reduce(0) { $0 + $1.size },
                source: ModelSource(huggingFaceRepo: "local/" + identity, revision: QwenFlashCheckpoint.revision,
                                    fileName: first, localDirectory: flashFolder), identityScheme: .sourceArtifactV2)
            return LLMModel(id: "local-" + identity, displayName: "Qwen3.8 Flash-Next", family: .qwen,
                publisher: "LUMI · Qwen", summary: "通过 LUMI Metal 引擎按需读取本机权重。", license: .unknown,
                architecture: unknownArchitecture(engine: .llamaCpp, context: QwenFlashCheckpoint.nativeContext),
                variants: [variant], defaultVariant: quant)
        }
        #if os(iOS)
        if let checkpoint = try DeepSeek41Checkpoint.inspect(selected, isDirectory: values.isDirectory == true) {
            let variants = DeepSeek41Checkpoint.variants(repository: "local/" + identity,
                firstFile: checkpoint.lastPathComponent, directory: flashFolder)
            let architecture = LLMArchitecture(modelType: DeepSeek41Checkpoint.architecture, swiftModelClass: "",
                hidden: 5120, layers: 40, vocab: 0, tieWordEmbeddings: false,
                attention: .fullAttention(kvHeads: 0, headDim: 0, layers: 0),
                nativeContext: DeepSeek41Checkpoint.contextLimit, thinkingCapable: false,
                eos: "<｜end▁of▁sentence｜>", chatTemplate: .repoFile("chat_template.jinja"),
                promptTemplate: .auto, reasoningStyle: .thinkTags)
            return LLMModel(id: "local-" + identity, displayName: "DeepSeek V4.1 Flash", family: .deepseek,
                publisher: "DeepSeek", summary: "iPhone 离线文本推理，可切换 2、4 或 6 个专家。",
                license: .mit, architecture: architecture, variants: variants, defaultVariant: variants[0].quant)
        }
        #endif
        let engine: EngineKind
        let directory: URL
        let fileName: String?
        var bytes: Int64 = 0
        var architecture: LLMArchitecture
        var quant = QuantSpec.other("本地权重")
        if values.isDirectory == true {
            engine = .mlx
            directory = selected
            fileName = nil
            let configURL = selected.appendingPathComponent("config.json")
            guard let configSize = try? configURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  configSize > 0, configSize <= 16_000_000,
                  let configData = try? Data(contentsOf: configURL),
                  let config = try? JSONSerialization.jsonObject(with: configData) as? [String: Any],
                  config["model_type"] is String || (config["text_config"] as? [String: Any])?["model_type"] is String
            else { throw LocalModelImportError.invalid("请选择包含有效 config.json 的完整 MLX 模型文件夹；GGUF 模型请直接选择 .gguf 文件。") }
            let fm = FileManager.default
            guard fm.fileExists(atPath: selected.appendingPathComponent("tokenizer.json").path)
                    || fm.fileExists(atPath: selected.appendingPathComponent("tokenizer.model").path)
            else { throw LocalModelImportError.invalid("模型缺少 tokenizer.json 或 tokenizer.model，请选择包含分词器的完整模型文件夹。") }
            let quantization = (config["quantization"] as? [String: Any]) ?? (config["quantization_config"] as? [String: Any])
            if let method = quantization?["quant_method"] as? String, ["awq", "gptq", "bitsandbytes"].contains(method.lowercased()) {
                throw LocalModelImportError.invalid("这是 \(method) 格式，请先转换为 MLX 权重，或选择 GGUF 文件。")
            }
            if let bits = quantization?["bits"] as? Int { quant = .other("\(bits)-bit") }
            let files = try fm.contentsOfDirectory(at: selected, includingPropertiesForKeys: [.fileSizeKey])
                .filter { $0.pathExtension.lowercased() == "safetensors" }
            guard !files.isEmpty else { throw LocalModelImportError.invalid("文件夹内没有 .safetensors 权重文件。") }
            if fm.fileExists(atPath: selected.appendingPathComponent("model.safetensors.index.json").path) {
                let index = selected.appendingPathComponent("model.safetensors.index.json")
                guard (try index.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max) <= 16_000_000,
                      let map = (try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])?["weight_map"] as? [String: String], !map.isEmpty
                else { throw LocalModelImportError.invalid("模型分片索引无效。") }
                let available = Set(files.map(\.lastPathComponent))
                guard Set(map.values).isSubset(of: available) else { throw LocalModelImportError.invalid("模型分片不完整，请补齐索引中列出的全部权重。") }
            }
            for file in files {
                let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size > 8 else { throw LocalModelImportError.invalid("权重文件为空或下载不完整：\(file.lastPathComponent)") }
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                guard try handle.read(upToCount: 8)?.count == 8 else { throw LocalModelImportError.invalid("无法读取模型权重，请重新选择并授权模型文件夹。") }
                let sum = bytes.addingReportingOverflow(Int64(size))
                guard !sum.overflow else { throw LocalModelImportError.invalid("权重文件大小超出支持范围。") }
                bytes = sum.partialValue
            }
            architecture = RemoteCatalog.parseMLXConfig(configData, fallback: unknownArchitecture(engine: .mlx))
                ?? unknownArchitecture(engine: .mlx)
        } else {
            engine = .llamaCpp
            directory = selected.deletingLastPathComponent()
            fileName = selected.lastPathComponent
            guard selected.pathExtension.lowercased() == "gguf", (values.fileSize ?? 0) > 24 else {
                throw LocalModelImportError.invalid("请选择有效的 .gguf 文件，或完整的 MLX 模型文件夹。")
            }
            let handle = try FileHandle(forReadingFrom: selected)
            defer { try? handle.close() }
            guard let header = try handle.read(upToCount: 8), header.count == 8,
                  Array(header.prefix(4)) == [0x47, 0x47, 0x55, 0x46],
                  [2, 3].contains(header[4]), header[5...7].allSatisfy({ $0 == 0 })
            else { throw LocalModelImportError.invalid("文件不是受支持的 GGUF v2/v3 权重，或下载尚未完成。") }
            bytes = Int64(values.fileSize ?? 0)
            architecture = unknownArchitecture(engine: engine)
        }
        let variant = LLMVariant(quant: quant, backend: engine == .mlx ? .mlxStock : .llamaCppGGUF,
            onDiskBytes: bytes,
            source: ModelSource(huggingFaceRepo: "local/" + identity, fileName: fileName, localDirectory: directory),
            identityScheme: .sourceArtifactV2)
        return LLMModel(id: "local-" + identity, displayName: selected.deletingPathExtension().lastPathComponent,
            family: RemoteCatalog.family(modelType: architecture.modelType), publisher: "本机文件",
            summary: "直接读取你选择的权重；不会复制或上传原文件。格式与架构的最终支持情况以加载结果为准。",
            license: .unknown, architecture: architecture, variants: [variant], defaultVariant: quant)
    }

    private static func unknownArchitecture(engine: EngineKind, context: Int = 4096) -> LLMArchitecture {
        LLMArchitecture(modelType: "generic", swiftModelClass: "", hidden: 0, layers: 0, vocab: 0,
            tieWordEmbeddings: false, attention: .fullAttention(kvHeads: 0, headDim: 0, layers: 0),
            // Conservative initial runtime budget until the engine reads the checkpoint metadata.
            nativeContext: context, thinkingCapable: true, eos: "", chatTemplate: .repoFile("chat_template.jinja"),
            promptTemplate: engine == .mlx ? .chatML : .auto, reasoningStyle: .thinkTags)
    }
}
