// SPDX-License-Identifier: MIT
import AppUI
import CryptoKit
import DAPACore
import AgentContracts
import Foundation
import Darwin

public struct NativeWebProgress: Codable, Equatable, Sendable {
    let version: Int
    let sourceSites: [String]
    let transfers: Int
    var searchSteps: [SearchStep]?

    struct SearchStep: Codable, Equatable, Sendable {
        enum State: String, Codable, Sendable {
            case hit, empty, filtered, blocked, timeout, failed, cancelled
            case rateLimited = "rate_limited"
            case dnsError = "dns_error"
            case budgetExhausted = "budget_exhausted"

            var label: String {
                switch self {
                case .hit: interfaceText("有可用结果")
                case .empty: interfaceText("无结果")
                case .filtered: interfaceText("结果均被过滤")
                case .blocked: interfaceText("连接受阻")
                case .timeout: interfaceText("超时")
                case .failed: interfaceText("服务失败")
                case .cancelled: interfaceText("已取消")
                case .rateLimited: interfaceText("限流")
                case .dnsError: interfaceText("域名解析失败")
                case .budgetExhausted: interfaceText("检索预算已用完")
                }
            }
        }

        let provider: String
        let state: State
        let sent: Bool
        var parseIssue: Bool? = nil
    }

    private static let searchOrders = [["tavily", "exa", "parallel", "firecrawl"], ["bing", "so360"],
        ["bing", "so360", "sogou", "exa", "parallel", "mwmbl", "tavily", "firecrawl"],
        ["bing", "so360", "sogou", "mwmbl", "tavily", "exa", "parallel", "firecrawl"],
        ["tavily", "exa", "parallel", "firecrawl", "bing", "so360", "sogou", "mwmbl"]]

    // Keep old endpoints for replay. Display names never come from page text or model output.
    static let searchServices: [String: (site: String, name: String)] = [
        "tavily": ("api.tavily.com", "Tavily"),
        "exa": ("mcp.exa.ai", "Exa"),
        "parallel": ("search.parallel.ai", "Parallel"),
        "firecrawl": ("mcp.firecrawl.dev", "Firecrawl"),
        "baidu": ("qianfan.baidubce.com", "百度"),
        "bing": ("cn.bing.com", "必应中国"),
        "so360": ("www.so.com", "360 搜索"),
        "sogou": ("www.sogou.com", "搜狗"),
        "mwmbl": ("api.mwmbl.org", "Mwmbl")
    ]

    static func validSite(_ site: String) -> Bool {
        guard !site.isEmpty, site.utf8.count <= 253 else { return false }
        if site.contains(":") {
            var address = in6_addr()
            return !site.utf8.contains(0) && inet_pton(AF_INET6, site, &address) == 1
        }
        return site.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            $0.range(of: #"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z"#, options: .regularExpression) != nil
        }
    }

    func valid(for operation: String) -> Bool {
        guard version == 1, (0...96).contains(transfers), sourceSites.count <= 8,
              sourceSites.allSatisfy(Self.validSite) else { return false }
        if let searchSteps {
            guard operation == "web_search", !searchSteps.isEmpty,
                  Self.searchOrders.contains(where: { $0.starts(with: searchSteps.map(\.provider)) }),
                  searchSteps.filter(\.sent).count == transfers else { return false }
            return searchSteps.allSatisfy { step in
                if let issue = step.parseIssue {
                    return issue && step.sent && [.hit, .filtered, .failed].contains(step.state)
                }
                return step.sent || ![.hit, .empty, .filtered].contains(step.state)
            }
        }
        return operation == "web_fetch" || operation == "web_search" || (operation == "find_in_page" && transfers == 0)
    }

    var summary: String {
        let count = transfers == 0 ? interfaceText("无新增请求") : interfaceText("\(transfers) 次请求")
        let headline = sourceSites.isEmpty ? count : count + " · " + interfaceText("来源站点") + " " + sourceSites.joined(separator: "、")
        guard let searchSteps, valid(for: "web_search") else { return headline }
        var lines = [headline]
        for (index, step) in searchSteps.enumerated() {
            guard let service = Self.searchServices[step.provider] else { continue }
            let sent = step.sent ? interfaceText("已发送") : interfaceText("未发送")
            let warning = step.state == .failed ? interfaceText("响应无法解析") : interfaceText("部分条目无法解析")
            let detail = step.parseIssue == true ? " · " + warning : ""
            lines.append("\(index + 1). \(service.name) · \(step.state.label) · \(sent)\(detail)")
        }
        if Self.searchOrders.contains(searchSteps.map(\.provider)),
           searchSteps.allSatisfy({ $0.state == .blocked || $0.state == .dnsError }) {
            lines.append(interfaceText("所有搜索服务均受阻，请检查 Mac 网络和代理设置后重试。"))
        }
        return lines.joined(separator: "\n")
    }
}

// Free-form text and titles are intentionally absent from the versioned transport.
public struct NativeWebEvent: Decodable, Equatable, Sendable {
    let type, callId, operation: String
    let webVersion: Int
    let runId, requestId, conversationId: UUID
    let botId: String?
    public let deviceId: String?
    let transfers, bytes, hop, httpStatus: Int?
    let transferId, attemptId, kind, method, site: String?
    let sourceSites: [String]?
}

/// One ledger per subscription owner. It survives reconnects, never crosses messages and is not serialized.
public struct NativeWebLedger {
    private struct Key: Hashable {
        let call, transfer, direction: String
    }
    private var events: [Key: NativeWebEvent] = [:]
    private var streamDevice: String?

    public init() {}

    public mutating func applyReceipt(_ receipt: NativeToolReceipt, webProgress: NativeWebProgress?,
                                      to record: inout ChatTransferRecord, for request: NativeChatRequest,
                                      runID: String) -> Bool {
        let bind = !request.usesMacChatRun && request.usesHostWebProgress &&
            ["web_fetch", "web_search", "find_in_page"].contains(receipt.operation)
        if bind {
            guard record.permitsWebProgress(for: request, runID: runID, deviceID: receipt.deviceId),
                  streamDevice == nil || receipt.deviceId == streamDevice else { return false }
        }
        guard record.applyToolReceipt(receipt, for: request, runID: runID, webProgress: webProgress) else { return false }
        // The gateway assigns the paired UUID. Pin it to this subscription, never to saved history.
        if bind { streamDevice = receipt.deviceId }
        return true
    }

    public mutating func apply(_ event: NativeWebEvent, to record: inout ChatTransferRecord,
                               for request: NativeChatRequest, runID: String) -> Bool {
        guard event.botId == request.botID,
              record.permitsWebProgress(for: request, runID: runID, deviceID: event.deviceId ?? (request.usesMacChatRun ? "local-mac" : nil)),
              request.usesMacChatRun || event.deviceId == streamDevice || (streamDevice == nil && event.type == "webInterrupted"),
              event.webVersion == 1, event.requestId == request.id,
              event.runId == UUID(uuidString: runID), event.conversationId == request.conversationID,
              event.callId.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9.:_-]{0,255}\z"#, options: .regularExpression) != nil
        else { return false }
        let index = record.steps.firstIndex { $0.callID == event.callId }
        let step = index.map { record.steps[$0] }
        if event.type == "webSources" {
            guard let index, step?.name == event.operation, step?.status == "done",
                  let prior = step?.webProgress, let sites = event.sourceSites, !sites.isEmpty,
                  prior.sourceSites.isEmpty || prior.sourceSites == sites else { return false }
            let updated = NativeWebProgress(version: 1, sourceSites: sites, transfers: prior.transfers,
                                            searchSteps: prior.searchSteps)
            guard updated.valid(for: event.operation) else { return false }
            record.steps[index].webProgress = updated
            return true
        }
        guard event.operation == "web_search" || event.operation == "web_fetch" else { return false }
        if event.type == "webInterrupted" {
            guard let count = event.transfers, (1...96).contains(count) else { return false }
            let progress = NativeWebProgress(version: 1, sourceSites: [], transfers: count)
            if let index, let step {
                guard step.name == event.operation else { return false }
                if step.webProgress != nil { return step.status == "cancelled" && step.webProgress == progress }
                guard step.isApprovalProgress == true else { return false }
                record.steps[index].isApprovalProgress = nil
                record.steps[index].webProgress = progress
                record.steps[index].destination = "network"
                record.steps[index].status = "cancelled"
            } else {
                var stopped = ChatTransferRecord.Step(name: event.operation, status: "cancelled", destination: "network")
                stopped.callID = event.callId
                stopped.webProgress = progress
                record.steps.append(stopped)
            }
            if !request.usesMacChatRun { streamDevice = event.deviceId }
            record.externalToolActivity = true
            return true
        }

        guard event.type == "webTraffic", step?.name == event.operation, let progress = step?.webProgress,
              let direction = event.kind, direction == "request" || direction == "response",
              let site = event.site, NativeWebProgress.validSite(site),
              let method = event.method, method == "socket" || method == "simulated",
              let hop = event.hop, (0..<progress.transfers).contains(hop),
              let attempt = event.attemptId, let transfer = event.transferId, transfer == "\(attempt)-\(hop)",
              event.operation == "web_fetch" ? UUID(uuidString: attempt) != nil :
                attempt.range(of: #"^[0-9a-f]{20}-q0-[a-z0-9_]{1,32}\z"#, options: .regularExpression) != nil,
              event.httpStatus.map({ (100...599).contains($0) }) ?? true, (event.bytes ?? 0) >= 0
        else { return false }
        let provider: String?
        if event.operation == "web_search" {
            guard hop == 0, let id = attempt.split(separator: "-").last,
                  let service = NativeWebProgress.searchServices[String(id)], site == service.site else { return false }
            if let steps = progress.searchSteps, !steps.contains(where: { $0.provider == id && $0.sent }) { return false }
            provider = service.name
        } else { provider = nil }
        let key = Key(call: event.callId, transfer: transfer, direction: direction)
        if let existing = events[key] { return existing == event }
        let upload = direction == "request"
        if upload {
            guard events.keys.filter({ $0.call == event.callId && $0.direction == direction }).count < progress.transfers
            else { return false }
            if progress.searchSteps != nil,
               events.values.contains(where: { $0.callId == event.callId && $0.kind == direction && $0.site == site }) {
                return false
            }
        } else {
            guard let sent = events[Key(call: event.callId, transfer: transfer, direction: "request")],
                  sent.site == site, sent.httpStatus == event.httpStatus, sent.method == method else { return false }
        }
        events[key] = event
        var traffic = record.websiteTraffic ?? ChatTransferRecord.WebsiteTraffic()
        let operation = ChatTransferRecord.Step.stepName(event.operation)
        let title = [operation, provider, hop > 0 ? interfaceText("重定向 \(hop)") : nil, event.httpStatus.map { "HTTP \($0)" },
                     method == "simulated" ? interfaceText("模拟") : nil].compactMap { $0 }.joined(separator: " · ")
        traffic.appendHostEntry(.init(kind: upload ? .request : .response, site: site, title: title, bytes: event.bytes,
                                      callID: event.callId, transferID: transfer))
        record.websiteTraffic = traffic
        record.externalToolActivity = true
        return true
    }
}

public struct NativeWorkspaceStep: Decodable, Identifiable, Sendable {
    public let id: String
    public let type: String
    public let at: String
    public let tool: String?
    public let callId: String?
    public let approvalId: String?
    public let expiresAt: Int64?
    private let detail: String?
    public let receipt: NativeToolReceipt?

    fileprivate func transferStep(destination: String?) -> ChatTransferRecord.Step? {
        let time = (try? Date(at, strategy: .iso8601)) ??
            (try? Date(at, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        guard let time else { return nil }
        let bytes = Array(SHA256.hash(data: Data(id.utf8)).prefix(16))
        let transferID = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                                     bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        var masker = PrivacyMasker(destination: .monitor)
        var step = ChatTransferRecord.Step(id: transferID, name: masker.mask(label, source: .toolResult),
                                           status: "已记录", destination: destination, at: time)
        step.callID = callId ?? receipt?.callId
        step.approvalID = approvalId
        return step
    }

    public var label: String {
        switch type {
        case "agent.tool.called", "tool_start": tool.map { interfaceText("调用工具 · \($0)") } ?? interfaceText("调用工具")
        case "agent.tool.completed", "tool_end": tool.map { interfaceText("工具完成 · \($0)") } ?? interfaceText("工具完成")
        case "browser_query": interfaceText("搜索网页")
        case "browser_request":
            if let detail, NativeWebProgress.validSite(detail) { interfaceText("访问 · \(detail)") }
            else { interfaceText("访问网站") }
        case "browser_page": interfaceText("打开网页")
        case "computer.command": interfaceText("隔离电脑命令")
        case "tool_receipt": [tool, receipt?.message].compactMap { $0 }.joined(separator: " · ")
        case "thread.progress": interfaceText("任务进展")
        case "thread.ask": interfaceText("等待答复")
        case "run.waiting_input", "waiting_input": interfaceText("等待输入")
        case "run.started", "run.running", "running": interfaceText("任务已开始")
        case "run.completed", "completed": interfaceText("任务已完成")
        case "run.failed", "failed": interfaceText("任务失败")
        case "cancelled": interfaceText("任务已停止")
        default: interfaceText("任务记录")
        }
    }
}

extension ChatTransferRecord {
    mutating func keepVisibleWebProgress(from prior: Self?) {
        websiteTraffic = prior?.websiteTraffic
        externalToolActivity = prior?.externalToolActivity ?? false
        for index in steps.indices where steps[index].webProgress != nil {
            let call = steps[index].callID
            steps[index].webProgress = prior?.steps.first { $0.callID == call }?.webProgress
        }
    }

    public mutating func updateWorkspaceSteps(_ events: [NativeWorkspaceStep], destination: String?,
                                              externalToolActivity: Bool? = nil) {
        // Polls contain a sliding window. An earlier request remains real even when its step expires.
        if externalToolActivity == true || events.contains(where: { $0.type == "browser_request" }) {
            self.externalToolActivity = true
        }
        steps = events.suffix(8).compactMap { $0.transferStep(destination: destination) }
    }

    mutating func redactLegacyWorkspaceSteps() {
        guard workspaceOperation == nil, hasWorkspaceRun else { return }
        for index in steps.indices {
            let step = steps[index]
            let name: String
            if step.name.hasPrefix("搜索 · ") || step.name.hasPrefix("Search · ") { name = interfaceText("搜索网页") }
            else if step.name.hasPrefix("打开 · ") || step.name.hasPrefix("Open · ") { name = interfaceText("打开网页") }
            else { continue }
            steps[index] = Step(id: step.id, name: name, status: step.status, destination: step.destination, at: step.at)
        }
    }

    func permitsWebProgress(for request: NativeChatRequest, runID: String, deviceID: String?) -> Bool {
        guard request.usesHostWebProgress, request.publicWebSearchEnabled, request.id == id, let deviceID else { return false }
        if request.usesMacChatRun { return deviceID == "local-mac" }
        guard UUID(uuidString: runID) == request.id else { return false }
        if source == .mac { return deviceID == "local-mac" || (request.botID == nil && deviceID == "service") }
        return source == .iPhone && UUID(uuidString: deviceID) != nil
    }

    // Older run logs included the query, full URL and untrusted page title in their monitor cards.
    public mutating func redactLegacyWebDetails() {
        let labels = ["联网搜索", "网页读取", "页内查找", "web_fetch", "web_search", "find_in_page"]
        var legacyStep = false
        for index in steps.indices where steps[index].webProgress == nil {
            guard (steps[index].callID != nil && labels.contains(steps[index].name)) ||
                    (steps[index].kind == .search && steps[index].destination == "network") else { continue }
            legacyStep = true
            steps[index].detail = nil
            steps[index].output = nil
            steps[index].command = nil
            steps[index].path = nil
            steps[index].files = nil
        }
        // The same thread may contain independent, on-device website captures.
        guard source == .mac || executedOn == .mac, var traffic = websiteTraffic, traffic.legacyUnverified != true,
              !traffic.entries.contains(where: { $0.transferID != nil }),
              legacyStep || traffic.entries.contains(where: {
                  $0.kind == .request && ($0.title.hasPrefix("搜索：") || $0.title.hasPrefix("读取："))
              })
        else { return }
        traffic.legacyUnverified = true
        for index in traffic.entries.indices {
            let old = traffic.entries[index]
            let site = NativeWebProgress.validSite(old.site) ? old.site : interfaceText("未知站点")
            traffic.entries[index] = .init(id: old.id, at: old.at, kind: old.kind, site: site,
                                          title: interfaceText("旧版记录 · 未核验"), bytes: old.bytes)
        }
        websiteTraffic = traffic
    }
}
