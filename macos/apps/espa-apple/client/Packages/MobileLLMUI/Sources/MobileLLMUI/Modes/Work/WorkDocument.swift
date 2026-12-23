// SPDX-License-Identifier: MIT
#if os(macOS)
import Foundation

struct WorkDocument: Identifiable {
    let id = UUID()
    let url: URL
    var text: String
    private var original: Data
    private static let limit = 1_048_576
    var changed: Bool { !text.utf8.elementsEqual(original) }

    enum Failure: LocalizedError {
        case unsupported, conflict

        var errorDescription: String? {
            switch self {
            case .unsupported: "仅支持不超过 1 MB 的 UTF-8 普通文本文件。"
            case .conflict: "文件已被其他程序修改。请先复制你的改动，再重新打开文件。"
            }
        }
    }

    init(url: URL) throws {
        let data = try Self.read(url)
        guard let decoded = String(data: data, encoding: .utf8) else { throw Failure.unsupported }
        self.url = url
        text = decoded
        original = data
    }

    private static func read(_ url: URL) throws -> Data {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard url.isFileURL, info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, size <= limit else { throw Failure.unsupported }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count == size, !bytes.contains(0) else { throw Failure.unsupported }
        return bytes
    }

    mutating func save() throws {
        let bytes = Data(text.utf8)
        guard bytes.count <= Self.limit, !bytes.contains(0) else { throw Failure.unsupported }
        guard try Self.read(url) == original else { throw Failure.conflict }
        try bytes.write(to: url, options: .atomic)
        original = bytes
    }
}
#endif
