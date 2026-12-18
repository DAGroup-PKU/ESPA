// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation

/// The card ESPA draws for one coding-agent tool call.
public enum CodingStepKind: String, Codable, Sendable, Equatable {
    case command, write, edit, read, search, other

    /// Unknown kinds from a newer Mac host render as a plain row instead of failing the reply.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = CodingStepKind(rawValue: raw) ?? .other
    }
}

/// One file a coding step or turn changed, with its unified diff (clipped by the host for very large files).
public struct CodeFileChange: Codable, Sendable, Equatable, Identifiable {
    public enum Status: String, Codable, Sendable, Equatable {
        case added, deleted, modified
        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Status(rawValue: raw) ?? .modified
        }
    }

    public var id: String { path }
    public let path: String
    public let status: Status
    public let additions: Int
    public let deletions: Int
    public let patch: String?

    public init(path: String, status: Status, additions: Int, deletions: Int, patch: String?) {
        self.path = path
        self.status = status
        self.additions = additions
        self.deletions = deletions
        self.patch = patch
    }

    /// The diff as display lines: hunk headers, context, additions and deletions (file headers dropped).
    public var diffLines: [DiffLine] { DiffLine.parse(patch ?? "") }
}

public struct DiffLine: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable { case hunk, context, added, removed, note }
    public let id: Int
    public let kind: Kind
    public let text: String
    public let oldNumber: Int?
    public let newNumber: Int?

    static func parse(_ patch: String) -> [DiffLine] {
        var lines: [DiffLine] = []
        var old = 0, new = 0
        for raw in patch.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("Index: ") || line.hasPrefix("====") || line.hasPrefix("--- ") || line.hasPrefix("+++ ")
                || line.hasPrefix("diff --git") || line.hasPrefix("new file mode") || line.hasPrefix("deleted file mode")
                || line.hasPrefix("index ") {
                continue
            }
            if line.hasPrefix("@@") {
                // @@ -a,b +c,d @@
                let parts = line.split(separator: " ")
                if parts.count >= 3 {
                    old = Int(parts[1].dropFirst().split(separator: ",").first ?? "") ?? 0
                    new = Int(parts[2].dropFirst().split(separator: ",").first ?? "") ?? 0
                }
                lines.append(.init(id: lines.count, kind: .hunk, text: line, oldNumber: nil, newNumber: nil))
            } else if line.hasPrefix("+") {
                lines.append(.init(id: lines.count, kind: .added, text: String(line.dropFirst()), oldNumber: nil, newNumber: new))
                new += 1
            } else if line.hasPrefix("-") {
                lines.append(.init(id: lines.count, kind: .removed, text: String(line.dropFirst()), oldNumber: old, newNumber: nil))
                old += 1
            } else if line.hasPrefix("\\") {
                lines.append(.init(id: lines.count, kind: .note, text: line, oldNumber: nil, newNumber: nil))
            } else if line.hasPrefix(" ") {
                lines.append(.init(id: lines.count, kind: .context, text: String(line.dropFirst()), oldNumber: old, newNumber: new))
                old += 1; new += 1
            } else if !line.isEmpty {
                lines.append(.init(id: lines.count, kind: .context, text: line, oldNumber: nil, newNumber: nil))
            }
        }
        return lines
    }
}

/// Per-conversation coding settings: the project folder ESPA works in, and Build or Plan mode.
public struct ConversationCoding: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable, Equatable, CaseIterable {
        case build, plan
        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Mode(rawValue: raw) ?? .build
        }
    }
    /// Absolute path of the project folder; nil keeps the Bot's own private folder.
    public var directory: String?
    public var mode: Mode

    public init(directory: String? = nil, mode: Mode = .build) {
        self.directory = directory
        self.mode = mode
    }

    public var folderName: String? {
        directory.map { URL(fileURLWithPath: $0).lastPathComponent }
    }
}

/// Requests ESPA sends to the Mac host about a coding conversation.
public enum NativeCodingAction: Sendable {
    /// Every file the conversation changed so far.
    case changes(workspaceID: String, conversationID: UUID)
    /// Undo a turn (and later turns): the host restores the files from its snapshot.
    case revert(workspaceID: String, conversationID: UUID, turnID: String)
}

public struct NativeCodingResult: Sendable, Equatable {
    public let directory: String?
    public let files: [CodeFileChange]
    /// Undo only: files the user changed after the turn, which undo left as they are.
    public let conflicts: [String]
    public init(directory: String?, files: [CodeFileChange], conflicts: [String] = []) {
        self.directory = directory
        self.files = files
        self.conflicts = conflicts
    }
}
