// SPDX-License-Identifier: MIT

import AppUI
import AgentContracts
import SwiftUI

public enum SensitiveChatText {
    static let onAccent = Theme.dynamic(dark: 0x711813, light: 0x8C1B15)
    static let onAccentBackground = Theme.dynamic(dark: 0xFFE6DE, light: 0xFFE9E2)

    static func highlight(_ text: AttributedString, color: Color = Theme.danger, background: Color? = nil) -> AttributedString {
        let visible = String(text.characters)
        let scan = PrivacyPreviewInput.scan(visible, source: .message)
        let visibleRanges = scan.hits.compactMap { hit -> Range<AttributedString.Index>? in
            let units = NSRange(location: hit.start, length: hit.end - hit.start)
            let complete = (visible as NSString).rangeOfComposedCharacterSequences(for: units)
            guard let range = Range(complete, in: visible) else { return nil }
            return Range<AttributedString.Index>(range, in: text)
        }
        let linkRanges = text.runs[\.link].compactMap { url, range -> Range<AttributedString.Index>? in
            guard let destination = url?.absoluteString,
                  !PrivacyPreviewInput.scan(destination.removingPercentEncoding ?? destination, source: .message).hits.isEmpty else {
                return nil
            }
            return range
        }
        let ranges = visibleRanges + linkRanges
        guard !ranges.isEmpty else { return text }
        var result = text
        for range in ranges {
            result[range].foregroundColor = color
            result[range].underlineStyle = .single
            for run in text[range].runs {
                var intent = run.inlinePresentationIntent ?? []
                intent.insert(.stronglyEmphasized)
                result[run.range].inlinePresentationIntent = intent
                if let background, run.backgroundColor == nil { result[run.range].backgroundColor = background }
            }
        }
        return result
    }

    public static func linkedText(_ text: String) -> Text {
        var result = AttributedString(text)
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        for match in detector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [] {
            guard let url = match.url, url.scheme == "https", let range = Range(match.range, in: text),
                  let indices = Range<AttributedString.Index>(range, in: result) else { continue }
            result[indices].link = url
        }
        return Text(highlight(result))
    }

    public static func plain(_ text: String) -> Text {
        Text(highlight(AttributedString(text)))
    }
}
