// SPDX-License-Identifier: MIT
import AgentContracts
import AppUI
import DAPACore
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
        case .reuseToolConsent: interfaceText("允许本机聊天和手动启动的工作区任务复用已授权的工具权限。工作区的搜索、导航、点击和填写仍需按次确认，Bot 联网遵循聊天的执行方式。可随时撤销。")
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
        var masker = PrivacyMasker(destination: .local)
        return masker.mask(text, source: .draft)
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
        let safe = removingLoginSecrets(from: text)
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
        let header = mailInstruction(removingLoginSecrets(from: text))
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

    fileprivate static func capture(_ pattern: String, in text: String) -> String? {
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
        self.text = accountTask == nil ? text : NativeAccountTask.removingLoginSecrets(from: text)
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
    public let precision: String?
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
                contextWindow: Int? = nil, precision: String? = nil, contextBaseline: ContextBaseline? = nil) {
        self.id = id
        self.name = name
        self.imageLimit = imageLimit
        self.location = location
        self.source = source
        self.weightFormat = weightFormat
        self.precision = precision
        self.availability = availability
        self.ordinaryMacChatOnly = ordinaryMacChatOnly
        self.textToolCalls = textToolCalls
        self.turnLimits = turnLimits
        self.contextWindow = contextWindow
        self.contextBaseline = contextBaseline.flatMap { ($0.system >= 0 && $0.tools >= 0) ? $0 : nil }
    }

    public var advertisedContextWindow: Int? {
        if let turnLimits, turnLimits.isValid { return turnLimits.maxContextTokens }
        // A verified local runner can have a smaller window than the settings picker.
        let minimum = hasVerifiedLocalWeights ? 1 : 512
        guard let contextWindow, (minimum...1_048_576).contains(contextWindow) else { return nil }
        return contextWindow
    }

    func chatContextWindow(requested: Int) -> Int? {
        let target = requested > 0 ? requested : ContextPolicy.automaticChatTarget
        return advertisedContextWindow.map { min(target, $0) } ?? (requested > 0 ? requested : nil)
    }

    /// A Mac host can budget a smaller prompt without resizing the runner's cache.
    var chatContextOptions: [Int] {
        guard let limit = advertisedContextWindow else { return ContextPolicy.ladder }
        return ContextPolicy.ladder.filter { $0 < limit } + [limit]
    }

    public static func supportsLocalFormat(_ format: String?) -> Bool {
        format == "SafeTensors" || format == "GGUF"
    }

    public var hasVerifiedLocalWeights: Bool {
        guard location == "local", source == "lumi", availability != "format-unverified" else { return false }
        return Self.supportsLocalFormat(weightFormat)
    }
    public var displayLabel: String {
        ModelDisplayLabel.formatted(name, id: id, precision: precision)
    }
    public var selectionLabel: String {
        guard hasVerifiedLocalWeights, let weightFormat else { return displayLabel }
        return "\(displayLabel) · \(weightFormat)"
    }
    var ordinaryChatLimits: TurnLimits? { ordinaryMacChatOnly == true ? turnLimits : nil }

    public func supportsConversation(isBot: Bool) -> Bool {
        guard availability != "format-unverified", availability != "runtime-unavailable", availability != "stale" else { return false }
        if location == "local" || source == "lumi" {
            return hasVerifiedLocalWeights
        }
        return true
    }

    public var catalogDetail: String {
        if hasVerifiedLocalWeights {
            if availability == "stale" { return interfaceText("上次记录，等待重新连接") }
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
    case catalog, download(String), importDirectory(URL), job(String)
}

public enum NativeModelTrialAction: Sendable {
    case catalog
    case run(id: String, modelId: String, prompt: String)
    case status(String)
    case cancel(String)
}

public struct NativeModelTrialResponse: Decodable, Sendable {
    public struct Model: Identifiable, Decodable, Sendable {
        public let id, name, format, location, device: String
        public let maxPromptBytes: Int

        public var displayLabel: String {
            #if os(macOS)
            return ModelDisplayLabel.managed(name)
            #else
            return ModelDisplayLabel.formatted(name, id: id)
            #endif
        }

        public var canRunOnMac: Bool {
            location == "local" && device == "mac" && NativeHostModel.supportsLocalFormat(format) && (1...200).contains(maxPromptBytes)
        }
    }

    public struct Job: Decodable, Sendable {
        public enum Status: String, Decodable, Sendable {
            case running, cancelling, completed, failed, cancelled
        }

        public let id, modelId: String
        public let status: Status
        public let text, error: String?
        public var active: Bool { status == .running || status == .cancelling }
    }

    public let models: [Model]?
    public let checksPending: Bool?
    public let job: Job?
}

/// Ephemeral local telemetry. A prepared worker does not have an allocated cache yet.
public struct NativeEngineMemory: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        case ready, loading, insufficient, streaming, resident, unknown
    }
    public let minimumBytes, availableBytes: Int64
    public let state: State
    public let window: Int?
    public let cacheBytes: Int64?
}

/// A read-only selection from a verified catalog. Only the host resolves asset locations.
public struct NativeModelPackageOption: Codable, Sendable, Equatable, Identifiable {
    public var id: String { combinationId }
    public let combinationId, variantId, displayName, weightsId, format, precision, runnerId: String
    public let components: [String]
    public let localManifest, localWeightsOnly, bundledCore: Bool?
    public let dualSource, offlineMirror: Bool?
    public let packageBytes, weightBytes, downloadBytes, requiredBytes, minMemoryBytes: Int64
    public let minMacOS: String
    public let blockers: [String]
}

#if os(macOS)
public enum NativePackageAction: Sendable {
    case catalog, checkUpdates(mirror: String), preview(String, String, URL?, mirror: String? = nil), confirm(String), job(String), cancel(String), rollback(String)
}

public struct NativePackageReply: Decodable, Sendable {
    public struct LocalWeights: Decodable, Sendable, Identifiable {
        public let id, status: String
        public let weightsId: String?
        public let bytes: Int64
        public let fileCount: Int
        public let formats: [String]
    }
    public let localWeights: [LocalWeights]?
    public let installedComponents: [String]?
    public let canCheckUpdates, updated: Bool?
    public let catalogRevision: Int?
    public let components: [String]?
    public struct Active: Decodable, Sendable {
        public let current: String
        public let previous: String?
        public let coreVersion, previousCoreVersion: String?
        public let combinationIds: [String]?
        public let previousCombinationIds: [String]?
        public let modelIdsByCombination: [String: [String]]?
        public let updates: [String: [String]]?
    }
    public struct Job: Decodable, Sendable {
        public let jobId, workspaceId, scope, status: String
        public let completedBytes, totalBytes: Int64
        public let checkedBytes, checkTotalBytes, registeredBytes, registerTotalBytes: Int64?
        public let code, modelId, candidate: String?
        public var running: Bool { !["completed", "failed", "cancelled"].contains(status) }
        public var phaseProgress: (done: Int64, total: Int64)? {
            let values: (Int64?, Int64?)
            switch status {
            case "downloading": values = (completedBytes, totalBytes)
            case "verifying": values = (checkedBytes, checkTotalBytes)
            case "preparing": values = (registeredBytes, registerTotalBytes)
            default: return nil
            }
            guard let done = values.0, let total = values.1, total > 0, (0...total).contains(done) else { return nil }
            return (done, total)
        }
    }
    public let active: Active?
    public let job: Job?
    public let planId: String?
    public let weightsReused: Bool?
    public let downloadBytes, requiredBytes: Int64?
    public let missing, reused: [String]?
}
#endif

public struct NativeModelDownloadResponse: Decodable, Sendable {
    public struct Recommendation: Identifiable, Decodable, Sendable {
        public let id, name, description, format: String
        public let approxBytes: Int64
        public let installed: Bool
        public let issue, precision: String?
        private let sourceAddress: String?

        #if os(macOS)
        public var displayLabel: String { ModelDisplayLabel.managed(name, precision: precision) }
        #endif
        public var sourceURL: URL? { NativeModelDownloadResponse.publisherURL(sourceAddress) }

        private enum CodingKeys: String, CodingKey {
            case id, name, description, format, approxBytes, installed, issue, precision
            case sourceAddress = "sourceURL"
        }
    }

    public struct InstalledModel: Identifiable, Decodable, Sendable {
        public let id, name, format, availability: String
        public let sizeBytes: Int64
        public let architecture, sourceFormat: String?
        public let issue, code, precision: String?
        private let sourceAddress: String?

        #if os(macOS)
        public var displayLabel: String { ModelDisplayLabel.managed(name, precision: precision) }
        #endif
        public var chatModelID: String { "lumi-managed:" + id }
        public var sourceURL: URL? { NativeModelDownloadResponse.publisherURL(sourceAddress) }

        private enum CodingKeys: String, CodingKey {
            case id, name, format, availability, sizeBytes, architecture, sourceFormat, issue, code, precision
            case sourceAddress = "sourceURL"
        }
    }

    public struct LocalCheckpoint: Identifiable, Decodable, Sendable {
        public let id, name, format, reason: String
        public let sizeBytes: Int64
        public let precision: String?
        #if os(macOS)
        public var displayLabel: String { ModelDisplayLabel.managed(name, precision: precision) }
        #endif
    }

    public struct Job: Decodable, Sendable {
        public let id, model, status, message: String
        public let code: String?
        public let completed, total: Int64
        public var active: Bool { status == "queued" || status == "downloading" || status == "importing" }
    }

    public let models: [Recommendation]?
    public let installedModels: [InstalledModel]?
    public let localCheckpoints: [LocalCheckpoint]?
    public let currentJob: Job?
    public let job: Job?
    public let registryWarning: String?
    public let checksPending: Bool?
    public let sourceAPI: Int?
    public let runtimeAPI: Int?

    public func visibleJob(following previous: Job?) -> Job? {
        guard let currentJob else { return nil }
        if currentJob.active || currentJob.id == previous?.id { return currentJob }
        return nil
    }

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

/// One grant per run or stream. Revocation can precede the first host receipt.
@MainActor
public final class MacRunWebAccess {
    public struct UnconfirmedRevocation: Error { public init() {} }

    public private(set) var revoked = false
    public var onRevoke: (() -> Void)?

    public var reviewingMail = false
    public var clarifiedMail: NativeChatMail?
    public internal(set) var changedMailChoice = false
    public private(set) var mailAccountChanged = false
    private(set) var interruptedMailReview = false

    func revoke(mailAccountChanged: Bool = false, smtpWithdrawn: Bool = false) {
        guard !revoked else { return }
        self.mailAccountChanged = mailAccountChanged
        interruptedMailReview = (mailAccountChanged || smtpWithdrawn) && reviewingMail
        revoked = true
        onRevoke?()
        onRevoke = nil
    }
}

public enum PendingMacRunAction: Sendable { case cancel, revokeWeb }

/// A stop can arrive before registration, even when the run has no web grant.
@MainActor
public final class MacRunStop {
    public internal(set) var requested = false
}

/// Check the host's proposed sender against the current input and the user's account list.
public struct NativeChatMail: Sendable, Equatable {
    public let sender, recipient: String
    public let binding: NativeMailBinding?

    private static let address = #"[a-zA-Z0-9._%+-]{1,64}@[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*\.[a-zA-Z]{2,}(?![a-zA-Z0-9_+-]|\.[a-zA-Z0-9])"#

    static func requestsSend(_ text: String) -> Bool {
        let writing = #"(?i)写一?封[^。\n]*的(?:电子)?邮件|\b(?:write|compose)\s+(?:(?:a|an|the)\s+)?e-?mail\b"#
        guard text.range(of: #"(?i)发(?:送)?(?:一?封)?\s*(?:电子)?邮件|(?:发送|发给)[^\n]*@|\bsend\s+(?:(?:a|an|the)\s+)?e-?mail\b|\A(?=[\s\S]*\bfrom\s+)[\s\S]*\bemail\s+[^\s@]+@"#,
                         options: .regularExpression) != nil,
              text.range(of: writing, options: .regularExpression) == nil,
              text.range(of: #"(?i)拟稿|拟一封|起草|草稿|代写|润色|改写|翻译|[勿别不](?:要|用|需|必|可)?\s*发|定时|排期|预约发送|稍后|如何|怎么|\b(?:draft|rewrite|translate|how|never|not|don['’]t|schedule|later)\b"#,
                         options: .regularExpression) == nil else { return false }
        return !NativeAccountTask.isScheduledMail(in: text)
    }

    private static func addresses(_ text: String, bound: Bool) -> (from: String?, to: String)? {
        guard requestsSend(text) else { return nil }
        let header = text.range(of: #"(?i)正文|\bbody\s*:"#, options: .regularExpression)
            .map { String(text[..<$0.lowerBound]) } ?? text
        let field = (bound ? #"\s*(?:是|为)?\s*[:：]?\s*("# : #"\s*(?:是|为|:|：)?\s*("#) + address + ")"
        let sender = bound
            ? #"(?i)(?:从|用|发件(?:人|邮箱|账号|账户|地址)|我的(?:邮箱|账号|账户)|\bfrom)"#
            : #"(?i)(?:从|用|发件人|发件邮箱|我的邮箱|\bfrom)"#
        let from = NativeAccountTask.capture(sender + field, in: header)
        guard text.filter({ $0 == "@" }).count == (from == nil ? 1 : 2),
              let to = NativeAccountTask.capture(#"(?i)(?:给|收件人|\bto|\bemail|\brecipient)"# + field, in: header),
              validRecipient(to) else { return nil }
        return (from?.lowercased(), to)
    }

    static func hasRecipient(_ text: String) -> Bool { addresses(text, bound: true) != nil }

    public static func validSender(_ text: String) -> Bool {
        validRecipient(text) && NativeServiceAccounts.smtpProvider(text.lowercased()) != nil
    }

    private static func namedRecipient(before: String, after: String) -> Bool {
        let name = #"(?:给|收件人\s*[是为：:]?)\s*[a-zA-Z][a-zA-Z0-9._-]{0,30}[a-zA-Z0-9]\s*([（(])\s*\z"#
        let end = #"\A\s*([）)])(?=\z|[，,。！？；\s发寄写])"#
        guard let opening = NativeAccountTask.capture(name, in: before),
              let closing = NativeAccountTask.capture(end, in: after) else { return false }
        return opening == "（" ? closing == "）" : closing == ")"
    }

    // Only an address cross-check on a proposed card. It never decides whether to ask the host to plan.
    private static func taskAddresses(_ text: String, clarification: String?) -> (from: String?, to: String)? {
        let unquoted = text.replacingOccurrences(of: #"“[^”]*”|「[^」]*」|"[^"]*"|‘[^’]*’|《[^》]*》|\x60[^\x60]*\x60"#,
                                                 with: " ", options: .regularExpression)
        let header = unquoted.range(of: #"(?i)正文|引用|原文|转述|示例|例子|\bbody\s*:"#, options: .regularExpression)
            .map { String(unquoted[..<$0.lowerBound]) } ?? unquoted
        guard PrivacyMasker.isBusinessText(text, source: .draft),
              let pattern = try? NSRegularExpression(pattern: #"(?<![a-zA-Z0-9._%+-])"# + address) else { return nil }
        let matches = pattern.matches(in: header, range: NSRange(header.startIndex..., in: header))
        guard matches.count <= 2, matches.count == text.filter({ $0 == "@" }).count else { return nil }
        var from: String?
        var to = clarification
        for match in matches {
            guard let range = Range(match.range, in: header) else { return nil }
            let value = String(header[range])
            let prefix = String(header[..<range.lowerBound])
            let sender = #"(?i)(?:从|用|发件(?:人|邮箱|账号|账户|地址)|我的(?:邮箱|账号|账户)|\bfrom)\s*(?:是|为)?\s*[:：]?\s*\z"#
            let target = #"(?i)(?:给|至|到|收件人|对方|邮箱|地址|邮件|电邮|\bto|\bemail|\brecipient)\s*(?:是|为)?\s*[:：,，(（]?\s*\z"#
            if prefix.range(of: sender, options: .regularExpression) != nil {
                guard from == nil else { return nil }
                from = value.lowercased()
            } else {
                guard to == nil, prefix.range(of: target, options: .regularExpression) != nil ||
                        namedRecipient(before: prefix, after: String(header[range.upperBound...])) else { return nil }
                to = value
            }
        }
        guard let to, validRecipient(to) else { return nil }
        return (from, to)
    }

    public init?(_ text: String, accounts: NativeMailAccounts? = nil, selectedID: String? = nil) {
        self.init(text, accounts: accounts, selectedID: selectedID, reviewingTask: false)
    }

    fileprivate init?(_ text: String, accounts: NativeMailAccounts?, selectedID: String?, reviewingTask: Bool,
                      clarification: String? = nil) {
        guard reviewingTask || accounts?.smtpVerificationID == nil else { return nil }
        let values = reviewingTask ? Self.taskAddresses(text, clarification: clarification)
                                   : Self.addresses(text, bound: accounts != nil)
        guard let addresses = values, addresses.from.map(Self.validSender) ?? true else { return nil }
        if let from = addresses.from, accounts?.smtpVerificationID == nil,
           !NativeMailAccounts.validEmail(from.lowercased()) { return nil }
        recipient = addresses.to
        if let accounts {
            // A UI selection and an explicit address must agree. Neither can fall back to a default.
            if addresses.from == nil {
                let senderHint = #"(?i)发件(?:人|邮箱|账号|账户|地址)|(?:用|从|换)[^，。\n@]*(?:邮箱|账号|账户)|\b(?:from|using)\b"#
                let header = text.range(of: #"(?i)主题|标题|正文|\b(?:subject|body)\s*:"#, options: .regularExpression)
                    .map { String(text[..<$0.lowerBound]) } ?? text
                guard header.replacingOccurrences(of: Self.address, with: "", options: .regularExpression)
                    .range(of: senderHint, options: .regularExpression) == nil else { return nil }
            }
            let account = accounts.accounts.first {
                if let selectedID { return $0.id == selectedID }
                if let from = addresses.from { return $0.email == from }
                return $0.id == accounts.defaultId
            }
            guard accounts.matches(workspace: accounts.workspaceId), let account, account.isValid,
                  addresses.from == nil || addresses.from == account.email else { return nil }
            sender = account.email
            binding = NativeMailBinding(id: account.id, revision: accounts.revision, workspaceId: accounts.workspaceId,
                                        selected: selectedID != nil, expiresAt: account.expiresAt,
                                        smtpVerificationID: accounts.smtpVerificationID)
        } else {
            guard selectedID == nil, let from = addresses.from else { return nil }
            sender = from
            binding = nil
        }
    }

    init?(restoring text: String, binding: NativeMailBinding, accounts: NativeMailAccounts?) {
        guard let addresses = Self.addresses(text, bound: true) else { return nil }
        self.binding = binding
        recipient = addresses.to
        // A missing or expired account can replay receipts but can never activate a card.
        sender = binding.current(in: accounts)?.email ?? ""
        guard sender.isEmpty || addresses.from == nil || addresses.from == sender else { return nil }
    }

    fileprivate func matches(_ text: String) -> Bool {
        guard let addresses = Self.addresses(text, bound: binding != nil), recipient == addresses.to else { return false }
        return (binding?.isValid ?? true) && (addresses.from == sender || (binding != nil && addresses.from == nil))
    }

    public static func validRecipient(_ text: String) -> Bool {
        text.range(of: "^" + address + #"\z"#, options: .regularExpression) != nil
    }
}

/// Persist only the negotiated upper bound. A restored run never adopts the latest account choice.
public struct NativeChatTaskScope: Codable, Sendable, Equatable {
    public let version: Int
    public let operations: [String]
    public let sourcesVersion: Int?
    public let workspaceID: String
    public let revision: Int
    public let selectedID: String?
    public let smtpVerificationID: String?

    public var isSupported: Bool {
        version == 1 && operations == ["mail_send"] && (sourcesVersion == nil || sourcesVersion == 1) && !workspaceID.isEmpty &&
            NativeMailAccounts.validRevision(revision) &&
            selectedID.map { UUID(uuidString: $0)?.uuidString.lowercased() == $0 } != false &&
            smtpVerificationID.map { selectedID != nil && UUID(uuidString: $0)?.uuidString.lowercased() == $0 } != false
    }
}

public struct NativeChatTask: Sendable {
    public let scope: NativeChatTaskScope
    public let mail: NativeChatMail?
    fileprivate let input: String

    public init?(_ text: String, accounts: NativeMailAccounts, selectedID: String? = nil, sourcesVersion: Int? = nil) {
        guard accounts.matches(workspace: accounts.workspaceId),
              text.range(of: #"^\s*(?:浏览器操作|微信发送|腾讯会议|预约会议并转微信)[：:]\s*\S"#, options: .regularExpression) == nil else { return nil }
        let smtp = accounts.smtpVerificationID
        if smtp != nil, let selectedID, selectedID != accounts.defaultId { return nil }
        let selectedID = smtp == nil ? selectedID : accounts.defaultId
        let scope = NativeChatTaskScope(version: 1, operations: ["mail_send"], sourcesVersion: sourcesVersion, workspaceID: accounts.workspaceId,
                                        revision: accounts.revision, selectedID: selectedID, smtpVerificationID: smtp)
        guard scope.isSupported else { return nil }
        self.scope = scope
        input = text
        mail = NativeChatMail(text, accounts: accounts, selectedID: selectedID, reviewingTask: true)
    }

    public func clarifying(recipient: String, accounts: NativeMailAccounts?) -> NativeChatMail? {
        guard mail == nil, scope.isSupported, NativeChatMail.validRecipient(recipient),
              let accounts, accounts.matches(workspace: scope.workspaceID), accounts.revision == scope.revision,
              accounts.smtpVerificationID == scope.smtpVerificationID,
              let checked = NativeChatMail(input, accounts: accounts, selectedID: scope.selectedID,
                                           reviewingTask: true, clarification: recipient),
              checked.recipient == recipient else { return nil }
        return checked
    }

    init(restoring text: String, scope: NativeChatTaskScope, binding: NativeMailBinding?, accounts: NativeMailAccounts?) {
        self.scope = scope
        input = text
        guard let binding, let accounts, binding.current(in: accounts) != nil,
              binding.smtpVerificationID == scope.smtpVerificationID,
              accounts.matches(workspace: scope.workspaceID), accounts.revision == scope.revision,
              let current = NativeChatMail(text, accounts: accounts, selectedID: scope.selectedID, reviewingTask: true),
              current.binding == binding else {
            mail = nil
            return
        }
        mail = current
    }
}

public struct NativeChatRequest: Sendable {
    public let workspaceMode: ESPAMode?
    public let id: UUID
    public let conversationID: UUID
    public let workspaceID: String
    public let botID: String?
    public let modelID: String
    public let messages: [NativeChatTurn]
    public let privacy: PrivacySummary?
    public let options: NativeChatGenerationOptions?
    public let publicWebSearchEnabled: Bool
    public let webNetworkMode: String?
    public let webParallelSearch: Bool?
    public let webMultiSourceSearch: Bool?
    public let restoredMultiSourceSearch: Bool
    public let mail: NativeChatMail?
    public let task: NativeChatTask?
    public var chatOperations: [String]? { mail == nil ? nil : ["mail_send"] }
    public var chatTaskVersion: Int? { task?.scope.version }
    public var chatTaskOperations: [String]? { task?.scope.operations }
    public var matchesTaskInput: Bool {
        guard let task, task.scope.isSupported, task.scope.workspaceID == workspaceID, mail == nil,
              let last = messages.last, last.role == "user", !last.content.isEmpty,
              messages.allSatisfy({ $0.jpegImages == nil }) else { return false }
        return task.input.utf8.elementsEqual(last.content.utf8)
    }
    public var matchesMailInput: Bool {
        guard let mail, mail.binding?.smtpVerificationID == nil, let last = messages.last, last.role == "user",
              messages.allSatisfy({ $0.jpegImages == nil }), PrivacyMasker.isBusinessText(last.content, source: .draft)
        else { return false }
        return (mail.binding == nil || mail.binding?.workspaceId == workspaceID) && mail.matches(last.content)
    }
    /// A restoration constraint only. It must never create a new grant in the HTTP body.
    public let restoredParallelSearch: Bool?
    public let allowsLocalActions: Bool
    public let usesMacChatRun: Bool
    public let restoresMacChatRun: Bool
    public let macRunWebAccess: MacRunWebAccess?
    public let macRunStop: MacRunStop?
    public let savedMacRunAnswer: String?
    /// Coding settings for this turn (project folder, Build or Plan); nil for ordinary chat.
    public let coding: ConversationCoding?
    /// "auto" or "ask" for hosts that support approval modes; nil otherwise.
    public let approvalMode: String?
    public let projectApprovalVersion: Int?
    public var isBotChat: Bool { botID != nil && coding == nil && !usesMacChatRun }
    public var usesHostWebProgress: Bool {
        if coding != nil { return projectApprovalVersion == 1 && !usesMacChatRun }
        return !usesMacChatRun || botID == nil
    }

    init(id: UUID, conversationID: UUID, workspaceID: String, botID: String?, modelID: String,
         messages: [NativeChatTurn], privacy: PrivacySummary? = nil,
         options: NativeChatGenerationOptions? = nil, publicWebSearchEnabled: Bool? = nil,
         webParallelSearch: Bool = false, restoredParallelSearch: Bool? = nil,
         webMultiSourceSearch: Bool = false, restoredMultiSourceSearch: Bool = false,
         allowsLocalActions: Bool = true, mail: NativeChatMail? = nil, task: NativeChatTask? = nil,
         coding: ConversationCoding? = nil, approvalMode: String? = nil, projectApprovalVersion: Int? = nil,
         usesMacChatRun: Bool = false, restoresMacChatRun: Bool = false, macRunWebAccess: MacRunWebAccess? = nil,
         macRunStop: MacRunStop? = nil, savedMacRunAnswer: String? = nil, workspaceMode: ESPAMode? = nil) {
        self.workspaceMode = workspaceMode
        self.usesMacChatRun = usesMacChatRun
        self.restoresMacChatRun = restoresMacChatRun
        self.macRunWebAccess = macRunWebAccess
        self.macRunStop = macRunStop
        self.savedMacRunAnswer = savedMacRunAnswer
        self.coding = coding
        self.approvalMode = approvalMode
        self.projectApprovalVersion = projectApprovalVersion
        self.id = id
        self.conversationID = conversationID
        self.workspaceID = workspaceID
        self.botID = botID
        self.modelID = modelID
        self.messages = messages
        self.privacy = privacy
        self.options = options
        self.publicWebSearchEnabled = publicWebSearchEnabled ?? false
        self.webNetworkMode = self.publicWebSearchEnabled && usesMacChatRun &&
            !restoresMacChatRun && botID == nil && coding == nil ? "follow" : nil
        self.webParallelSearch = self.webNetworkMode != nil && webParallelSearch ? true : nil
        self.restoredParallelSearch = restoresMacChatRun ? restoredParallelSearch : nil
        self.webMultiSourceSearch = self.webNetworkMode != nil && webMultiSourceSearch &&
            (workspaceMode == .chat || workspaceMode == .epsa) ? true : nil
        self.restoredMultiSourceSearch = restoresMacChatRun && restoredMultiSourceSearch
        self.allowsLocalActions = allowsLocalActions
        self.mail = mail
        self.task = task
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
    case mailDraftRetained
    case taskDraftRetained
    case answer(String)
    case replaceAnswer(String)
    case reasoning(String)
    case progress(ChatTransferRecord)
    case modelProgress(ModelRuntimeProgress)
    case finished(modelID: String, modelName: String, engine: String, reachedOutputLimit: Bool = false,
                  generation: NativeGenerationMeasurement? = nil, webCitations: [NativeWebCitation]? = nil)
}

public struct MacRunFailure: LocalizedError {
    public let errorDescription: String?
    public let state: ChatTransferRecord.State

    init(_ failure: NativeHostHTTPFailure) {
        errorDescription = failure.errorDescription
        switch failure {
        case .runtimeInterrupted, .engineUnavailable, .runtimeTimeout: state = .interrupted
        default: state = .failed
        }
    }

    public init(code: String?) {
        if let failure = NativeHostHTTPFailure.modelFailure(code: code) {
            self = Self(failure)
            return
        }
        state = code == "run_interrupted" ? .interrupted : .failed
        errorDescription = Self.serviceMessage(code: code) ?? "本轮对话未完成。请检查模型管理中的可用状态，再重试。"
    }

    public static func serviceMessage(code: String?) -> String? {
        switch code {
        case "agent_declined": "未批准或确认已过期，本轮未执行。"
        case "agent_revoked": "Agent 授权已撤销，本轮已停止。"
        case "agent_access_denied": "当前权限或连接不允许执行，请查看 Agent 面板。"
        case "agent_command_invalid": "请在关闭联网的本机普通文字聊天中使用 /skill 名称 问题 或 /mcp 工具名 JSON。"
        case "invalid_mcp_arguments": "请用 JSON 对象传入 MCP 参数。"
        case "mcp_request_failed": "本机工具执行失败，请检查参数或重新连接。"
        case "run_interrupted": "Mac 服务已重启，运行已中断。"
        case "web_proxy_unavailable": interfaceText("本机 HTTPS 代理不可用，本轮未改用直连。请检查 Mac 网络和代理设置后重试。")
        case "model_catalog_unauthorized": "Mac 模型目录授权失败，请检查服务版本。"
        case "model_catalog_timeout": "Mac 模型目录响应超时，请稍后重试。"
        case "model_catalog_invalid": "Mac 模型目录格式不兼容。"
        case "model_catalog_offline": "Mac 模型管理服务暂不可用，请稍后重试。"
        default: nil
        }
    }
}

extension ChatTransferRecord {
    public mutating func finishMacRun(reason: String?) {
        switch reason {
        case "timeout": statusDetail = interfaceText("本轮超时")
        case "interrupted": statusDetail = interfaceText("模型输出中断")
        default: statusDetail = nil
        }
        state = statusDetail == nil ? .completed : .interrupted
    }

    public mutating func applyToolReceipt(_ receipt: NativeToolReceipt, for request: NativeChatRequest, runID: String,
                                          webProgress: NativeWebProgress? = nil) -> Bool {
        guard id == request.id, receipt.matches(workspaceID: request.workspaceID, botID: request.botID,
                              conversationID: request.conversationID.uuidString, runID: runID) else { return false }
        if request.mail != nil || request.task != nil, receipt.operation == "mail_send" {
            guard receipt.deviceId == "local-mac", receipt.effect == "write",
                  receipt.status != .succeeded else { return false }
        }
        if let webProgress {
            guard permitsWebProgress(for: request, runID: runID, deviceID: receipt.deviceId),
                  receipt.effect == "read", webProgress.sourceSites.isEmpty,
                  webProgress.valid(for: receipt.operation)
            else { return false }
        }
        let status: String
        switch receipt.status {
        case .succeeded: status = "done"
        case .accepted: status = "已受理"
        case .cancelled: status = "cancelled"
        case .failed: status = "failed"
        case .uncertain: status = "结果待核对"
        }
        var masker = PrivacyMasker(destination: .monitor)
        let detail = masker.mask(receipt.message, source: .toolResult)
        if let index = steps.lastIndex(where: { $0.callID == receipt.callId }) {
            guard (request.coding != nil && request.projectApprovalVersion == nil) || steps[index].name == receipt.operation else { return false }
            if steps[index].isApprovalProgress == true {
                if let webProgress {
                    steps[index].webProgress = webProgress
                    steps[index].destination = webProgress.transfers > 0 ? "network" : "device"
                }
                steps[index].isApprovalProgress = nil
            } else if webProgress != nil || steps[index].webProgress != nil {
                return steps[index].name == receipt.operation && steps[index].webProgress?.transfers == webProgress?.transfers &&
                    steps[index].webProgress?.searchSteps == webProgress?.searchSteps &&
                    steps[index].status == status && steps[index].detail == detail
            } else if request.coding == nil || request.projectApprovalVersion == 1, steps[index].hasFinalToolOutcome {
                return steps[index].status == status && steps[index].detail == detail
            }
            steps[index].status = status
            steps[index].detail = detail
        } else {
            var step = Step(name: receipt.operation, status: status,
                            destination: webProgress.map { $0.transfers > 0 ? "network" : "device" }, detail: detail)
            step.webProgress = webProgress
            step.callID = receipt.callId
            steps.append(step)
        }
        return true
    }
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
    public var workspaceID: String? {
        didSet {
            guard workspaceID != oldValue else { return }
            selectedWebmailID = nil
            clearServiceAccounts()
            smtpSelected = workspaceID.map { defaults.bool(forKey: "espa.smtpSelected." + $0) } ?? false
        }
    }
    public var online = false {
        didSet { if !online { clearServiceAccounts() } }
    }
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
    public var modelCatalogError: String?
    public var modelSetupRequired = false
    public var modelPackageOptions: [NativeModelPackageOption] = []
    #if os(macOS)
    public var modelMemory: [String: NativeEngineMemory] = [:]
    public var managePackages: (@MainActor (NativePackageAction) async throws -> NativePackageReply)?
    public var manageAgent: (@MainActor (AgentControlRequest) async throws -> NativeAgentControl)?
    public var agentReviewRunID: UUID?
    #endif
    public var agentManifest: NativeAgentManifest?
    public var liveAgentManifest: NativeAgentManifest? {
        guard online, let manifest = agentManifest, manifest.version == 1,
              manifest.workspaceId == workspaceID else { return nil }
        return manifest
    }
    public var supportsModelJobLookup = false
    public var supportsOriginalModelSources = false
    public var supportsModelRuntimeProgress = false
    public var supportsModelFolderImport = false
    public var manageModelDownloads: (@MainActor (NativeModelDownloadAction) async throws -> NativeModelDownloadResponse)?
    public var manageModelTrials: (@MainActor (NativeModelTrialAction) async throws -> NativeModelTrialResponse)?
    private var lastModelTrial: (workspaceID: String?, id: String)?
    public var lastModelTrialID: String? {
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
    public var supportsWorkbenchWebSearchTool = false
    public var supportsNativePhoneInference = false
    public var supportsNativePhoneWorkSelections = false
    public var resourceHostID: String?
    public var offersNativePublicResearch = false
    public var privacyMaskingVersion: Int?
    public var supportsMacChatRuns = false
    public var supportsMacChatWebPolicy = false
    public var supportsMacParallelSearch = false
    public var supportsMacMultiSourceSearch = false
    public var supportsBotWebPolicy = false
    public var supportsToolReceipts = false
    /// Nil means no registered transport, so the event stream still decides the outcome.
    public var cancelMacChatRun: (@MainActor (UUID) async throws -> Bool?)?
    public var interruptPendingMacRun: (@MainActor (String, UUID, UUID, PendingMacRunAction) async throws -> Bool)?
    public var generate: (@MainActor (NativeChatRequest) -> AsyncThrowingStream<NativeChatEvent, Error>)?
    /// The Mac host runs ESPA's coding agent (project folders, Build/Plan, file changes, undo).
    public var supportsCoding = false
    /// The Mac host runs LUMI chat turns through its OpenCode agent, which owns web search (web_search / web_fetch).
    public var hostAgentEngineSearches = false
    /// The Mac host lets the user choose "自动执行" or "每步确认" for agent steps.
    public var supportsApprovalModes = false
    /// Separate from the original picker and account-draft routing capability.
    public var chatApprovalVersion: Int?
    public var chatOperations: Set<String> = []
    public var chatTaskVersion: Int?
    public var chatTaskSourcesVersion: Int?
    public var chatTaskOperations: Set<String> = []

    public var supportsTaskPlanning: Bool {
        chatTaskVersion == 1 && chatTaskOperations.contains("mail_send") &&
            (smtpSelected ? verifySMTP != nil : chatOperations.contains("mail_send") && chatMailAccountsVersion == 1) &&
            supportsMacChatRuns && supportsMacChatWebPolicy &&
            chatApprovalVersion == 1 && supportsApprovalModes && privacyMaskingVersion == 1
    }

    public func supportsTask(_ scope: NativeChatTaskScope) -> Bool {
        guard supportsTaskPlanning, scope.isSupported, workspaceID == scope.workspaceID,
              scope.sourcesVersion == nil || scope.sourcesVersion == chatTaskSourcesVersion,
              let accounts = activeMailAccounts, accounts.workspaceId == scope.workspaceID,
              accounts.revision == scope.revision, accounts.smtpVerificationID == scope.smtpVerificationID else { return false }
        return !smtpSelected || scope.selectedID == accounts.defaultId
    }

    public var serviceAccounts: NativeServiceAccounts? {
        didSet { if serviceAccounts != oldValue { invalidateSMTP() } }
    }
    public var manageServiceAccounts: (@MainActor (NativeServiceCommand) async throws -> NativeServiceAccounts)?
    public var verifySMTP: (@MainActor (NativeServiceAccount, NativeServiceAccounts) async throws -> (String, Int64))? {
        didSet { if verifySMTP == nil { invalidateSMTP() } }
    }
    public var revokeSMTP: (@MainActor (String, Int, String) async -> Void)?
    public var smtpWebAllowed: (@MainActor () -> Bool)?
    public var canVerifySMTP: Bool {
        online && verifySMTP != nil && revokeSMTP != nil && manageServiceAccounts != nil && smtpWebAllowed?() == true
    }
    public private(set) var smtpSelected = false
    var selectedWebmailID: String?
    private var verifiedSMTP: NativeMailAccounts?
    @ObservationIgnored private var verifyingSMTP: UUID?
    @ObservationIgnored private var smtpExpiry: Task<Void, Never>?
    @ObservationIgnored var mailChoiceChanged: (() -> Void)?

    // Keep the mode on loss of connectivity. A web account with the same address cannot replace it.
    public var activeMailAccounts: NativeMailAccounts? {
        guard smtpSelected else { return mailAccounts }
        guard canVerifySMTP,
              let verifiedSMTP, verifiedSMTP.workspaceId == workspaceID,
              verifiedSMTP.revision == serviceAccounts?.revision,
              verifiedSMTP.defaultId == serviceAccounts?.defaults["mail_send"],
              verifiedSMTP.accounts.first?.isValid == true else { return nil }
        return verifiedSMTP
    }

    public func selectSMTP(_ enabled: Bool) {
        guard let workspaceID else { return }
        defaults.set(enabled, forKey: "espa.smtpSelected." + workspaceID)
        guard smtpSelected != enabled else { return }
        smtpSelected = enabled
        invalidateSMTP(channelChanged: true)
    }

    func preferSMTPIfUnconfigured() {
        guard online, verifySMTP != nil, let workspaceID,
              defaults.object(forKey: "espa.smtpSelected." + workspaceID) == nil else { return }
        // An unresolved webmail list can still contain a previous default.
        if chatMailAccountsVersion == 1, mailAccounts == nil { return }
        selectSMTP(selectedWebmailID == nil && mailAccounts?.defaultId == nil && mailAccounts?.login == nil)
    }

    public func invalidateSMTP(channelChanged: Bool = false) {
        verifyingSMTP = nil
        smtpExpiry?.cancel()
        smtpExpiry = nil
        let previous = verifiedSMTP
        verifiedSMTP = nil
        if channelChanged || previous != nil { mailChoiceChanged?() }
        if let previous, let id = previous.defaultId, let verification = previous.smtpVerificationID, let revokeSMTP {
            Task { await revokeSMTP(id, previous.revision, verification) }
        }
    }

    public func verifyDefaultSMTP(in snapshot: NativeServiceAccounts) async throws {
        guard verifyingSMTP == nil, canVerifySMTP, smtpSelected, workspaceID == snapshot.workspaceId, serviceAccounts == snapshot,
              let verifySMTP, let revokeSMTP, let id = snapshot.defaults["mail_send"],
              let item = snapshot.accounts.first(where: { $0.id == id }), item.enabled,
              NativeServiceAccounts.smtpProvider(item.identifier) == item.provider,
              item.operations == ["mail_send"], !Task.isCancelled else { throw CancellationError() }
        invalidateSMTP()
        let ticket = UUID()
        verifyingSMTP = ticket
        defer { if verifyingSMTP == ticket { verifyingSMTP = nil } }
        let (generation, expiry) = try await verifySMTP(item, snapshot)
        let account = NativeMailAccount(id: id, email: item.identifier, expiresAt: expiry)
        let verified = NativeMailAccounts(workspaceId: snapshot.workspaceId, revision: snapshot.revision,
                                          account: account, smtpVerificationID: generation)
        let now = Int64(Date.now.timeIntervalSince1970 * 1_000)
        guard verifyingSMTP == ticket, canVerifySMTP, smtpSelected, !Task.isCancelled,
              workspaceID == snapshot.workspaceId, serviceAccounts == snapshot,
              verified.matches(workspace: snapshot.workspaceId), expiry > now, expiry <= now + 1_800_000 else {
            await revokeSMTP(id, snapshot.revision, generation)
            throw CancellationError()
        }
        verifiedSMTP = verified
        smtpExpiry = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(expiry - now))
            guard !Task.isCancelled, self?.verifiedSMTP == verified else { return }
            self?.invalidateSMTP()
        }
    }

    public func clearServiceAccounts() {
        verifySMTP = nil
        revokeSMTP = nil
        manageServiceAccounts = nil
        serviceAccounts = nil
    }

    public var chatMailAccountsVersion: Int?
    public var mailAccounts: NativeMailAccounts?
    public var manageMailAccounts: (@MainActor (NativeMailCommand) async throws -> NativeMailAccounts)?
    public var cancelMailHandoff: (@MainActor () -> Void)?

    public func supportsMail(_ mail: NativeChatMail) -> Bool {
        if smtpSelected {
            guard supportsTaskPlanning, let binding = mail.binding, binding.smtpVerificationID != nil else { return false }
            return binding.current(in: activeMailAccounts)?.email == mail.sender
        }
        guard chatOperations.contains("mail_send") else { return false }
        guard let binding = mail.binding else { return chatMailAccountsVersion == nil }
        return chatMailAccountsVersion == 1 && mailAccounts?.workspaceId == workspaceID &&
            binding.current(in: mailAccounts)?.email == mail.sender
    }

    public var projectApprovalVersion: Int?
    public var workspaceApprovalVersion: Int?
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
                    var record = original
                    record.redactLegacyWorkspaceSteps()
                    guard record.workspaceOperation == .calendarCreate, record.isActive else { return record }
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
