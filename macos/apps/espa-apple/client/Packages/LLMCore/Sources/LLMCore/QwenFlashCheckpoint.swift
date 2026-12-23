// SPDX-License-Identifier: MIT
import Foundation
import CryptoKit
import Darwin
#if os(iOS)
import os
#endif

/// The pinned Qwen flash checkpoint and the exact files in each supported package.
public enum QwenFlashCheckpoint {
    public struct Shard: Sendable {
        public let name: String
        public let size: Int64
        public let sha256: String
    }

    public static let repository = "ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF"
    public static let revision = "1868010e27505d4b8cc15970cdcc4dd76005d7de"
    // qwen4exp.context_length in the pinned GGUF's header.
    public static let nativeContext = 262_144
    #if os(iOS)
    public static let phoneExpertCacheTargetBytes: UInt64 = 2_250_000_000
    private static let phoneExpertAllocation = OSAllocatedUnfairLock(initialState: UInt64(0))

    public static var phoneExpertCacheBytes: UInt64 { phoneExpertAllocation.withLock { $0 } }

    public static func recordPhoneExpertCache(bytes: UInt64) {
        phoneExpertAllocation.withLock { $0 = bytes }
    }
    #endif
    public static let engineRevision = "4c7154be3c28f84c37a3d3cdd238bb17bda4ceb3"
    // SHA-256 of the bundled, unsigned ESPAQwen device runtime.
    public static let strataRevision = "f06ab6017801e6e531183e853fff0ad5391fbf3f204c3c68210a4c317faac697"
    public static let ftwDirectory = "Qwen3.8-Flash-Next-Q2_0-FTW"
    public static let ftwManifest = "freetoken_weight.json"
    private static let ftwEngineRevision = "qwen-flash-ftw-1"
    public static let ftwFiles: [(name: String, size: Int64)] = [
        ("config.json", 118), (ftwManifest, 484_240),
        ("freetoken-00000.ftw", 8_429_506_560), ("freetoken-00001.ftw", 8_433_459_200),
        ("freetoken-00002.ftw", 8_454_647_808), ("freetoken-00003.ftw", 8_474_750_976),
        ("freetoken-00004.ftw", 8_589_934_592), ("freetoken-00005.ftw", 8_589_934_592),
        ("freetoken-00006.ftw", 8_589_934_592), ("freetoken-00007.ftw", 6_862_602_240),
    ]
    public static let shards = [
        Shard(name: "Qwen3.8-Flash-Next-GSQ-RCO-Q2_0-00001-of-00002.gguf", size: 37_623_740_192,
              sha256: "69820c02ec7d0b45ef2ebb19d6620299db749fe2aded7f39f93c6b88b199b720"),
        Shard(name: "Qwen3.8-Flash-Next-GSQ-RCO-Q2_0-00002-of-00002.gguf", size: 28_800_138_432,
              sha256: "316b46f3a2dbd68c900f43136ab9449f9dcc3725dfd8c794847c204bc161e113")
    ]

    public static let hcPack = Shard(name: "hc-Q5_0.gguf", size: 443_697_888,
        sha256: "9522928fbb6bede31c5a1908390ed436cdbbfa2725a4096019deff7702d5fdef")
    public static let phoneFiles = shards + [hcPack]

    public static func matches(_ variant: LLMVariant) -> Bool {
        if matchesFTW(variant) { return true }
        guard let name = variant.source.fileName else { return false }
        return shards.contains { $0.name == URL(fileURLWithPath: name).lastPathComponent }
    }

    public static func matchesFTW(_ variant: LLMVariant) -> Bool {
        variant.backend == .llamaCppFTW && variant.source.fileName == ftwManifest
            && variant.source.revision == revision && variant.source.localDirectory != nil
    }

    /// Replacing a weight file or the inference backend invalidates its on-device qualification.
    public static func installationStamp(in root: URL, firstFile: String) -> String? {
        let directory = root.appendingPathComponent(firstFile).deletingLastPathComponent()
        let ftw = firstFile == ftwManifest
        var fields = ftw ? [revision, engineRevision, ftwEngineRevision] : [revision, strataRevision]
        let files = ftw ? ftwFiles : phoneFiles.map { (name: $0.name, size: $0.size) }
        for file in files {
            let url = directory.appendingPathComponent(file.name)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.size] as? NSNumber)?.int64Value == file.size,
                  let inode = attrs[.systemFileNumber] as? NSNumber,
                  let modified = attrs[.modificationDate] as? Date else { return nil }
            fields.append("\(inode.uint64Value)-\(modified.timeIntervalSince1970)")
        }
        return fields.joined(separator: ":")
    }

    /// Verify bytes on the device before using a new installation. Run off the main actor.
    public static func verifyShards(in directory: URL) throws {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 4 * 1024 * 1024, alignment: 4096)
        defer { buffer.deallocate() }
        for shard in phoneFiles {
            let input = try FileHandle(forReadingFrom: directory.appendingPathComponent(shard.name))
            defer { try? input.close() }
            #if os(iOS)
            // A full hash is a sequential verification pass, separate from inference's weight cache.
            _ = fcntl(input.fileDescriptor, F_NOCACHE, 1)
            #endif
            var hash = SHA256()
            while true {
                try Task.checkCancellation()
                let count = Darwin.read(input.fileDescriptor, buffer.baseAddress, buffer.count)
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<count]))
            }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == shard.sha256 else {
                throw LocalModelImportError.invalid("Qwen 权重校验失败，请重新传入 " + shard.name)
            }
        }
    }
}
