// SPDX-License-Identifier: MIT

import Foundation
import PDFKit
import UniformTypeIdentifiers

/// A local snapshot of the readable content of a file explicitly picked by the user.
struct ChatDocument: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let name: String
    let text: String
    let pagesWithoutText: Int?

    init(id: UUID = UUID(), name: String, text: String, pagesWithoutText: Int? = nil) {
        self.id = id
        self.name = name
        self.text = text
        self.pagesWithoutText = pagesWithoutText
    }

    var uncheckedTextCount: Int {
        max(text.isEmpty ? 1 : 0, min(Self.maxPages, pagesWithoutText ?? 0))
    }

    private static let maxPages = 200
    static let maxFiles = 4
    static let maxContentBytes = 48_000
    private static let maxSourceBytes = 16 * 1024 * 1024
    static let pickerTypes: [UTType] = [.plainText, .sourceCode, .pdf, .json, .xml, .commaSeparatedText, .tabSeparatedText]
        + ["md", "markdown", "jsonl", "log"].compactMap { UTType(filenameExtension: $0) }

    enum ImportError: LocalizedError {
        case unsupported, sourceTooLarge, textTooLarge, unreadable, protectedPDF, tooManyPages, tooManyFiles

        var errorDescription: String? {
            switch self {
            case .unsupported: "请选择文本文件或有文字层的 PDF。"
            case .sourceTooLarge: "单个文件需小于 16 MB。"
            case .textTooLarge: "文件文字太长。请拆分成较短的文件后重试。"
            case .unreadable: "文件中没有可读取的文字。扫描件需要先进行文字识别。"
            case .protectedPDF: "请先解除 PDF 密码或复制限制。"
            case .tooManyPages: "单个 PDF 最多支持 200 页。"
            case .tooManyFiles: "每条消息最多添加 4 个文档。"
            }
        }
    }

    static func read(_ url: URL) throws -> Self {
        try ChatFileReader.read(url, using: readCoordinatedFile)
    }

    private static func readCoordinatedFile(_ url: URL) throws -> Self {
        let attributes = try url.resourceValues(forKeys: [.contentTypeKey])
        let type = attributes.contentType ?? UTType(filenameExtension: url.pathExtension)
        let name = url.lastPathComponent.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let title = String(String.UnicodeScalarView(name)).trimmingCharacters(in: .whitespacesAndNewlines)
        let filename = title.isEmpty ? "文档" : String(title.prefix(180))
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard try file.seekToEnd() <= maxSourceBytes else { throw ImportError.sourceTooLarge }
        try file.seek(toOffset: 0)
        let data = try file.read(upToCount: maxSourceBytes + 1) ?? Data()
        guard data.count <= maxSourceBytes else { throw ImportError.sourceTooLarge }
        if type?.conforms(to: .pdf) == true || url.pathExtension.lowercased() == "pdf" {
            return try readPDF(data, name: filename)
        }
        let knownTextFile = ["txt", "md", "markdown", "csv", "tsv", "json", "jsonl", "xml", "log"]
            .contains(url.pathExtension.lowercased())
        guard knownTextFile || pickerTypes.contains(where: { type?.conforms(to: $0) == true }) else {
            throw ImportError.unsupported
        }
        let hasUTF16BOM = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff])
        let decoded = String(data: data, encoding: hasUTF16BOM ? .utf16 : .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let decoded, !decoded.isEmpty, !decoded.contains("\u{0}") else { throw ImportError.unreadable }
        guard decoded.utf8.count <= maxContentBytes else { throw ImportError.textTooLarge }
        return Self(name: filename, text: decoded)
    }

    private static func readPDF(_ data: Data, name: String) throws -> Self {
        guard let pdf = PDFDocument(data: data) else { throw ImportError.unreadable }
        guard !pdf.isLocked, pdf.allowsCopying else { throw ImportError.protectedPDF }
        guard pdf.pageCount <= maxPages else { throw ImportError.tooManyPages }
        var chunks: [String] = []
        var bytes = 0
        var unreadable = 0
        for index in 0..<pdf.pageCount {
            try Task.checkCancellation()
            guard let text = pdf.page(at: index)?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else {
                unreadable += 1
                continue
            }
            let chunk = "[Page \(index + 1)]\n" + text
            bytes += chunk.utf8.count + (chunks.isEmpty ? 0 : 2)
            guard bytes <= maxContentBytes else { throw ImportError.textTooLarge }
            chunks.append(chunk)
        }
        guard !chunks.isEmpty else { throw ImportError.unreadable }
        return Self(name: name, text: chunks.joined(separator: "\n\n"), pagesWithoutText: unreadable == 0 ? nil : unreadable)
    }

    var modelContext: String {
        let pages = pagesWithoutText.map { " (\($0) pages had no extractable text)" } ?? ""
        let block = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { "> " + $0 }.joined(separator: "\n")
        return "User-attached document: \(name)\(pages)\n" + block
    }
}

struct ChatAttachmentTarget: Equatable, Sendable {
    let conversationID: UUID?
    let eraseEpoch: UInt64
}

enum ChatFileReader {
    static func read<Value>(_ url: URL, using read: (URL) throws -> Value) throws -> Value {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var imported: Result<Value, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinatedURL in
            imported = Result {
                let attributes = try coordinatedURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else {
                    throw CocoaError(.fileReadUnsupportedScheme)
                }
                return try read(coordinatedURL)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let imported else { throw CocoaError(.fileReadUnknown) }
        return try imported.get()
    }
}
