// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import LLMCore

/// A Bot reply that can prefill the local calendar editor. Saving still requires native review.
public struct NativeCalendarProposal: Equatable, Sendable {
    public let title: String
    public let start: Date
    public let end: Date
    public let notes: String

    public static func isRelevant(to messages: [Message]) -> Bool {
        messages.filter { $0.role == .user }.suffix(2).contains { turn in
            turn.answer.range(of: #"(?i)日程|日历|行事历|会议|写进日程|记到日历|\b(?:calendar|schedule|appointment|meeting)\b"#,
                              options: .regularExpression) != nil
        }
    }

    public static var chatGuidance: String {
        let clock = ISO8601DateFormatter()
        clock.timeZone = .autoupdatingCurrent
        return """
        本机时间 \(clock.string(from: Date()))，时区 \(clock.timeZone.identifier)。按对话语义判断用户是否要记录日程。普通聊天、举例、询问和否定请求正常回答。要安排日程时，结合之前的消息和更正提取实际活动标题、日期与时段；相对日期用本机时间。信息不足就问缺少的内容。邮件邀请和订票是独立操作，不混入标题，不声称已发送或预订。若当前可调用创建日历事件工具，用户明确要求保存且信息完整时调用工具，以工具结果为准。需要用户审阅或没有写入工具时，仅在信息完整后输出下面的草稿。
        """ + "\n" + formatGuidance
    }

    static let hostGuidance = "请根据消息和上下文整理日历草稿。" + formatGuidance

    private static let formatGuidance = """
    拟稿格式：默认本机时区，缺少开始时间、结束时间或时长时先问用户。信息齐全时，用实际内容替换下面的占位符，只返回一个代码块。start、end 使用带时区的 ISO 8601，秒写成 00。notes 可省略。只拟稿，别声称已写入日历。
    ```calendar-draft
    {"title":"标题","start":"YYYY-MM-DDTHH:mm:00±HH:MM","end":"YYYY-MM-DDTHH:mm:00±HH:MM","notes":"备注"}
    ```
    """

    public init?(reply: String) {
        guard let fields = NativeDraftProposalKind.calendar.fields(in: reply),
              Set(fields.keys).isSubset(of: ["title", "start", "end", "notes"]),
              let title = fields["title"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty, title.count <= 120,
              !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let start = fields["start"].flatMap(Self.instant),
              let end = fields["end"].flatMap(Self.instant), end > start else { return nil }
        let notes = fields["notes"] ?? ""
        guard notes.utf8.count <= 8_192,
              !notes.unicodeScalars.contains(where: { $0.value < 32 && ![9, 10, 13].contains($0.value) }) else { return nil }
        self.title = title
        self.start = start
        self.end = end
        self.notes = notes
    }

    private static func instant(_ text: String) -> Date? {
        guard text.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:00(?:Z|[+-][0-9]{2}:[0-9]{2})\z"#,
                         options: .regularExpression) != nil else { return nil }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.calendar = Calendar(identifier: .gregorian)
        parser.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
        parser.isLenient = false
        return parser.date(from: text)
    }
}

public struct NativeCalendarCommand: Equatable, Sendable {
    public let title: String
    public let start: Date?
    let automaticDraft: CalendarEventDraft?

    private static let clock = try? NSRegularExpression(pattern:
        #"(大后天|后天|明天|今天)\s*(凌晨|早上|上午|中午|下午|傍晚|晚上)?\s*([0-9]{1,2}|[零〇一二两三四五六七八九十]{1,3})(?:[:：]([0-9]{2})|[点时](?:(半)|([0-9]{1,2}|[零〇一二两三四五六七八九十]{1,3})分)?)"#)

    static func requestedTime(in text: String, now: Date, calendar: Calendar) -> Date? {
        let hits = clock?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
        guard hits.count == 1, let hit = hits.first else { return nil }
        return date(from: hit, in: text, now: now, calendar: calendar)
    }

    static func recognizes(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count <= 512 && !text.contains(where: \.isNewline)
            && NativeAccountTask.directCommand(text).range(of: #"\A(?:(?:在|用)\s*(?:系统)?日历(?:里|上|中)?\s*)?(?:预订|预定|预约|安排|创建|添加|订|定|建|记)(?=\s|[一个日历程会大后明今下到])"#,
                          options: .regularExpression) != nil
            && text.range(of: #"日程|日历|会议"#, options: .regularExpression) != nil
            && text.range(of: #"腾讯会议|飞书会议|(?<![A-Za-z0-9])(?:Zoom|Teams)(?![A-Za-z0-9])|会议室|会议链接|入会链接|[?？]"#,
                          options: [.caseInsensitive, .regularExpression]) == nil
    }

    public init?(text: String, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = NativeAccountTask.directCommand(text)
        let toCalendar = #"\A把\s*((?:大后天|后天|明天|今天)[^\n，,。；;]+?)\s*(?:加|添加|记|写|存|保存)(?:到|进|入)\s*(?:系统)?日历[。！!]?\z"#
        let commandText = normalized.replacingOccurrences(
            of: toCalendar, with: "安排日程 $1", options: .regularExpression)
        guard Self.recognizes(commandText) else { return nil }
        let parts = commandText.split(maxSplits: 1, whereSeparator: { $0 == "，" || $0 == "," })
        let command = String(parts.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitTitle = String(parts.dropFirst().first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = Self.clock?.matches(in: command, range: NSRange(command.startIndex..., in: command)) ?? []
        if matches.count == 1, let match = matches.first, let timedRange = Range(match.range, in: command) {
            let afterClock = String(command[timedRange.upperBound...])
            let suffix = afterClock.replacingOccurrences(
                of: #"^\s*(?:的)?(?:日程|会议|日历)?\s*(?:(?:主题|标题)(?:为|是)?\s*)?[:：]?\s*"#,
                with: "", options: .regularExpression)
            let needsManualTime = afterClock.range(of: #"^\s*(?:到|至|[-—–~～0-9零〇一二两三四五六七八九十])"#,
                                                   options: .regularExpression) != nil
                || command.range(of: #"时区|北京时间|(?<![A-Za-z0-9])(?:UTC|GMT|PST|PDT|EST|EDT|CST|JST)(?![A-Za-z0-9])|小时|分钟"#,
                                 options: [.regularExpression, .caseInsensitive]) != nil
            title = String((explicitTitle.isEmpty && !needsManualTime ? suffix : explicitTitle).prefix(120))
            start = needsManualTime ? nil : Self.date(from: match, in: command, now: now, calendar: calendar)
            let beforeClock = String(command[..<timedRange.lowerBound])
            let hour = Range(match.range(at: 3), in: command).flatMap { Self.number(String(command[$0])) }
            let clearHour = match.range(at: 2).location != NSNotFound || match.range(at: 4).location != NSNotFound
                || hour == 0 || (hour ?? 0) > 12
            let eventTitle = explicitTitle.last == "。" ? String(explicitTitle.dropLast()) : explicitTitle
            automaticDraft = clearHour ? Self.directDraft(start: start, beforeClock: beforeClock,
                                                          afterClock: afterClock, title: eventTitle) : nil
        } else {
            title = String(explicitTitle.prefix(120))
            start = nil
            automaticDraft = nil
        }
    }

    private static func directDraft(start: Date?, beforeClock: String, afterClock: String,
                                    title: String) -> CalendarEventDraft? {
        guard let start, !title.isEmpty, title.count <= 120,
              !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              beforeClock.range(of: #"\A(?:请\s*)?(?:(?:帮|给)我\s*)?(?:预订|预定|预约|安排|创建|添加|订|定|建|记)\s*(?:一[个条场项]\s*)?\z"#,
                                options: .regularExpression) != nil,
              afterClock.range(of: #"\A\s*的?\s*(?:日程|会议|日历)\s*[:：]?\s*\z"#,
                               options: .regularExpression) != nil,
              title.range(of: #"[,，;；。:：@]|草稿|邀请|发给|发送|通知|提醒我|然后|并[且把发]|顺便|时区|北京时间|小时|分钟|重复|每周|日历|Outlook|Exchange|Google Calendar|iCloud|(?:保存|添加|加|写|同步)到"#,
                          options: [.caseInsensitive, .regularExpression]) == nil else { return nil }
        return CalendarEventDraft(title: title, start: start, end: start.addingTimeInterval(3600))
    }

    private static func date(from match: NSTextCheckingResult, in text: String, now: Date, calendar: Calendar) -> Date? {
        func part(_ index: Int) -> String {
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
        guard let offset = ["今天": 0, "明天": 1, "后天": 2, "大后天": 3][part(1)],
              let hour = number(part(3)), let day = calendar.date(byAdding: .day, value: offset, to: now) else { return nil }
        let period = part(2)
        let explicitPM = (13...23).contains(hour) && ["下午", "傍晚", "晚上"].contains(period)
        guard explicitPM || (period.isEmpty ? (0...23).contains(hour) : (1...12).contains(hour)) else { return nil }
        let localHour: Int
        switch period {
        case "": localHour = hour
        case _ where explicitPM: localHour = hour
        case "凌晨" where hour == 12 || hour <= 5: localHour = hour % 12
        case "早上" where hour < 12, "上午" where hour < 12: localHour = hour
        case "中午" where hour == 11 || hour == 12: localHour = hour
        case "中午" where hour <= 2: localHour = hour + 12
        case "下午": localHour = hour % 12 + 12
        case "傍晚" where (5...11).contains(hour), "晚上" where (6...11).contains(hour): localHour = hour + 12
        default: return nil
        }
        let minutes = part(4).isEmpty ? part(6) : part(4)
        let minute = part(5).isEmpty ? (minutes.isEmpty ? 0 : number(minutes) ?? -1) : 30
        guard (0...59).contains(minute),
              let start = calendar.date(bySettingHour: localHour, minute: minute, second: 0, of: day),
              calendar.isDate(start, inSameDayAs: day), calendar.component(.hour, from: start) == localHour,
              calendar.component(.minute, from: start) == minute, start > now else { return nil }
        return start
    }

    private static func number(_ text: String) -> Int? {
        if let value = Int(text) { return value }
        let digits = ["零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
                      "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        let parts = text.components(separatedBy: "十")
        if parts.count == 1 { return digits[text] }
        guard parts.count == 2,
              let tens = parts[0].isEmpty ? 1 : digits[parts[0]],
              let ones = parts[1].isEmpty ? 0 : digits[parts[1]] else { return nil }
        return tens * 10 + ones
    }
}
