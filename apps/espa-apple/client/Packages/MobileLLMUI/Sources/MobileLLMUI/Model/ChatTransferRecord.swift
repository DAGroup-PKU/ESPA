// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AppUI
import Foundation
import Darwin
import AppRuntime
import LLMCore

/// Application payload counts, not wire or system-wide traffic. Nil denotes missing coverage.
public struct ChatTransferRecord: Identifiable, Codable, Equatable, Sendable {
    public enum Device: String, Codable, Sendable {
        case iPhone, mac, cloud
        public static var current: Self {
            #if os(iOS)
            .iPhone
            #else
            .mac
            #endif
        }
        var name: String {
            switch self { case .iPhone: "iPhone"; case .mac: "Mac"; case .cloud: interfaceText("云端") }
        }
        var locationTitle: String {
            self == .cloud ? name : interfaceText("本地 ") + name
        }
    }
    public enum State: String, Codable, Sendable {
        case pending, generating, completed, cancelled, failed, interrupted
        var title: String {
            switch self {
            case .pending: interfaceText("等待回执")
            case .generating: interfaceText("生成中")
            case .completed: interfaceText("已完成")
            case .cancelled: interfaceText("已停止")
            case .failed: interfaceText("失败")
            case .interrupted: interfaceText("记录中断")
            }
        }
    }
    public enum WorkspaceOperation: String, Codable, Sendable {
        case fileUpload
        case fileDownload
        case calendarCreate
        case mailRead, mailSend, meetingSchedule, openApp

        var serviceTitle: String? {
            switch self {
            case .fileUpload, .fileDownload: nil
            case .calendarCreate: interfaceText("日历")
            case .mailRead, .mailSend: interfaceText("邮件")
            case .meetingSchedule: interfaceText("腾讯会议")
            case .openApp: interfaceText("Mac 应用")
            }
        }
    }

    public struct Step: Identifiable, Codable, Equatable, Sendable {
        public let id: UUID
        public let name: String
        public var status: String
        public let at: Date
        public let destination: String?
        public var detail: String?
        /// Coding-agent steps: the call this step tracks and the card ESPA draws for it. Nil on every other
        /// step, so records written before coding mode decode unchanged.
        public var callID: String?
        public var kind: CodingStepKind?
        public var command: String?
        public var path: String?
        public var output: String?
        public var exitCode: Int?
        public var files: [CodeFileChange]?
        public init(id: UUID = UUID(), name: String, status: String, destination: String? = nil, detail: String? = nil, at: Date = Date()) {
            self.id = id
            self.name = name
            self.status = status
            self.at = at
            self.destination = destination
            self.detail = detail
        }

        /// True when the step carries a coding card rather than a plain name/status row.
        public var isCodingStep: Bool { callID != nil && kind != nil }
    }

    /// Files a coding turn changed in the user's project, and the turn id that "undo" reverts.
    public struct CodeChanges: Codable, Equatable, Sendable {
        public var turnID: String?
        public var directory: String?
        public var files: [CodeFileChange]
        public var reverted: Bool?
        public init(turnID: String?, directory: String?, files: [CodeFileChange], reverted: Bool? = nil) {
            self.turnID = turnID
            self.directory = directory
            self.files = files
            self.reverted = reverted
        }
    }

    /// The model's context window on one step: its size, the tokens each part of the prompt took, and the room
    /// kept free for the reply. `estimated` is true when the Mac counted bytes instead of the model's tokens.
    public struct ContextUsage: Codable, Equatable, Sendable {
        public struct Part: Codable, Equatable, Sendable {
            public let key: String
            public let tokens: Int
            public init(key: String, tokens: Int) { self.key = key; self.tokens = tokens }
        }
        public let limit: Int
        public let reserve: Int?
        public let parts: [Part]
        public let estimated: Bool
        public init(limit: Int, reserve: Int?, parts: [Part], estimated: Bool) {
            self.limit = limit; self.reserve = reserve; self.parts = parts; self.estimated = estimated
        }
        /// A part the Mac has not measured yet (a model's system prompt and tools before its first reply).
        public static let unmeasuredKey = "unmeasured"
        public var used: Int { parts.reduce(0) { $0 + max(0, $1.tokens) } }
        public var fraction: Double { limit > 0 ? min(1, Double(used) / Double(limit)) : 0 }
    }

    struct WebsiteTraffic: Codable, Equatable, Sendable {
        struct Entry: Identifiable, Codable, Equatable, Sendable {
            enum Kind: String, Codable, Sendable { case request, response, excerpt }

            var id = UUID()
            var at = Date()
            let kind: Kind
            let site: String
            let title: String
            var text: String? = nil
            var bytes: Int? = nil
        }

        var entries: [Entry] = []
        var omittedEntries = false
    }

    public let id: UUID
    public let source: Device
    public var executedOn: Device?
    public var state: State
    public var model: String?
    public var modelID: String?
    var modelDisplayLabel: String?
    public var engine: String?
    public let startedAt: Date
    public var updatedAt: Date
    public var sentBytes: Int?
    public var receivedBytes: Int?
    public var firstOutputAt: Date?
    public var steps: [Step] = []
    public var codeChanges: CodeChanges?
    /// What filled the model's context on this turn's latest step, for the composer's context ring
    /// (optional → older records decode as nil).
    public var contextUsage: ContextUsage?
    public var residentMemoryBytes: Int64?
    public var processFootprint: Int64?
    public var processCPUPercent: Double?
    public var externalToolActivity = false
    var websiteTraffic: WebsiteTraffic?
    public var privacy: ChatTransferPrivacy?
    public var executionEnvironment: String?
    public var workspaceOperation: WorkspaceOperation?
    public var workspaceStatusFinal: Bool?
    public var workspaceTaskOriginID: String?
    public var workspaceTaskBotID: String?
    public var statusDetail: String?
    var calendarRequestKey: String?
    private var processCPUStart: Double?
    private var processSampleStart: Double?

    public init(id: UUID, source: Device = .current, model: String? = nil) {
        self.id = id
        self.source = source
        self.model = model
        self.state = .pending
        self.startedAt = Date()
        self.updatedAt = startedAt
    }

    mutating func sampleLocalProcess() {
        let bytes = MemoryProbe.residentBytes()
        processFootprint = bytes > 0 ? Int64(exactly: bytes) : nil
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return }
        let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        let now = ProcessInfo.processInfo.systemUptime
        if let previous = processCPUStart, let start = processSampleStart, now - start >= 0.2 {
            processCPUPercent = max(0, 100 * (cpu - previous) / (now - start))
        }
        processCPUStart = cpu
        processSampleStart = now
    }

    var route: String {
        guard let executedOn else { return interfaceText("去向待确认") }
        if executedOn == source { return interfaceText("此") + (source == .mac ? " Mac" : " iPhone") }
        return source.name + " → " + executedOn.name
    }

    var isActive: Bool { state == .pending || state == .generating }

    /// One real HTTP exchange the Mac's agent made with a public site (search engine or web page), as the
    /// host measured it: `upload` is what was sent (query or URL), the response is what came back.
    public mutating func appendWebsiteTraffic(upload: Bool, site: String, title: String, text: String?, bytes: Int?) {
        var traffic = websiteTraffic ?? WebsiteTraffic()
        guard traffic.entries.count < 80 else { traffic.omittedEntries = true; websiteTraffic = traffic; return }
        traffic.entries.append(.init(kind: upload ? .request : .response, site: String(site.prefix(120)),
                                     title: String(title.prefix(160)), text: text.map { String($0.prefix(600)) },
                                     bytes: bytes.flatMap { $0 >= 0 ? $0 : nil }))
        websiteTraffic = traffic
        externalToolActivity = true
    }

    /// The model ran on another device than the one the request came from (for example iPhone → Mac).
    var crossesDevices: Bool {
        guard let executedOn, executedOn != .cloud else { return false }
        return executedOn != source
    }

    /// Bytes that actually left or reached this device over a network: requests to a cloud model or a paired
    /// Mac, plus the agent's exchanges with public websites. Chat with a model on this same device is not counted.
    var networkBytes: (sent: Int?, received: Int?) {
        let offDevice = executedOn == .cloud || engine == EngineKind.online.rawValue || crossesDevices
        let entries = websiteTraffic?.entries ?? []
        let webSent = entries.filter { $0.kind == .request }.compactMap(\.bytes)
        let webReceived = entries.filter { $0.kind != .request }.compactMap(\.bytes)
        func total(_ model: Int?, _ web: [Int]) -> Int? {
            let parts = (offDevice ? [model].compactMap { $0 } : []) + web
            return parts.isEmpty ? nil : parts.reduce(0, +)
        }
        return (total(sentBytes.flatMap { $0 >= 0 ? $0 : nil }, webSent),
                total(receivedBytes.flatMap { $0 >= 0 ? $0 : nil }, webReceived))
    }

    var hasWorkspaceRun: Bool { workspaceStatusFinal != nil || executionEnvironment != nil }
    var hasNetworkToolActivity: Bool {
        if websiteTraffic != nil { return true }
        return externalToolActivity && (workspaceOperation == nil || workspaceOperation == .meetingSchedule)
    }

    func executionLocation(confirmedCloudModel: Bool = false) -> String {
        executedOn?.locationTitle ?? (confirmedCloudModel || engine == EngineKind.online.rawValue ? interfaceText("云端") : interfaceText("位置待确认"))
    }

    var userFlow: String { Self.flow(upload: sentBytes, download: receivedBytes) }
    var modelFlow: String { Self.flow(upload: receivedBytes, download: sentBytes) }

    private static func flow(upload: Int?, download: Int?) -> String {
        let parts = [(interfaceText("上传"), upload), (interfaceText("下载"), download)].compactMap { direction, value in
            value.flatMap { $0 >= 0 ? direction + " " + bytes($0) : nil }
        }
        return parts.isEmpty ? interfaceText("本次无收发计量") : parts.joined(separator: " · ")
    }

    static func bytes(_ count: Int?) -> String {
        guard let count, count >= 0 else { return interfaceText("未知") }
        if count < 1_000 { return "\(count) B" }
        return ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .decimal)
    }
}

/// Advisory evidence about the app's request text. Matches contain labels only.
public struct ChatTransferPrivacy: Codable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case credential, personal, email, phone, account, username, landline, identity, passport, travelPermit
        case driverLicense, bankCard, bankAccount, verificationCode, cardSecurityCode, taxID, companyID
        case employeeID, studentID, socialSecurity, medicalID, membership, customerID, order, shipment
        case invoice, contract, insurance, meetingID, vehiclePlate, vehicleID

        var title: String {
            switch self {
            case .credential: interfaceText("密码、密钥或令牌")
            case .personal: interfaceText("私密字段或链接")
            case .email: interfaceText("邮箱")
            case .phone: interfaceText("手机号")
            case .account: interfaceText("账号")
            case .username: interfaceText("用户名")
            case .landline: interfaceText("固定电话")
            case .identity: interfaceText("身份证号")
            case .passport: interfaceText("护照号")
            case .travelPermit: interfaceText("通行证号")
            case .driverLicense: interfaceText("驾驶证号")
            case .bankCard: interfaceText("银行卡号")
            case .bankAccount: interfaceText("银行账户号")
            case .verificationCode: interfaceText("验证码")
            case .cardSecurityCode: interfaceText("银行卡安全码")
            case .taxID: interfaceText("税号")
            case .companyID: interfaceText("统一社会信用代码")
            case .employeeID: interfaceText("工号")
            case .studentID: interfaceText("学号")
            case .socialSecurity: interfaceText("社保号")
            case .medicalID: interfaceText("医疗识别号")
            case .membership: interfaceText("会员号")
            case .customerID: interfaceText("客户号")
            case .order: interfaceText("订单号")
            case .shipment: interfaceText("运单号")
            case .invoice: interfaceText("发票号")
            case .contract: interfaceText("合同号")
            case .insurance: interfaceText("保单号")
            case .meetingID: interfaceText("会议号")
            case .vehiclePlate: interfaceText("车牌号")
            case .vehicleID: interfaceText("车辆识别代码")
            }
        }

        var excludeFromExternalTasks: Bool {
            switch self {
            case .credential, .verificationCode, .cardSecurityCode, .identity, .passport, .travelPermit,
                 .driverLicense, .bankCard, .bankAccount, .socialSecurity: true
            default: false
            }
        }
    }

    let categories: [Kind]
    public let textScanComplete: Bool
    public let containsUninspectedImages: Bool
    private var uninspectedAttachments: Bool?

    public var categoryTitles: [String] { categories.map(\.title) }
    public var containsUninspectedAttachments: Bool { uninspectedAttachments == true }

    func including(_ other: Self) -> Self {
        let kinds = Set(categories + other.categories)
        return Self(categories: Kind.allCases.filter(kinds.contains), textScanComplete: textScanComplete && other.textScanComplete,
                    containsUninspectedImages: containsUninspectedImages || other.containsUninspectedImages,
                    uninspectedAttachments: containsUninspectedAttachments || other.containsUninspectedAttachments)
    }

    public static func inspectingText(_ text: String, uninspectedAttachments: Bool = false) -> Self {
        var result = inspecting([NativeChatTurn(role: "user", content: text)])
        result.uninspectedAttachments = uninspectedAttachments ? true : nil
        return result
    }

    private static let textBudget = 256 * 1_024
    private static let fieldValue = #"(?:"([^"\r\n]{1,120})"|'([^'\r\n]{1,120})'|["']?([^\s"'，。；;,]{1,120}))"#
    private static let chineseCredentialLabels = "密码|口令|密钥|令牌"
    private static let asciiCredentialLabels = #"password|passwd|passcode|secret[_ -]?key|client[_ -]?secret|api[_ -]?key|(?:access[_ -]?)?token"#
    private static let credentialLabel = "(?:" + chineseCredentialLabels + #"|\b(?:PIN|"# + asciiCredentialLabels + #")\b)"#
    private static let explicitCredentialLabel = "(?:" + chineseCredentialLabels + "|" + asciiCredentialLabels + #"|\bPIN\b)"#
    private static let quotedCredential = #""([^"\r\n]{1,120})"|'([^'\r\n]{1,120})'|“([^”\r\n]{1,120})”|‘([^’\r\n]{1,120})’|\x60([^\x60\r\n]{1,120})\x60"#
    private static let credentialToken = #"[A-Z0-9!@#$%^&*_=+./:?~\-]"#
    private static let credentialEnd = #"(?=$|[\s\p{Pe}\p{Pf}"'\x60，。；、;,])"#
    private static let credentialCaptures = Array(1...6)
    private static let namedFields: [(Kind, String)] = [
        (.account, #"邮箱账号|邮箱账户|账号|帐号|账户|\baccount\b|(?:login|account)[_ -]?(?:id|number|name)"#),
        (.username, #"登录名|登陆名|用户名|用户名称|username|user[_ -]name"#),
        (.landline, #"固定电话|座机(?:号码)?|办公电话|landline"#),
        (.identity, #"身份证(?:件)?(?:号|号码)|公民身份号码|national[_ -]?id"#),
        (.passport, #"护照(?:号码|号|编号)|passport(?:[ _-]?(?:number|no\.?|id))?"#),
        (.travelPermit, #"港澳通行证(?:号码|号)|台湾通行证(?:号码|号)|回乡证(?:号码|号)|签证(?:号码|号)|visa[_ -]?(?:number|no\.?)"#),
        (.driverLicense, #"驾驶证(?:号码|号)|驾驶执照(?:号码|号)|driver'?s? license (?:number|no\.?)"#),
        (.bankCard, #"银行卡(?:号码|号)|信用卡(?:号码|号)|借记卡(?:号码|号)|card[_ -]?number"#),
        (.bankAccount, #"银行(?:账号|帐号|账户号)|IBAN|bank[_ -]?account(?:[_ -]?number)?"#),
        (.verificationCode, #"短信验证码|动态验证码|验证码|一次性验证码|one[_ -]?time[_ -]?(?:code|password)|OTP"#),
        (.cardSecurityCode, #"银行卡安全码|信用卡安全码|CVV2?|CVC2?"#),
        (.taxID, #"纳税人识别号|个人税号|税号|tax[_ -]?(?:id|number)|TIN"#),
        (.companyID, #"统一社会信用代码|工商注册号|企业注册号|company[_ -]?registration[_ -]?(?:number|no\.?)"#),
        (.employeeID, #"员工(?:编号|号)|工号|employee[_ -]?(?:id|number)"#),
        (.studentID, #"学籍号|学号|student[_ -]?(?:id|number)"#),
        (.socialSecurity, #"社会保障(?:号码|号)|社保(?:号码|号|卡号)|SSN|social[_ -]?security[_ -]?(?:number|no\.?)"#),
        (.medicalID, #"医保(?:卡号|号)|就诊(?:卡号|号)|病历号|patient[_ -]?id|medical[_ -]?record[_ -]?number"#),
        (.membership, #"会员号|会员编号|membership[_ -]?(?:id|number)"#),
        (.customerID, #"客户(?:编号|号)|customer[_ -]?(?:id|number)"#),
        (.order, #"订单(?:号码|编号|号)|order[_ -]?(?:id|number|no\.?)"#),
        (.shipment, #"快递单号|物流单号|运单(?:号码|号)|tracking[_ -]?(?:number|no\.?)"#),
        (.invoice, #"发票号码|发票代码|发票号|invoice[_ -]?(?:number|no\.?|id)"#),
        (.contract, #"合同(?:编号|号)|contract[_ -]?(?:number|no\.?|id)"#),
        (.insurance, #"保险单号|保单号|policy[_ -]?(?:number|no\.?)"#),
        (.meetingID, #"会议(?:号码|号)|meeting[_ -]?(?:id|number)"#),
        (.vehiclePlate, #"车牌号|车辆号牌|license[_ -]?plate"#),
        (.vehicleID, #"车辆识别(?:代码|号)|车架号|VIN"#),
    ]
    private static let labeledValue = #"[\p{Zs}\t]*(?:[是为][\p{Zs}\t]*[:=]?|\bis\b[ \t]*[:=]?|[:=])[\p{Zs}\t]*(?:"([^"\r\n]{1,120})"|'([^'\r\n]{1,120})'|“([^”\r\n]{1,120})”|([^\s"'“”‘’。，；、,;]{1,120}))"#
    private static let rules: [(kind: Kind, regex: NSRegularExpression, captures: [Int])] = makeRules()

    private static func makeRules() -> [(Kind, NSRegularExpression, [Int])] {
        let valueRules: [(Kind, String, [Int])] = [
        (.credential, "(?i)" + explicitCredentialLabel + #"["']?\s*(?:[是为][\p{Zs}\t]*)?[:=]\s*(?:"# + quotedCredential
         + #"|["']?([^\s"'“”‘’\x60，。；;,]{1,120}))"#, credentialCaptures),
        // In prose, 是 and 为 may introduce an explanation. Match quoted values and standalone tokens.
        (.credential, "(?i)" + credentialLabel + #"[\p{Zs}\t]*(?:是|为|\bis\b)[\p{Zs}\t]*(?![\p{Zs}\t:=]|(?:not|never|required|incorrect|invalid|wrong|missing|optional|unknown)\b)(?:"# + quotedCredential
         + "|(" + credentialToken + "{1,120})" + credentialEnd + ")", credentialCaptures),
        // A value following a label directly needs a quote or a digit to distinguish it from ordinary words.
        (.credential, "(?i)" + credentialLabel + #"[\p{Zs}\t]*(?:"# + quotedCredential
         + "|((?=" + credentialToken + "{0,119}[0-9])" + credentialToken + "{4,120})" + credentialEnd + ")", credentialCaptures),
        (.credential, #"\b(?:sk[-_]|gh[pousr]_|github_pat_|glpat-|xox[baprs]-)[A-Za-z0-9_-]{12,}\b|\b(?:AKIA|ASIA)[A-Z0-9]{16}\b|-----BEGIN (?:[A-Z0-9]+ )?PRIVATE KEY-----"#, [0]),
        (.credential, #"\bBearer[ \t]+([A-Za-z0-9._~+/=-]{8,})"#, [1]),
        (.personal, #"(?im)\b(?:home address|mailing address|medical diagnosis|medical history|confidential information)\s*(?:is\b\s*|[:=]\s*)([^\r\n;]{1,240})"#, [1]),
        (.personal, #"(?im)(?:家庭住址|详细住址|病历|诊断结果|私密内容|隐私内容|保密内容)\s*(?:是|为|[:=：])\s*"# + fieldValue, [1, 2, 3]),
        (.personal, #"(?i)https?://[A-Z0-9.-]{1,253}/(?:join|invite|dm)/[^\s<>"']+"#, [0]),
        (.identity, #"(?<![0-9])[0-9]{6}(?:19|20)[0-9]{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12][0-9]|3[01])[0-9]{3}[0-9Xx](?![0-9])"#, [0]),
        (.email, #"(?i)(?<![A-Z0-9._%+-])[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}(?![A-Z0-9-])"#, [0]),
        (.phone, #"(?<![0-9])(?:\+?86[ -]*)?1[ -]*[3-9](?:[ -]*[0-9]){9}(?![0-9])"#, [0])
        ]
        let namedRules = namedFields.map { kind, label in
            (kind, "(?i)(?:" + label + ")" + labeledValue, [1, 2, 3, 4])
        }
        let numberRules: [(Kind, String, [Int])] = [
            (.phone, #"(?i)\b(?:mobile|cell|phone)(?:[ -](?:phone|number)){0,2}\s*(?:is\b\s*|[:=]\s*)(\+?(?:\([0-9]{2,4}\)|[0-9])[0-9 ()-]{5,22}[0-9])"#, [1]),
            (.bankCard, #"(?i)\b(?:credit |debit )?card number\s*(?:is\b\s*|[:=]\s*)([0-9](?:[ -]?[0-9]){11,18})(?![0-9])"#, [1]),
            (.phone, #"(?:手机(?:号码|号)|移动电话)\s*(?:[是为]\s*)?[:=]?\s*(\+?[0-9](?:[ -]?[0-9]){6,14})(?![0-9])"#, [1]),
            (.passport, #"(?i)(?:护照号码|护照号)\s*([A-Z0-9]{4,20})(?![A-Z0-9])"#, [1]),
            (.bankCard, #"(?:银行卡号|信用卡号|借记卡号)\s*(?:[是为]\s*)?[:=]?\s*([0-9](?:[ -]?[0-9]){11,18})(?![0-9])"#, [1]),
            (.landline, #"(?:固定电话|座机|办公电话)\s*(?:[是为]\s*)?[:=]?\s*((?:\+?[0-9]{1,3}[ -]?)?(?:\([0-9]{2,5}\)[ -]?|[0-9]{2,5}[ -])?[0-9]{3,4}[ -]?[0-9]{4}(?:\s*(?:转|ext\.?)\s*[0-9]{1,6})?)(?![0-9])"#, [1]),
        ]
        return (valueRules + namedRules + numberRules).compactMap { kind, pattern, captures in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (kind, regex, captures)
        }
    }

    private struct Match {
        var range: NSRange
        let label: String
        let priority: Int
        let kind: Kind
    }

    private static func label(for kind: Kind, context: String) -> (String, Int) {
        switch kind {
        case .credential:
            if context.range(of: #"(?i)令牌|Bearer|token"#, options: .regularExpression) != nil { return ("令牌", 5) }
            if context.range(of: #"(?i)密钥|api[_ -]?key"#, options: .regularExpression) != nil { return ("密钥", 5) }
            return (context.isEmpty ? "密钥或令牌" : "密码", 5)
        case .personal:
            if context.contains("住址") || context.localizedCaseInsensitiveContains("address") { return ("住址", 3) }
            if context.contains("病历") || context.contains("诊断") || context.localizedCaseInsensitiveContains("medical") { return ("健康信息", 3) }
            return ("私密信息", 2)
        case .email, .phone: return (kind.title, 1)
        case .identity: return (kind.title, context.isEmpty ? 2 : 4)
        case .verificationCode, .cardSecurityCode, .bankCard, .bankAccount: return (kind.title, 6)
        default: return (kind.title, 4)
        }
    }

    private static func matches(in text: String) -> [(Range<String.Index>, String, Kind)] {
        let inspected = normalizedScanText(text, limit: textBudget)
        let scanRange = NSRange(inspected.startIndex..., in: inspected)
        let original = text as NSString
        let found = rules.flatMap { rule in
            rule.regex.matches(in: inspected, range: scanRange).compactMap { match -> Match? in
                guard let value = rule.captures.lazy.map({ match.range(at: $0) })
                    .first(where: { $0.length > 0 && $0.location != NSNotFound }) else { return nil }
                let prefix = NSRange(location: match.range.location, length: value.location - match.range.location)
                let context = (inspected as NSString).substring(with: prefix)
                let detected = if rule.kind == .personal, prefix.length == 0,
                                  (inspected as NSString).substring(with: value).hasPrefix("http") {
                    ("私密链接", 2)
                } else { label(for: rule.kind, context: context) }
                return Match(range: original.rangeOfComposedCharacterSequences(for: value),
                             label: detected.0, priority: detected.1, kind: rule.kind)
            }
        }.sorted { $0.range.location < $1.range.location }
        var merged: [Match] = []
        for item in found {
            if let previous = merged.last, item.range.location < NSMaxRange(previous.range) {
                var preferred = item.priority > previous.priority ? item : previous
                preferred.range = NSUnionRange(previous.range, item.range)
                merged[merged.count - 1] = preferred
            } else {
                merged.append(item)
            }
        }
        return merged.compactMap { item in Range(item.range, in: text).map { ($0, item.label, item.kind) } }
    }

    /// Display-only ranges in the original text, using the same rules as the advisory summary.
    public static func sensitiveRanges(in text: String) -> [Range<String.Index>] {
        matches(in: text).map { $0.0 }
    }

    static func externalTaskText(_ text: String) -> String {
        var result = ""
        var cursor = text.startIndex
        for (range, _, kind) in matches(in: text) where kind.excludeFromExternalTasks {
            result += text[cursor..<range.lowerBound] + "[已移除]"
            cursor = range.upperBound
        }
        return result + text[cursor...]
    }

    struct PreviewSegment: Equatable {
        let text: String
        var category: String?
        var isSensitive: Bool { category != nil }
    }

    static func previewSegments(in text: String, hideSensitive: Bool, limit: Int = 240) -> [PreviewSegment] {
        guard !text.isEmpty else { return [] }
        // Resolve matches before clipping so a value that crosses the preview boundary stays protected.
        let visible = text.prefix(limit)
        guard visible.utf8.count <= textBudget else { return [.init(text: "…")] }
        var cursor = text.startIndex
        let end = visible.endIndex
        var segments: [PreviewSegment] = []
        for (range, category, _) in matches(in: text).prefix(while: { $0.0.lowerBound < end }) {
            if cursor < range.lowerBound {
                segments.append(.init(text: String(text[cursor..<range.lowerBound])))
            }
            cursor = min(end, range.upperBound)
            segments.append(.init(text: hideSensitive ? "[已隐藏]" : String(text[range.lowerBound..<cursor]), category: category))
        }
        if cursor < end { segments.append(.init(text: String(text[cursor..<end]))) }
        if end < text.endIndex { segments.append(.init(text: "…")) }
        return segments
    }

    private static func normalizedScanText(_ text: String, limit: Int) -> String {
        let utf8 = text.utf8
        var end = utf8.index(utf8.startIndex, offsetBy: limit, limitedBy: utf8.endIndex) ?? utf8.endIndex
        while end != utf8.endIndex, (utf8[end] & 0xC0) == 0x80 { utf8.formIndex(before: &end) }
        let slice = text[..<end]
        guard slice.unicodeScalars.contains(where: { $0.value == 0x3000 || (0xFF01...0xFF5E).contains($0.value) }) else {
            return end == utf8.endIndex ? text : String(slice)
        }
        // Fold fullwidth ASCII and space into one UTF-16 code unit each so ranges still point into the draft.
        var result = String.UnicodeScalarView()
        for scalar in slice.unicodeScalars {
            let value = scalar.value
            if value == 0x3000 { result.append(" ") }
            else if (0xFF01...0xFF5E).contains(value), let halfwidth = Unicode.Scalar(value - 0xFEE0) { result.append(halfwidth) }
            else { result.append(scalar) }
        }
        return String(result)
    }

    public static func inspecting(_ turns: [NativeChatTurn]) -> Self {
        var matches: Set<Kind> = []
        var bytesRemaining = textBudget
        var textScanComplete = true
        for turn in turns.reversed() {
            let size = turn.content.utf8.count
            let scanned = min(size, bytesRemaining)
            if scanned < size { textScanComplete = false }
            guard scanned > 0 else { continue }
            bytesRemaining -= scanned
            let text = normalizedScanText(turn.content, limit: scanned)
            let range = NSRange(text.startIndex..., in: text)
            for rule in rules where !matches.contains(rule.kind) {
                if rule.regex.firstMatch(in: text, range: range) != nil { matches.insert(rule.kind) }
            }
        }
        return Self(categories: Kind.allCases.filter(matches.contains), textScanComplete: textScanComplete,
                    containsUninspectedImages: turns.contains { !($0.jpegImages?.isEmpty ?? true) })
    }
}

extension ChatTransferRecord.Step {
    static func stepName(_ name: String) -> String {
        switch name {
        case "datetime", "current_datetime": interfaceText("查看日期时间")
        case "calculator", "calculate": interfaceText("计算")
        case "command": interfaceText("Mac 本机命令")
        case "browser", "browser-open": interfaceText("Mac 浏览器")
        case "browser_search", "web_search": interfaceText("搜索网页")
        case "browser_search_baidu": interfaceText("搜索百度")
        case "browser_navigate", "read_webpage": interfaceText("打开网页")
        case "browser_observe": interfaceText("读取当前页")
        case "browser_type": interfaceText("填写网页")
        case "browser_click": interfaceText("点击网页控件")
        case "browser_scroll": interfaceText("滚动网页")
        case "browser_show": interfaceText("交还浏览器控制权")
        case "mac_mail_accounts": interfaceText("查看邮件账户")
        case "mac_mail_recent": interfaceText("读取近期邮件")
        case "mac_mail_send": interfaceText("提交邮件")
        case "mac_calendar_lists": interfaceText("查看日历列表")
        case "mac_calendar_create": interfaceText("添加日程")
        case "mac_calendar_get": interfaceText("核对日程")
        case "mac_reminder_lists": interfaceText("查看提醒列表")
        case "mac_reminder_create": interfaceText("添加提醒")
        case "mac_reminder_get": interfaceText("核对提醒")
        case "mac_desktop_status": interfaceText("检查 Mac 应用控制")
        case "mac_desktop_activate": interfaceText("打开 Mac 应用")
        case "mac_desktop_observe": interfaceText("读取应用窗口")
        case "mac_desktop_act": interfaceText("操作应用窗口")
        case "tencent_meeting_status": interfaceText("检查腾讯会议授权")
        case "tencent_meeting_get": interfaceText("核对腾讯会议")
        case "tencent_meeting_schedule": interfaceText("预约腾讯会议")
        case "network": interfaceText("联网")
        default:
            name.unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) }) ? name : "工具操作"
        }
    }

    static func stepStatus(_ status: String) -> String {
        switch status {
        case "running", "started": interfaceText("执行中")
        case "done", "completed", "success": interfaceText("已完成")
        case "failed", "error": interfaceText("失败")
        case "pending", "queued": interfaceText("等待")
        case "cancelled", "canceled": interfaceText("已取消")
        default:
            status.unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) }) ? status : "已记录"
        }
    }
}
