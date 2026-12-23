// SPDX-License-Identifier: MIT
import AgentContracts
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
        public internal(set) var destination: String?
        public var detail: String?
        var webProgress: NativeWebProgress?
        public var privacyInspection: PrivacySummary?
        public var masking: PrivacyMaskingSummary?
        /// The host call owns its card and receipt. A model proposal has a separate engine ID.
        public var callID: String?
        public var parentCallID: String?
        public var engineStepID: String?
        public var engineMessageID: String?
        public var approvalID: String?
        public var approvalReason: String?
        public var isApprovalProgress: Bool?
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

        var hasFinalToolOutcome: Bool {
            isApprovalProgress != true && ["done", "failed", "cancelled"].contains(status)
        }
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
        public let compactedMessages: Int?
        public init(limit: Int, reserve: Int?, parts: [Part], estimated: Bool, compactedMessages: Int? = nil) {
            self.limit = limit; self.reserve = reserve; self.parts = parts; self.estimated = estimated
            self.compactedMessages = compactedMessages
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
            var callID: String?
            var transferID: String?
        }

        var entries: [Entry] = []
        var omittedEntries = false
        var legacyUnverified: Bool?
        var totalUploads: Int?
        var totalDownloads: Int?
        var sent: Int?
        var received: Int?
        var sentPartial: Bool?
        var receivedPartial: Bool?

        var sentIncomplete: Bool {
            sentPartial ?? (omittedEntries || entries.contains { $0.kind == .request && $0.bytes == nil })
        }
        var receivedIncomplete: Bool {
            receivedPartial ?? (omittedEntries || entries.contains { $0.kind == .response && $0.bytes == nil })
        }

        // The detail cap is independent of transfer totals. Missing bytes are not a measured zero.
        mutating func appendHostEntry(_ entry: Entry) {
            if totalUploads == nil {
                totalUploads = 0
                totalDownloads = 0
                sentPartial = omittedEntries
                receivedPartial = omittedEntries
                for existing in entries { count(existing) }
            }
            count(entry)
            if entries.count < 80 { entries.append(entry) } else { omittedEntries = true }
        }

        private mutating func count(_ entry: Entry) {
            let upload = entry.kind == .request
            if upload { totalUploads? += 1 } else { totalDownloads? += 1 }
            let previous = (upload ? sent : received) ?? 0
            guard let bytes = entry.bytes, bytes >= 0, bytes <= Int.max - previous else {
                if upload { sentPartial = true } else { receivedPartial = true }
                return
            }
            if upload { sent = previous + bytes } else { received = previous + bytes }
        }
    }

    public let id: UUID
    public let source: Device
    public var executedOn: Device?
    public var webAnswerPhase: String? = nil
    public var state: State {
        didSet {
            if !isActive {
                steps.removeAll { $0.callID?.hasPrefix("engine/") == true && $0.status == "running" }
                // A dropped stream can leave the decision or the business outcome unresolved.
                for index in steps.indices where steps[index].isApprovalProgress == true {
                    switch steps[index].status {
                    case "awaiting_approval", "awaiting_handoff", "allow_selected", "deny_selected":
                        steps[index].status = "stopped"
                    case "submitting": steps[index].status = "unconfirmed"
                    case "acknowledged", "running": steps[index].status = "uncertain"
                    default: break
                    }
                }
            }
        }
    }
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
    public struct RunUsage: Codable, Equatable, Sendable {
        public let steps, output: Int
        public let input, reasoning, cacheRead, cacheWrite: Int?

        public var isValid: Bool {
            (1...65_536).contains(steps) &&
            [input, output, reasoning, cacheRead, cacheWrite].compactMap { $0 }.allSatisfy { (0...steps * 1_048_576).contains($0) }
        }
    }

    public var runUsage: RunUsage?
    public var contextUsage: ContextUsage?
    public var residentMemoryBytes: Int64?
    public var processFootprint: Int64?
    public var processCPUPercent: Double?
    public var externalToolActivity = false
    var websiteTraffic: WebsiteTraffic?
    public var privacy: ChatTransferPrivacy?
    public var privacyPreview: PrivacySummary?
    public var privacyInspection: PrivacySummary?
    public var masking: PrivacyMaskingSummary?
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

    /// Replay starts at the first frame. Its earlier approval events cannot replace a saved receipt.
    mutating func keepReplayEvidence(from saved: Self?) {
        guard let saved, saved.id == id, saved.modelID == modelID else { return }
        privacyPreview = privacyPreview ?? saved.privacyPreview
        privacyInspection = privacyInspection ?? saved.privacyInspection
        masking = masking ?? saved.masking
        websiteTraffic = websiteTraffic ?? saved.websiteTraffic
        externalToolActivity = externalToolActivity || saved.externalToolActivity
        var receipts: [Step] = []
        for prior in saved.steps {
            guard let call = prior.callID, !call.hasPrefix("engine/"),
                  prior.hasFinalToolOutcome || ["已受理", "结果待核对"].contains(prior.status) else { continue }
            if let index = steps.firstIndex(where: { $0.callID == call }) {
                let fresh = steps.remove(at: index)
                if fresh.name == prior.name, fresh.isApprovalProgress != true,
                   !prior.hasFinalToolOutcome || fresh.status == prior.status {
                    receipts.append(fresh)
                    continue
                }
            }
            receipts.append(prior)
        }
        steps.insert(contentsOf: receipts, at: 0)
    }

    /// Older, unversioned routes. Ordinary Mac runs require the structured event and its receipt.
    public mutating func appendWebsiteTraffic(upload: Bool, site: String, title: String, text: String?, bytes: Int?) {
        var traffic = websiteTraffic ?? WebsiteTraffic()
        func excerpt(_ value: String, limit: Int) -> String {
            let source: PrivacySource = upload ? .toolArguments : .toolResult
            let scan = PrivacyDetector.scan(value, source: source)
            let end = scan.prefixEnd(value.prefix(limit).utf16.count)
            var masker = PrivacyMasker(destination: .monitor)
            return String(masker.mask(String(decoding: value.utf16.prefix(end), as: UTF16.self), source: source).prefix(limit))
        }
        traffic.appendHostEntry(.init(kind: upload ? .request : .response, site: excerpt(site, limit: 120),
                                     title: excerpt(title, limit: 160), text: text.map { excerpt($0, limit: 600) },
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
        let measured = websiteTraffic?.legacyUnverified == true ? nil : websiteTraffic
        let entries = measured?.entries ?? []
        let webSent = measured?.totalUploads != nil ? [measured?.sent].compactMap { $0 }
            : entries.filter { $0.kind == .request }.compactMap(\.bytes)
        let webReceived = measured?.totalDownloads != nil ? [measured?.received].compactMap { $0 }
            : entries.filter { $0.kind != .request }.compactMap(\.bytes)
        func total(_ model: Int?, _ web: [Int]) -> Int? {
            let parts = (offDevice ? [model].compactMap { $0 } : []) + web
            var result = 0
            for part in parts {
                guard part >= 0, part <= Int.max - result else { return nil }
                result += part
            }
            return parts.isEmpty ? nil : result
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

/// Unversioned advisory labels retained for stored receipts and existing package clients.
public struct ChatTransferPrivacy: Codable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case credential, personal, email, phone, account, username, landline, identity, passport, travelPermit
        case driverLicense, bankCard, bankAccount, verificationCode, cardSecurityCode, taxID, companyID
        case employeeID, studentID, socialSecurity, medicalID, membership, customerID, order, shipment
        case invoice, contract, insurance, meetingID, vehiclePlate, vehicleID

        // Old records use different category keys and a different display order.
        var category: PrivacyCategory {
            switch self {
            case .credential: .credential
            case .personal: .privateInfo
            case .email: .email
            case .phone: .mobile
            case .account: .account
            case .username: .username
            case .landline: .landline
            case .identity: .nationalID
            case .passport: .passport
            case .travelPermit: .travelPermit
            case .driverLicense: .driverLicense
            case .bankCard: .bankCard
            case .bankAccount: .bankAccount
            case .verificationCode: .verificationCode
            case .cardSecurityCode: .cardSecurityCode
            case .taxID: .taxID
            case .companyID: .creditCode
            case .employeeID: .employeeID
            case .studentID: .studentID
            case .socialSecurity: .socialSecurity
            case .medicalID: .medicalID
            case .membership: .memberID
            case .customerID: .customerID
            case .order: .orderID
            case .shipment: .trackingID
            case .invoice: .invoiceID
            case .contract: .contractID
            case .insurance: .policyID
            case .meetingID: .meetingID
            case .vehiclePlate: .licensePlate
            case .vehicleID: .vin
            }
        }
    }

    let categories: [Kind]
    public let textScanComplete: Bool
    public let containsUninspectedImages: Bool
    private let uninspectedAttachments: Bool?

    public var categoryTitles: [String] { categories.map { $0.category.displayName } }
    public var containsUninspectedAttachments: Bool { uninspectedAttachments == true }

    private init(summary: PrivacySummary, images: Bool = false, attachments: Bool = false) {
        categories = Kind.allCases.filter { summary.categories[$0.category.rawValue] != nil }
        textScanComplete = summary.unchecked == 0
        containsUninspectedImages = images
        uninspectedAttachments = attachments ? true : nil
    }

    @available(*, deprecated, message: "Use PrivacyDetector.scan for new previews.")
    public static func inspectingText(_ text: String, uninspectedAttachments: Bool = false) -> Self {
        Self(summary: PrivacyPreviewInput.scan(text, source: .message).summary, attachments: uninspectedAttachments)
    }

    @available(*, deprecated, message: "Use PrivacyDetector.scan for each selected field and PrivacySummary.combine.")
    public static func inspecting(_ turns: [NativeChatTurn]) -> Self {
        // Historic previews spend the shared text budget on the newest turns first.
        let input = PrivacyPreviewInput(turns.reversed().map { (.message, $0.content) })
        return Self(summary: input.inspect().summary, images: turns.contains { $0.jpegImages?.isEmpty == false })
    }

    @available(*, deprecated, message: "Use PrivacyDetector.scan for original UTF-16 offsets.")
    public static func sensitiveRanges(in text: String) -> [Range<String.Index>] {
        PrivacyPreviewInput.scan(text, source: .message).hits.compactMap { hit in
            let range = NSRange(location: hit.start, length: hit.end - hit.start)
            return Range((text as NSString).rangeOfComposedCharacterSequences(for: range), in: text)
        }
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
        case "web_fetch": interfaceText("读取网页")
        case "find_in_page": interfaceText("页内查找")
        case "browser_search_baidu": interfaceText("搜索百度")
        case "browser_navigate", "browser_open", "read_webpage": interfaceText("打开网页")
        case "browser_observe": interfaceText("读取当前页")
        case "browser_type": interfaceText("填写网页")
        case "browser_click": interfaceText("点击网页控件")
        case "browser_scroll": interfaceText("滚动网页")
        case "browser_press": interfaceText("网页按键")
        case "browser_show", "browser_ask_user": interfaceText("交还浏览器控制权")
        case "understand": interfaceText("补充收件人")
        case "task.understand": interfaceText("理解请求")
        case "task.web_search": interfaceText("查找公开资料")
        case "task.web_fetch": interfaceText("核对公开原文")
        case "task.compose": interfaceText("撰写草稿")
        case "task.mail_send": interfaceText("核对发送步骤")
        case "mac_mail_accounts": interfaceText("查看邮件账户")
        case "mac_mail_recent": interfaceText("读取近期邮件")
        case "mac_mail_send", "mail_send": interfaceText("提交邮件")
        case "wechat_send": interfaceText("发送微信")
        case "mac_calendar_lists": interfaceText("查看日历列表")
        case "mac_calendar_create": interfaceText("添加日程")
        case "mac_calendar_get": interfaceText("核对日程")
        case "mac_reminder_lists": interfaceText("查看提醒列表")
        case "mac_reminder_create": interfaceText("添加提醒")
        case "robot_submit_task": interfaceText("提交机器人任务")
        case "robot_get_task": interfaceText("查询机器人任务")
        case "robot_cancel_task": interfaceText("请求取消机器人任务")
        case "mac_reminder_get": interfaceText("核对提醒")
        case "mac_desktop_status": interfaceText("检查 Mac 应用控制")
        case "mac_desktop_activate": interfaceText("打开 Mac 应用")
        case "mac_desktop_observe": interfaceText("读取应用窗口")
        case "mac_desktop_act": interfaceText("操作应用窗口")
        case "tencent_meeting_status": interfaceText("检查腾讯会议授权")
        case "tencent_meeting_get": interfaceText("核对腾讯会议")
        case "tencent_meeting_schedule", "meeting_schedule": interfaceText("预约腾讯会议")
        case "network": interfaceText("联网")
        case let value where value.hasPrefix("skill."): interfaceText("技能") + " · " + String(value.dropFirst(6))
        case let value where value.hasPrefix("mcp."): "MCP · " + String(value.dropFirst(4))
        default:
            name.unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) }) ? name : "工具操作"
        }
    }

    var statusLabel: String {
        if status == "blocked", name.hasPrefix("task.") { return interfaceText("已停止") }
        let label = Self.stepStatus(status)
        guard let reason = approvalReason, reason != status,
              ["blocked", "denied", "expired", "revoked", "privacy_blocked", "no_channel", "invalid_target", "requires_user"].contains(reason)
        else { return label }
        return label + " · " + Self.stepStatus(reason)
    }

    static func stepStatus(_ status: String) -> String {
        switch status {
        case "awaiting_approval": interfaceText("等待确认")
        case "awaiting_handoff": interfaceText("等待接管")
        case "allow_selected": interfaceText("已选择确认")
        case "deny_selected": interfaceText("已选择拒绝")
        case "submitting": interfaceText("确认提交中")
        case "acknowledged": interfaceText("审批回复已接收")
        case "not_sent": interfaceText("审批回复未送达")
        case "unconfirmed": interfaceText("审批回复待核实")
        case "expired": interfaceText("确认已失效")
        case "blocked": interfaceText("未获授权")
        case "denied": interfaceText("已拒绝")
        case "privacy_blocked": interfaceText("隐私检查未通过")
        case "no_channel": interfaceText("无法请求确认")
        case "invalid_target": interfaceText("目标无效")
        case "requires_user": interfaceText("需本人接管")
        case "revoked": interfaceText("授权已撤销")
        case "stopped": interfaceText("已停止")
        case "running", "started": interfaceText("执行中")
        case "done", "completed", "success", "succeeded": interfaceText("已完成")
        case "accepted", "已受理": interfaceText("已受理")
        case "uncertain", "结果待核对": interfaceText("待核实")
        case "failed", "error": interfaceText("失败")
        case "pending", "queued": interfaceText("等待")
        case "cancelled", "canceled": interfaceText("已取消")
        default:
            status.unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) }) ? status : "已记录"
        }
    }
}
