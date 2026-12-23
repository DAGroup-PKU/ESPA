// SPDX-License-Identifier: MIT
import Foundation
import CryptoKit

struct HistoryOrigin: Codable, Equatable, Sendable {
    let source: String
    let originalID: UUID
    let batch: UUID
    let importedAt: Date
    let digest: Data
}

#if os(macOS)
import ImageIO
import UniformTypeIdentifiers

extension Conversation {
    func historyDigest() throws -> Data {
        var copy = self
        copy.historyOrigin = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Data(SHA256.hash(data: try encoder.encode(copy)))
    }
}

// Decode only inert fields. A native Conversation also contains live workspace handles and approvals.
struct HistoryImport: Sendable {
    private struct Export: Decodable {
        struct Metadata: Decodable { let format: String; let version: Int }
        let metadata: Metadata?
        let version: Int?
        let records, conversations: [Record]?
    }
    private struct Header: Decodable {
        let id: UUID
        let title: String
        let createdAt, updatedAt: Date
    }
    private struct Record: Decodable {
        let info: Header
        let messages: [Turn]
        private enum CodingKeys: CodingKey { case info, messages }
        init(from decoder: Decoder) throws {
            let row = try decoder.container(keyedBy: CodingKeys.self)
            info = try row.decodeIfPresent(Header.self, forKey: .info) ?? Header(from: decoder)
            messages = try row.decode([Turn].self, forKey: .messages)
        }
    }
    private struct Turn: Decodable {
        struct Photo: Decodable { let contentType, base64: String? }
        let role: String
        let createdAt: Date
        let answer, text: String?
        let images, attachments: [Photo]?
        let pendingMacChatRun: Bool?
    }

    let batch = UUID()
    let source: String
    private(set) var chats: [Conversation] = []
    private(set) var pictures: [UUID: Data] = [:]
    private(set) var skipped = 0
    private(set) var omittedPictures = 0
    static let limit = 32 * 1024 * 1024

    static func read(_ url: URL) throws -> Self {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= limit else { throw CocoaError(.fileReadTooLarge) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try Self(data: file.read(upToCount: limit + 1) ?? Data())
    }

    init(data: Data) throws {
        guard data.count <= Self.limit else { throw CocoaError(.fileReadTooLarge) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer()
            if let offset = try? value.decode(Double.self), (0...4_000_000_000).contains(offset) {
                return Date(timeIntervalSinceReferenceDate: offset)
            }
            return try Date(try value.decode(String.self), strategy: .iso8601)
        }
        let input = try decoder.decode(Export.self, from: data)
        let rows: [Record]
        if input.version == 1, input.metadata == nil, input.conversations == nil, let records = input.records {
            source = "Electron / Mac"
            rows = records
        } else if input.metadata?.format == "dapa.bot-history", input.metadata?.version == 1,
                  input.records == nil, let records = input.conversations {
            source = "Mac Bot"
            rows = records
        } else { throw CocoaError(.fileReadCorruptFile) }
        guard !rows.isEmpty, rows.count <= 2000,
              rows.reduce(0, { $0 + $1.messages.count }) <= 30000 else { throw CocoaError(.fileReadCorruptFile) }
        var seen = Set<UUID>()
        let now = Date()
        for row in rows {
            let info = row.info
            guard seen.insert(info.id).inserted else { skipped += 1; continue }
            var chat = Conversation(title: String(info.title.prefix(200)), createdAt: info.createdAt,
                                    updatedAt: info.updatedAt, modelID: "", variantID: "")
            for turn in row.messages where turn.pendingMacChatRun != true {
                guard let role = Message.Role(rawValue: turn.role), role != .system else { continue }
                var refs: [ImageRef] = []
                for photo in turn.images ?? turn.attachments ?? [] {
                    guard let encoded = photo.base64 else { omittedPictures += 1; continue }
                    guard pictures.count < 100, (photo.contentType ?? "image/jpeg") == "image/jpeg",
                          let data = Data(base64Encoded: encoded), data.count <= 4_000_000,
                          Self.validJPEG(data) else { throw CocoaError(.fileReadCorruptFile) }
                    let ref = ImageRef()
                    pictures[ref.id] = data
                    refs.append(ref)
                }
                let answer = turn.answer ?? turn.text ?? ""
                if !answer.isEmpty || !refs.isEmpty {
                    chat.messages.append(Message(role: role, createdAt: turn.createdAt, answer: answer,
                                                 attachments: refs.isEmpty ? nil : refs))
                }
            }
            guard !chat.messages.isEmpty else { skipped += 1; continue }
            chat.historyOrigin = try HistoryOrigin(source: source, originalID: info.id, batch: batch,
                                                    importedAt: now, digest: chat.historyDigest())
            chats.append(chat)
        }
    }

    private static func validJPEG(_ data: Data) -> Bool {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(src) as String? == UTType.jpeg.identifier,
              CGImageSourceGetStatus(src) == .statusComplete,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(w), (1...8192).contains(h), w * h <= 16_000_000 else { return false }
        return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) != nil
    }

    func newChats(excluding existing: [Conversation]) -> [Conversation] {
        let known = Set(existing.compactMap { $0.historyOrigin?.originalID })
        return chats.filter { $0.historyOrigin.map { !known.contains($0.originalID) } ?? false }
    }
}
#endif
