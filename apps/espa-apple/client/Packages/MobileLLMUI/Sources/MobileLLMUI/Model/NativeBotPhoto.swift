// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum NativeBotPhoto {
    static let maxValueBytes = 200_000
    private static let maxFileBytes = 32 * 1024 * 1024
    private static let pngPrefix = "data:image/png;base64,"
    private static let storedTypes: [String: UTType] = [
        "data:image/png;base64": .png, "data:image/jpeg;base64": .jpeg,
        "data:image/webp;base64": .webP, "data:image/gif;base64": .gif,
    ]
    private static let importTypes: Set<String> = Set(
        [UTType.png, .jpeg, .webP, .gif, .heic, .heif, .tiff].map(\.identifier)
    )

    enum ImportError: LocalizedError {
        case unsupported, tooLarge

        var errorDescription: String? {
            switch self {
            case .unsupported: "无法读取这张图片。请选择 PNG、JPEG、HEIC、WebP、GIF 或 TIFF。"
            case .tooLarge: "图片过大，请选择小于 32 MB、最长边不超过 8192 像素的图片。"
            }
        }
    }

    static func isPicture(_ value: String?) -> Bool { value?.hasPrefix("data:image/") == true }

    static func preview(_ value: String?) -> CGImage? {
        guard let value, value.utf8.count <= maxValueBytes, let comma = value.firstIndex(of: ","),
              let type = storedTypes[String(value[..<comma])],
              let data = Data(base64Encoded: String(value[value.index(after: comma)...])),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == type.identifier,
              let (width, height) = dimensions(of: source), max(width, height) <= 4096
        else { return nil }
        return thumbnail(of: source, limit: 256)
    }

    static func importFile(_ url: URL) throws -> String {
        guard url.isFileURL else { throw ImportError.unsupported }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw ImportError.unsupported }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard try handle.seekToEnd() <= maxFileBytes else { throw ImportError.tooLarge }
        try handle.seek(toOffset: 0)
        guard let data = try handle.read(upToCount: maxFileBytes + 1), !data.isEmpty
        else { throw ImportError.unsupported }
        guard data.count <= maxFileBytes else { throw ImportError.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?, importTypes.contains(type),
              let (width, height) = dimensions(of: source) else { throw ImportError.unsupported }
        guard max(width, height) <= 8192, width * height <= 52_000_000 else { throw ImportError.tooLarge }
        guard let raster = thumbnail(of: source, limit: 1024) else { throw ImportError.unsupported }
        return try encodeSquare(raster)
    }

    private static func dimensions(of source: CGImageSource) -> (Int, Int)? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = props[kCGImagePropertyPixelHeight] as? Int, height > 0
        else { return nil }
        return (width, height)
    }

    private static func thumbnail(of source: CGImageSource, limit: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
        ] as CFDictionary)
    }

    private static func encodeSquare(_ raster: CGImage) throws -> String {
        let edge = min(raster.width, raster.height)
        let crop = CGRect(x: (raster.width - edge) / 2, y: (raster.height - edge) / 2, width: edge, height: edge)
        guard let square = raster.cropping(to: crop), let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        else { throw ImportError.unsupported }
        for size in [256, 224, 192, 160] {
            try Task.checkCancellation()
            guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw ImportError.unsupported }
            context.interpolationQuality = .high
            context.draw(square, in: CGRect(x: 0, y: 0, width: size, height: size))
            let buffer = NSMutableData()
            guard let image = context.makeImage(),
                  let output = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil)
            else { throw ImportError.unsupported }
            CGImageDestinationAddImage(output, image, nil)
            guard CGImageDestinationFinalize(output) else { throw ImportError.unsupported }
            let value = pngPrefix + (try keepPixelChunks(buffer as Data)).base64EncodedString()
            if value.utf8.count <= maxValueBytes { return value }
        }
        throw ImportError.tooLarge
    }

    private static func keepPixelChunks(_ png: Data) throws -> Data {
        var output = Data(png.prefix(8))
        var offset = 8
        while offset + 12 <= png.count {
            let length = png[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            let end = offset + length + 12
            guard end <= png.count else { break }
            let type = String(decoding: png[(offset + 4)..<(offset + 8)], as: UTF8.self)
            if ["IHDR", "sRGB", "IDAT", "IEND"].contains(type) {
                output.append(png[offset..<end])
            }
            offset = end
            if type == "IEND" && offset == png.count { return output }
        }
        throw ImportError.unsupported
    }
}
