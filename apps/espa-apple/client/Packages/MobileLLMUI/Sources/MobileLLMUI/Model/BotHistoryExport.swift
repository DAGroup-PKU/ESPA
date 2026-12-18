// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation

struct BotHistoryRemoval {
    let target: NativeBotProfileTarget
    let chatIDs: Set<UUID>
}

/// Owns one private, temporary export until the system save dialog releases it.
final class BotHistoryExport: Sendable {
    let url: URL
    let filename: String

    private init(url: URL, filename: String) {
        self.url = url
        self.filename = filename
    }

    deinit {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private struct Metadata: Encodable {
        let format = "dapa.bot-history"
        let version = 1
        let exportedAt: Date
        let botID: String
        let botName: String
        let workspaceID: String
    }

    private struct ChatMetadata: Encodable {
        let id: UUID
        let title: String
        let createdAt: Date
        let updatedAt: Date
    }

    private struct Image: Encodable {
        let id: UUID
        let contentType = "image/jpeg"
        let base64: Data?
        let missing: Bool?
    }

    private struct Turn: Encodable {
        let id: UUID
        let role: Message.Role
        let createdAt: Date
        let text: String
        let quote: MessageReplyQuote?
        let documents: [ChatDocument]?
        let images: [Image]?
    }

    static func write(target: NativeBotProfileTarget, conversations: [Conversation],
                      streamingMessageID: UUID?, store: ConversationStore,
                      pendingImageBytes: [UUID: Data]) async throws -> BotHistoryExport {
        try Task.checkCancellation()
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("DAPA-bot-export-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let name = target.name.replacingOccurrences(of: #"[^\p{L}\p{N}_-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let filename = (name.isEmpty ? "Bot" : String(name.prefix(60))) + "-聊天记录.json"
        let file = BotHistoryExport(url: folder.appendingPathComponent(filename), filename: filename)
        try Data().write(to: file.url, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: file.url)
        defer { try? handle.close() }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        func write(_ text: String) throws { try handle.write(contentsOf: Data(text.utf8)) }
        try write("{\n  \"metadata\": ")
        try handle.write(contentsOf: encoder.encode(Metadata(exportedAt: Date(), botID: target.botID,
            botName: target.name, workspaceID: target.workspaceID)))
        try write(",\n  \"conversations\": [")
        for (position, conversation) in conversations.enumerated() {
            try Task.checkCancellation()
            try write(position == 0 ? "\n    {" : ",\n    {")
            try write("\"info\": ")
            try handle.write(contentsOf: encoder.encode(ChatMetadata(id: conversation.id,
                title: conversation.displayTitle, createdAt: conversation.createdAt, updatedAt: conversation.updatedAt)))
            try write(",\n     \"messages\": [")
            let visible = conversation.messages.filter {
                $0.role != .system && $0.id != streamingMessageID && $0.hasVisibleContent
            }
            for (index, message) in visible.enumerated() {
                try Task.checkCancellation()
                var images: [Image] = []
                for ref in message.attachments ?? [] {
                    let data: Data?
                    if let pending = pendingImageBytes[ref.id] { data = pending }
                    else { data = await store.attachmentData(ref.id) }
                    images.append(.init(id: ref.id, base64: data, missing: data == nil ? true : nil))
                }
                let turn = Turn(id: message.id, role: message.role, createdAt: message.createdAt,
                                text: message.answer, quote: message.replyQuote, documents: message.documents,
                                images: images.isEmpty ? nil : images)
                try write(index == 0 ? "\n      " : ",\n      ")
                try handle.write(contentsOf: encoder.encode(turn))
            }
            try write("\n     ]}")
        }
        try write("\n  ]\n}\n")
        return file
    }
}
