// SPDX-License-Identifier: MIT
#if os(macOS)
import AppKit
import AgentContracts
import MobileLLMUI
import DAPACore
import Foundation
import Observation

@MainActor
@Observable
final class MacNativeToolState {
    static let shared = MacNativeToolState()
    private static let webSearchDisabledKey = "espa.mac.publicWebSearchDisabled"
    private(set) var directory: MacAuthorizedDirectory?
    private(set) var taskBrowserPresentationID: UUID?
    private(set) var taskBrowser: MacWorkspaceBrowser?
    private(set) var pending: Approval?
    private(set) var commandRunning = false
    private(set) var handoff: Proposal?
    @ObservationIgnored private var handoffDecision: CheckedContinuation<Bool, Never>?
    var allowBotBrowser = !UserDefaults.standard.bool(forKey: MacNativeToolState.webSearchDisabledKey) {
        didSet {
            if !allowBotBrowser, let handoff { finishHandoff(handoff.id, resume: false) }
            if !allowBotBrowser, let pending {
                switch pending.action {
                case .browser, .chatBrowser: approve(pending.id, false)
                case .app where pending.proposal?.requiresWebAccess == true: approve(pending.id, false)
                case .command, .app: break
                }
            }
        }
    }
    @ObservationIgnored var openWorkspacePage: (@MainActor (URL) async throws -> Void)?
    @ObservationIgnored private var commandTask: Task<MacProjectCommand.Result, Error>?
    @ObservationIgnored private var taskBrowsers: [String: MacWorkspaceBrowser] = [:]
    @ObservationIgnored private var browserRunOrder: [String] = []
    @ObservationIgnored private var browserRelayRunning = false
    private var decision: CheckedContinuation<Bool, Never>?
    /// Approvals the user answered with "always allow in this chat".
    @ObservationIgnored private var alwaysApproved: Set<UUID> = []
    /// Only the active card can supply the final values.
    @ObservationIgnored private var editedValues: [UUID: [String: String]] = [:]

    private struct BrowserCommand: Decodable {
        let id: UUID
        let runId: String
        let operation: String
        let args: [String: String]
    }

    private struct BrowserCommandReply: Decodable {
        let command: BrowserCommand?
    }

    func serveLocalWorkspaceBrowser() async {
        guard !browserRelayRunning, let endpoint = try? ServerEndpoint(NativeWorkbenchClient.macOrigin) else { return }
        browserRelayRunning = true
        let session = NativeWorkbenchClient.session(endpoint: endpoint)
        defer { browserRelayRunning = false; session.invalidateAndCancel() }
        while !Task.isCancelled {
            do {
                let request = try await NativeWorkbenchClient.authorizedRequest("local-browser-command", endpoint: endpoint, paired: "")
                let (data, response) = try await session.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                let decoded = try JSONDecoder().decode(BrowserCommandReply.self, from: data)
                guard let command = decoded.command else {
                    try await Task.sleep(for: .milliseconds(650))
                    continue
                }
                let output = await execute(command)
                var result = try await NativeWorkbenchClient.authorizedRequest("local-browser-result", endpoint: endpoint, paired: "")
                result.httpMethod = "POST"
                result.setValue("application/json", forHTTPHeaderField: "Content-Type")
                result.httpBody = try JSONEncoder().encode(["id": command.id.uuidString.lowercased(), "output": output])
                _ = try await session.data(for: result)
            } catch {
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func releaseTaskBrowser() { taskBrowser = nil }

    private func execute(_ command: BrowserCommand) async -> String {
        if Task.isCancelled { return "The Mac browser request was cancelled." }
        let page: MacWorkspaceBrowser
        if let existing = taskBrowsers[command.runId] {
            page = existing
        } else {
            guard command.operation == "navigate" else { return "Open an approved page first." }
            if browserRunOrder.count >= 6, let oldest = browserRunOrder.first(where: { taskBrowsers[$0] !== taskBrowser }) {
                taskBrowsers.removeValue(forKey: oldest)
                browserRunOrder.removeAll { $0 == oldest }
            }
            page = MacWorkspaceBrowser()
            taskBrowsers[command.runId] = page
            browserRunOrder.append(command.runId)
        }
        if command.operation == "show" {
            taskBrowser = page
            taskBrowserPresentationID = UUID()
            NSApplication.shared.activate()
            return "Displayed the current work browser on the Mac. The user has manual control."
        }
        if taskBrowser === page, ["navigate", "click", "type"].contains(command.operation) {
            return "This browser is under manual control. The user can close the browser panel to return control."
        }
        do {
            if command.operation == "navigate" {
                guard let value = command.args["url"], let url = MacWorkspaceBrowser.address(value),
                      let navigation = page.navigate(url, fromBot: true) else { return "Invalid public HTTPS address." }
                do { try await page.wait(for: navigation) }
                catch { page.stop(navigation); throw error }
            }
            return try await page.taskInteraction(command.operation, arguments: command.args)
        } catch {
            return "The Mac browser could not complete this action. Observe the page before trying another action."
        }
    }

    struct Proposal: Identifiable, Decodable, Sendable {
        struct Source: Decodable, Sendable {
            let title, url: String
            let checkedAt: Int64
            let claims: [String]

            var valid: Bool {
                func plain(_ value: String, limit: Int) -> Bool {
                    !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf16.count <= limit &&
                        !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) ||
                            CharacterSet.newlines.contains($0) || $0.properties.isBidiControl }
                }
                guard plain(title, limit: 160), plain(url, limit: 2048),
                      let link = URL(string: url, encodingInvalidCharacters: false),
                      link.scheme == "https", link.host?.isEmpty == false,
                      link.user == nil, link.password == nil, link.query == nil, link.fragment == nil,
                      checkedAt > 0, checkedAt <= Int64(Date.now.timeIntervalSince1970 * 1_000),
                      (1...64).contains(claims.count), Set(claims).count == claims.count else { return false }
                return claims.allSatisfy { plain($0, limit: 80) }
            }
        }

        let id: UUID
        let kind: String
        let command: MacProjectCommand?
        let url: String?
        var session: String? = nil
        var handoffConversation: UUID? = nil
        var detail: String? = nil
        var reuseConsent: Bool? = nil
        var localReminder: Bool? = nil
        var webLookup: Bool? = nil
        var webParallelSearch: Bool? = nil
        var target: String? = nil
        var operation, channel, sender: String?
        var chatMailAccountId: String?
        var chatMailRevision: Int?
        var chatMailVerificationId: String?
        var sites: [String]? = nil
        var costNotice: String? = nil
        let mode: BrowserMode?
        /// Coding-agent approvals: a short title, the exact command or paths, the folder it runs in, and
        /// whether "always allow in this chat" is offered (with the rule the Mac will remember).
        var title: String? = nil
        var preview: String? = nil
        var workingDirectory: String? = nil
        var allowsAlways: Bool? = nil
        var alwaysPattern: String? = nil
        /// Optional wording for confirmations that are not command approvals (for example "确认发送这封邮件？").
        var heading: String? = nil
        var confirmLabel: String? = nil
        var cancelLabel: String? = nil
        /// Fields the user may edit before confirming (for example a message's recipient and text).
        var fields: [EditableField]? = nil
        var sources: [Source]? = nil

        var capability: String { kind == "browser" && mode == .open ? "browser-open" : kind }
        var requiresWebAccess: Bool { webLookup == true || target != nil }
        var hasChatSession: Bool {
            guard let session, session.hasPrefix("chat-") else { return false }
            return UUID(uuidString: String(session.dropFirst(5))) != nil
        }
        private var reviewsWebAccess: Bool { kind == "chat-app" && title == "确认联网" }

        func matchesProject(_ operation: String, owner: ChatApprovalOwner) -> Bool {
            guard owner.projectApprovalVersion == 1, owner.chatApprovalVersion == nil,
                  kind == "chat-app", allowsAlways == false, reuseConsent != true,
                  let workingDirectory, workingDirectory == owner.projectDirectory,
                  preview?.isEmpty == false, detail?.isEmpty == false, title?.isEmpty == false,
                  command == nil, url == nil, mode == nil, session == nil, fields == nil, sources == nil,
                  alwaysPattern == nil, localReminder == nil, webLookup == nil, webParallelSearch == nil,
                  target == nil, self.operation == nil, channel == nil, sender == nil,
                  chatMailAccountId == nil, chatMailRevision == nil, chatMailVerificationId == nil,
                  sites == nil, costNotice == nil, heading == nil,
                  confirmLabel == nil, cancelLabel == nil else { return false }
            return ChatApprovalEvent.projectReads.contains(operation) ||
                (owner.projectMode == "build" && ChatApprovalEvent.projectWrites.contains(operation))
        }

        // Decodable normally ignores unknown keys. Never hide an extra destination from the sheet.
        static func hasOnlyMailFields(in line: Data) -> Bool {
            guard let frame = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let card = frame["proposal"] as? [String: Any],
                  let fields = card["fields"] as? [[String: Any]] else { return false }
            let known = ["id", "kind", "operation", "channel", "sender", "target", "detail", "title", "heading",
                         "confirmLabel", "cancelLabel", "preview", "allowsAlways", "fields",
                         "chatMailAccountId", "chatMailRevision", "chatMailVerificationId", "sources"]
            if let raw = card["sources"] {
                guard card["operation"] as? String == "mail_send",
                      let sources = raw as? [[String: Any]], (1...2).contains(sources.count),
                      sources.allSatisfy({ Set($0.keys) == ["title", "url", "checkedAt", "claims"] }) else { return false }
            }
            if card["channel"] as? String == "smtp" {
                guard let verification = card["chatMailVerificationId"] as? String,
                      UUID(uuidString: verification)?.uuidString.lowercased() == verification else { return false }
            } else if card["chatMailVerificationId"] != nil { return false }
            guard !(card["chatMailAccountId"] is NSNull), !(card["chatMailRevision"] is NSNull) else { return false }
            return Set(card.keys).isSubset(of: known) &&
                fields.allSatisfy { Set($0.keys).isSubset(of: ["key", "label", "value", "multiline"]) }
        }

        func matchesClarification() -> Bool {
            guard kind == "chat-app", operation == "understand", channel == nil, sender == nil, sources == nil,
                  target == nil, chatMailAccountId == nil, chatMailRevision == nil, chatMailVerificationId == nil, allowsAlways == false,
                  reuseConsent == nil, command == nil, url == nil, mode == nil, session == nil,
                  localReminder == nil, webLookup == nil, webParallelSearch == nil, sites == nil,
                  costNotice == nil, workingDirectory == nil, alwaysPattern == nil, preview == nil,
                  detail?.isEmpty == false, let fields, fields.count == 1 else { return false }
            return fields[0].key == "to" && fields[0].label == "收件人" &&
                fields[0].value.isEmpty && fields[0].multiline == nil
        }

        func matchesMail(sender: String, recipient: String, binding: NativeMailBinding? = nil) -> Bool {
            if let sources {
                guard (1...2).contains(sources.count), Set(sources.map(\.url)).count == sources.count,
                      sources.allSatisfy(\.valid) else { return false }
            }
            guard chatMailAccountId == binding?.id, chatMailRevision == binding?.revision,
                  binding?.isValid != false, NativeChatMail.validSender(sender),
                  kind == "chat-app", operation == "mail_send", chatMailVerificationId == binding?.smtpVerificationID,
                  channel == (binding?.smtpVerificationID == nil ? "webmail" : "smtp"),
                  self.sender == sender, target == recipient, allowsAlways == false,
                  reuseConsent == nil, command == nil, url == nil, mode == nil, session == nil,
                  localReminder == nil, webLookup == nil, webParallelSearch == nil, sites == nil,
                  costNotice == nil, workingDirectory == nil, alwaysPattern == nil,
                  detail?.isEmpty == false, let fields, fields.map(\.key) == ["to", "subject", "body"],
                  fields.map(\.label) == ["收件人", "主题", "正文"],
                  fields[0].value == recipient, fields[0].multiline == nil,
                  fields[1].multiline == nil, fields[2].multiline == true else { return false }
            return Self.validMailEdits(to: recipient, subject: fields[1].value, body: fields[2].value)
        }

        static func validMailEdits(to: String, subject: String, body: String) -> Bool {
            NativeChatMail.validRecipient(to) && !subject.contains(where: \.isNewline) &&
            [to, subject, body].allSatisfy {
                $0.utf16.count <= 20_000 && !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                    !$0.unicodeScalars.contains { $0.value == 0 || $0.properties.isBidiControl }
            }
        }

        // An opaque chat-app from a different feature must not become a web approval on replay.
        func matches(_ operation: String, approvalMode: String, parallelSearch: Bool) -> Bool {
            let robot = ChatApprovalEvent.robotOperations.contains(operation)
            guard self.operation == (robot ? operation : nil), channel == nil, sender == nil, sources == nil, chatMailAccountId == nil, chatMailRevision == nil,
                  chatMailVerificationId == nil,
                  command == nil, url == nil, mode == nil, reuseConsent != true, allowsAlways != true,
                  workingDirectory == nil, alwaysPattern == nil, let detail, !detail.isEmpty,
                  (localReminder == true) == (operation == "mac_reminder_create"),
                  webParallelSearch == (operation == "web_search" && parallelSearch ? true : nil),
                  costNotice == nil || (operation == "web_search" && costNotice?.isEmpty == false) else { return false }
            if kind == "chat-handoff" {
                return hasChatSession && webLookup != true && fields == nil && target == nil && sites == nil &&
                    ["browser_ask_user", "mail_send", "meeting_schedule"].contains(operation)
            }
            guard kind == "chat-app", session == nil else { return false }
            if robot {
                guard allowsAlways == false, fields == nil, sites == nil, webLookup == nil, localReminder == nil,
                      heading == nil, confirmLabel == nil, cancelLabel == nil, title?.isEmpty == false,
                      let target, let url = URL(string: target, encodingInvalidCharacters: false),
                      ["https", "http"].contains(url.scheme), url.host?.isEmpty == false, url.user == nil,
                      url.password == nil, url.query == nil, url.fragment == nil, let preview else { return false }
                let lines = preview.components(separatedBy: "\n")
                guard lines.count == 5, lines[0].utf8.elementsEqual(target.utf8), !lines[1].isEmpty,
                      lines[2] == detail, !lines[3].isEmpty,
                      let args = try? JSONSerialization.jsonObject(with: Data(lines[4].utf8)) as? [String: Any]
                else { return false }
                if operation == "robot_submit_task" {
                    return (args["capability"] as? String)?.isEmpty == false && (args["instruction"] as? String)?.isEmpty == false
                }
                return args.count == 1 && (args["task_id"] as? String)?.isEmpty == false
            }
            let gesture = ["browser_click", "browser_type", "browser_press", "browser_scroll", "browser_observe"].contains(operation)
            let lookup = ["web_search", "web_fetch", "find_in_page"].contains(operation)
            if lookup || gesture || operation == "browser_open" {
                guard approvalMode == "ask" || costNotice != nil || gesture || operation == "browser_open", allowsAlways == false, fields == nil,
                      (webLookup == true) == lookup,
                      let target, !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let preview, !gesture || preview.contains("\n" + detail) else { return false }
                let lines = preview.components(separatedBy: "\n")
                guard lines.count >= 2,
                      lines[0].utf8.elementsEqual(target.utf8), !lines[1].isEmpty else { return false }
                if operation == "web_search" {
                    guard let sites, !sites.isEmpty, Set(sites).count == sites.count else { return false }
                    if let costNotice, lines.last != costNotice { return false }
                    let destinations = lines.dropFirst().dropLast(costNotice == nil ? 0 : 1)
                    let displayed = destinations.flatMap { $0.split(whereSeparator: { $0.isWhitespace || $0 == "、" }).dropFirst() }
                    return displayed.map(String.init) == sites && sites.allSatisfy {
                        $0.range(of: #"^[a-z0-9.-]+\.[a-z]{2,}\z"#, options: .regularExpression) != nil
                    }
                }
                guard sites == nil else { return false }
                if operation == "find_in_page" { return UUID(uuidString: target) != nil }
                guard let url = URL(string: target), let host = url.host, !host.isEmpty,
                      url.user == nil, url.password == nil else { return false }
                return url.scheme == "https" || (operation == "web_fetch" && url.scheme == "http")
            }
            guard webLookup != true, sites == nil, target == nil else { return false }
            return ["mail_send", "wechat_send", "meeting_schedule", "mac_reminder_create"].contains(operation)
        }

        var activityLabel: String {
            if reviewsWebAccess { return "确认联网" }
            if ["browser", "chat-browser", "chat-handoff"].contains(kind) { return "Mac 浏览器" }
            return kind == "chat-app" ? "Mac 应用" : "Mac 命令"
        }

        var previewSymbol: String {
            if reviewsWebAccess { return "globe" }
            if title == "终端命令" { return "terminal" }
            return heading == nil ? "lock.shield" : "envelope"
        }
    }

    struct EditableField: Identifiable, Decodable, Sendable, Equatable {
        let key: String
        let label: String
        let value: String
        var multiline: Bool? = nil
        var id: String { key }
    }

    enum BrowserMode: String, Decodable, Sendable {
        case open, read
    }

    enum Action: Equatable {
        case command(MacProjectCommand, MacAuthorizedDirectory)
        case browser(URL, BrowserMode)
        case chatBrowser(String)
        case app(String)
    }

    struct Approval: Identifiable {
        let id: UUID
        let action: Action
        /// Set for coding-agent approvals that show a preview sheet instead of the plain alert.
        var proposal: Proposal? = nil
        var suggestedRecipient: String? = nil
        var displayFields: [EditableField]? {
            guard let suggestedRecipient, NativeChatMail.validRecipient(suggestedRecipient),
                  proposal?.matchesClarification() == true, let field = proposal?.fields?.first else { return proposal?.fields }
            return [.init(key: field.key, label: field.label, value: suggestedRecipient)]
        }
        var showsPreview: Bool { proposal?.preview?.isEmpty == false || proposal?.fields?.isEmpty == false }
    }

    struct Receipt {
        let output: String
        let status: String
        let attemptedNetwork: Bool
    }

    func enabledActions(supportsBrowserOpening: Bool, allowsBrowser: Bool) -> [String] {
        var actions = directory == nil ? [] : ["command"]
        if allowBotBrowser && allowsBrowser { actions += supportsBrowserOpening ? ["browser", "browser-open"] : ["browser"] }
        return actions
    }

    func setDirectory(_ selection: URL?) throws {
        let selected = try selection.map(MacAuthorizedDirectory.init)
        if let pending, case .command = pending.action { approve(pending.id, false) }
        stopCommand()
        directory = selected
    }

    func stopCommand() { commandTask?.cancel() }

    func approve(_ id: UUID, values: [String: String]) {
        guard pending?.id == id, let fields = pending?.proposal?.fields,
              fields.count == values.count, Set(fields.map(\.key)) == Set(values.keys),
              values.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              !BusinessFieldReview.needsEditing(values.map { (PrivacyDetector.isRecipient($0.key) ? .recipient : .toolArguments, $0.value) })
        else { approve(id, false); return }
        if pending?.proposal?.operation == "understand" {
            guard pending?.proposal?.matchesClarification() == true,
                  let to = values["to"], NativeChatMail.validRecipient(to) else { return }
        }
        if pending?.proposal?.operation == "mail_send" {
            guard let to = values["to"], let subject = values["subject"], let body = values["body"],
                  Proposal.validMailEdits(to: to, subject: subject, body: body) else { return }
        }
        editedValues[id] = values
        approve(id, true)
    }

    func approveAlways(_ id: UUID) {
        guard pending?.id == id, pending?.proposal?.allowsAlways == true else { return }
        alwaysApproved.insert(id)
        approve(id, true)
    }

    func approve(_ id: UUID, _ approved: Bool) {
        guard pending?.id == id else { return }
        let resolve = decision
        decision = nil
        pending = nil
        resolve?.resume(returning: approved)
    }

    func finishHandoff(_ id: UUID, resume: Bool) {
        guard handoff?.id == id else { return }
        let resolve = handoffDecision
        handoffDecision = nil
        handoff = nil
        resolve?.resume(returning: resume)
    }

    func resolveChatApproval(_ proposal: Proposal, expiresAt: Int64?, checkEvery interval: Duration,
                             suggestedRecipient: String? = nil,
                             whilePending: @escaping @MainActor () async -> Bool) async -> Receipt? {
        // The event reader is suspended while the sheet is open, including when the channel ends.
        let monitor = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { break }
                if !(await whilePending()), !Task.isCancelled {
                    approve(proposal.id, false)
                    finishHandoff(proposal.id, resume: false)
                    return false
                }
            }
            return true
        }
        let result = await resolve(proposal, expiresAt: expiresAt, suggestedRecipient: suggestedRecipient)
        monitor.cancel()
        return await monitor.value ? result : nil
    }

    func resolve(_ proposal: Proposal, expiresAt: Int64? = nil, suggestedRecipient: String? = nil) async -> Receipt {
        let remaining = expiresAt.map { Double($0) / 1000 - Date.now.timeIntervalSince1970 } ?? 280
        guard remaining > 0 else {
            return Receipt(output: "declined", status: "已失效", attemptedNetwork: false)
        }
        let limit = Duration.seconds(min(remaining, 300))
        if proposal.kind == "chat-handoff" {
            guard allowBotBrowser, handoff == nil, proposal.hasChatSession else {
                return Receipt(output: "unavailable", status: "不可用", attemptedNetwork: false)
            }
            let timeout = Task {
                do { try await Task.sleep(for: limit) } catch { return }
                finishHandoff(proposal.id, resume: false)
            }
            defer { timeout.cancel() }
            let resume = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled else { continuation.resume(returning: false); return }
                    handoffDecision = continuation
                    handoff = proposal
                }
            } onCancel: {
                Task { @MainActor in self.finishHandoff(proposal.id, resume: false) }
            }
            return Receipt(output: resume ? "resume-browser" : "declined",
                           status: resume ? "已交还模型" : "已取消", attemptedNetwork: false)
        }
        guard let action = action(for: proposal), pending == nil else {
            return Receipt(output: "The operation is unavailable.", status: "不可用", attemptedNetwork: false)
        }
        let allowed: Bool
        let editable = proposal.fields?.isEmpty == false
        defer {
            editedValues.removeValue(forKey: proposal.id)
            alwaysApproved.remove(proposal.id)
        }
        if proposal.reuseConsent == true && !editable {
            allowed = true
        } else {
            allowed = await confirm(proposal.id, action: action, limit: limit,
                                    proposal: editable || proposal.preview?.isEmpty == false ? proposal : nil,
                                    suggestedRecipient: suggestedRecipient)
        }
        if Task.isCancelled {
            return Receipt(output: "The operation was cancelled.", status: "已停止", attemptedNetwork: false)
        }
        guard allowed, action == self.action(for: proposal) else {
            return Receipt(output: "The user did not approve this operation.", status: "未获确认", attemptedNetwork: false)
        }
        var attemptedNetwork = false
        do {
            switch action {
            case .command(let command, let directory):
                let result = try await run(command, in: directory)
                let output = "Exit status: \(result.exitCode)\n" + result.output + (result.truncated ? "\n[Output clipped]" : "")
                return Receipt(output: output, status: result.exitCode == 0 ? "已完成" : "失败", attemptedNetwork: false)
            case .app:
                if let changed = editedValues.removeValue(forKey: proposal.id),
                   let data = try? JSONSerialization.data(withJSONObject: changed, options: [.sortedKeys]),
                   let json = String(data: data, encoding: .utf8) {
                    return Receipt(output: "allow-app-action-edited\n" + json, status: "已修改并确认", attemptedNetwork: false)
                }
                if editable { return Receipt(output: "declined", status: "未获确认", attemptedNetwork: false) }
                if alwaysApproved.remove(proposal.id) != nil {
                    return Receipt(output: "allow-app-action-always", status: "已授权（本对话）", attemptedNetwork: false)
                }
                return Receipt(output: "allow-app-action", status: "已授权", attemptedNetwork: false)
            case .chatBrowser:
                return Receipt(output: "allow-browser-action", status: "已授权", attemptedNetwork: false)
            case .browser(let url, .read):
                let output = try await MacWorkspaceBrowser.inspect(url) { attemptedNetwork = true }
                return Receipt(output: output, status: "已完成", attemptedNetwork: attemptedNetwork)
            case .browser(let url, .open):
                guard let openWorkspacePage else { throw NativeWorkbenchClient.Failure.offline }
                attemptedNetwork = true
                try await openWorkspacePage(url)
                return Receipt(output: "Opened the approved page in the ESPA Chromium panel.",
                               status: "已完成", attemptedNetwork: true)
            }
        } catch {
            let cancelled = error is CancellationError
            return Receipt(output: cancelled ? "The operation was cancelled." : "The approved operation failed.",
                           status: cancelled ? "已停止" : "失败", attemptedNetwork: attemptedNetwork)
        }
    }

    private func confirm(_ id: UUID, action: Action, limit: Duration, proposal: Proposal? = nil,
                         suggestedRecipient: String? = nil) async -> Bool {
        let timeout = Task {
            do { try await Task.sleep(for: proposal == nil ? min(limit, .seconds(55)) : limit) } catch { return }
            approve(id, false)
        }
        defer { timeout.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: false); return }
                decision = continuation
                pending = Approval(id: id, action: action, proposal: proposal, suggestedRecipient: suggestedRecipient)
            }
        } onCancel: {
            Task { @MainActor in self.approve(id, false) }
        }
    }

    func run(_ command: MacProjectCommand, in directory: MacAuthorizedDirectory) async throws -> MacProjectCommand.Result {
        guard !commandRunning, self.directory == directory else { throw CocoaError(.fileReadNoPermission) }
        let task = Task { try await command.run(in: directory) }
        commandTask = task
        commandRunning = true
        defer { commandTask = nil; commandRunning = false }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    private func action(for proposal: Proposal) -> Action? {
        if proposal.kind == "command", !commandRunning, let command = proposal.command, let directory {
            return .command(command, directory)
        }
        if proposal.kind == "chat-app", allowBotBrowser || !proposal.requiresWebAccess,
           let detail = proposal.detail, !detail.isEmpty { return .app(detail) }
        if proposal.kind == "chat-browser", allowBotBrowser, let detail = proposal.detail, !detail.isEmpty {
            return .chatBrowser(detail)
        }
        if proposal.kind == "browser", allowBotBrowser, let value = proposal.url,
           PrivacyMasker.isPublicText(value),
           let url = MacWorkspaceBrowser.address(value) {
            return .browser(url, proposal.mode ?? .read)
        }
        return nil
    }
}
#endif
