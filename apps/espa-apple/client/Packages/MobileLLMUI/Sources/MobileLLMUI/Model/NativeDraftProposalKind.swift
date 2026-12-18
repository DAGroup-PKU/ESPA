// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation

enum NativeDraftProposalKind: String, Codable, Sendable {
    case calendar, message

    var hostGuidance: String {
        switch self {
        case .calendar: NativeCalendarProposal.hostGuidance
        case .message: NativeMessageProposal.hostGuidance
        }
    }

    func fields(in reply: String) -> [String: String]? {
        guard reply.utf8.count <= 16_384 else { return nil }
        let lines = reply.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline)
        guard lines.count >= 3, lines.first == "```\(rawValue)-draft", lines.last == "```" else { return nil }
        return try? JSONDecoder().decode([String: String].self,
            from: Data(lines.dropFirst().dropLast().joined(separator: "\n").utf8))
    }
}
