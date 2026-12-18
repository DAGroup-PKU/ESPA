// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import MobileLLMUI

final class NativeBotAppearanceTests: XCTestCase {
    func testCatalogBotDecodesWebAppearanceAndLegacyPayloads() throws {
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(NativeChatBot.self, from: Data(#"{"id":"bot-a","name":"A"}"#.utf8))
        XCTAssertEqual(legacy, NativeChatBot(id: "bot-a", name: "A"))
        let profile = try decoder.decode(NativeChatBot.self, from: Data(#"""
        {"id":"bot-a","name":"A","color":"#8B5CF6::shape_10","avatarSet":"rakazo",
         "description":"Research","pinned":true,"tools":[{"id":"time","name":"Time","available":true}]}
        """#.utf8))
        let appearance = NativeBotAppearance(id: profile.id, color: profile.color, avatarSet: profile.avatarSet)
        XCTAssertEqual(profile.description, "Research")
        XCTAssertTrue(profile.pinned)
        XCTAssertEqual(profile.tools.map(\.id), ["time"])
        XCTAssertEqual(appearance.rgb, 0xA97EFE)
        XCTAssertEqual(appearance.shape, 2)
        XCTAssertFalse(appearance.plated)
        XCTAssertEqual(try decoder.decode(NativeChatBot.self, from: JSONEncoder().encode(profile)), profile)
    }

    func testWebIdentityFamiliesAndCustomColors() {
        let organic = NativeBotAppearance(id: "a", color: "#a4F", avatarSet: "organic")
        XCTAssertEqual(organic.shape, 6)
        XCTAssertEqual(organic.rgb, 0xAA44FF)
        let plated = NativeBotAppearance(id: "a", color: "#10B981", avatarSet: "rakazo")
        XCTAssertEqual(plated.shape, 1)
        XCTAssertEqual(plated.rgb, 0x00C972)
        XCTAssertTrue(plated.plated)
    }

    func testOnlyBoundedInlineRasterPhotosAreRead() {
        let gif = "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"
        XCTAssertEqual(NativeBotPhoto.preview("data:image/gif;base64," + gif)?.width, 1)
        XCTAssertNil(NativeBotPhoto.preview("data:image/png;base64," + gif))
        XCTAssertNil(NativeBotPhoto.preview("data:image/svg+xml;base64," + gif))
        XCTAssertNil(NativeBotPhoto.preview("https://example.invalid/avatar.png"))
        XCTAssertNil(NativeBotPhoto.preview("data:image/gif;base64," + String(repeating: "A", count: 200_000)))
    }

    func testImportedPhotoIsCenterCroppedAndReencodedWithoutSourceMetadata() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 300, height: 100, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 100))
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        context.fill(CGRect(x: 95, y: 0, width: 110, height: 100))
        let image = try XCTUnwrap(context.makeImage())
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(fixture as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "private fixture"],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let value = try NativeBotPhoto.importFile(fixture)
        XCTAssertTrue(value.hasPrefix("data:image/png;base64,"))
        XCTAssertLessThanOrEqual(value.utf8.count, NativeBotPhoto.maxValueBytes)
        let preview = try XCTUnwrap(NativeBotPhoto.preview(value))
        XCTAssertEqual(preview.width, 256)
        XCTAssertEqual(preview.height, 256)
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { bytes in
            let sample = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                                 bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            sample.draw(preview, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        XCTAssertGreaterThan(pixel[1], 220)
        XCTAssertLessThan(pixel[0], 30)
        let base64 = try XCTUnwrap(value.split(separator: ",").last)
        let bytes = try XCTUnwrap(Data(base64Encoded: String(base64)))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        let details = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        XCTAssertNil(details?[kCGImagePropertyExifDictionary])
    }

    func testPhotoImportRejectsInvalidAndOversizedFiles() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: fixture) }
        try Data("not a photo".utf8).write(to: fixture)
        XCTAssertThrowsError(try NativeBotPhoto.importFile(fixture)) {
            XCTAssertEqual($0 as? NativeBotPhoto.ImportError, .unsupported)
        }
        let file = try FileHandle(forWritingTo: fixture)
        try file.truncate(atOffset: 33 * 1024 * 1024)
        try file.close()
        XCTAssertThrowsError(try NativeBotPhoto.importFile(fixture)) {
            XCTAssertEqual($0 as? NativeBotPhoto.ImportError, .tooLarge)
        }
    }

    func testIdleMotionRedrawsOnlyDuringTheBlinkAndEndsWithOpenEyes() {
        let blink = NativeBotBlinkSchedule(period: 6, offset: 0)
        let start = Date(timeIntervalSinceReferenceDate: 1)
        let frames = Array(blink.entries(from: start, mode: .normal).prefix(8))
            .map(\.timeIntervalSinceReferenceDate)
        XCTAssertEqual(frames[0], 6, accuracy: 0.001)
        XCTAssertEqual(blink.scale(at: frames[3]), 0.12, accuracy: 0.001)
        XCTAssertEqual(blink.scale(at: frames[6]), 1, accuracy: 0.001)
        XCTAssertEqual(frames[7], 12, accuracy: 0.001)
    }
}
