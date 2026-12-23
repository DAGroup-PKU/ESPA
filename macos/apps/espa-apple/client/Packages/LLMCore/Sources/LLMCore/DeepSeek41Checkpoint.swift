// SPDX-License-Identifier: MIT
import Foundation

public enum DeepSeek41Checkpoint {
    public static let architecture = "deepseek41"
    public static let revision = "deepseek41-iphone-gguf-v1"
    public static let fastRevision = "deepseek41-iphone-gguf-fast-v1"
    public static let balancedRevision = "deepseek41-iphone-gguf-balanced-v1"
    public static let installedDirectory = "DeepSeek41Weights"
    public static let contextLimit = 32_768 // its phone engine is built for 32K
    public static let frameworkPath = "ESPADeepSeek41.framework/ESPADeepSeek41"

    // ISTA-DASLab's six-shard llama.cpp layout. Exact sizes prevent a transfer in progress
    // from appearing in the model picker before it has all tensors.
    public static let files: [(name: String, size: Int64)] = [
        5_780_704, 39_535_781_184, 39_736_712_000, 39_036_908_384, 19_923_784_832, 110_595_290_816
    ].enumerated().map { index, size in
        ("DeepSeek-V4.1-Flash-1017-GSQ-RCO-IQ2_XXS-0000\(index + 1)-of-00006.gguf", size)
    }
    public static let totalBytes = files.reduce(Int64(0)) { $0 + $1.size }

    public static func matches(_ variant: LLMVariant) -> Bool {
        expertCount(for: variant) != nil
    }

    public static func expertCount(for variant: LLMVariant) -> Int32? {
        guard variant.backend == .llamaCppGGUF else { return nil }
        switch variant.source.revision {
        case fastRevision: return 2
        case balancedRevision: return 4
        case revision: return 6
        default: return nil
        }
    }

    public static func storagePath(_ variant: LLMVariant) -> String? {
        guard matches(variant) else { return nil }
        return variant.source.localDirectory?.resolvingSymlinksInPath().standardizedFileURL.path
    }

    public static func variants(repository: String, firstFile: String, directory: URL) -> [LLMVariant] {
        let presets: [(String, QuantSpec)] = [
            (balancedRevision, .other("IQ2_XXS · 均衡")),
            (fastRevision, .other("IQ2_XXS · 极速")),
            (revision, .other("IQ2_XXS"))
        ]
        return presets.map { preset in
            LLMVariant(quant: preset.1, backend: .llamaCppGGUF, onDiskBytes: totalBytes,
                source: ModelSource(huggingFaceRepo: repository, revision: preset.0,
                    fileName: firstFile, localDirectory: directory), identityScheme: .sourceArtifactV2)
        }
    }

    public static func inspect(_ selected: URL, isDirectory: Bool) throws -> URL? {
        let directory = isDirectory ? selected : selected.deletingLastPathComponent()
        let fm = FileManager.default
        let first = directory.appendingPathComponent(files[0].name)
        if isDirectory {
            guard fm.fileExists(atPath: first.path) else { return nil }
        } else {
            guard files.contains(where: { $0.name == selected.lastPathComponent }) else { return nil }
        }
        let resolvedDirectory = directory.resolvingSymlinksInPath().standardizedFileURL.path
        for shard in files {
            let file = directory.appendingPathComponent(shard.name).resolvingSymlinksInPath().standardizedFileURL
            guard file.deletingLastPathComponent().path == resolvedDirectory,
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, values.fileSize.map(Int64.init) == shard.size else {
                throw LocalModelImportError.invalid("缺少完整的 DeepSeek GGUF 分片：\(shard.name)")
            }
        }
        guard try hasCurrentHeader(first) else {
            throw LocalModelImportError.invalid("DeepSeek 分片格式不匹配。请选择 1017 GSQ-RCO IQ2_XXS 的新版 GGUF。")
        }
        return first
    }

    private static func hasCurrentHeader(_ file: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 128 * 1024),
              header.starts(with: [0x47, 0x47, 0x55, 0x46, 3, 0, 0, 0]) else { return false }
        var marker = Data("general.architecture".utf8)
        marker.append(contentsOf: [8, 0, 0, 0, 10, 0, 0, 0, 0, 0, 0, 0])
        marker.append(contentsOf: architecture.utf8)
        return header.range(of: marker) != nil &&
            header.range(of: Data("deepseek41.attention.kv_source_layers".utf8)) != nil
    }
}
