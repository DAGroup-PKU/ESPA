// SPDX-License-Identifier: MIT
import CryptoKit
import Darwin
import Foundation

/// Publishes a complete USB transfer in the App's own Documents directory. The model still has to
/// pass the existing full payload and generation qualification before it becomes selectable.
public enum QwenFlashTransferStage {
    public static let incomingDirectory = QwenFlashCheckpoint.ftwDirectory + "-Incoming"
    public static let receiptFile = "dapa-ftw-transfer.json"
    private static let manifestSHA256 = "e3adaab256a4e928c2125fbbd437bfbac77573c95ed0100fe63f9d25452e4fba"

    private struct Receipt: Decodable {
        let version: Int
        let manifestSHA256: String
        let fileSizes: [String: Int64]
    }

    public static func promote(in documents: URL) throws -> URL {
        try promote(in: documents, fileSizes: Dictionary(uniqueKeysWithValues: QwenFlashCheckpoint.ftwFiles),
                    manifestSHA256: manifestSHA256)
    }

    static func promote(in documents: URL, fileSizes: [String: Int64], manifestSHA256: String) throws -> URL {
        let pending = documents.appendingPathComponent(incomingDirectory, isDirectory: true)
        let destination = documents.appendingPathComponent(QwenFlashCheckpoint.ftwDirectory, isDirectory: true)
        let fm = FileManager.default
        let attributes = try pending.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard documents.isFileURL, !fm.fileExists(atPath: destination.path),
              attributes.isDirectory == true, attributes.isSymbolicLink == false else {
            throw LocalModelImportError.invalid("无法导入暂存的 FTW 文件夹，请检查本机模型位置。")
        }
        let receiptURL = pending.appendingPathComponent(receiptFile)
        let receiptData = try readSmallFile(receiptURL, maximum: 16 * 1024)
        let receipt = try JSONDecoder().decode(Receipt.self, from: receiptData)
        let fileNames = Set(try fm.contentsOfDirectory(atPath: pending.path))
        guard receipt.version == 1, receipt.manifestSHA256 == manifestSHA256, receipt.fileSizes == fileSizes,
              fileNames == Set(fileSizes.keys).union([receiptFile]) else {
            throw LocalModelImportError.invalid("FTW 暂存清单与已传输的文件不一致。")
        }
        for (name, size) in fileSizes {
            let file = pending.appendingPathComponent(name)
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false, values.fileSize.map(Int64.init) == size else {
                throw LocalModelImportError.invalid("FTW 暂存文件不完整：\(name)")
            }
        }
        let manifest = try readSmallFile(pending.appendingPathComponent(QwenFlashCheckpoint.ftwManifest), maximum: 4 * 1024 * 1024)
        let digest = SHA256.hash(data: manifest).map { String(format: "%02x", $0) }.joined()
        guard digest == manifestSHA256 else {
            throw LocalModelImportError.invalid("FTW 暂存清单校验失败。")
        }
        guard renamex_np(pending.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return destination
    }

    private static func readSmallFile(_ file: URL, maximum: Int) throws -> Data {
        let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size > 0, size <= maximum else {
            throw LocalModelImportError.invalid("FTW 传输回执或清单无效。")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: maximum + 1), data.count == size else {
            throw LocalModelImportError.invalid("读取期间 FTW 传输回执或清单发生变化。")
        }
        return data
    }
}
