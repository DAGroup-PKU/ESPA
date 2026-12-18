// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AppUI
import Foundation
import LLMCore
import Observation

public struct NativeChatBotTool: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let available: Bool
    public let requires: String?

    public init(id: String, name: String, available: Bool, requires: String? = nil) {
        self.id = id
        self.name = name
        self.available = available
        self.requires = requires
    }
}

public struct NativeChatBot: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let color: String?
    public let avatarSet: String?
    public let description: String?
    public let pinned: Bool
    public let archived: Bool
    public var sectionId: String?
    public let tools: [NativeChatBotTool]
    public let workbenchLinked: Bool
    public let defaultModelId: String?

    public init(id: String, name: String, color: String? = nil, avatarSet: String? = nil,
                description: String? = nil, pinned: Bool = false, archived: Bool = false,
                tools: [NativeChatBotTool] = [], sectionId: String? = nil, workbenchLinked: Bool = false,
                defaultModelId: String? = nil) {
        self.id = id
        self.name = name
        self.color = color
        self.avatarSet = avatarSet
        self.description = description
        self.pinned = pinned
        self.archived = archived
        self.sectionId = sectionId
        self.tools = tools
        self.workbenchLinked = workbenchLinked
        self.defaultModelId = defaultModelId
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        name = try fields.decode(String.self, forKey: .name)
        color = try fields.decodeIfPresent(String.self, forKey: .color)
        avatarSet = try fields.decodeIfPresent(String.self, forKey: .avatarSet)
        description = try fields.decodeIfPresent(String.self, forKey: .description)
        pinned = try fields.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        archived = try fields.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        sectionId = try fields.decodeIfPresent(String.self, forKey: .sectionId)
        tools = try fields.decodeIfPresent([NativeChatBotTool].self, forKey: .tools) ?? []
        workbenchLinked = try fields.decodeIfPresent(Bool.self, forKey: .workbenchLinked) ?? false
        defaultModelId = try fields.decodeIfPresent(String.self, forKey: .defaultModelId)
    }
}

public enum NativeAutomationPermission: String, CaseIterable, Identifiable, Sendable {
    case macApps, workspace
    #if os(macOS)
    case reuseToolConsent
    #endif

    public var id: Self { self }

    public var title: String {
        switch self {
        #if os(macOS)
        case .reuseToolConsent: interfaceText("本机工具免重复确认")
        #endif
        case .macApps: interfaceText("Mac 应用")
        case .workspace: interfaceText("工作区网页与桌面")
        }
    }

    public var consentMessage: String {
        switch self {
        #if os(macOS)
        case .reuseToolConsent: interfaceText("允许本机聊天和手动启动的工作区任务直接使用已授权的工具，包括浏览、点击、填写、发送邮件和创建日程。可随时撤销。")
        #endif
        case .macApps:
            "允许 ESPA 根据你的指令打开 Mac 上的应用，并操作已接入的应用。系统权限和账户登录仍由你确认。发送邮件和创建会议前会请你核对并确认。"
        case .workspace:
            "允许 ESPA 根据你的指令在当前工作区读取网页和界面、点击及填写内容。下单和付款会单独确认，密码和验证码由你输入。"
        }
    }
}

public struct NativeAutomationPermissions: Decodable, Equatable, Sendable {
    let macApps: Bool
    let workspace: Bool
    var reuseToolConsent: Bool? = nil

    public func allows(_ permission: NativeAutomationPermission) -> Bool {
        switch permission {
        #if os(macOS)
        case .reuseToolConsent: reuseToolConsent == true
        #endif
        case .macApps: macApps
        case .workspace: workspace
        }
    }
}

public enum NativeAccountTask: String, Sendable, Hashable {
    case mailRead, mailSend, mailQueue, meeting, flightSearch, flightPurchase, openApp

    public var title: String {
        switch self {
        case .mailQueue: interfaceText("定时邮件列表")
        case .mailRead: interfaceText("查阅邮件")
        case .mailSend: interfaceText("发送邮件")
        case .meeting: interfaceText("预约腾讯会议")
        case .flightSearch: interfaceText("查询机票")
        case .flightPurchase: interfaceText("预订机票")
        case .openApp: interfaceText("打开 Mac 应用")
        }
    }

    public var usesWorkbenchModel: Bool { self == .flightSearch || self == .flightPurchase }

    public static func removingLoginSecrets(from text: String) -> String {
        ChatTransferPrivacy.externalTaskText(text)
    }

    private static let directPrefix = #"\A(?:(?:你好|您好)[，,。！!\s]+)?(?:麻烦\s*)?(?:请(?:你|您)?\s*)?(?:(?:能不能|可不可以|可以)\s*)?(?:(?:帮|给|替)我\s*)?"#
    static func directCommand(_ text: String) -> String {
        text.replacingOccurrences(of: directPrefix, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)^please\s+"#, with: "", options: .regularExpression)
    }
    private static let meetingDay = #"(?:大后天|后天|明天|今天)"#
    private static let meetingPeriod = #"(?:凌晨|早上|上午|中午|下午|傍晚|晚上)"#
    private static let meetingTime = "(?:" + meetingPeriod + #"\s*)?(?:[0-9]{1,2}|[零〇一二两三四五六七八九十]{1,3})(?:[:：][0-9]{2}|[点时](?:半|(?:[0-9]{1,2}|[零〇一二两三四五六七八九十]{1,3})分)?)"#
    private static let meetingRange = try? NSRegularExpression(pattern:
        "(" + meetingDay + #")?\s*(?:从\s*)?("# + meetingTime + #")\s*(?:到|至|[-–—~～])\s*("#
        + meetingDay + #")?\s*("# + meetingTime + ")")

    static func recognize(_ input: String) -> Self? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 64_000 else { return nil }
        let command = directCommand(text)
            .replacingOccurrences(of: #"(?i)(发(?:送)?(?:一?封)?\s*)gmail(?![.A-Za-z0-9_@])"#, with: "$1邮件", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)^(?:用|通过)\s*gmail\s*(?=给|发|写)"#, with: "", options: .regularExpression)
        let heading = command.split(maxSplits: 1, whereSeparator: { "，,；;\n".contains($0) }).first.map(String.init) ?? command
        let english = command.replacingOccurrences(of: #"(?i)^please\s+"#, with: "", options: .regularExpression)
        if english.range(of: #"(?i)^(?:show|list|view|check)\s+(?:my\s+)?scheduled\s+(?:e-?mails?|messages?)\b"#, options: .regularExpression) != nil { return .mailQueue }
        if english.range(of: #"(?i)^(?:book|schedule|arrange|create)\s+(?:a\s+|an\s+)?(?:meeting\s+(?:on|using)\s+)?(?:tencent|voov)\s+meeting\b"#, options: .regularExpression) != nil { return .meeting }
        if english.range(of: #"(?i)^(?:(?:send|schedule)\s+(?:(?:a|an|the)\s+)?(?:e-?mail|gmail)\b|email\s+[^\s@]+@)"#, options: .regularExpression) != nil { return .mailSend }
        let bookingHeading = heading.replacingOccurrences(of: "^(?:" + meetingDay + "|" + meetingPeriod + "|今晚|明晚)(?:" + meetingPeriod + ")?(?:" + meetingTime + ")?\\s*(?:帮我)?", with: "", options: .regularExpression)
        if bookingHeading.range(of: #"^(?:(?:在|用|通过)\s*腾讯会议(?:里|上|中)?\s*)?(?:预约|约|预订|预定|安排|创建|订|开)"#,
                                options: .regularExpression) != nil,
           (heading.range(of: "腾讯会议|会议室|线上会议|视频会议", options: .regularExpression) != nil ||
            bookingHeading.range(of: #"^(?:预[约订定]|订|约).{0,45}会议(?:$|[，,。])"#, options: .regularExpression) != nil),
           heading.range(of: "(?i)线下|实体|如何|怎么|zoom|teams|飞书|钉钉|[?？]", options: .regularExpression) == nil { return .meeting }
        if command.contains("机票") || command.contains("航班") {
            if command.range(of: #"^(购买|买|订|预订|预定)"#, options: .regularExpression) != nil { return .flightPurchase }
            if command.range(of: #"^(查|找|看|搜索)"#, options: .regularExpression) != nil { return .flightSearch }
        }
        if command.range(of: #"^(?:(?:查看|查询|看看|检查|管理|取消|列出)(?:一下)?(?:我的)?)?(?:定时邮件|待发邮件|待发送的?邮件|预约发送的?邮件)(?:列表|队列)?[。！!]?$"#,
                         options: .regularExpression) != nil { return .mailQueue }
        if isScheduledMail(in: text) { return .mailSend }
        if heading.range(of: #"邮件|邮箱|收件箱"#, options: .regularExpression) != nil {
            if command.range(of: #"^(?:发|给.+(?:发|写|寄)|写(?:一封)?邮件|用.+发送)"#, options: .regularExpression) != nil { return .mailSend }
        }
        if readsMailbox(heading) { return .mailRead }
        if command.hasPrefix("打开"), !appName(in: command).isEmpty { return .openApp }
        return nil
    }

    private static func readsMailbox(_ heading: String) -> Bool {
        let resource = #"(?i)邮件|邮箱|收件箱|\b(?:inbox|e-?mails?|gmail|outlook)\b"#
        guard heading.range(of: resource, options: .regularExpression) != nil,
              heading.range(of: #"(?i)^\s*(?:打开|访问|浏览|open|visit)?\s*https?://"#, options: .regularExpression) == nil
        else { return false }
        let personal = #"(?i)收件箱|我的(?:[^，。？?]{0,12})(?:邮箱|邮件)|未读邮件|收到的?邮件|发给我的?邮件|\b(?:my|our)\s+(?:\w+\s+){0,2}(?:inbox|e-?mails?|gmail|outlook)\b|\b(?:inbox|unread (?:e-?mails?|messages))\b"#
        let accountScoped = heading.range(of: personal, options: .regularExpression) != nil
        if !accountScoped, heading.range(of: #"(?i)营销|教程|模板|配置|设置|注册|申请|诈骗|服务状态|故障|官网|公开|\b(?:marketing|tutorial|template|setup|settings|register|outage|public|official)\b"#,
                                        options: .regularExpression) != nil { return false }
        let operation = #"(?i)查看|看看|看下|看一下|查阅|查收|检查|查询|找出|搜索|阅读|总结|汇总|概括|摘要|简报|列出|有哪些|有什么|有没有|几封|多少封|\b(?:read|check|summari[sz]e|summary|digest|list|show|unread)\b"#
        let directRead = #"(?i)^\s*(?:查|找|看|读|检查|搜索|总结|汇总|概括|列出|\b(?:read|check|summari[sz]e|list|show)\b)"#
        let dated = #"(?i)今天|今日|昨天|昨日|最近|最新|本周|\b(?:today|yesterday|recent|latest)\b|\d{4}-\d{2}-\d{2}"#
        return heading.range(of: directRead, options: .regularExpression) != nil
            || heading.range(of: operation, options: .regularExpression) != nil
            || accountScoped || heading.range(of: dated, options: .regularExpression) != nil
    }

    public static func mailReadDay(in text: String, now: Date = .now,
                                   calendar: Calendar = .autoupdatingCurrent) -> String? {
        if let exact = text.range(of: #"(?<!\d)\d{4}-\d{2}-\d{2}(?!\d)"#, options: .regularExpression) {
            return PhoneWebSearch.publicationDay(String(text[exact]), calendar: calendar)
        }
        let yesterday = text.range(of: #"(?i)昨天|昨日|\byesterday\b"#, options: .regularExpression) != nil
        let today = text.range(of: #"(?i)今天|今日|\btoday\b"#, options: .regularExpression) != nil
        guard today != yesterday,
              let date = calendar.date(byAdding: .day, value: yesterday ? -1 : 0, to: now) else { return nil }
        return date.formatted(Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day())
    }

    public static func mailReceivedDay(_ value: String) -> String? {
        PhoneWebSearch.publicationDay(value)
    }

    private static let naturalMailBody = #"(?:(?:告诉|通知|提醒)(?:他们|她们|对方|[他她])|跟(?:对方|[他她])说|\bsaying\b|\blet (?:them|him|her) know(?: that)?\b)\s*[,，:：]?\s*"#

    private static func mailInstruction(_ text: String) -> String {
        text.range(of: #"(?i)\b(?:body|subject|message)\s*:|正文|(?:邮件的?|发的)?内容[是为：:]|主题|标题|"# + naturalMailBody, options: .regularExpression)
            .map { String(text[..<$0.lowerBound]) } ?? text
    }

    public static func isScheduledMail(in text: String) -> Bool {
        let prefix = text.range(of: #"(?i)(?:发(?:送)?(?:一?封)?邮件|(?:给|\bto\s+|\bemail\s+)[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,})\s*[:：]"#, options: .regularExpression).map { String(text[..<$0.upperBound]) } ?? text
        let instruction = mailInstruction(prefix).trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: directPrefix, with: "", options: .regularExpression)
        if instruction.range(of: #"(?i)^(?:please\s+)?(?:send|schedule|email)\b"#, options: .regularExpression) != nil {
            return instruction.range(of: #"(?i)\b(?:schedule|later|tomorrow|today|tonight|next|at\s+\d|on\s+(?:\w+day|\d)|in\s+\d+)\b|\d{1,2}:\d{2}"#, options: .regularExpression) != nil
        }
        guard instruction.range(of: "^(?:查|找|看|读|检查|搜索|总结|解释|为什么|我想知道)", options: .regularExpression) == nil
        else { return false }
        return instruction.range(of: "邮件|邮箱", options: .regularExpression) != nil &&
            instruction.range(of: "发|寄", options: .regularExpression) != nil &&
            instruction.range(of: "定时|预约|稍后|稍晚|待会|晚点|今天|明天|后天|今晚|明晚|周[一二三四五六日天]|星期|[0-9]+月|[0-9一二两三四五六七八九十]+[点时分]|[0-9]+[:：][0-9]{2}", options: .regularExpression) != nil &&
            instruction.range(of: "如何|怎么|不要|不用|取消|[?？]", options: .regularExpression) == nil
    }

    private static func englishTime(in text: String, now: Date, calendar: Calendar) -> Date? {
        guard text.range(of: #"(?i)\b(?:UTC|GMT|[ECMP][DS]T|BST|JST)\b"#, options: .regularExpression) == nil else { return nil }
        let text = text.replacingOccurrences(of: #"(?i)\b(?:at\s+)?(\d{1,2}(?::[0-5]\d)?\s*(?:am|pm)?)\s+(today|tomorrow)\b"#,
                                             with: "$2 at $1", options: .regularExpression)
        let clock = #"(?i)\b(today|tomorrow)\s+(?:at\s+)?(\d{1,2})(?::([0-5]\d))?\s*(am|pm)?\b"#
        guard let regex = try? NSRegularExpression(pattern: clock),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func part(_ index: Int) -> String {
            Range(match.range(at: index), in: text).map { text[$0].lowercased() } ?? ""
        }
        guard var hour = Int(part(2)), hour <= 23 else { return nil }
        if !part(4).isEmpty {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (part(4) == "pm" ? 12 : 0)
        } else if hour <= 12 && part(3).isEmpty { return nil }
        guard let day = calendar.date(byAdding: .day, value: part(1) == "tomorrow" ? 1 : 0, to: now),
              let start = calendar.date(bySettingHour: hour, minute: Int(part(3)) ?? 0, second: 0, of: day),
              calendar.isDate(start, inSameDayAs: day), start > now else { return nil }
        return start
    }

    public static func mailSendTime(in text: String, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) -> Date? {
        let instruction = mailInstruction(text).replacingOccurrences(of: "今晚", with: "今天晚上")
            .replacingOccurrences(of: "明晚", with: "明天晚上")
        return englishTime(in: instruction, now: now, calendar: calendar) ?? NativeCalendarCommand.requestedTime(in: instruction, now: now, calendar: calendar)
    }

    public static func appName(in text: String) -> String {
        capture(directPrefix + #"打开\s*(?:Mac\s*(?:上的|上)?\s*)?([^/\\:：，,；;。?？！\n]{1,120})[。！]?\z"#,
                in: text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
    }

    public struct MailFields {
        public let sender, recipient, subject, body: String
    }

    public static func mailFields(in text: String) -> MailFields {
        let safe = ChatTransferPrivacy.externalTaskText(text)
        let bodyField = #"(?i)(?:\bbody|\bmessage|发的内容|邮件的?内容|正文|内容)\s*(?:[是为]\s*[:：]?|[:：])\s*"#
        let boundary = "(?i)(?:" + bodyField + "|" + naturalMailBody + ")"
        let explicitBody = capture("(?is)" + boundary + #"(.+)\z"#, in: safe)
        // Common dictation form: “给…发邮件：明天见” or “email …: see you tomorrow”.
        let dictatedBody = capture(#"(?is)(?:发(?:送)?(?:一?封)?邮件|(?:给|\bto\s+|\bemail\s+)[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,})\s*[:：]\s*(.+)\z"#, in: safe)
        let rawBody = explicitBody ?? dictatedBody ?? ""
        let trailingSubject = #"(?i)[，,；;\n]\s*(?:邮件(?:的)?)?(?:标题|主题|subject)\s*(?:是|为|[:：])\s*(.+?)\s*[。]?\z"#
        let suffixSubject = capture(trailingSubject, in: rawBody)
        let body = rawBody.range(of: trailingSubject, options: .regularExpression)
            .map { String(rawBody[..<$0.lowerBound]) } ?? rawBody
        let header = safe.range(of: boundary, options: .regularExpression)
            .map { String(safe[..<$0.lowerBound]) } ?? safe
        let email = #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#
        return MailFields(
            sender: capture(#"(?i)(?:发件(?:账户|邮箱|人)|我的(?:账户|账号|邮箱)|账号|账户|邮箱)\s*(?:[是为]\s*[:：]?|[:：])\s*([^\s，,；;。]+)"#, in: header)
                ?? capture(#"(?i)(?:\bfrom\s*:?|用|从)\s*("# + email + ")", in: header) ?? "",
            recipient: capture(#"(?i)(?:\b(?:to|recipient|email)\s*:?\s*|收件人\s*(?:是|为)?\s*[:：]?\s*|给\s*)("# + email + ")", in: header) ?? "",
            subject: suffixSubject ?? capture(#"(?i)(?:\bsubject|主题|标题)\s*(?:[是为]\s*[:：]?|[:：])\s*([^\r\n，,；;]+)"#, in: header) ?? "邮件",
            body: body)
    }

    /// Keep explicitly joined recipients together when preparing a phone mail draft.
    static func phoneMailRecipients(in text: String) -> [String] {
        let first = mailFields(in: text).recipient
        guard !first.isEmpty else { return [] }
        let header = mailInstruction(ChatTransferPrivacy.externalTaskText(text))
        guard let beginning = header.range(of: first, options: .caseInsensitive) else { return [first] }
        let remaining = String(header[beginning.upperBound...])
        let address = #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#
        let pattern = #"(?i)\A(?:\s*(?:[,，、;；]|和|以及|\band\b)\s*"# + address + ")+"
        guard let list = remaining.range(of: pattern, options: .regularExpression),
              let regex = try? NSRegularExpression(pattern: address, options: .caseInsensitive) else { return [first] }
        let other = String(remaining[list])
        return [first] + regex.matches(in: other, range: NSRange(other.startIndex..., in: other)).compactMap {
            Range($0.range, in: other).map { String(other[$0]) }
        }
    }

    static func explicitMeetingTitle(in text: String) -> String? {
        capture(#"(?:叫做|叫作|叫|名为)\s*([^，,。；;\n]+)"#, in: text) ?? capture(#"(?i)(?:\bsubject|\btitle|主题|标题)\s*(?:[是为]\s*[:：]?|[:：])\s*([^\n，,。；;]+)"#, in: text)
    }

    static func suggestedMeetingStart(in text: String, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) -> Date {
        let offsets = [("大后天", 3), ("三天后", 3), ("3天后", 3), ("后天", 2), ("明晚", 1), ("明天", 1), ("今晚", 0), ("今天", 0)]
        if let (_, days) = offsets.first(where: { text.contains($0.0) }),
           let day = calendar.date(byAdding: .day, value: days, to: now) {
            let hour = text.contains("晚") ? 19 : text.contains("下午") ? 15 : 9
            if let preferred = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day), preferred > now { return preferred }
            if let midnight = calendar.dateInterval(of: .day, for: day)?.end {
                return min(now.addingTimeInterval(900), midnight.addingTimeInterval(-1))
            }
        }
        return now.addingTimeInterval(3600)
    }

    public static func meetingDraft(in text: String, now: Date = .now,
                                    calendar: Calendar = .autoupdatingCurrent) -> CalendarEventDraft? {
        guard recognize(text) == .meeting else { return nil }
        if let start = englishTime(in: mailInstruction(text), now: now, calendar: calendar) {
            let whenText = mailInstruction(text)
            let title = explicitMeetingTitle(in: text) ?? "腾讯会议"
            if let endClock = capture(#"(?i)(?:\b(?:to|until)\s+|[-–]\s*)(\d{1,2}(?::\d{2})?\s*(?:am|pm)?)\b"#, in: whenText) {
                let day = calendar.isDate(start, inSameDayAs: now) ? "today" : "tomorrow"
                guard let end = englishTime(in: day + " " + endClock, now: now, calendar: calendar),
                      (60...43200).contains(end.timeIntervalSince(start)) else { return nil }
                return CalendarEventDraft(title: title, start: start, end: end)
            }
            let minutes = capture(#"(?i)\bfor\s+(\d+)\s*(?:min|minute)s?\b"#, in: text).flatMap(Int.init)
            let hours = capture(#"(?i)\bfor\s+(\d+)\s*(?:hr|hour)s?\b"#, in: text).flatMap(Int.init)
            guard hours.map({ (1...12).contains($0) }) ?? true else { return nil }
            let length = minutes ?? (hours ?? 1) * 60
            guard (1...720).contains(length) else { return nil }
            return CalendarEventDraft(title: title, start: start, end: start.addingTimeInterval(Double(length * 60)))
        }
        let normalized = text.replacingOccurrences(of: "三天后", with: "大后天").replacingOccurrences(of: "3天后", with: "大后天").replacingOccurrences(of: #"今晚(?=\s*(?:1[3-9]|2[0-3])[:：点时])"#, with: "今天", options: .regularExpression)
            .replacingOccurrences(of: "今晚", with: "今天晚上")
            .replacingOccurrences(of: "明晚", with: "明天晚上")
            .replacingOccurrences(of: "(" + Self.meetingDay + ")(" + Self.meetingPeriod + #")\s*从"#,
                                  with: "$1从$2", options: .regularExpression)
        let command = text.replacingOccurrences(of: directPrefix, with: "", options: .regularExpression)
        let title = explicitMeetingTitle(in: command)
            ?? capture(#"(?:腾讯会议|线上会议)[，,：:]\s*([^，,。；;\n]{1,120})[。；;\n]"#, in: command)
            ?? capture(#"[，,]\s*(?!时长)([^，,；;\n。]{1,120})[。]?\z"#, in: command) ?? "腾讯会议"
        let normalizedCommand = normalized.replacingOccurrences(of: directPrefix, with: "", options: .regularExpression)
        let timeText = normalizedCommand
        let intervals = meetingRange?.matches(in: timeText, range: NSRange(timeText.startIndex..., in: timeText)) ?? []
        guard intervals.count <= 1 else { return nil }
        if let interval = intervals.first {
            func part(_ group: Int) -> String {
                Range(interval.range(at: group), in: timeText).map { String(timeText[$0]) } ?? ""
            }
            guard timeText.range(of: #"\d{1,4}[年月日号]|\d{4}[-/]\d{1,2}[-/]\d{1,2}|下(?:周|星期)|时区|(?i)\b(?:UTC|GMT|PST|PDT|EST|EDT|JST)\b"#,
                                 options: .regularExpression) == nil else { return nil }
            let day = part(1).isEmpty ? "今天" : part(1)
            let startClock = part(2)
            let inheritedPeriod = capture("^(" + meetingPeriod + ")", in: startClock) ?? ""
            let endClock = part(4)
            let endHasPeriod = endClock.range(of: "^" + meetingPeriod, options: .regularExpression) != nil
            let endIs24Hour = endClock.range(of: #"^(?:0[0-9]|1[3-9]|2[0-3])(?:[:：点时])"#, options: .regularExpression) != nil
            let endDay = part(3).isEmpty ? day : part(3)
            let endPrefix = endHasPeriod || endIs24Hour ? "" : inheritedPeriod
            guard let start = NativeCalendarCommand.requestedTime(in: day + startClock, now: now, calendar: calendar),
                  let end = NativeCalendarCommand.requestedTime(in: endDay + endPrefix + endClock, now: now, calendar: calendar),
                  (60...43_200).contains(end.timeIntervalSince(start)) else { return nil }
            return CalendarEventDraft(title: title, start: start, end: end)
        }
        let length = capture(#"(?:时长\s*(?:为|是)?\s*[:：]?\s*)?([0-9]{1,3})\s*分钟"#, in: text).flatMap(Int.init)
            ?? capture(#"([0-9]{1,2})\s*小时"#, in: text).flatMap(Int.init).map { $0 * 60 }
            ?? (text.contains("半小时") ? 30 : 60)
        guard let time = NativeCalendarCommand.requestedTime(in: normalized, now: now, calendar: calendar), (1...720).contains(length),
              normalized.range(of: #"[0-9]\s*(?:到|至|[-–—~～])\s*[0-9]"#, options: .regularExpression) == nil else { return nil }
        return CalendarEventDraft(title: title, start: time, end: time.addingTimeInterval(Double(length) * 60))
    }

    private static func capture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return text[range].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A one-time selection from the visible composer. It stays in memory until the task closes.
public struct NativeWorkbenchComposerDraft: Identifiable, Hashable, Sendable {
    public struct Attachment: Identifiable, Sendable {
        public let id: UUID
        public let filename: String
        public let mimeType: String
        public let data: Data
    }

    public let id = UUID()
    public let text: String
    let fromShortcut: Bool
    public let originalText: String
    public let attachments: [Attachment]
    public let accountTask: NativeAccountTask?
    public let sourceConversationID: UUID?
    public let startsPublicBrowsing: Bool

    init(text: String, documents: [ChatDocument], images: [PendingImage],
         accountTask: NativeAccountTask? = nil, sourceConversationID: UUID? = nil, fromShortcut: Bool = false,
         startsPublicBrowsing: Bool = false) {
        self.startsPublicBrowsing = startsPublicBrowsing
        self.fromShortcut = fromShortcut
        originalText = text
        self.text = accountTask == nil ? text : ChatTransferPrivacy.externalTaskText(text)
        self.accountTask = accountTask
        self.sourceConversationID = sourceConversationID
        attachments = documents.map { document in
            let filename = document.name.lowercased().hasSuffix(".pdf") ? document.name + ".txt" : document.name
            return Attachment(id: document.id, filename: filename, mimeType: "text/plain", data: Data(document.text.utf8))
        } + images.enumerated().map { index, image in
            Attachment(id: image.id, filename: "聊天图片-\(index + 1).jpg", mimeType: "image/jpeg", data: image.data)
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

public struct NativeBotWorkbenchRequest: Identifiable, Hashable, Sendable {
    public enum Panel: String, CaseIterable, Hashable, Sendable {
        case memory, routines, computer, files
        case openWork = "open-work"
        case workspaceTask = "workspace-task"

        public var title: String {
            switch self {
            case .routines: interfaceText("例程")
            case .openWork: interfaceText("待办")
            case .workspaceTask: interfaceText("工作区任务")
            case .memory: interfaceText("Bot 记忆")
            case .computer: interfaceText("工作区电脑")
            case .files: interfaceText("工作区文件")
            }
        }

        public var icon: String {
            switch self {
            case .routines: "clock.arrow.circlepath"
            case .openWork: "checklist"
            case .workspaceTask: "play.circle"
            case .memory: "book"
            case .computer: "desktopcomputer"
            case .files: "folder"
            }
        }
    }
    public let workspaceID: String
    public let botID: String
    public let panel: Panel
    public let conversationID: UUID?
    public let composerDraft: NativeWorkbenchComposerDraft?
    public let recoverAccountRoute: Bool
    public let taskRecordID: UUID?
    public var accountTaskRouting: Bool { composerDraft?.accountTask != nil || recoverAccountRoute }
    public var id: Self { self }

    public init(workspaceID: String, botID: String, panel: Panel, conversationID: UUID? = nil,
                composerDraft: NativeWorkbenchComposerDraft? = nil, recoverAccountRoute: Bool = false,
                taskRecordID: UUID? = nil) {
        self.workspaceID = workspaceID
        self.botID = botID
        self.panel = panel
        self.conversationID = conversationID
        self.composerDraft = composerDraft
        self.recoverAccountRoute = recoverAccountRoute
        self.taskRecordID = taskRecordID
    }
}

public struct NativeWorkbenchLinkCandidate: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
}

public struct NativeBotSection: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let name: String
}

public struct NativeBotSectionRequest: Encodable, Sendable {
    public enum Action: String, Encodable, Sendable { case create, rename, remove, move, reorder }
    public enum Placement: String, Encodable, Sendable { case before, after }
    public let action: Action
    public let workspaceId: String
    public let sectionId: String?
    public var botId: String?
    public var name: String?
    public var targetBotId: String?
    public var placement: Placement?
}

public struct NativeBotSectionReceipt: Decodable, Sendable {
    public let workspaceId: String
    public let sections: [NativeBotSection]
    public let assignments: [String: String]
    public let order: [String]?
}

struct NativeBotSidebarGroup: Identifiable {
    let id: String
    let title: String?
    let section: NativeBotSection?
    let bots: [NativeChatBot]

    static func expanded(bots: [NativeChatBot], sections: [NativeBotSection], searching: Bool) -> [Self] {
        let visible = bots.filter { !$0.archived }
        let pinned = visible.filter(\.pinned)
        let unpinned = visible.filter { !$0.pinned }
        var groups: [Self] = []
        if !pinned.isEmpty { groups.append(.init(id: "pinned", title: "置顶", section: nil, bots: pinned)) }
        let members = Dictionary(grouping: unpinned, by: \.sectionId)
        for section in sections {
            let bots = members[section.id] ?? []
            if !searching || !bots.isEmpty {
                groups.append(.init(id: "section:" + section.id, title: section.name, section: section, bots: bots))
            }
        }
        let known = Set(sections.map(\.id))
        let unassigned = unpinned.filter { $0.sectionId.map { !known.contains($0) } ?? true }
        if !unassigned.isEmpty || (!searching && !sections.isEmpty) {
            let title = pinned.isEmpty && sections.isEmpty ? nil : "未分组"
            groups.append(.init(id: "unassigned", title: title, section: nil, bots: unassigned))
        }
        return groups
    }
}

enum NativeBotSidebarDrop: Equatable {
    case move(String?)
    case reorder(NativeBotSectionRequest.Placement)

    static func between(_ source: NativeChatBot, _ target: NativeChatBot, in bots: [NativeChatBot]) -> Self? {
        guard !source.archived, !target.archived, source.id != target.id, source.pinned == target.pinned else { return nil }
        if !source.pinned, source.sectionId != target.sectionId { return .move(target.sectionId) }
        guard let from = bots.firstIndex(where: { $0.id == source.id }),
              let to = bots.firstIndex(where: { $0.id == target.id }) else { return nil }
        return .reorder(from < to ? .after : .before)
    }

    static func into(_ sectionID: String?, from source: NativeChatBot) -> Self? {
        guard !source.archived, !source.pinned, source.sectionId != sectionID else { return nil }
        return .move(sectionID)
    }
}

public struct NativeHostModel: Identifiable, Codable, Equatable, Sendable {
    public struct TurnLimits: Codable, Equatable, Sendable {
        let maxInputBytes, maxMessages, maxOutputTokens, maxContextTokens: Int

        var isValid: Bool {
            (1...262_144).contains(maxInputBytes) && (1...128).contains(maxMessages)
                && (1...32_768).contains(maxOutputTokens) && (maxOutputTokens..<1_048_577).contains(maxContextTokens)
        }
    }

    public let id: String
    public let name: String
    public let imageLimit: Int?
    public let location: String?
    public let source: String?
    public let weightFormat: String?
    public let availability: String?
    public let ordinaryMacChatOnly: Bool?
    public let textToolCalls: Bool?
    public let turnLimits: TurnLimits?
    public let contextWindow: Int?
    /// What the Mac last measured as the fixed part of this model's prompt (tokens): the system prompt ESPA and
    /// OpenCode send and the tool descriptions. nil until the model has answered once on this Mac.
    public let contextBaseline: ContextBaseline?

    public struct ContextBaseline: Codable, Equatable, Sendable {
        public let system: Int
        public let tools: Int
        public let estimated: Bool?
        public init(system: Int, tools: Int, estimated: Bool? = nil) {
            self.system = system; self.tools = tools; self.estimated = estimated
        }
    }

    public init(id: String, name: String, imageLimit: Int? = nil, location: String? = nil, source: String? = nil,
                weightFormat: String? = nil, availability: String? = nil,
                ordinaryMacChatOnly: Bool? = nil, textToolCalls: Bool? = nil, turnLimits: TurnLimits? = nil,
                contextWindow: Int? = nil, contextBaseline: ContextBaseline? = nil) {
        self.id = id
        self.name = name
        self.imageLimit = imageLimit
        self.location = location
        self.source = source
        self.weightFormat = weightFormat
        self.availability = availability
        self.ordinaryMacChatOnly = ordinaryMacChatOnly
        self.textToolCalls = textToolCalls
        self.turnLimits = turnLimits
        self.contextWindow = contextWindow
        self.contextBaseline = contextBaseline.flatMap { ($0.system >= 0 && $0.tools >= 0) ? $0 : nil }
    }

    public var advertisedContextWindow: Int? {
        if let turnLimits, turnLimits.isValid { return turnLimits.maxContextTokens }
        guard let contextWindow, (512...1_048_576).contains(contextWindow) else { return nil }
        return contextWindow
    }

    func chatContextWindow(requested: Int) -> Int? {
        let target = requested > 0 ? requested : ContextPolicy.automaticChatTarget
        return advertisedContextWindow.map { min(target, $0) } ?? (requested > 0 ? requested : nil)
    }

    public var hasVerifiedLocalWeights: Bool {
        guard location == "local", source == "lumi", availability != "format-unverified" else { return false }
        return ["LUMI", "Strata", "GGUF", "FTW", "SafeTensors"].contains(weightFormat ?? "")
    }
    public var displayLabel: String { ModelDisplayLabel.formatted(name, id: id) }
    var ordinaryChatLimits: TurnLimits? { ordinaryMacChatOnly == true ? turnLimits : nil }

    public func supportsConversation(isBot: Bool) -> Bool {
        guard availability != "format-unverified", availability != "runtime-unavailable" else { return false }
        if location == "local" || source == "lumi" {
            return hasVerifiedLocalWeights
        }
        return true
    }

    var catalogDetail: String {
        if hasVerifiedLocalWeights {
            if availability == "runtime-unavailable" { return interfaceText("此 Mac 暂无法运行") }
            let state = availability == "loaded" ? interfaceText("已载入") : interfaceText("就绪")
            var parts = [state]
            if (imageLimit ?? 0) > 0 { parts.append(interfaceText("支持图片")) }
            return parts.joined(separator: " · ")
        }
        return interfaceText("权重未就绪")
    }
}

public enum NativeModelDownloadAction: Sendable {
    case catalog, download(String), importDirectory(URL)
}

public enum NativeModelTrialAction: Sendable {
    case catalog
    case run(id: String, modelId: String, prompt: String)
    case status(String)
    case cancel(String)
}

public struct NativeModelTrialResponse: Decodable, Sendable {
    struct Model: Identifiable, Decodable, Sendable {
        let id, name, format, location, device: String
        let maxPromptBytes: Int

        var displayLabel: String { ModelDisplayLabel.formatted(name, id: id) }

        var canRunOnMac: Bool {
            location == "local" && device == "mac" && (1...200).contains(maxPromptBytes)
        }
    }

    struct Job: Decodable, Sendable {
        enum Status: String, Decodable, Sendable {
            case running, cancelling, completed, failed, cancelled
        }

        let id, modelId: String
        let status: Status
        let text, error: String?
        var active: Bool { status == .running || status == .cancelling }
    }

    let models: [Model]?
    let job: Job?
}

public struct NativeModelDownloadResponse: Decodable, Sendable {
    struct Recommendation: Identifiable, Decodable, Sendable {
        let id, name, description, format: String
        let approxBytes: Int64
        let installed: Bool
        let issue: String?
        private let sourceAddress: String?

        var sourceURL: URL? { NativeModelDownloadResponse.publisherURL(sourceAddress) }

        private enum CodingKeys: String, CodingKey {
            case id, name, description, format, approxBytes, installed, issue
            case sourceAddress = "sourceURL"
        }
    }

    struct InstalledModel: Identifiable, Decodable, Sendable {
        let id, name, format, availability: String
        let sizeBytes: Int64
        let architecture, sourceFormat: String?
        private let sourceAddress: String?

        var chatModelID: String { "lumi-managed:" + id }
        var sourceURL: URL? { NativeModelDownloadResponse.publisherURL(sourceAddress) }

        private enum CodingKeys: String, CodingKey {
            case id, name, format, availability, sizeBytes, architecture, sourceFormat
            case sourceAddress = "sourceURL"
        }
    }

    struct LocalCheckpoint: Identifiable, Decodable, Sendable {
        let id, name, format, reason: String
        let sizeBytes: Int64
    }

    struct Job: Decodable, Sendable {
        let id, model, status, message: String
        let completed, total: Int64
        var active: Bool { status == "queued" || status == "downloading" || status == "importing" }
    }

    let models: [Recommendation]?
    let installedModels: [InstalledModel]?
    let localCheckpoints: [LocalCheckpoint]?
    let currentJob: Job?
    let job: Job?

    private static func publisherURL(_ address: String?) -> URL? {
        guard let address, let components = URLComponents(string: address),
              components.scheme == "https", components.host == "huggingface.co",
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil
        else { return nil }
        return components.url
    }
}

public struct NativeBotProfile: Codable, Equatable, Sendable {
    public var name = ""
    public var description = ""
    public var instructions = ""
    public var color = "#FF781C"
    public var avatarSet = "organic"
    public var pinned = false
    public var enabledTools = ["datetime", "calculator"]
    /// Omit on legacy or unrelated edits. An empty value resets an explicit default.
    public var defaultModelId: String?

    public init() {}
}

public struct NativeBotProfileRequest: Encodable, Sendable {
    public enum Action: String, Encodable, Sendable { case read, create, update, duplicate, archive, restore }
    public let action: Action
    public let workspaceId: String
    public let botId: String
    public var profile: NativeBotProfile?
    public var revision: String?
    public var sourceBotId: String?
}

public struct NativeBotProfileReceipt: Decodable, Sendable {
    public let bot: NativeChatBot
    public let profile: NativeBotProfile
    public let revision: String
}

public struct NativeChatTurn: Codable, Equatable, Sendable {
    public let role: String
    public let content: String
    public let jpegImages: [Data]?

    init(role: String, content: String, jpegImages: [Data] = []) {
        self.role = role
        self.content = content
        self.jpegImages = jpegImages.isEmpty ? nil : jpegImages
    }
}

public struct NativeChatGenerationOptions: Codable, Equatable, Sendable {
    public let temperature: Double?
    public let topP: Double?
    public let topK: Int?
    public let repetitionPenalty: Double?
    public let maxTokens: Int?
    public let contextLength: Int?
    public let thinkingEnabled: Bool?
    public let systemPrompt: String?

    public init(temperature: Double? = nil, topP: Double? = nil, topK: Int? = nil,
                repetitionPenalty: Double? = nil, maxTokens: Int? = nil,
                contextLength: Int? = nil, thinkingEnabled: Bool? = nil,
                systemPrompt: String? = nil) {
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.repetitionPenalty = repetitionPenalty
        self.maxTokens = maxTokens
        self.contextLength = contextLength
        self.thinkingEnabled = thinkingEnabled
        self.systemPrompt = systemPrompt
    }
}

public struct NativeChatRequest: Sendable {
    public let id: UUID
    public let conversationID: UUID
    public let workspaceID: String
    public let botID: String?
    public let modelID: String
    public let messages: [NativeChatTurn]
    public let privacy: ChatTransferPrivacy?
    public let options: NativeChatGenerationOptions?
    public let publicWebSearchEnabled: Bool
    public let allowsLocalActions: Bool
    /// Coding settings for this turn (project folder, Build or Plan); nil for ordinary chat.
    public let coding: ConversationCoding?
    /// "auto" or "ask" for hosts that support approval modes; nil otherwise.
    public let approvalMode: String?

    init(id: UUID, conversationID: UUID, workspaceID: String, botID: String?, modelID: String,
         messages: [NativeChatTurn], privacy: ChatTransferPrivacy? = nil,
         options: NativeChatGenerationOptions? = nil, publicWebSearchEnabled: Bool = true, allowsLocalActions: Bool = true,
         coding: ConversationCoding? = nil, approvalMode: String? = nil) {
        self.coding = coding
        self.approvalMode = approvalMode
        self.id = id
        self.conversationID = conversationID
        self.workspaceID = workspaceID
        self.botID = botID
        self.modelID = modelID
        self.messages = messages
        self.privacy = privacy
        self.options = options
        self.publicWebSearchEnabled = publicWebSearchEnabled
        self.allowsLocalActions = allowsLocalActions
    }
}

public struct NativeBrowserFrame: Sendable {
    public let url: URL
    public let title: String
    public let thumbnail: Data?
    public let text: String
    public let toolName: String

    public init(url: URL, title: String, thumbnail: Data?, text: String, toolName: String) {
        self.url = url
        self.title = title
        self.thumbnail = thumbnail
        self.text = text
        self.toolName = toolName
    }
}

public enum NativeChatEvent: Sendable {
    case browserPage(NativeBrowserFrame)
    case answer(String)
    case reasoning(String)
    case progress(ChatTransferRecord)
    case finished(modelID: String, modelName: String, engine: String, reachedOutputLimit: Bool = false,
                  generation: NativeGenerationMeasurement? = nil)
}

/// What the Mac runtime itself counted for a reply. Streamed text is no measure: the host also relays
/// sources and notices, and chunks can carry several tokens or arrive in bursts.
public struct NativeGenerationMeasurement: Sendable, Equatable {
    public let outputTokens: Int
    /// Decode steps per second as timed by the runtime; nil when it could not be attributed to tokens.
    public let decodeTokensPerSecond: Double?

    public init?(outputTokens: Int, decodeTokensPerSecond: Double?) {
        guard outputTokens >= 0 else { return nil }
        self.outputTokens = outputTokens
        if let rate = decodeTokensPerSecond, rate.isFinite, rate > 0, outputTokens > 1 {
            self.decodeTokensPerSecond = rate
        } else {
            self.decodeTokensPerSecond = nil
        }
    }
}

/// Resource evidence furnished by the explicitly paired Mac or the local native host.
public struct NativeResourceSnapshot: Decodable, Equatable, Sendable {
    public enum State: String, Decodable, Sendable {
        case live, stale, unavailable, unsupported
    }

    public struct Metric: Decodable, Equatable, Identifiable, Sendable {
        public var id: String { key }
        public let key: String
        public let value: Double
        public let unit: String
    }

    public let state: State
    public let at: String?
    public let metrics: [Metric]
    public let thermal: String?

    public static let unsupported = Self(state: .unsupported, at: nil, metrics: [], thermal: nil)

    func value(_ key: String, unit: String) -> Double? {
        metrics.first(where: { $0.key == key && $0.unit == unit && $0.value.isFinite && $0.value >= 0 })?.value
    }

    var sampledAt: Date? {
        guard let at else { return nil }
        return (try? Date(at, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(at, strategy: .iso8601))
    }
}

@MainActor @Observable
public final class NativeChatWorkspace {
    public var workspaceID: String?
    public var online = false
    public var workbenchOrigin: String?
    public var bots: [NativeChatBot] = []
    public var sections: [NativeBotSection] = []
    public var supportsDailyAppTools = false
    public var supportsBotReordering = false
    public var supportsBotLifecycle = false
    public var supportsAvatarPhotos = false
    public var supportsBotDefaultModel = false
    public var models: [NativeHostModel] = []
    public var unavailableModels: [NativeHostModel] = []
    public var supportsModelFolderImport = false
    public var manageModelDownloads: (@MainActor (NativeModelDownloadAction) async throws -> NativeModelDownloadResponse)?
    public var manageModelTrials: (@MainActor (NativeModelTrialAction) async throws -> NativeModelTrialResponse)?
    private var lastModelTrial: (workspaceID: String?, id: String)?
    var lastModelTrialID: String? {
        get { lastModelTrial?.workspaceID == workspaceID ? lastModelTrial?.id : nil }
        set { lastModelTrial = newValue.map { (workspaceID, $0) } }
    }
    public var openPhoneMessageDraft: (@MainActor (String) -> Void)?
    public var openCalendarDraft: (@MainActor (String) -> Void)?
    public var createCalendarEvent: (@MainActor (CalendarEventDraft) async throws -> Void)?
    public var searchWeb: (@MainActor (String) async throws -> NativeWebSearchEvidence)?
    public var loadResources: (@MainActor () async throws -> NativeResourceSnapshot)?
    /// Refreshes an acknowledged workspace run. A nil interval ends monitor polling.
    public var refreshWorkspaceTaskTransfer: (@MainActor (_ conversationID: UUID, _ recordID: UUID) async -> Duration?)?
    public var readAutomationPermissions: (@MainActor () async throws -> NativeAutomationPermissions)?
    public var updateAutomationPermission: (@MainActor (NativeAutomationPermission, Bool) async throws -> NativeAutomationPermissions)?
    public var supportsHostResources = false
    public var supportsLocalTaskEngine = false
    public var supportsNativePhoneInference = false
    public var supportsNativePhoneWorkSelections = false
    public var resourceHostID: String?
    public var offersNativePublicResearch = false
    public var generate: (@MainActor (NativeChatRequest) -> AsyncThrowingStream<NativeChatEvent, Error>)?
    /// The Mac host runs ESPA's coding agent (project folders, Build/Plan, file changes, undo).
    public var supportsCoding = false
    /// The Mac host runs LUMI chat turns through its OpenCode agent, which owns web search (web_search / web_fetch).
    public var hostAgentEngineSearches = false
    /// The Mac host lets the user choose "自动执行" or "每步确认" for agent steps.
    public var supportsApprovalModes = false
    public var coding: (@MainActor (NativeCodingAction) async throws -> NativeCodingResult)?
    public var manageBot: (@MainActor (NativeBotProfileRequest) async throws -> NativeBotProfileReceipt)?
    public var manageBotSections: (@MainActor (NativeBotSectionRequest) async throws -> Void)?
    public var workbenchLinkCandidates: (@MainActor (_ workspaceID: String, _ botID: String) async throws -> [NativeWorkbenchLinkCandidate])?
    public var activateWorkbench: (@MainActor (_ workspaceID: String, _ botID: String, _ existingBotID: String?) async throws -> Void)?
    let attention: NativeBotAttentionStore
    private var pinUpdates: Set<[String]> = []
    private var workspaceTaskTransfers: [UUID: [ChatTransferRecord]]
    private var workspaceTaskPreviews: [UUID: (request: String?, response: String?)] = [:]
    @ObservationIgnored private let defaults: UserDefaults
    private static let taskTransfersKey = "dapa.native.workspace-task-transfers.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.taskTransfersKey),
           let saved = try? JSONDecoder().decode([UUID: [ChatTransferRecord]].self, from: data) {
            workspaceTaskTransfers = saved.mapValues { records in
                records.map { original in
                    guard original.workspaceOperation == .calendarCreate, original.isActive else { return original }
                    var record = original
                    record.state = .interrupted
                    record.statusDetail = "上次保存中断，请在日历核对"
                    return record
                }
            }
        } else {
            workspaceTaskTransfers = [:]
        }
        attention = NativeBotAttentionStore(defaults: defaults)
    }

    public func recordWorkspaceTask(_ record: ChatTransferRecord, conversationID: UUID) {
        var records = workspaceTaskTransfers[conversationID, default: []]
        if let existing = records.first(where: { $0.id == record.id }) {
            guard existing != record, existing.updatedAt <= record.updatedAt else { return }
        }
        records.removeAll { $0.id == record.id }
        records.append(record)
        records.sort { $0.startedAt > $1.startedAt }
        workspaceTaskTransfers[conversationID] = Array(records.prefix(16))
        if workspaceTaskTransfers.count > 64,
           let oldest = workspaceTaskTransfers.min(by: {
               ($0.value.first?.startedAt ?? .distantPast) < ($1.value.first?.startedAt ?? .distantPast)
           })?.key {
            workspaceTaskTransfers.removeValue(forKey: oldest)
        }
        if let data = try? JSONEncoder().encode(workspaceTaskTransfers) {
            defaults.set(data, forKey: Self.taskTransfersKey)
        }
    }

    public func workspaceTaskRecords(conversationID: UUID) -> [ChatTransferRecord] {
        workspaceTaskTransfers[conversationID] ?? []
    }

    func finalizedWorkspaceRunIDs(conversationID: UUID, fallbackWorkspaceID: String?) -> [UUID] {
        guard let workspaceID else { return [] }
        return workspaceTaskRecords(conversationID: conversationID).compactMap { record in
            guard record.workspaceOperation == nil, record.hasWorkspaceRun,
                  (record.workspaceTaskOriginID ?? fallbackWorkspaceID) == workspaceID else { return nil }
            let legacyTerminal = record.state == .completed || record.state == .cancelled || record.state == .failed
            guard record.workspaceStatusFinal ?? legacyTerminal else { return nil }
            return record.id
        }
    }

    public func updateTaskPreview(recordID: UUID, request: String? = nil, response: String? = nil) {
        let old = workspaceTaskPreviews[recordID]
        workspaceTaskPreviews[recordID] = (request ?? old?.request, response ?? old?.response)
        if workspaceTaskPreviews.count > 64 {
            let retained = Set(workspaceTaskTransfers.values.flatMap { $0 }
                .sorted { $0.startedAt > $1.startedAt }.prefix(64).map(\.id))
            workspaceTaskPreviews = workspaceTaskPreviews.filter { retained.contains($0.key) }
        }
    }

    func taskPreview(_ recordID: UUID) -> (request: String?, response: String?)? {
        workspaceTaskPreviews[recordID]
    }

    func removeWorkspaceTaskRecords(conversationID: UUID? = nil) {
        if let conversationID {
            guard let records = workspaceTaskTransfers.removeValue(forKey: conversationID) else { return }
            for record in records { workspaceTaskPreviews.removeValue(forKey: record.id) }
            if let data = try? JSONEncoder().encode(workspaceTaskTransfers) {
                defaults.set(data, forKey: Self.taskTransfersKey)
            }
        } else {
            workspaceTaskTransfers.removeAll()
            workspaceTaskPreviews.removeAll()
            defaults.removeObject(forKey: Self.taskTransfersKey)
        }
    }
}

extension NativeChatWorkspace {
    func canPin(_ target: NativeBotProfileTarget) -> Bool {
        online && manageBot != nil && target.resolve(in: self)?.archived == false
    }

    func isUpdatingPin(_ target: NativeBotProfileTarget) -> Bool { pinUpdates.contains(target.id) }

    @discardableResult
    func setBotPinned(_ pinned: Bool, target: NativeBotProfileTarget) async throws -> Bool {
        guard canPin(target), let manageBot, pinUpdates.insert(target.id).inserted else { return false }
        defer { pinUpdates.remove(target.id) }
        let receipt = try await manageBot(.init(action: .read, workspaceId: target.workspaceID, botId: target.botID))
        try Task.checkCancellation()
        guard canPin(target), receipt.bot.id == target.botID, !receipt.bot.archived else { return false }
        var profile = receipt.profile
        profile.pinned = pinned
        let updated = try await manageBot(.init(action: .update, workspaceId: target.workspaceID, botId: target.botID,
                                                profile: profile, revision: receipt.revision))
        return workspaceID == target.workspaceID && updated.bot.id == target.botID && updated.bot.pinned == pinned
    }

    func visibleBotGroups(at now: Date) -> [NativeBotSidebarGroup] {
        guard let workspaceID else { return [] }
        let available = bots.filter {
            !attention.status(workspaceID: workspaceID, botID: $0.id).isSnoozed(at: now)
        }
        return NativeBotSidebarGroup.expanded(bots: available, sections: sections, searching: true)
    }

    func bot(for conversation: Conversation) -> NativeChatBot? {
        guard let workspaceID, conversation.hostWorkspaceID == workspaceID,
              let id = conversation.botID else { return nil }
        return bots.first { $0.id == id }
    }

    func initialModel(for bot: NativeChatBot) -> NativeHostModel? {
        guard let id = bot.defaultModelId, !id.isEmpty else { return botModels.first }
        // Keep a missing preference visible so a draft can't silently go to a different model.
        return botModels.first(where: { $0.id == id }) ?? NativeHostModel(id: id, name: id)
    }

    var botModels: [NativeHostModel] { models.filter { $0.supportsConversation(isBot: true) } }

    func canOpenWorkbench(botID: String, workspaceID: String) -> Bool {
        online && workbenchOrigin != nil && workspaceID == self.workspaceID
            && bots.contains { $0.id == botID && $0.workbenchLinked && !$0.archived }
    }

    static var localDevice: String {
        #if os(iOS)
        interfaceText("此 iPhone")
        #else
        interfaceText("此 Mac")
        #endif
    }

    func liveModel(for conversation: Conversation) -> NativeHostModel? {
        guard online, workspaceID != nil, workspaceID == conversation.hostWorkspaceID,
              conversation.botID == nil || bot(for: conversation)?.archived == false,
              let id = conversation.hostModel?.id else { return nil }
        return models.first { $0.id == id && $0.supportsConversation(isBot: conversation.botID != nil) }
    }

    func canGenerate(_ conversation: Conversation) -> Bool {
        generate != nil && liveModel(for: conversation) != nil
    }
}
