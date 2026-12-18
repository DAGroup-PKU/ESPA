// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation

enum PublicSearchDate {
    // Keep date tokens out of URLs, model identifiers and longer numeric strings.
    static let explicitPattern = #"(?<![A-Za-z0-9_./@-])(?:(?:[0-9]{4}-)?[0-9]{1,2}-[0-9]{1,2}|(?:[0-9]{4}/)?[0-9]{1,2}/[0-9]{1,2}|(?:[0-9]{4}\s*年\s*)?[0-9]{1,2}\s*月\s*[0-9]{1,2}\s*[日号])(?![A-Za-z0-9_./@-])"#
    private static let explicitExpression = try! NSRegularExpression(pattern: explicitPattern)

    struct ExplicitDay {
        let text: String
        let year: Int?
        let month: Int
        let day: Int

        func isoDay(defaultYear: Int) -> String? {
            let date = String(format: "%04d-%02d-%02d", year ?? defaultYear, month, day)
            return PhoneWebSearch.publicationDay(date) == date ? date : nil
        }
    }

    static func explicitDays(in text: String) -> [ExplicitDay] {
        explicitExpression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let token = String(text[range])
            let parts = token.split(whereSeparator: { !$0.isASCII || !$0.isNumber }).compactMap { Int($0) }
            guard parts.count == 2 || parts.count == 3 else { return nil }
            return .init(text: token, year: parts.count == 3 ? parts[0] : nil,
                         month: parts[parts.count - 2], day: parts[parts.count - 1])
        }
    }

    private static let relativeForms = [
        (-2, #"前天|\bday before yesterday\b"#),
        (2, #"后天|\bday after tomorrow\b"#),
        (-1, #"昨天|昨日|\byesterday(?:'s)?\b"#),
        (1, #"明天|明日|\btomorrow(?:'s)?\b"#),
        (0, #"今天|今日|\btoday(?:'s)?\b"#)
    ]
    static let relativePattern = "(?i:" + relativeForms.map(\.1).joined(separator: "|") + ")"
    private static let relativeExpression = try! NSRegularExpression(pattern: relativePattern)

    static func relativeOffsets(in text: String) -> Set<Int> {
        let matches = relativeExpression.matches(in: text, range: NSRange(text.startIndex..., in: text))
        return Set(matches.compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let token = text[range]
            return relativeForms.first { _, pattern in
                token.range(of: "^(?:" + pattern + ")$", options: [.regularExpression, .caseInsensitive]) != nil
            }?.0
        })
    }

    static func localDay(_ date: Date, offset: Int = 0, calendar: Calendar) -> String {
        let localDate = calendar.date(byAdding: .day, value: offset, to: date) ?? date
        return localDate.formatted(Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day())
    }
}
