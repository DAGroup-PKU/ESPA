// SPDX-License-Identifier: MIT
import CryptoKit
import Foundation
import XCTest
@testable import LLMCore

final class QwenFlashTransferStageTests: XCTestCase {
    func testPromotesTheExactSealedFolderAndPreservesTheExistingDestination() throws {
        let (documents, files, digest) = try fixture()
        defer { try? FileManager.default.removeItem(at: documents) }
        let pending = documents.appendingPathComponent(QwenFlashTransferStage.incomingDirectory)
        let destination = documents.appendingPathComponent(QwenFlashCheckpoint.ftwDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        XCTAssertThrowsError(try QwenFlashTransferStage.promote(in: documents, fileSizes: files, manifestSHA256: digest))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.path))
        try FileManager.default.removeItem(at: destination)

        let result = try QwenFlashTransferStage.promote(in: documents, fileSizes: files, manifestSHA256: digest)
        XCTAssertEqual(result.standardizedFileURL.path, destination.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        XCTAssertEqual(try Data(contentsOf: result.appendingPathComponent("freetoken-00000.ftw")), Data([0, 1, 2]))
    }

    func testManifestTamperingOrTruncatedWeightsDoNotPublish() throws {
        let (documents, files, digest) = try fixture()
        defer { try? FileManager.default.removeItem(at: documents) }
        let pending = documents.appendingPathComponent(QwenFlashTransferStage.incomingDirectory)
        let destination = documents.appendingPathComponent(QwenFlashCheckpoint.ftwDirectory)
        let weight = pending.appendingPathComponent("freetoken-00000.ftw")
        try Data([0, 1]).write(to: weight)
        XCTAssertThrowsError(try QwenFlashTransferStage.promote(in: documents, fileSizes: files, manifestSHA256: digest))
        try Data([0, 1, 2]).write(to: weight)
        let manifest = pending.appendingPathComponent(QwenFlashCheckpoint.ftwManifest)
        try Data(repeating: 0, count: Int(files[QwenFlashCheckpoint.ftwManifest]!)).write(to: manifest)
        XCTAssertThrowsError(try QwenFlashTransferStage.promote(in: documents, fileSizes: files, manifestSHA256: digest))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    private func fixture() throws -> (URL, [String: Int64], String) {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let pending = documents.appendingPathComponent(QwenFlashTransferStage.incomingDirectory, isDirectory: true)
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        let files: [String: Data] = [QwenFlashCheckpoint.ftwManifest: Data("synthetic FTW manifest".utf8),
                                     "config.json": Data("{}".utf8), "freetoken-00000.ftw": Data([0, 1, 2])]
        for (name, bytes) in files { try bytes.write(to: pending.appendingPathComponent(name)) }
        let sizes = files.mapValues { Int64($0.count) }
        let manifest = try XCTUnwrap(files[QwenFlashCheckpoint.ftwManifest])
        let digest = SHA256.hash(data: manifest).map { String(format: "%02x", $0) }.joined()
        let seal: [String: Any] = ["version": 1, "manifestSHA256": digest, "fileSizes": sizes]
        try JSONSerialization.data(withJSONObject: seal).write(to: pending.appendingPathComponent(QwenFlashTransferStage.receiptFile))
        return (documents, sizes, digest)
    }
}
