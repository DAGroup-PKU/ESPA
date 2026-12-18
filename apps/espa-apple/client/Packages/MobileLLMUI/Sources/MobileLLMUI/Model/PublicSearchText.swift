// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation

enum PublicSearchText {
    private static let field = #"标题|题目|链接|网址|摘要|来源|\b(?:titles?|links?|urls?|summar(?:y|ies)|sources?)\b"#
    private static let fieldList = #"(?i)(?:的\s*|\bwith\s+|\binclude\s+|[,，:：]\s*)?"# + "(?:" + field + ")"
        + #"(?:\s*(?:、|和|与|及|[,，]|\band\b)\s*(?:"# + field + #")){1,4}(?=[\s。？！.!?]*$)"#

    static func resultFields(in text: String) -> Range<String.Index>? {
        text.range(of: fieldList, options: .regularExpression)
    }

    static func lookupText(_ text: String) -> String {
        guard let fields = resultFields(in: text) else { return text }
        return text.replacingCharacters(in: fields, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。！？.!?")))
    }

    // Apply only after the publisher has been identified. Match a whole known name,
    // allowing a missing separator or one typing edit without rewriting the rest of the request.
    static func canonicalizingResource(in text: String, names: [String]) -> String {
        let label = text.matches(of: #/[A-Za-z]+/#)
        let candidates = names.compactMap { name -> (String, [Character], Int)? in
            let words = name.split(separator: " ")
            let spelling = Array(words.joined().lowercased())
            return spelling.count >= 8 ? (name, spelling, words.count) : nil
        }
        var correction: (Range<String.Index>, String)?
        for start in label.indices {
            for (name, spelling, wordCount) in candidates {
                for count in 1...wordCount where start + count <= label.count {
                    let end = start + count - 1
                    let range = label[start].range.lowerBound..<label[end].range.upperBound
                    let phrase = text[range]
                    guard phrase.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isWhitespace || $0 == "-") }) else { continue }
                    let input = Array(phrase.lowercased().filter(\.isLetter))
                    if input == spelling {
                        return phrase.caseInsensitiveCompare(name) == .orderedSame ? text : text.replacingCharacters(in: range, with: name)
                    }
                    guard oneTypingEdit(input, spelling) else { continue }
                    if let correction, correction.0 != range { return text }
                    correction = (range, name)
                }
            }
        }
        return correction.map { text.replacingCharacters(in: $0.0, with: $0.1) } ?? text
    }

    private static func oneTypingEdit(_ lhs: [Character], _ rhs: [Character]) -> Bool {
        guard abs(lhs.count - rhs.count) <= 1 else { return false }
        if lhs.count == rhs.count {
            let differences = lhs.indices.filter { lhs[$0] != rhs[$0] }
            if differences.count == 1 { return true }
            guard differences.count == 2 else { return false }
            let first = differences[0], second = differences[1]
            return first + 1 == second && lhs[first] == rhs[second] && lhs[second] == rhs[first]
        }
        let (shorter, longer) = lhs.count < rhs.count ? (lhs, rhs) : (rhs, lhs)
        let index = shorter.indices.first(where: { shorter[$0] != longer[$0] }) ?? shorter.endIndex
        return shorter[index...].elementsEqual(longer[(index + 1)...])
    }
}
