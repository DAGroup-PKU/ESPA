// SPDX-License-Identifier: MIT
import CryptoKit
import Foundation

/// Original Unsloth checkpoint consumed directly by the LUMI iOS expert pager.
public enum Qwen36GGUF {
    public static let fileName = "Qwen3.6-35B-A3B-UD-Q2_K_XL.gguf"
    public static let bytes: Int64 = 12_290_628_576
    static let revision = "a483e9e6cbd595906af30beda3187c2663a1118c"

    public static func isComplete(in directory: URL) -> Bool {
        let file = directory.appendingPathComponent(fileName)
        let info = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        return info?.isRegularFile == true && info?.isSymbolicLink == false && info?.fileSize == Int(bytes)
    }

    public static func matches(_ variant: LLMVariant) -> Bool {
        variant.backend == .llamaCppGGUF && variant.source.localDirectory != nil
            && variant.source.fileName == fileName && variant.onDiskBytes == bytes
    }
}

/// The mixed-codec archive qualified with the local Qwen3.6 expert pager.
public enum Qwen36FTW {
    public static let revision = "8dc4c7b64d1104040691d034eabde7f13d155b5c80afc8b83928baa315076006"
    public static let shard = "freetoken-00000.ftw"
    public static let bytes: Int64 = 12_291_039_232

    public static func matches(_ variant: LLMVariant) -> Bool {
        variant.backend == .llamaCppFTW && variant.source.revision == revision
            && variant.source.fileName == QwenFlashCheckpoint.ftwManifest && variant.source.localDirectory != nil
    }

    public static func isPhoneFTW(_ variant: LLMVariant) -> Bool {
        matches(variant) || QwenFlashCheckpoint.matchesFTW(variant)
    }

    static func recognizes(_ directory: URL) throws -> Bool {
        let index = directory.appendingPathComponent(QwenFlashCheckpoint.ftwManifest)
        guard let size = try? index.resourceValues(forKeys: [.fileSizeKey]).fileSize, size == 178227 else { return false }
        guard SHA256.hash(data: try Data(contentsOf: index)).map({ String(format: "%02x", $0) }).joined() == revision else { return false }
        let file = try directory.appendingPathComponent(shard).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard file.isRegularFile == true, file.isSymbolicLink != true, file.fileSize.map(Int64.init) == bytes else {
            throw LocalModelImportError.invalid("Qwen3.6 FTW 权重文件缺失或不完整。")
        }
        return true
    }
}

extension Qwen36FTW {
    private struct Plan: Decodable {
        struct Tensor: Decodable {
            let global_off: UInt64
            let nbytes: Int
            let sha256: String
        }
        let total_bytes: UInt64
        let tensors: [Tensor]
    }

    /// Repack the installed quantization without loading a model or rewriting its original weights.
    public static func migrate(source: URL, destination: URL, manifest: Data) throws -> URL {
        let fm = FileManager.default
        if try recognizes(destination) { return destination }
        guard SHA256.hash(data: manifest).map({ String(format: "%02x", $0) }).joined() == revision,
              try source.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(Qwen36GGUF.bytes) else {
            throw LocalModelImportError.invalid("此迁移需要原版 Qwen3.6 UD-Q2_K_XL 完整权重。")
        }
        let plan = try JSONDecoder().decode(Plan.self, from: manifest)
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".qwen36-" + UUID().uuidString)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temporary) }
        let payload = temporary.appendingPathComponent(shard)
        try Data().write(to: payload)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: payload)
        defer { try? output.close() }
        var offset: UInt64 = 0
        for tensor in plan.tensors {
            try input.seek(toOffset: offset)
            try output.seek(toOffset: tensor.global_off)
            var left = tensor.nbytes
            var hash = SHA256()
            while left > 0 {
                try Task.checkCancellation()
                guard let data = try input.read(upToCount: min(left, 4 << 20)), !data.isEmpty else {
                    throw LocalModelImportError.invalid("Qwen3.6 源文件不完整。")
                }
                hash.update(data: data)
                try output.write(contentsOf: data)
                left -= data.count
            }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == tensor.sha256 else {
                throw LocalModelImportError.invalid("Qwen3.6 源权重校验失败。")
            }
            offset += (UInt64(tensor.nbytes) + 31) / 32 * 32
        }
        try output.truncate(atOffset: plan.total_bytes)
        try output.synchronize()
        try manifest.write(to: temporary.appendingPathComponent(QwenFlashCheckpoint.ftwManifest), options: .atomic)
        try fm.moveItem(at: temporary, to: destination)
        return destination
    }
}
