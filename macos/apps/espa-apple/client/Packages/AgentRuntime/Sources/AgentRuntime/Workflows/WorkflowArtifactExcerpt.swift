// SPDX-License-Identifier: MIT

import AgentContracts
import Foundation

/// One original-text reader shared by coordinator operations and model-facing artifact tools.
enum WorkflowArtifactExcerpt {
    static func read(_ raw: CanonicalJSON, id: String, offset: Int, length: Int) throws -> [String: JSONValue] {
        guard offset >= 0, (1...12_000).contains(length) else { throw WorkflowTaskGraphError.unavailableInput }
        let value = try JSONDecoder().decode(JSONValue.self, from: raw.data)
        let text: String
        if case .string(let content) = value { text = content } else { text = raw.string }
        let units = Array(text.utf16)
        guard offset < units.count else { throw WorkflowTaskGraphError.unavailableInput }
        var end = min(units.count, offset + length)
        func splitsScalar(_ index: Int) -> Bool {
            index > 0 && index < units.count && (0xD800...0xDBFF).contains(units[index - 1])
                && (0xDC00...0xDFFF).contains(units[index])
        }
        guard !splitsScalar(offset) else { throw WorkflowTaskGraphError.unavailableInput }
        if splitsScalar(end) { end -= 1 }
        guard end > offset, let range = Range(NSRange(location: offset, length: end - offset), in: text) else {
            throw WorkflowTaskGraphError.unavailableInput
        }
        // A slice can cut off a label or part of a value. Keep the original cursor but hide
        // these fragments before a model-facing tool result is formed.
        var selected = String(text[range])
        if offset != 0 || end != units.count {
            let full = PrivacyDetector.scan(text, source: .toolResult)
            let visible = PrivacyDetector.scan(selected, source: .toolResult)
            var output = "", cursor = offset
            for hit in full.hits where hit.start < end && offset < hit.end {
                if visible.hits.contains(where: { $0.start + offset <= hit.start && hit.end <= $0.end + offset
                    && Set(hit.categories).isSubset(of: $0.categories) }) { continue }
                output += String(decoding: units[cursor..<max(offset, hit.start)], as: UTF16.self) + "[已隐藏]"
                cursor = min(end, hit.end)
            }
            selected = output + String(decoding: units[cursor..<end], as: UTF16.self)
        }
        return ["id": .string(id), "sourceDigest": .string(raw.fingerprint.rawValue),
            "offset": .integer(Int64(offset)), "nextOffset": .integer(Int64(end)), "totalCharacters": .integer(Int64(units.count)),
            "content": .string(selected), "truncated": .bool(end < units.count)]
    }
}
