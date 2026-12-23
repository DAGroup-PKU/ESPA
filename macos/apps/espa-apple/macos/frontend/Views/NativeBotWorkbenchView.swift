// SPDX-License-Identifier: MIT
import AgentContracts
import CryptoKit
import DAPACore
import ImageIO
import MobileLLMUI
import PDFKit
import SwiftUI
import AppUI
import UniformTypeIdentifiers
import WebKit

struct NativeBotWorkbenchView: View {
    let request: NativeBotWorkbenchRequest
    let closePanel: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var scope: NativeWorkbenchScope

    init(container: AppContainer, request: NativeBotWorkbenchRequest, closePanel: (() -> Void)? = nil) {
        self.request = request
        self.closePanel = closePanel
        _scope = State(initialValue: NativeWorkbenchScope(container: container, request: request))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Label(request.composerDraft?.accountTask?.title ?? request.panel.title,
                          systemImage: request.panel.icon).scaledFont(.headline)
                        .accessibilityIdentifier("dapa.native-workbench." + request.panel.rawValue)
                    if request.composerDraft?.accountTask == nil, let bot = scope.bot {
                        Text(bot.name).scaledFont(.caption).foregroundStyle(.secondary)
                    }
                    if request.panel == .workspaceTask, scope.isLinked, !scope.isCurrent {
                        Label(interfaceText("工作区连接已断开"), systemImage: "wifi.slash")
                            .scaledFont(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Button(interfaceText("关闭")) {
                    if let closePanel { closePanel() }
                    else { dismiss() }
                }
                    .accessibilityIdentifier("dapa.close-bot-workbench")
            }
            .padding(14)
            Divider()
            if scope.isCurrent || (scope.isLinked && [.routines, .openWork, .workspaceTask].contains(request.panel)) {
                switch request.panel {
                case .memory: WorkbenchMemoryView(scope: scope)
                case .routines: WorkbenchRoutinesView(scope: scope)
                case .openWork: WorkbenchTasksView(scope: scope)
                case .workspaceTask:
                    let account = request.composerDraft?.accountTask
                    WorkbenchAutomationGate(scope: scope, permission: account?.usesWorkbenchModel == false ? .macApps : .workspace) {
                        if let draft = request.composerDraft, let action = account, !action.usesWorkbenchModel {
                            WorkbenchAccountTaskView(scope: scope, draft: draft, action: action)
                        } else {
                            WorkbenchLumiTaskView(scope: scope)
                        }
                    }
                case .files: WorkbenchFilesView(scope: scope)
                case .computer: WorkbenchComputerView(scope: scope)
                }
            } else {
                ContentUnavailableView(interfaceText("工作区不可用"), systemImage: "desktopcomputer",
                    description: Text(interfaceText("请连接此 Bot 所属的 Mac，并确认 Bot 可用。")))
            }
        }
        #if os(macOS)
        .frame(minWidth: closePanel == nil ? 520 : 0, minHeight: closePanel == nil ? 440 : 0)
        .background(.background)
        #endif
    }
}

@MainActor
private final class NativeWorkbenchScope {
    let container: AppContainer
    let request: NativeBotWorkbenchRequest
    let client = NativeWorkbenchClient()

    init(container: AppContainer, request: NativeBotWorkbenchRequest) {
        self.container = container
        self.request = request
    }

    var bot: NativeChatBot? {
        let workspace = container.nativeWorkspace
        guard workspace.workspaceID == request.workspaceID else { return nil }
        return workspace.bots.first { $0.id == request.botID }
    }

    var isCurrent: Bool {
        container.nativeWorkspace.online && isLinked
    }

    var isLinked: Bool { bot?.workbenchLinked == true && bot?.archived == false }

    var submissionIsCurrent: Bool {
        request.conversationID == nil || request.panel != .workspaceTask ||
            (conversation != nil && container.chat.activeID == request.conversationID)
    }

    var conversation: Conversation? {
        guard let id = request.conversationID, let chat = container.chat.conversation(id: id) else { return nil }
        guard request.accountTaskRouting ||
                (request.panel == .workspaceTask && chat.botID == nil) ||
                (chat.hostWorkspaceID == request.workspaceID && chat.botID == request.botID) else { return nil }
        return chat
    }

    func call<Output: Decodable>(_ operation: String, _ input: [String: JSONValue] = [:],
                                 beforeSend: (() throws -> Void)? = nil,
                                 inspection: ((PrivacySummary?) -> Void)? = nil,
                                 payloadReceipt: ((Int, Int) -> Void)? = nil) async throws -> Output {
        guard isCurrent else { throw NativeWorkbenchClient.Failure.changed }
        let disabling: Bool
        if case .bool(false) = input["active"], input.count == 2, input["routineId"] != nil { disabling = true }
        else { disabling = false }
        if operation == "task.start" || operation == "task.answer" || operation == "task.browserAction"
            || operation == "routines.testRun" || operation == "routines.create" || (operation == "routines.update" && !disabling)
            || (operation.hasPrefix("account.") && operation != "account.mailCancel") {
            guard container.nativeWorkspace.privacyMaskingVersion == 1 else { throw NativeWorkbenchClient.Failure.unsupported }
            if !submissionIsCurrent {
                throw NativeWorkbenchClient.Failure.changed
            }
        }
        let output: Output = try await client.call(operation, workspaceID: request.workspaceID,
                                                  botID: request.botID, input: input, conversationID: request.conversationID,
                                                  requireReceipt: container.nativeWorkspace.supportsToolReceipts,
                                                  beforeSend: beforeSend, inspection: inspection, payloadReceipt: payloadReceipt)
        guard isCurrent else { throw NativeWorkbenchClient.Failure.changed }
        return output
    }

    func takeControl(isRequested: () -> Bool = { true }) async throws -> WorkbenchControlCoordinator.Grant {
        let key = WorkbenchControlCoordinator.Key(origin: client.controlOrigin, workspaceID: request.workspaceID,
                                                  botID: request.botID)
        return try await WorkbenchControlCoordinator.shared.acquire(for: key, isCurrent: { isCurrent },
                                                                     isRequested: isRequested, request: {
            try await self.client.call("computer.takeover", workspaceID: self.request.workspaceID, botID: self.request.botID)
        }, release: { await self.releaseLease($0) })
    }

    private func releaseLease(_ leaseID: String) async {
        let _: WorkbenchOK? = try? await client.call("computer.release", workspaceID: request.workspaceID,
                                                      botID: request.botID, input: ["leaseId": .string(leaseID)])
    }
}

private struct WorkbenchOK: Decodable { let ok: Bool }

private struct WorkbenchAutomationGate<Content: View>: View {
    let scope: NativeWorkbenchScope
    let permission: NativeAutomationPermission
    @ViewBuilder let content: () -> Content
    @State private var authorized = false
    @State private var checking = true
    @State private var askPermission = false
    @State private var error: String?

    var body: some View {
        Group {
            if authorized {
                content()
            } else if checking {
                ProgressView(interfaceText("正在检查授权")).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label(permission.title, systemImage: "hand.raised")
                } description: {
                    Text(error ?? interfaceText("此任务正在等待你的授权。"))
                } actions: {
                    Button(error == nil ? interfaceText("查看并授权") : interfaceText("重新检查")) {
                        if error == nil { askPermission = true }
                        else { Task { await loadPermission() } }
                    }
                    .disabled(!scope.isCurrent)
                    .accessibilityIdentifier("dapa.automation.review")
                }
            }
        }
        .task(id: scope.isCurrent) {
            guard scope.isCurrent else {
                if !authorized { checking = false }
                return
            }
            await loadPermission()
        }
        .alert(interfaceText("允许自动控制") + permission.title + "？", isPresented: $askPermission) {
            Button(interfaceText("暂不允许"), role: .cancel) {}
            Button(interfaceText("允许自动控制")) { Task { await grantPermission() } }
                .accessibilityIdentifier("dapa.automation.allow")
        } message: {
            Text(permission.consentMessage + interfaceText(" 此授权仅适用于当前设备，可在「设置 → Data & Privacy」撤销。"))
        }
    }

    private func loadPermission() async {
        checking = true
        defer { checking = false }
        do {
            let state: NativeAutomationPermissions = try await scope.call("automation.status")
            try Task.checkCancellation()
            error = nil
            authorized = state.allows(permission)
            askPermission = !authorized
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func grantPermission() async {
        checking = true
        defer { checking = false }
        do {
            let state: NativeAutomationPermissions = try await scope.call("automation.set", [
                "scope": .string(permission.rawValue), "allowed": .bool(true)
            ])
            authorized = state.allows(permission)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct WorkbenchAccountTaskView: View {
    struct MailAccount: Decodable { let name: String; let addresses: [String] }
    struct MeetingStatus: Decodable { let authorized: Bool; let authorizing: Bool? }
    struct Receipt: Decodable {
        struct Email: Decodable {
            let sender, subject, received, excerpt: String
        }
        let status: String
        let messages: [Email]?
        let meeting_code, join_url: String?
        let subject, start, end: String?
        let appName: String?
    }

    let scope: NativeWorkbenchScope
    let draft: NativeWorkbenchComposerDraft
    let action: NativeAccountTask
    struct ScheduledMail: Decodable, Identifiable {
        let nonce, subject, sendAt, status: String
        let deliveryReceipt: NativeToolReceipt?
        var id: String { nonce }
        func statusLabel(workspaceID: String, botID: String) -> String {
            if let deliveryReceipt {
                guard deliveryReceipt.version == 1, deliveryReceipt.workspaceId == workspaceID, deliveryReceipt.botId == botID,
                      deliveryReceipt.conversationId == nil,
                      deliveryReceipt.deviceId == "local-mac", deliveryReceipt.operation == "account.mailSend",
                      deliveryReceipt.callId == "delivery-" + nonce.lowercased(), deliveryReceipt.runId.hasPrefix("scheduled-mail-"),
                      deliveryReceipt.effect == "write" else { return interfaceText("工作区返回的记录无法验证。") }
                if deliveryReceipt.status == .uncertain { return interfaceText("请在 Mac 邮件中核对") }
                if deliveryReceipt.status == .failed { return interfaceText("未能提交至 Mac 邮件账户") }
                if deliveryReceipt.status == .cancelled { return interfaceText("已取消") }
            }
            return switch status {
            case "scheduled": interfaceText("待发送")
            case "submitted": interfaceText("已交给邮件账户")
            case "cancelled": interfaceText("已取消")
            case "blocked": interfaceText("授权已失效")
            default: interfaceText("请在 Mac 邮件中核对")
            }
        }
    }
    @State private var scheduledMail: [ScheduledMail]?
    @State private var sendLater: Bool
    @State private var prepareFailed = false
    @State private var sender = ""
    @State private var addresses: [String] = []
    @State private var recipient: String
    @State private var subject: String
    @State private var bodyText: String
    @State private var start: Date
    @State private var end: Date
    @State private var timeSpecified: Bool
    @State private var authorized = false
    @State private var retryAfterAuthorization: UUID?
    @State private var meetingAuthorizationPending = false
    @State private var missingMailAccount = false
    @State private var busy = true
    @State private var attempted = false
    @State private var prepared = false
    @State private var notice: String?
    @State private var result: String?

    init(scope: NativeWorkbenchScope, draft: NativeWorkbenchComposerDraft, action: NativeAccountTask) {
        self.scope = scope
        self.draft = draft
        self.action = action
        let mail = NativeAccountTask.mailFields(in: draft.originalText)
        let meeting = NativeAccountTask.meetingDraft(in: draft.text)
        let defaultStart = Date().addingTimeInterval(3600)
        let scheduled = action == .mailSend && NativeAccountTask.isScheduledMail(in: draft.originalText)
        let sendTime = scheduled ? NativeAccountTask.mailSendTime(in: draft.originalText) : nil
        _sendLater = State(initialValue: scheduled)
        _recipient = State(initialValue: mail.recipient)
        _subject = State(initialValue: action == .meeting ? meeting?.title ?? "腾讯会议" : mail.subject)
        _bodyText = State(initialValue: mail.body)
        _start = State(initialValue: meeting?.start ?? sendTime ?? defaultStart)
        _end = State(initialValue: meeting?.end ?? defaultStart.addingTimeInterval(3600))
        _timeSpecified = State(initialValue: meeting != nil || sendTime != nil)
    }

    var body: some View {
        Form {
            Section(action.title) {
                if action == .meeting {
                    TextField(interfaceText("会议主题"), text: $subject)
                    DatePicker(interfaceText("开始时间"), selection: $start)
                        .onChange(of: start) { old, new in
                            let duration = end.timeIntervalSince(old)
                            if (60...43_200).contains(duration) { end = new.addingTimeInterval(duration) }
                        }
                    DatePicker(interfaceText("结束时间"), selection: $end)
                    Toggle(interfaceText("确认日期和时间"), isOn: $timeSpecified)
                } else if action == .openApp {
                    LabeledContent(interfaceText("应用"), value: NativeAccountTask.appName(in: draft.text))
                } else if action != .mailQueue {
                    Picker(interfaceText("邮件账号"), selection: $sender) {
                        Text(interfaceText("选择账号")).tag("")
                        ForEach(addresses, id: \.self) { address in Text(address).tag(address) }
                    }
                    if action == .mailSend {
                        TextField(interfaceText("收件人"), text: $recipient)
                        TextField(interfaceText("主题"), text: $subject)
                        TextField(interfaceText("正文"), text: $bodyText, axis: .vertical)
                        Toggle(interfaceText("定时发送"), isOn: $sendLater)
                        if sendLater {
                            DatePicker(interfaceText("发送时间"), selection: $start)
                            Toggle(interfaceText("确认发送时间"), isOn: $timeSpecified)
                            Text(interfaceText("由已配对的 Mac 执行。若到时主机离线，会在恢复运行后发送。")).scaledFont(.footnote)
                        }
                    }
                }
            }
            .disabled(busy || attempted)
            ChatDraftPrivacyAdvisory(fields: accountFields)
            if !attempted && (action == .mailSend || action == .meeting) && BusinessFieldReview.needsEditing(accountFields) {
                Text(BusinessFieldReview.warning).scaledFont(.caption).foregroundStyle(.red)
            }
            if let notice { Text(notice).foregroundStyle(.secondary) }
            if let result { SensitiveChatText.plain(result).textSelection(.enabled) }
            if busy {
                ProgressView()
            } else if prepareFailed {
                Button(interfaceText("重新检查连接和账户")) { Task { await prepare() } }
                    .disabled(!scope.isCurrent)
            } else if !attempted && action == .meeting && !authorized {
                Button(meetingAuthorizationPending ? interfaceText("等待在 Mac 上确认授权") : interfaceText("开始腾讯会议授权")) {
                    Task { await beginMeetingAuthorization() }
                }
                .disabled(!scope.isCurrent || meetingAuthorizationPending)
                .accessibilityIdentifier("dapa.account-task.meeting-authorize")
                Button(interfaceText("重新检查授权")) { Task { await prepare() } }
                    .disabled(!scope.isCurrent)
                    .accessibilityIdentifier("dapa.account-task.recheck")
            } else if !attempted && action != .openApp && action != .mailQueue {
                if missingMailAccount {
                    Button(interfaceText("在 Mac 打开邮件")) { Task { await openMailApp() } }
                        .disabled(!scope.isCurrent)
                    Button(interfaceText("重新检查发件账户")) { Task { await prepare() } }
                        .disabled(!scope.isCurrent)
                }
                Button(action == .mailRead ? interfaceText("查看邮件") : sendLater ? interfaceText("确认定时发送") : interfaceText("确认") + action.title) {
                    guard let confirmed = prepareExecution() else { return }
                    Task { await execute(confirmed) }
                }
                .disabled(!canExecute || ((action == .mailSend || action == .meeting) && BusinessFieldReview.needsEditing(accountFields)))
                .accessibilityIdentifier("dapa.account-task.confirm")
            }
            if action == .mailSend || action == .mailQueue {
                Section(interfaceText("定时邮件")) {
                    Button(interfaceText("查看或刷新定时邮件")) { Task { await refreshScheduled() } }
                    if let scheduledMail {
                        if scheduledMail.isEmpty { Text(interfaceText("当前没有定时邮件")) }
                        ForEach(scheduledMail) { mail in
                            VStack(alignment: .leading) {
                                Text(mail.subject)
                                Text((try? Date(mail.sendAt, strategy: .iso8601).formatted()) ?? mail.sendAt)
                                Text(mail.statusLabel(workspaceID: scope.request.workspaceID, botID: scope.request.botID))
                                if mail.status == "scheduled" {
                                    Button(interfaceText("取消定时发送")) {
                                        Task {
                                            do {
                                                let _: Receipt = try await scope.call("account.mailCancel", ["nonce": .string(mail.id)])
                                                await refreshScheduled()
                                            } catch { notice = error.localizedDescription }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .disabled(busy || !scope.isCurrent)
            }
        }
        .formStyle(.grouped)
        .task {
            guard !prepared else { return }
            prepared = true
            await prepare()
        }
        .task(id: meetingAuthorizationPending) {
            guard meetingAuthorizationPending else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(3))
                    let status: MeetingStatus = try await scope.call("account.meetingStatus")
                    if status.authorizing == true { continue }
                    await prepare()
                    return
                } catch { return }
            }
        }
    }

    private func refreshScheduled() async {
        do { scheduledMail = try await scope.call("account.mailScheduled") }
        catch { scheduledMail = nil; notice = error.localizedDescription }
    }

    private var canExecute: Bool {
        guard scope.isCurrent, authorized, !busy, !attempted else { return false }
        switch action {
        case .mailRead: return !sender.isEmpty
        case .mailSend:
            return !sender.isEmpty && recipient.range(of: #"^[^\s<>@,;]+@[^\s<>@,;]+\.[^\s<>@,;]+$"#, options: .regularExpression) != nil
                && !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && subject.utf16.count <= 240
                && !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && bodyText.utf16.count <= 32000
                && (!sendLater || (timeSpecified && start > .now))
        case .meeting: return timeSpecified && !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && subject.utf16.count <= 120 && start > .now && (60...43_200).contains(end.timeIntervalSince(start))
        case .openApp: return !NativeAccountTask.appName(in: draft.text).isEmpty
        case .mailQueue, .flightSearch, .flightPurchase: return false
        }
    }

    private var operation: ChatTransferRecord.WorkspaceOperation {
        switch action {
        case .mailRead, .mailQueue: .mailRead
        case .mailSend: .mailSend
        case .openApp: .openApp
        default: .meetingSchedule
        }
    }

    private var accountFields: [(PrivacySource, String)] {
        switch action {
        case .mailSend: [(.toolArguments, sender), (.recipient, recipient), (.toolArguments, subject), (.toolArguments, bodyText)]
        case .meeting: [(.toolArguments, subject)]
        case .mailRead: [(.toolArguments, sender)]
        case .openApp: [(.toolArguments, NativeAccountTask.appName(in: draft.text))]
        default: []
        }
    }

    private func taskRecord(_ change: (inout ChatTransferRecord) -> Void) {
        scope.updateTransfer(draft.id.uuidString, model: nil) { record in
            record.workspaceOperation = operation
            if record.executedOn == nil { record.executedOn = .mac }
            change(&record)
        }
    }

    private func prepare() async {
        busy = true
        prepareFailed = false
        authorized = false
        taskRecord { $0.statusDetail = "正在准备" + action.title }
        do {
            if action == .mailQueue {
                scheduledMail = try await scope.call("account.mailScheduled")
                notice = nil
                busy = false
                taskRecord { $0.state = .completed; $0.statusDetail = "已读取定时邮件" }
                scope.container.chat.clearSubmittedAccountDraft(draft)
                return
            }
            if action == .meeting {
                let status: MeetingStatus = try await scope.call("account.meetingStatus")
                authorized = status.authorized
                meetingAuthorizationPending = status.authorizing == true
                notice = authorized ? nil : (meetingAuthorizationPending
                    ? interfaceText("请在 Mac 的腾讯会议官方页面确认授权。")
                    : interfaceText("腾讯会议预约接口尚未授权。启动授权后，请在 Mac 的腾讯会议官方页面确认。"))
            } else if action == .openApp {
                authorized = true
            } else {
                let accounts: [MailAccount] = try await scope.call("account.mailAccounts")
                addresses = Array(Set(accounts.flatMap(\.addresses))).sorted()
                let requested = NativeAccountTask.mailFields(in: draft.originalText).sender
                let matching = accounts.flatMap { account in
                    account.name.caseInsensitiveCompare(requested) == .orderedSame ? account.addresses :
                        account.addresses.filter { $0.caseInsensitiveCompare(requested) == .orderedSame }
                }
                let matchingAddresses = Set(matching)
                if matchingAddresses.count == 1, let address = matchingAddresses.first { sender = address }
                else if requested.isEmpty, addresses.count == 1 { sender = addresses[0] }
                else if !addresses.contains(sender) || !requested.isEmpty { sender = "" }
                authorized = !addresses.isEmpty
                missingMailAccount = !authorized || (!requested.isEmpty && matchingAddresses.isEmpty)
                notice = missingMailAccount ? interfaceText("请在 Mac 邮件的「添加账户」中登录要使用的邮箱，再重新检查。") : nil
            }
            taskRecord {
                $0.state = .pending
                $0.statusDetail = authorized && !missingMailAccount ? "等待核对" : notice
            }
        } catch {
            notice = error.localizedDescription
            prepareFailed = true
            taskRecord { $0.state = .failed; $0.statusDetail = "账户准备失败" }
        }
        busy = false
        if (action == .mailRead || action == .openApp), let request = prepareExecution() { await execute(request) }
    }

    private func beginMeetingAuthorization() async {
        busy = true
        defer { busy = false }
        do {
            let receipt: Receipt = try await scope.call("account.meetingAuthorize")
            if receipt.status == "authorized" {
                await prepare()
            } else if receipt.status == "waiting" {
                notice = interfaceText("请在 Mac 的腾讯会议官方页面确认授权。")
                meetingAuthorizationPending = true
            } else {
                notice = interfaceText("暂时无法启动腾讯会议授权。")
            }
        } catch { notice = error.localizedDescription }
    }

    private func openMailApp() async {
        busy = true
        defer { busy = false }
        do {
            let _: Receipt = try await scope.call("account.openApp", ["name": .string("Mail")])
            notice = interfaceText("请在 Mac 邮件中添加并登录发件账户，随后重新检查。")
        } catch { notice = error.localizedDescription }
    }

    // Capture the exact fields and prevent a second confirmation before starting asynchronous delivery.
    private func prepareExecution() -> (name: String, args: [String: JSONValue])? {
        guard canExecute else { return nil }
        if (action == .mailSend || action == .meeting) && BusinessFieldReview.needsEditing(accountFields) {
            notice = BusinessFieldReview.warning
            return nil
        }
        let name: String
        var args: [String: JSONValue]
        switch action {
        case .mailRead:
            name = "account.mailRecent"
            args = ["address": .string(sender)]
        case .mailSend:
            name = sendLater ? "account.mailSchedule" : "account.mailSend"
            args = ["sender": .string(sender), "recipient": .string(recipient), "subject": .string(subject),
                    "body": .string(bodyText)]
            if sendLater {
                args["sendAt"] = .string(start.ISO8601Format())
                args["nonce"] = .string(draft.id.uuidString)
            }
        case .meeting:
            name = "account.meetingSchedule"
            args = ["subject": .string(subject), "start": .string(start.ISO8601Format()), "end": .string(end.ISO8601Format())]
            if let retryAfterAuthorization { args["nonce"] = .string(retryAfterAuthorization.uuidString) }
        case .openApp:
            name = "account.openApp"
            args = ["name": .string(NativeAccountTask.appName(in: draft.text))]
        case .mailQueue, .flightPurchase, .flightSearch:
            return nil
        }
        busy = true
        attempted = true
        return (name, args)
    }

    private func execute(_ confirmed: (name: String, args: [String: JSONValue])) async {
        defer { busy = false }
        let preview = PrivacySummary.combine(accountFields.enumerated().map { index, field in
            PrivacyDetector.scan(field.1, source: field.0, field: index).summary
        })
        taskRecord {
            $0.state = .generating
            $0.statusDetail = "正在" + action.title
            $0.privacyPreview = preview
            $0.privacyInspection = nil
        }
        do {
            let receipt: Receipt = try await scope.call(confirmed.name, confirmed.args, inspection: { inspection in
                if scope.isCurrent { taskRecord { $0.privacyInspection = inspection } }
            }) { sent, received in
                taskRecord { $0.sentBytes = sent; $0.receivedBytes = received }
            }
            let success: Bool
            switch (action, receipt.status) {
            case (.mailRead, "found"):
                let rows = receipt.messages ?? []
                let day = NativeAccountTask.mailReadDay(in: draft.originalText)
                let matching = day.map { day in
                    rows.filter { NativeAccountTask.mailReceivedDay($0.received) == day }
                } ?? rows
                let summaries = matching.map {
                    "\($0.subject)\n\($0.sender) · \($0.received)\n\($0.excerpt)"
                }.joined(separator: "\n\n")
                if rows.isEmpty {
                    result = "收件箱暂无邮件"
                } else if let day {
                    let count = "已核对最近 \(rows.count) 封邮件"
                    result = matching.isEmpty
                        ? "\(count)，其中没有可确认在 \(day) 收到的邮件。"
                        : "\(day) 收件摘要 · \(count)，其中 \(matching.count) 封符合日期。\n\n" + summaries
                } else {
                    result = summaries
                }
                success = true
            case (.mailSend, "scheduled"):
                result = "已安排在" + start.formatted(date: .abbreviated, time: .shortened) + "由 Mac 发送。"
                success = true
                await refreshScheduled()
            case (.mailSend, "submitted"):
                result = interfaceText("邮件已交给 Mac 邮件账户，尚无投递回执。")
                success = true
            case (.meeting, "authorization_required"):
                retryAfterAuthorization = UUID()
                attempted = false
                authorized = false
                meetingAuthorizationPending = false
                notice = interfaceText("腾讯会议授权已过期。请重新授权后确认预约。")
                taskRecord { $0.state = .pending; $0.statusDetail = "等待重新授权" }
                return
            case (.meeting, "verified"):
                let confirmedStart = receipt.start.flatMap { try? Date($0, strategy: .iso8601) } ?? start
                let confirmedEnd = receipt.end.flatMap { try? Date($0, strategy: .iso8601) } ?? end
                result = [
                    "腾讯会议已预约并回查确认。",
                    "会议主题：" + (receipt.subject ?? subject),
                    "开始时间：" + confirmedStart.formatted(date: .abbreviated, time: .shortened),
                    "结束时间：" + confirmedEnd.formatted(date: .abbreviated, time: .shortened),
                    receipt.meeting_code.map { "会议号：" + $0 },
                    receipt.join_url.map { "入会链接：" + $0 }
                ].compactMap { $0 }.joined(separator: "\n")
                success = true
            case (.openApp, "opened"):
                result = "已在 Mac 打开" + (receipt.appName.map { " " + $0 } ?? "应用")
                success = true
            default:
                result = receipt.status == "authorization_required" ? "请检查账户授权。" :
                    "执行结果待核对。" + (receipt.meeting_code.map { " 会议号 " + $0 } ?? "")
                success = false
            }
            taskRecord {
                $0.state = success ? .completed : .interrupted
                switch (action, receipt.status) {
                case (.mailSend, "submitted"): $0.statusDetail = interfaceText("已交给邮件账户")
                case (.mailSend, "scheduled"): $0.statusDetail = "已安排定时发送"
                default: $0.statusDetail = success ? "已完成" : "结果待核对"
                }
                $0.externalToolActivity = true
                if action == .meeting && success { $0.executedOn = .cloud }
            }
            if success { scope.container.chat.clearSubmittedAccountDraft(draft) }
        } catch {
            notice = error.localizedDescription
            if action == .mailSend && sendLater {
                await refreshScheduled()
                if let scheduledMail, !scheduledMail.contains(where: { $0.nonce == draft.id.uuidString }) { attempted = false }
            }
            taskRecord {
                if let failure = error as? NativeWorkbenchClient.Failure, case .receipt(let receipt) = failure,
                   receipt.status == .failed || receipt.status == .cancelled {
                    $0.state = receipt.status == .cancelled ? .cancelled : .failed
                    $0.statusDetail = receipt.message
                } else {
                    $0.state = .interrupted
                    $0.statusDetail = "结果待核对"
                }
            }
        }
    }

}

private struct WorkbenchFailure: View {
    let error: String
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(interfaceText("暂时无法读取"), systemImage: "exclamationmark.circle")
        } description: {
            Text(error)
        } actions: {
            Button(interfaceText("重试"), action: retry).buttonStyle(.bordered)
        }
    }
}

private struct WorkbenchListState<Item> {
    var items: [Item]?
    var error: String?
}

private struct WorkbenchMemoryDocument: Decodable, Identifiable {
    let id: String
    let path: String
    let content: String
    let revision: Int64
}

private struct WorkbenchMemoryView: View {
    let scope: NativeWorkbenchScope
    @State private var state = WorkbenchListState<WorkbenchMemoryDocument>()
    @State private var edit: WorkbenchMemoryDocument?

    var body: some View {
        Group {
            if let records = state.items, !records.isEmpty {
                List(records) { item in
                    Button {
                        edit = item
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(item.path, systemImage: "doc.text")
                            if !item.content.isEmpty {
                                Text(item.content).lineLimit(2).scaledFont(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            } else if let error = state.error {
                WorkbenchFailure(error: error) { Task { await load() } }
            } else if state.items != nil {
                ContentUnavailableView(interfaceText("暂无 Bot 记忆"), systemImage: "book")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .sheet(item: $edit) { document in
            WorkbenchMemoryEditor(document: document, scope: scope) { saved in
                if let index = state.items?.firstIndex(where: { $0.id == saved.id }) {
                    state.items?[index] = saved
                }
            }
        }
    }

    private func load() async {
        do {
            state.items = try await scope.call("memory.list")
            state.error = nil
        } catch is CancellationError {} catch {
            state.error = error.localizedDescription
            state.items = nil
        }
    }
}

private struct WorkbenchMemoryEditor: View {
    let scope: NativeWorkbenchScope
    let onSave: (WorkbenchMemoryDocument) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var document: WorkbenchMemoryDocument
    @State private var text: String
    @State private var error: String?
    @State private var saving = false
    @State private var revisionNeedsReview = false
    @State private var newerDocument: WorkbenchMemoryDocument?
    @State private var confirmReload = false

    init(document: WorkbenchMemoryDocument, scope: NativeWorkbenchScope, onSave: @escaping (WorkbenchMemoryDocument) -> Void) {
        self.scope = scope
        self.onSave = onSave
        _document = State(initialValue: document)
        _text = State(initialValue: document.content)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 8) {
                TextEditor(text: $text).scaledFont(.body, design: .monospaced).padding(8)
                    .accessibilityIdentifier("dapa.memory.content")
                if let error { Text(error).scaledFont(.caption).foregroundStyle(.red).padding(8) }
                if let newerDocument {
                    DisclosureGroup(interfaceText("工作区版本 \(newerDocument.revision)")) {
                        ScrollView {
                            Text(verbatim: newerDocument.content).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 145)
                        if revisionNeedsReview {
                            Button(interfaceText("按此版本继续编辑")) { confirmReload = true }
                        }
                    }
                    .padding(.horizontal, 8)
                    if !revisionNeedsReview {
                        Text(interfaceText("已采用版本 \(document.revision)，草稿已保留。"))
                            .scaledFont(.caption).foregroundStyle(.secondary).padding(.horizontal, 8)
                    }
                } else if revisionNeedsReview {
                    Button(interfaceText("重新读取工作区版本")) {
                        Task {
                            guard !saving else { return }
                            saving = true
                            await loadConflictingRevision()
                            saving = false
                        }
                    }.disabled(saving).padding(8)
                }
            }
            .navigationTitle(document.path)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(interfaceText("取消")) { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(interfaceText("保存")) { Task { await save() } }
                        .disabled(saving || text == document.content || revisionNeedsReview)
                }
            }
            .confirmationDialog(interfaceText("按新版本继续编辑？"), isPresented: $confirmReload, titleVisibility: .visible) {
                Button(interfaceText("保留草稿并采用新版本")) {
                    guard let newerDocument else { return }
                    document = newerDocument
                    revisionNeedsReview = false
                    error = nil
                    onSave(newerDocument)
                }
            } message: {
                Text(interfaceText("当前草稿和工作区版本都会保留供比较。请合并需要的修改。下次保存会按此版本检查冲突。"))
            }
        }
        .interactiveDismissDisabled(saving || text != document.content)
        #if os(macOS)
        .frame(minWidth: 490, minHeight: 340)
        #endif
    }

    private func save() async {
        guard !saving, !revisionNeedsReview, text != document.content else { return }
        saving = true
        defer { saving = false }
        do {
            let saved: WorkbenchMemoryDocument = try await scope.call("memory.update", [
                "documentId": .string(document.id), "content": .string(text),
                "expectedRevision": .integer(document.revision)
            ])
            onSave(saved)
            dismiss()
        } catch NativeWorkbenchClient.Failure.rejected("workbench_conflict") {
            revisionNeedsReview = true
            await loadConflictingRevision()
        } catch { self.error = error.localizedDescription }
    }

    private func loadConflictingRevision() async {
        let latest: [WorkbenchMemoryDocument]? = try? await scope.call("memory.list")
        newerDocument = latest?.first { $0.id == document.id && $0.revision != document.revision }
        error = newerDocument == nil ? interfaceText("暂时无法读取此记忆的新版本。当前修改仍在编辑框。")
            : interfaceText("编辑期间此记忆已更新。当前修改仍在编辑框。")
    }
}

private struct WorkbenchRoutine: Decodable, Identifiable {
    let id: String
    let name: String
    let prompt: String
    let crons: [String]
    let timezone: String
    let active: Bool
    let notify: Bool
    let editable: Bool?
    let nextRunAt: String?
    let modelId: String?
    let nativeLumiBound: Bool?
    let webhookEnabled: Bool?
    let githubEnabled: Bool?
    let messageProvider: String?
    let emailSenders: String?
    let watch: JSONValue?

    var usesLegacyTrigger: Bool {
        webhookEnabled == true || githubEnabled == true || messageProvider != nil || emailSenders != nil || watch != nil
            || crons.isEmpty || crons.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "@once" }
    }
}

private struct WorkbenchRoutineHistory: Decodable {
    struct Run: Decodable, Identifiable {
        let id: String
        let status: String
        let createdAt: String
    }
    struct Cursor: Decodable {
        let id: String
        let createdAt: String
    }
    let runs: [Run]
    let nextCursor: Cursor?
}

private struct WorkbenchRoutinesView: View {
    let scope: NativeWorkbenchScope
    @State private var state = WorkbenchListState<WorkbenchRoutine>()
    @State private var editor: RoutineEditorTarget?
    @State private var history: WorkbenchRoutine?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button(interfaceText("新建例程"), systemImage: "plus") { editor = RoutineEditorTarget() }
                    .disabled(state.items == nil)
            }.padding(.horizontal, 12).padding(.vertical, 8)
            if let records = state.items, !records.isEmpty {
                List(records) { row in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(row.name).scaledFont(.headline)
                            Spacer()
                            Text(row.active ? interfaceText("已启用") : interfaceText("已暂停")).scaledFont(.caption).foregroundStyle(.secondary)
                        }
                        if let next = row.nextRunAt, row.active {
                            Text(interfaceText("下次运行 \(workbenchDateLabel(next))")).scaledFont(.caption)
                        }
                        if row.nativeLumiBound == true, let model = row.modelId {
                            Text("LUMI · \(model)").scaledFont(.caption).foregroundStyle(.secondary)
                        } else if row.usesLegacyTrigger {
                            Text(interfaceText("旧版触发方式")).scaledFont(.caption).foregroundStyle(.secondary)
                        }
                        HStack {
                            Button(interfaceText("运行记录")) { history = row }
                            if row.editable != false {
                                Button(interfaceText("编辑")) { editor = RoutineEditorTarget(routine: row) }
                            }
                        }.buttonStyle(.borderless)
                    }
                }
            } else if let error = state.error {
                WorkbenchFailure(error: error) { Task { await load() } }
            } else if state.items != nil {
                ContentUnavailableView(interfaceText("暂无例程"), systemImage: "clock.arrow.circlepath")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .sheet(item: $editor) { target in
            WorkbenchRoutineEditor(scope: scope, target: target) { await load() }
        }
        .sheet(item: $history) { target in
            WorkbenchRoutineRunsView(scope: scope, routine: target)
        }
    }

    private func load() async {
        do {
            state.items = try await scope.call("routines.list")
            state.error = nil
        } catch is CancellationError {} catch {
            state.items = nil
            state.error = error.localizedDescription
        }
    }
}

private struct RoutineEditorTarget: Identifiable {
    let id = UUID()
    var routine: WorkbenchRoutine?
}

private struct WorkbenchRoutineEditor: View {
    let scope: NativeWorkbenchScope
    let target: RoutineEditorTarget
    let onSave: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var prompt = ""
    @State private var cron = ""
    @State private var timezone = TimeZone.current.identifier
    @State private var enabled = false
    @State private var notify = true
    @State private var error: String?
    @State private var testReceipt: String?
    @State private var testNonce: (modelID: String, nonce: String)?
    @State private var saving = false
    @State private var testing = false
    @State private var confirmDelete = false
    @State private var confirmTest = false
    @State private var models: [WorkbenchModel]?
    @State private var selectedModel = ""

    private var isLegacy: Bool { target.routine?.usesLegacyTrigger == true }
    private var canUseSelectedModel: Bool { models?.contains { $0.id == selectedModel } == true }

    var body: some View {
        NavigationStack {
            Form {
                TextField(interfaceText("名称"), text: $name)
                    .accessibilityIdentifier("dapa.routine.name")
                    .disabled(isLegacy)
                TextField(interfaceText("任务内容"), text: $prompt, axis: .vertical).lineLimit(3...8).disabled(isLegacy)
                    .accessibilityIdentifier("dapa.routine.prompt")
                Section(interfaceText("时间表")) {
                    TextField(interfaceText("Cron（每行一个）"), text: $cron, axis: .vertical).lineLimit(2...5)
                        .accessibilityIdentifier("dapa.routine.cron")
                    TextField(interfaceText("时区"), text: $timezone).autocorrectionDisabled()
                    Toggle(interfaceText("通知"), isOn: $notify)
                    Text(interfaceText("例如 0 9 * * 1-5 表示工作日 09:00。")).scaledFont(.caption).foregroundStyle(.secondary)
                }
                .disabled(isLegacy)
                if isLegacy {
                    Text(interfaceText("此例程使用旧版触发方式，可查看历史、暂停或删除。"))
                        .scaledFont(.caption).foregroundStyle(.secondary)
                } else {
                    Section(interfaceText("本地 LUMI")) {
                        if let models, !models.isEmpty {
                            let labels = ModelDisplayLabel.pickerLabels(models.map { (id: $0.id, label: $0.name) })
                            Picker(interfaceText("执行模型"), selection: $selectedModel) {
                                Text(interfaceText("请选择")).tag("")
                                ForEach(models) { model in Text(labels[model.id] ?? model.name).tag(model.id) }
                            }.accessibilityIdentifier("dapa.routine.model")
                        } else if models == nil && scope.isCurrent {
                            ProgressView()
                        } else {
                            Text(interfaceText("当前没有可验证的 LUMI 模型。仍可编辑并保存暂停的例程。"))
                                .scaledFont(.caption).foregroundStyle(.secondary)
                        }
                        if let row = target.routine, row.nativeLumiBound == true,
                           let model = row.modelId, models?.contains(where: { $0.id == model }) != true {
                            LabeledContent(interfaceText("原绑定"), value: model)
                        }
                        Toggle(interfaceText("启用例程"), isOn: $enabled)
                            .accessibilityIdentifier("dapa.routine.enabled")
                            .disabled(!enabled && !canUseSelectedModel)
                        if target.routine != nil {
                            Button(interfaceText("试运行")) { confirmTest = true }
                                .disabled(!scope.isCurrent || saving || testing || !canUseSelectedModel)
                        }
                    }
                }
                if let testReceipt { Text(testReceipt).scaledFont(.caption).foregroundStyle(.secondary) }
                if let error { Text(error).foregroundStyle(.red).scaledFont(.caption) }
                if target.routine != nil {
                    if target.routine?.active == true {
                        Button(interfaceText("暂停例程")) { Task { await pause() } }
                            .disabled(!scope.isCurrent || saving || testing)
                    }
                    Button(interfaceText("删除例程"), role: .destructive) { confirmDelete = true }
                        .disabled(!scope.isCurrent || saving || testing)
                }
            }
            .navigationTitle(target.routine == nil ? interfaceText("新建例程") : interfaceText("编辑例程"))
            .onAppear {
                guard let row = target.routine else { return }
                name = row.name
                prompt = row.prompt
                cron = row.crons.joined(separator: "\n")
                timezone = row.timezone
                notify = row.notify
                enabled = row.active
            }
            .task(id: scope.isCurrent) {
                if scope.isCurrent, !isLegacy { await loadModels() }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(interfaceText("取消")) { dismiss() }.disabled(saving || testing) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(interfaceText("保存")) { Task { await save() } }.disabled(!scope.isCurrent || saving || testing || !isValid)
                }
            }
            .confirmationDialog(interfaceText("删除此例程？"), isPresented: $confirmDelete, titleVisibility: .visible) {
                Button(interfaceText("删除例程"), role: .destructive) { Task { await remove() } }
            }
            .confirmationDialog(interfaceText("试运行此例程？"), isPresented: $confirmTest, titleVisibility: .visible) {
                Button(interfaceText("试运行")) { Task { await testRun() } }
            } message: {
                Text(interfaceText("这次运行使用已保存的例程内容和当前选择的 LUMI 模型。"))
            }
        }
        .interactiveDismissDisabled(saving || testing)
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 430)
        #endif
    }

    private var crons: [String] {
        cron.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private var isValid: Bool {
        !isLegacy && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.utf16.count <= 80
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && TimeZone(identifier: timezone) != nil && !crons.isEmpty && !crons.contains("@once")
            && (!enabled || canUseSelectedModel)
    }

    private func loadModels() async {
        do {
            let available: [WorkbenchModel] = try await scope.call("task.models")
            models = available
            if selectedModel.isEmpty, target.routine?.nativeLumiBound == true, let raw = target.routine?.modelId {
                if available.contains(where: { $0.id == raw }) { selectedModel = raw }
            }
            if !available.contains(where: { $0.id == selectedModel }) { selectedModel = "" }
        } catch is CancellationError {} catch { models = [] }
    }

    private func save() async {
        var input: [String: JSONValue] = [
            "name": .string(name.trimmingCharacters(in: .whitespacesAndNewlines)), "prompt": .string(prompt),
            "timezone": .string(timezone), "active": .bool(enabled), "notify": .bool(notify)
        ]
        if crons != target.routine?.crons { input["crons"] = .array(crons.map(JSONValue.string)) }
        if canUseSelectedModel { input["lumiModelId"] = .string(selectedModel) }
        if let id = target.routine?.id { input["routineId"] = .string(id) }
        await persist {
            let _: WorkbenchRoutine = try await scope.call(target.routine == nil ? "routines.create" : "routines.update", input)
        }
    }

    private func pause() async {
        guard let id = target.routine?.id else { return }
        await persist {
            let _: WorkbenchRoutine = try await scope.call("routines.update", ["routineId": .string(id), "active": .bool(false)])
        }
    }

    private func testRun() async {
        guard !testing, !saving, canUseSelectedModel, let id = target.routine?.id else { return }
        let model = selectedModel
        if let testNonce, testNonce.modelID != model {
            error = interfaceText("请使用上次试运行时选择的模型重试。")
            return
        }
        let nonce = testNonce?.nonce ?? UUID().uuidString
        testNonce = (model, nonce)
        testing = true
        error = nil
        testReceipt = nil
        let usesNativeEngine = scope.container.nativeWorkspace.supportsLocalTaskEngine
        defer { testing = false }
        do {
            let receipt: WorkbenchRunReceipt = try await scope.call("routines.testRun", [
                "routineId": .string(id), "clientNonce": .string(nonce), "lumiModelId": .string(model)
            ])
            guard receipt.matches(nil) else { throw NativeWorkbenchClient.Failure.invalid }
            if usesNativeEngine && receipt.modelId != model { throw WorkbenchTaskIdentityError.modelMismatch }
            testNonce = nil
            testReceipt = interfaceText("已提交试运行。可在运行记录中查看结果。")
        } catch { self.error = error.localizedDescription }
    }

    private func remove() async {
        guard let id = target.routine?.id else { return }
        await persist {
            let _: WorkbenchOK = try await scope.call("routines.remove", ["routineId": .string(id)])
        }
    }

    private func persist(_ operation: () async throws -> Void) async {
        guard !saving, !testing, scope.isCurrent else { return }
        saving = true
        defer { saving = false }
        do {
            try await operation()
            await onSave()
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

private struct WorkbenchRoutineRunsView: View {
    let scope: NativeWorkbenchScope
    let routine: WorkbenchRoutine
    @Environment(\.dismiss) private var dismiss
    @State private var runs: [WorkbenchRoutineHistory.Run]?
    @State private var cursor: WorkbenchRoutineHistory.Cursor?
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                ForEach(runs ?? []) { run in
                    LabeledContent(workbenchDateLabel(run.createdAt), value: statusLabel(run.status))
                }
                if runs?.isEmpty == true { Text(interfaceText("暂无运行记录")).foregroundStyle(.secondary) }
                if let error { Text(error).scaledFont(.caption).foregroundStyle(.red) }
                if loading { ProgressView() }
                if let cursor, !loading {
                    Button(interfaceText("加载更多")) { Task { await load(after: cursor) } }
                }
            }
            .navigationTitle(interfaceText("运行记录"))
            .toolbar { Button(interfaceText("关闭")) { dismiss() } }
            .task { await load() }
            .refreshable { await load() }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 340)
        #endif
    }

    private func load(after: WorkbenchRoutineHistory.Cursor? = nil) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        var input: [String: JSONValue] = ["routineId": .string(routine.id), "limit": .integer(20)]
        if let after { input["before"] = .object(["id": .string(after.id), "createdAt": .string(after.createdAt)]) }
        do {
            let reply: WorkbenchRoutineHistory = try await scope.call("routines.history", input)
            runs = (after == nil ? [] : (runs ?? [])) + reply.runs
            cursor = reply.nextCursor
            error = nil
        } catch is CancellationError {} catch { self.error = error.localizedDescription }
    }

    private func statusLabel(_ status: String) -> String {
        switch status {
        case "queued": interfaceText("排队中")
        case "running": interfaceText("运行中")
        case "done", "completed", "succeeded": interfaceText("已完成")
        case "failed", "error": interfaceText("失败")
        case "cancelled": interfaceText("已取消")
        case "waiting_input": interfaceText("等待输入")
        default: interfaceText("状态未知")
        }
    }
}

private func workbenchDateLabel(_ raw: String) -> String {
    let parser = ISO8601DateFormatter()
    parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = parser.date(from: raw) { return date.formatted(date: .abbreviated, time: .shortened) }
    parser.formatOptions = .withInternetDateTime
    return parser.date(from: raw)?.formatted(date: .abbreviated, time: .shortened) ?? interfaceText("时间未知")
}

private struct WorkbenchTask: Decodable, Identifiable {
    let id: String
    let title: String
    let status: Status
    let notes: String

    enum Status: String, Decodable, CaseIterable {
        case open, parked, done

        var title: String {
            switch self {
            case .open: interfaceText("进行中")
            case .parked: interfaceText("暂缓")
            case .done: interfaceText("完成")
            }
        }
    }
}

private struct WorkbenchTasksView: View {
    let scope: NativeWorkbenchScope
    @State private var state = WorkbenchListState<WorkbenchTask>()
    @State private var editor: TaskEditorTarget?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button(interfaceText("新建待办"), systemImage: "plus") { editor = TaskEditorTarget() }
                    .disabled(state.items == nil)
            }.padding(.horizontal, 12).padding(.vertical, 8)
            if let items = state.items, !items.isEmpty {
                List {
                    ForEach(WorkbenchTask.Status.allCases, id: \.self) { status in
                        let rows = items.filter { $0.status == status }
                        if !rows.isEmpty {
                            Section(status.title) {
                                ForEach(rows) { task in
                                    Button { editor = TaskEditorTarget(task: task) } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(task.title)
                                            if !task.notes.isEmpty {
                                                Text(task.notes).scaledFont(.caption).foregroundStyle(.secondary).lineLimit(2)
                                            }
                                        }
                                    }.buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            } else if let error = state.error {
                WorkbenchFailure(error: error) { Task { await load() } }
            } else if state.items != nil {
                ContentUnavailableView(interfaceText("暂无待办"), systemImage: "checklist")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .sheet(item: $editor) { selection in
            WorkbenchTaskEditor(scope: scope, target: selection) { await load() }
        }
    }

    private func load() async {
        do {
            state.items = try await scope.call("scratchpad.list", ["includeDone": .bool(true)])
            state.error = nil
        } catch is CancellationError {} catch {
            state.items = nil
            state.error = error.localizedDescription
        }
    }
}

private struct TaskEditorTarget: Identifiable {
    let id = UUID()
    var task: WorkbenchTask?
}

private struct WorkbenchTaskEditor: View {
    let scope: NativeWorkbenchScope
    let target: TaskEditorTarget
    let onSave: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var notes = ""
    @State private var status = WorkbenchTask.Status.open
    @State private var error: String?
    @State private var saving = false
    @State private var confirmDelete = false

    var body: some View {
        NavigationStack {
            Form {
                TextField(interfaceText("标题"), text: $title)
                TextField(interfaceText("备注"), text: $notes, axis: .vertical).lineLimit(3...10)
                Picker(interfaceText("状态"), selection: $status) {
                    ForEach(WorkbenchTask.Status.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if let error { Text(error).foregroundStyle(.red).scaledFont(.caption) }
                if target.task != nil {
                    Button(interfaceText("删除待办"), role: .destructive) { confirmDelete = true }.disabled(saving)
                }
            }
            .navigationTitle(target.task == nil ? interfaceText("新建待办") : interfaceText("编辑待办"))
            .onAppear {
                if let task = target.task {
                    title = task.title
                    notes = task.notes
                    status = task.status
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(interfaceText("取消")) { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(interfaceText("保存")) { Task { await save() } }
                        .disabled(saving || trimmedTitle.isEmpty || trimmedTitle.count > 200 || notes.count > 4_000)
                }
            }
            .confirmationDialog(interfaceText("删除此待办？"), isPresented: $confirmDelete, titleVisibility: .visible) {
                Button(interfaceText("删除待办"), role: .destructive) { Task { await remove() } }
            }
        }
        .interactiveDismissDisabled(saving)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 360)
        #endif
    }

    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() async {
        var input: [String: JSONValue] = ["title": .string(trimmedTitle), "notes": .string(notes), "status": .string(status.rawValue)]
        if let id = target.task?.id { input["itemId"] = .string(id) }
        await persist {
            let _: WorkbenchTask = try await scope.call(target.task == nil ? "scratchpad.create" : "scratchpad.update", input)
        }
    }

    private func remove() async {
        guard let id = target.task?.id else { return }
        await persist {
            let _: WorkbenchOK = try await scope.call("scratchpad.remove", ["itemId": .string(id)])
        }
    }

    private func persist(_ operation: () async throws -> Void) async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            try await operation()
            await onSave()
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

private struct WorkbenchFile: Decodable, Identifiable {
    let path: String
    let kind: String
    let size: Int64
    var id: String { path }
    var name: String { path.split(separator: "/").last.map(String.init) ?? path }
    var isDirectory: Bool { kind == "dir" }
}

private struct WorkbenchTextFile: Decodable, Identifiable {
    let path: String
    let content: String
    var id: String { path }
}

private struct WorkbenchDownload: Decodable {
    let path: String
    let contentBase64: String
}

private struct WorkbenchExport: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private func readableWorkbenchText(_ data: Data, mimeType: String) -> String? {
    let type = mimeType.lowercased()
    let readableTypes = ["application/json", "application/xml", "application/x-ndjson", "application/javascript",
                         "application/yaml", "application/x-yaml", "application/toml"]
    guard type.hasPrefix("text/") || readableTypes.contains(type), data.count <= 256 * 1024 else { return nil }
    let encoding: String.Encoding = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) ? .utf16 : .utf8
    guard let text = String(data: data, encoding: encoding), !text.contains("\0"),
          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return text
}

private struct WorkbenchUploadReview: Sendable {
    let name: String
    let folder: String
    let destination: String
    let environment: String
    let data: Data
    let privacy: PrivacySummary

    static func prepare(_ url: URL, folder: String, environment: String) throws -> Self {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .contentTypeKey])
        let name = url.lastPathComponent
        guard values.isRegularFile == true, !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\\") else { throw WorkbenchFileError.invalidFile }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limitMiB = environment == "mac" ? 8 : 10
        let limit = limitMiB * 1_048_576
        var data = Data()
        while let chunk = try handle.read(upToCount: min(65_536, limit - data.count + 1)), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= limit else { throw WorkbenchFileError.tooLarge(limitMiB) }
        }
        let target = folder.isEmpty ? name : folder + "/" + name
        let mimeType = values.contentType?.preferredMIMEType
            ?? UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? ""
        let text = readableWorkbenchText(data, mimeType: mimeType)
        let privacy = PrivacySummary.combine([
            PrivacyDetector.scan(folder, source: .workspace).summary,
            PrivacyDetector.scan(name, source: .attachmentName).summary,
            text.map { PrivacyDetector.scan($0, source: .attachmentText).summary }
                ?? .missing(mimeType.lowercased().hasPrefix("image/") ? .image : .attachmentText)
        ])
        return Self(name: name, folder: folder, destination: target, environment: environment, data: data, privacy: privacy)
    }
}

private struct WorkbenchFilesView: View {
    let scope: NativeWorkbenchScope
    @State private var path = ""
    @State private var state = WorkbenchListState<WorkbenchFile>()
    @State private var loadingPath: String?
    @State private var preview: WorkbenchFilePreview?
    @State private var selectedFile: WorkbenchFile?
    @State private var actionError: String?
    @State private var pendingUpload: WorkbenchUploadReview?
    @State private var importing = false
    @State private var busy = false
    @State private var exporting = false
    @State private var export: WorkbenchExport?
    @State private var exportType = UTType.data
    @State private var exportName = "file"

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if !path.isEmpty { Button(interfaceText("上一级"), systemImage: "chevron.up") { enter(parentPath) } }
                Text("/" + path).scaledFont(.caption, design: .monospaced).lineLimit(1).truncationMode(.head)
                Spacer()
                Button(interfaceText("上传文件"), systemImage: "square.and.arrow.up") { importing = true }
                    .disabled(busy || pendingUpload != nil || state.items == nil)
            }.padding(.horizontal, 12).padding(.vertical, 8)
            if let pendingUpload { uploadSelection(pendingUpload) }
            if let items = state.items, !items.isEmpty {
                List(items) { file in
                    Button {
                        if file.isDirectory { enter(file.path) }
                        else { selectedFile = file }
                    } label: {
                        HStack {
                            Label(file.name, systemImage: file.isDirectory ? "folder" : "doc")
                            Spacer()
                            if !file.isDirectory {
                                Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                                    .scaledFont(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.buttonStyle(.plain)
                }
            } else if let error = state.error {
                WorkbenchFailure(error: error) { Task { await load(path) } }
            } else if state.items != nil {
                ContentUnavailableView(interfaceText("此文件夹为空"), systemImage: "folder")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: path) { await load(path) }
        .refreshable { await load(path) }
        .sheet(item: $preview) { file in
            WorkbenchFilePreviewView(file: file)
        }
        .confirmationDialog(interfaceText("工作区文件"), isPresented: Binding(get: { selectedFile != nil }, set: { if !$0 { selectedFile = nil } }),
                            titleVisibility: .visible, presenting: selectedFile) { file in
            Button(interfaceText("预览文件")) { Task { await open(file) } }
            Button(interfaceText("下载文件")) { Task { await download(file) } }
        } message: { file in Text(file.name) }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url):
                let folder = path
                Task {
                    await perform {
                        let computer: WorkbenchComputerStatus = try await scope.call("computer.status")
                        guard computer.canUpload else { throw WorkbenchFileError.computerUnavailable }
                        let review = try await Task.detached(priority: .userInitiated) {
                            try WorkbenchUploadReview.prepare(url, folder: folder, environment: computer.kind)
                        }.value
                        guard scope.isCurrent, path == folder else { return }
                        pendingUpload = review
                    }
                }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { actionError = interfaceText("无法读取所选文件。") }
            }
        }
        .fileExporter(isPresented: $exporting, document: export, contentTypes: [exportType], defaultFilename: exportName) { result in
            export = nil
            if case .failure = result { actionError = interfaceText("无法保存下载的文件。") }
        } onCancellation: {
            export = nil
        }
        .alert(interfaceText("文件操作"), isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button(interfaceText("好")) { actionError = nil }
        } message: { Text(actionError ?? "") }
    }

    private func uploadSelection(_ review: WorkbenchUploadReview) -> some View {
        let nameInUse = state.items?.contains { $0.name == review.name } == true
        let nativeConflict = review.environment == "mac" && nameInUse
        let targetDescription = review.environment == "mac"
            ? (nativeConflict ? interfaceText("此文件夹已存在同名项目，请先重命名所选文件。") : interfaceText("文件将存入此 Bot 的 Mac 工作区。"))
            : interfaceText("文件将存入此 Bot 的工作区。上传会临时接管隔离电脑。")
        return VStack(alignment: .leading, spacing: 8) {
            SensitiveChatText.plain(review.name).scaledFont(.headline).lineLimit(2)
                .accessibilityIdentifier("dapa.workbench.upload-selection")
            Text(targetDescription)
                .scaledFont(.caption).foregroundStyle(.secondary)
            if review.privacy.count > 0 || review.privacy.coverage != .checked {
                PrivacySummaryLabel(review.privacy)
                if review.privacy.sources.contains(.image) {
                    Text(interfaceText("图片（未检查）")).scaledFont(.caption)
                }
            }
            HStack {
                Spacer()
                Button(interfaceText("取消")) { pendingUpload = nil }
                Button(nameInUse && !nativeConflict ? interfaceText("替换文件") : interfaceText("上传"),
                       role: nameInUse && !nativeConflict ? .destructive : nil) {
                    pendingUpload = nil
                    Task { await upload(review) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(nativeConflict)
                .accessibilityIdentifier("dapa.workbench.upload-selected")
            }
            .disabled(busy)
        }
        .padding(12)
        .background(.quaternary.opacity(0.28))
    }

    private var parentPath: String {
        path.split(separator: "/").dropLast().joined(separator: "/")
    }

    private func enter(_ folder: String) {
        guard !busy, path != folder else { return }
        pendingUpload = nil
        state = WorkbenchListState()
        path = folder
    }

    private func load(_ folder: String) async {
        guard loadingPath != folder else { return }
        loadingPath = folder
        defer { if loadingPath == folder { loadingPath = nil } }
        do {
            let items: [WorkbenchFile] = try await scope.call("computer.files", ["path": .string(folder)])
            guard path == folder else { return }
            state.items = items.sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            state.error = nil
        } catch is CancellationError {} catch {
            guard path == folder else { return }
            state.items = nil
            state.error = error.localizedDescription
        }
    }

    private func open(_ file: WorkbenchFile) async {
        await perform {
            let type = UTType(filenameExtension: (file.name as NSString).pathExtension)
            if type == .pdf || type?.conforms(to: .image) == true {
                let bytes = try await downloadData(file)
                preview = try WorkbenchFilePreview(name: file.name, type: type, data: bytes)
            } else {
                let text: WorkbenchTextFile = try await scope.call("computer.readFile", ["path": .string(file.path)])
                guard text.path == file.path else { throw NativeWorkbenchClient.Failure.invalid }
                preview = .init(name: file.name, content: .text(text.content))
            }
        }
    }

    private func download(_ file: WorkbenchFile) async {
        await perform {
            let bytes = try await downloadData(file)
            scope.recordFileDownload(name: file.name, bytes: bytes.count)
            export = WorkbenchExport(data: bytes)
            exportName = file.name
            exportType = UTType(filenameExtension: (file.name as NSString).pathExtension) ?? .data
            exporting = true
        }
    }

    private func downloadData(_ file: WorkbenchFile) async throws -> Data {
        let reply: WorkbenchDownload = try await scope.call("computer.downloadFile", ["path": .string(file.path)])
        guard reply.path == file.path,
              let bytes = Data(base64Encoded: reply.contentBase64) else { throw NativeWorkbenchClient.Failure.invalid }
        return bytes
    }

    private func upload(_ review: WorkbenchUploadReview) async {
        guard path == review.folder else { return }
        await perform {
            let status: WorkbenchComputerStatus = try await scope.call("computer.status")
            guard status.kind == review.environment, status.canUpload else {
                throw WorkbenchFileError.computerUnavailable
            }
            let grant = status.kind == "docker" ? try await scope.takeControl() : nil
            var record = ChatTransferRecord(id: UUID())
            record.workspaceOperation = .fileUpload
            record.privacyPreview = review.privacy
            record.executionEnvironment = workbenchExecutionLabel(status.kind)
            record.statusDetail = "等待文件上传回执"
            let conversationID = scope.conversation?.id
            saveUploadReceipt(record, conversationID: conversationID)
            if conversationID != nil {
                scope.container.nativeWorkspace.updateTaskPreview(recordID: record.id,
                                                                   request: (review.destination as NSString).lastPathComponent)
            }
            do {
                let encoded = await Task.detached(priority: .userInitiated) { review.data.base64EncodedString() }.value
                var input: [String: JSONValue] = ["path": .string(review.destination), "contentBase64": .string(encoded)]
                if let grant { input["leaseId"] = .string(grant.leaseId) }
                let reply: WorkbenchOK = try await scope.call("computer.uploadFile", input, payloadReceipt: { sent, received in
                    record.sentBytes = sent
                    record.receivedBytes = received
                })
                guard reply.ok else { throw NativeWorkbenchClient.Failure.invalid }
                record.state = .completed
                record.executedOn = .mac
                record.statusDetail = "文件已上传"
            } catch {
                record.state = .interrupted
                record.statusDetail = "上传结果待确认"
                record.updatedAt = .now
                saveUploadReceipt(record, conversationID: conversationID)
                if let grant { await WorkbenchControlCoordinator.shared.release(grant) }
                throw error
            }
            record.updatedAt = .now
            saveUploadReceipt(record, conversationID: conversationID)
            if let grant { await WorkbenchControlCoordinator.shared.release(grant) }
            await load(review.folder)
        }
    }

    private func saveUploadReceipt(_ record: ChatTransferRecord, conversationID: UUID?) {
        guard let conversationID, scope.conversation?.id == conversationID else { return }
        scope.container.nativeWorkspace.recordWorkspaceTask(record, conversationID: conversationID)
    }

    private func perform(_ operation: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do { try await operation() }
        catch { actionError = error.localizedDescription }
    }
}

private enum WorkbenchFileError: LocalizedError {
    case invalidFile, tooLarge(Int), computerUnavailable, previewUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidFile: interfaceText("请选取普通文件。")
        case .tooLarge(let limit): interfaceText("请选择不超过 \(limit) MiB 的文件。")
        case .computerUnavailable: interfaceText("Bot 的工作区当前无法接收文件。")
        case .previewUnavailable: interfaceText("无法预览此文件。可以下载后打开。")
        }
    }
}

private struct WorkbenchFilePreview: Identifiable {
    enum Content {
        case text(String)
        case image(CGImage)
        case pdf(PDFDocument)
    }

    let id = UUID()
    let name: String
    let content: Content

    init(name: String, content: Content) {
        self.name = name
        self.content = content
    }

    init(name: String, type: UTType?, data: Data) throws {
        self.name = name
        if type == .pdf, let document = PDFDocument(data: data), !document.isLocked, document.pageCount > 0 {
            content = .pdf(document)
        } else if type?.conforms(to: .image) == true,
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 2_048
                  ] as CFDictionary) {
            content = .image(thumbnail)
        } else if type?.conforms(to: .text) == true,
                  let text = String(data: data, encoding: .utf8), !text.contains("\0") {
            content = .text(text)
        } else {
            throw WorkbenchFileError.previewUnavailable
        }
    }
}

private struct WorkbenchFilePreviewView: View {
    let file: WorkbenchFilePreview
    @Environment(\.dismiss) private var dismiss
    @State private var pageNumber = 0

    var body: some View {
        NavigationStack {
            Group {
                switch file.content {
                case .text(let text):
                    ScrollView {
                        SensitiveChatText.plain(text).scaledFont(.body, design: .monospaced).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding()
                    }
                case .image(let image):
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                case .pdf(let document):
                    pdfPreview(document)
                }
            }
            .navigationTitle(file.name)
            .toolbar { Button(interfaceText("关闭")) { dismiss() } }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 370)
        #endif
    }

    private func pdfPreview(_ document: PDFDocument) -> some View {
        VStack {
            if let page = document.page(at: pageNumber) {
                let thumbnail = page.thumbnail(of: CGSize(width: 1_280, height: 1_740), for: .cropBox)
                #if os(macOS)
                Image(nsImage: thumbnail).resizable().scaledToFit()
                #else
                Image(uiImage: thumbnail).resizable().scaledToFit()
                #endif
            }
            HStack {
                Button(interfaceText("上一页"), systemImage: "chevron.left") { pageNumber -= 1 }
                    .disabled(pageNumber == 0)
                Text("\(pageNumber + 1) / \(document.pageCount)").scaledFont(.caption, monospacedDigit: true)
                Button(interfaceText("下一页"), systemImage: "chevron.right") { pageNumber += 1 }
                    .disabled(pageNumber + 1 >= document.pageCount)
            }
            .padding()
        }
    }
}

private struct WorkbenchComputerStatus: Decodable {
    let kind: String
    let state: String
    let screenAvailable: Bool
    let terminalAvailable: Bool
    var controlledByOther: Bool?
    let nativeControlsAvailable: Bool?
    var canConnectDocker: Bool?
    var connectedDocker: Bool?

    var canUpload: Bool {
        state == "running" && (kind == "mac" || kind == "docker" && nativeControlsAvailable == true)
    }

    var canWatchDesktop: Bool {
        kind == "docker" && nativeControlsAvailable == true && state == "running" && screenAvailable
    }

    var canStartDesktop: Bool {
        kind == "docker" && nativeControlsAvailable == true && ["stopped", "suspended", "error"].contains(state)
    }

    var stateLabel: String {
        switch state {
        case "stopped": interfaceText("已停止")
        case "booting": interfaceText("启动中")
        case "running": interfaceText("运行中")
        case "suspended": interfaceText("已暂停")
        case "error": interfaceText("故障")
        default: interfaceText("未知")
        }
    }
}

struct WorkbenchControlLease: Decodable, Sendable {
    let leaseId: String
    let expiresAt: String

    @MainActor static func acquire(isCurrent: () -> Bool, isRequested: () -> Bool = { true },
                                   request: @escaping @MainActor () async throws -> Self,
                                   release: @escaping @MainActor (String) async -> Void) async throws -> Self {
        try Task.checkCancellation()
        guard isRequested() else { throw CancellationError() }
        guard isCurrent() else { throw NativeWorkbenchClient.Failure.changed }
        // The RPC has its own timeout. Keep reading a possible grant if the view stops waiting.
        let requestTask = Task { try await request() }
        let lease = try await requestTask.value
        guard isCurrent(), isRequested(), !Task.isCancelled else {
            // A late grant owns server state even after the caller or its scope has gone away.
            await Task { await release(lease.leaseId) }.value
            try Task.checkCancellation()
            guard isRequested() else { throw CancellationError() }
            throw NativeWorkbenchClient.Failure.changed
        }
        return lease
    }
}

@MainActor
final class WorkbenchControlCoordinator {
    static let shared = WorkbenchControlCoordinator()

    struct Key: Hashable {
        let origin: String?
        let workspaceID: String
        let botID: String
    }

    struct Grant {
        let leaseId: String
        fileprivate let key: Key
        fileprivate let owner: UUID
        fileprivate let remoteRelease: @MainActor (String) async -> Void
    }

    private enum Reservation { case owned(UUID), releasing }
    private var reservations: [Key: Reservation] = [:]

    func acquire(for key: Key, isCurrent: () -> Bool, isRequested: () -> Bool = { true },
                 request: @escaping @MainActor () async throws -> WorkbenchControlLease,
                 release: @escaping @MainActor (String) async -> Void) async throws -> Grant {
        guard reservations[key] == nil else { throw NativeWorkbenchClient.Failure.rejected("native_control_in_use") }
        let owner = UUID()
        reservations[key] = .owned(owner)
        do {
            let lease = try await WorkbenchControlLease.acquire(isCurrent: isCurrent, isRequested: isRequested,
                                                                request: request, release: release)
            return Grant(leaseId: lease.leaseId, key: key, owner: owner, remoteRelease: release)
        } catch {
            reservations[key] = nil
            throw error
        }
    }

    func release(_ grant: Grant) async {
        guard case .owned(grant.owner) = reservations[grant.key] else { return }
        // The host can return the same lease to this device until it processes the release.
        reservations[grant.key] = .releasing
        await Task { await grant.remoteRelease(grant.leaseId) }.value
        reservations[grant.key] = nil
    }
}

private struct WorkbenchScreenPath: Decodable {
    let url: String?
}

private struct WorkbenchBrowserPreviewReply: Decodable {
    struct Thumbnail: Decodable {
        let mimeType: String
        let contentBase64: String
        let width: Int
        let height: Int

        var image: CGImage? {
            let maxBytes = 128 * 1024
            guard mimeType == "image/jpeg", (1...480).contains(width), (1...300).contains(height),
                  contentBase64.utf8.count <= 4 * ((maxBytes + 2) / 3), let data = Data(base64Encoded: contentBase64),
                  data.count <= maxBytes, let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  properties[kCGImagePropertyPixelWidth] as? Int == width,
                  properties[kCGImagePropertyPixelHeight] as? Int == height else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
    }

    let state: String
    let title: String?
    let origin: String?
    let capturedAt: String?
    let thumbnail: Thumbnail?

    var preview: WorkbenchBrowserPreview {
        if state == "empty" { return .empty }
        guard state == "visible", let title, let capturedAt, let image = thumbnail?.image,
              let date = (try? Date(capturedAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
                ?? (try? Date(capturedAt, strategy: Date.ISO8601FormatStyle())) else { return .unavailable }
        return .visible(.init(title: String(title.prefix(180)), origin: verifiedOrigin, capturedAt: date, image: image))
    }

    private var verifiedOrigin: String? {
        guard let origin, origin.utf8.count <= 512, let url = URLComponents(string: origin),
              url.scheme == "https" || url.scheme == "http", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/" else { return nil }
        return origin
    }
}

private enum WorkbenchBrowserPreview {
    struct Page {
        let title: String
        let origin: String?
        let capturedAt: Date
        let image: CGImage
    }

    case visible(Page)
    case empty
    case unavailable
}

private struct WorkbenchScreenSession: Identifiable {
    let id = UUID()
    let request: URLRequest
    let dataStore: WKWebsiteDataStore
    let rules: WKContentRuleList
    let lease: WorkbenchControlCoordinator.Grant?
}

private enum WorkbenchScreenConnection: String {
    case loading, connecting, waitingForFrame, connected, frameTimedOut, failed, disconnected

    var label: String {
        switch self {
        case .loading, .connecting: interfaceText("正在连接")
        case .waitingForFrame: interfaceText("等待画面")
        case .connected: interfaceText("实时连接")
        case .frameTimedOut, .failed, .disconnected: interfaceText("连接已结束")
        }
    }
}

struct WorkbenchViewerControlStatus {
    let controlledByOther: Bool?
    var canRequestControl: Bool { controlledByOther != true }

    var notice: String? {
        switch controlledByOther {
        case true: interfaceText("另一处会话当前持有控制权。")
        case false: nil
        case nil: interfaceText("控制权状态待确认。")
        }
    }

    @MainActor
    static func refresh(isWatching: () -> Bool, readStatus: () async throws -> Bool?,
                        update: (Self) -> Void) async {
        guard isWatching(), !Task.isCancelled else { return }
        let controlledByOther = try? await readStatus()
        guard isWatching(), !Task.isCancelled else { return }
        update(Self(controlledByOther: controlledByOther))
    }
}

private struct WorkbenchComputerView: View {
    private enum Surface { case desktop, terminal }
    private struct PreviewPoll: Equatable {
        let enabled: Bool
        let screenID: UUID?
        let receivedFrame: Bool
    }

    let scope: NativeWorkbenchScope
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var viewportSize: CGSize = .zero
    #endif
    @State private var desktopAspectRatio: CGFloat?
    @State private var status: WorkbenchComputerStatus?
    @State private var error: String?
    @State private var busy = false
    @State private var visible = false
    @State private var presentationID = UUID()
    @State private var pendingLease: WorkbenchControlCoordinator.Grant?
    @State private var stopRequested = false
    @State private var controlRequested = false
    @State private var screen: WorkbenchScreenSession?
    @State private var connection = WorkbenchScreenConnection.loading
    @State private var watchOnFirstLoad = true
    @State private var browserPreview: WorkbenchBrowserPreview?
    @State private var surface: Surface = .desktop
    #if os(macOS)
    @Environment(\.openMacWorkspaceTab) private var openMacWorkspaceTab
    #endif

    var body: some View {
        VStack(spacing: 0) {
            if surface == .terminal { terminalHeader }
            if let status, status.kind == "mac" {
                nativeComputer(status)
            } else if let screen {
                VStack(spacing: 0) {
                    screenHeader(screen)
                    if screen.lease == nil, let notice = viewerControl.notice {
                        Text(notice).scaledFont(.caption).foregroundStyle(.secondary).padding(.horizontal, 10)
                            .accessibilityIdentifier("dapa.workbench.viewer-control")
                    }
                    if let error {
                        Text(error).scaledFont(.caption).foregroundStyle(.red).padding(.horizontal, 10)
                    }
                    Divider()
                    ZStack {
                        WorkbenchCapabilityWebView(session: screen) { state, aspectRatio in
                            guard self.screen?.id == screen.id else { return }
                            if let aspectRatio { desktopAspectRatio = aspectRatio }
                            connection = state
                            if state == .failed || state == .disconnected || state == .frameTimedOut {
                                closeScreen(clearPreview: false)
                                if state == .frameTimedOut {
                                    error = interfaceText("连接已建立，但尚未收到桌面画面。可重试实时画面。")
                                } else {
                                    error = surface == .terminal ? interfaceText("终端连接已关闭。可重新打开终端。") : interfaceText("实时连接已关闭。可重新打开画面。")
                                }
                            }
                        }
                        .id(screen.id)
                        .allowsHitTesting(connection == .connected)
                        .accessibilityIdentifier("dapa.workbench.capability-surface")
                        if let page = desktopStillPage {
                            desktopStill(page)
                                .overlay(alignment: .bottom) {
                                    ProgressView(interfaceText("正在接收桌面画面"))
                                        .scaledFont(.caption)
                                        .padding(8)
                                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                                        .padding(.bottom, 10)
                                }
                                .allowsHitTesting(false)
                        } else if connection == .loading || connection == .connecting || connection == .waitingForFrame {
                            ProgressView(connection == .waitingForFrame ? interfaceText("正在接收桌面画面") :
                                surface == .terminal ? interfaceText("正在连接终端") : interfaceText("正在连接实时画面"))
                                .padding(12)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .frame(height: portraitViewerHeight)
                    .layoutPriority(1)
                    .clipped()
                }
            } else if surface == .desktop {
                desktopSetup
            } else if let status {
                List {
                    Section(interfaceText("沙箱状态")) {
                        LabeledContent(interfaceText("运行环境"), value: status.kind == "docker" ? interfaceText("Docker 隔离电脑") : interfaceText("不可用"))
                        LabeledContent(interfaceText("状态"), value: status.stateLabel)
                        if status.kind == "docker",
                           status.nativeControlsAvailable == true {
                            controls(status)
                        } else {
                            Text(interfaceText("此工作区未提供可用的隔离电脑。")).foregroundStyle(.secondary)
                        }
                    }
                    if busy { ProgressView() }
                    if let error { Text(error).scaledFont(.callout).foregroundStyle(.red) }
                    Button(interfaceText("刷新状态"), systemImage: "arrow.clockwise") { Task { await load() } }
                        .disabled(busy)
                }
            } else if let error {
                WorkbenchFailure(error: error) { Task { await load() } }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if shouldObserveBrowser, let browserPreview {
                browserPreviewCard(browserPreview, showsThumbnail: desktopStillPage == nil)
            }
            if portraitViewerHeight != nil { Spacer(minLength: 0) }
        }
        #if os(iOS)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { viewportSize = $0 }
        #endif
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            endPresentation()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .background else { return }
            if surface == .desktop && (screen != nil || busy) { watchOnFirstLoad = true }
            endPresentation()
        }
        .task { await load() }
        .task(id: readinessPollInterval) {
            guard let interval = readinessPollInterval else { return }
            while !Task.isCancelled, readinessPollInterval == interval {
                do { try await Task.sleep(for: interval) } catch { return }
                guard !Task.isCancelled, readinessPollInterval == interval else { return }
                await load()
            }
        }
        .task(id: previewPoll) {
            let poll = previewPoll
            guard !Task.isCancelled else { return }
            guard poll.enabled else {
                browserPreview = nil
                return
            }
            while !Task.isCancelled, poll == previewPoll {
                do {
                    let reply: WorkbenchBrowserPreviewReply = try await scope.call("computer.browserPreview")
                    guard !Task.isCancelled, poll == previewPoll else { return }
                    browserPreview = reply.preview
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled, poll == previewPoll else { return }
                    browserPreview = .unavailable
                    switch error {
                    case NativeWorkbenchClient.Failure.unsupported,
                         NativeWorkbenchClient.Failure.rejected("invalid_workbench_request"):
                        return
                    default:
                        break
                    }
                }
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
            }
        }
        .onChange(of: shouldStartWatching, initial: true) { _, now in
            guard now else { return }
            watchOnFirstLoad = false
            Task { await open(interactive: false) }
        }
        .task(id: watchedScreenID) {
            guard let watchedID = watchedScreenID else { return }
            while !Task.isCancelled, watchedScreenID == watchedID {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                await WorkbenchViewerControlStatus.refresh(isWatching: { watchedScreenID == watchedID }, readStatus: {
                    let reply: WorkbenchComputerStatus = try await scope.call("computer.status")
                    return reply.controlledByOther
                }, update: { status?.controlledByOther = $0.controlledByOther })
            }
        }
        .task(id: screen?.id) {
            guard let session = screen, let lease = session.lease else { return }
            while !Task.isCancelled, screen?.id == session.id {
                do {
                    try await Task.sleep(for: .seconds(5))
                    let reply: WorkbenchOK = try await scope.call("computer.heartbeat", ["leaseId": .string(lease.leaseId)])
                    if !reply.ok { throw NativeWorkbenchClient.Failure.changed }
                } catch is CancellationError {
                    return
                } catch {
                    guard screen?.id == session.id else { return }
                    closeScreen()
                    self.error = interfaceText("控制连接已失效。请刷新状态后重试。")
                    return
                }
            }
        }
        .confirmationDialog(interfaceText("停止工作区电脑？"), isPresented: $stopRequested, titleVisibility: .visible) {
            Button(interfaceText("停止"), role: .destructive) { Task { await setState("computer.stop") } }
        }
        .confirmationDialog(surface == .terminal ? interfaceText("接管并打开隔离终端？") : interfaceText("接管工作区电脑？"),
                            isPresented: $controlRequested, titleVisibility: .visible) {
            Button(surface == .terminal ? interfaceText("接管并打开终端") : interfaceText("接管")) { Task { await open(interactive: true) } }
        } message: {
            Text(surface == .terminal
                 ? interfaceText("终端可在此 Bot 的隔离电脑里运行命令、查看日志。返回桌面时归还控制权。")
                 : interfaceText("当前设备将获得此隔离电脑的临时控制权。关闭窗口后归还。"))
        }
    }

    private func nativeComputer(_ status: WorkbenchComputerStatus) -> some View {
        Form {
            Section(interfaceText("Mac 本机")) {
                LabeledContent(interfaceText("状态"), value: status.stateLabel)
                #if os(macOS)
                Button(interfaceText("浏览器"), systemImage: "globe") { openMacWorkspaceTab?(.browser) }
                Button(interfaceText("终端"), systemImage: "terminal") { openMacWorkspaceTab?(.terminal) }
                #else
                Label(interfaceText("在配对的 Mac 上使用浏览器和终端"), systemImage: "desktopcomputer")
                    .foregroundStyle(.secondary)
                #endif
            }
            Button(interfaceText("刷新状态"), systemImage: "arrow.clockwise") { Task { await load() } }
        }
        .formStyle(.grouped)
        .accessibilityIdentifier("dapa.workbench.native-computer")
    }

    private func screenHeader(_ screen: WorkbenchScreenSession) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                screenStatus(screen).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                screenActions(screen).fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 9) {
                screenStatus(screen)
                screenActions(screen)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
    }

    private func screenStatus(_ screen: WorkbenchScreenSession) -> some View {
        HStack(spacing: 6) {
            Label(screen.lease == nil ? interfaceText("只读画面") : interfaceText("已接管"), systemImage: screen.lease == nil ? "eye" : "hand.raised")
                .scaledFont(.subheadline)
            Text(connection.label).scaledFont(.caption).foregroundStyle(.secondary)
        }
    }

    private func screenActions(_ screen: WorkbenchScreenSession) -> some View {
        HStack(spacing: 10) {
            if screen.lease == nil {
                Button(interfaceText("接管")) { controlRequested = true }
                    .disabled(busy || connection != .connected || !viewerControl.canRequestControl)
                    .accessibilityIdentifier("dapa.workbench.takeover")
                Button(interfaceText("关闭画面")) {
                    error = nil
                    closeScreen()
                }
                .disabled(busy)
            } else {
                Button(interfaceText("归还控制权")) { Task { await returnControl() } }
                    .disabled(busy)
                    .accessibilityIdentifier("dapa.workbench.release")
            }
            if surface == .desktop { moreActions }
        }
    }

    private var terminalHeader: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button(interfaceText("返回电脑画面"), systemImage: "chevron.left") { Task { await showSurface(.desktop) } }
                .disabled(busy)
                .accessibilityIdentifier("dapa.workbench.back-to-desktop")
            Label(interfaceText("沙箱终端"), systemImage: "terminal").scaledFont(.headline)
            Text(interfaceText("在这个 Bot 的隔离电脑里运行命令、查看日志。"))
                .scaledFont(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("dapa.workbench.terminal-description")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
    }

    @ViewBuilder
    private var moreActions: some View {
        if let status, status.kind == "docker", status.nativeControlsAvailable == true {
            let offersTerminal = status.terminalAvailable || status.canStartDesktop || status.state == "booting"
            if offersTerminal || status.canWatchDesktop || status.connectedDocker == true {
                Menu {
                    #if os(macOS)
                    if status.connectedDocker == true {
                        Button(interfaceText("断开工作区电脑"), systemImage: "xmark.circle") {
                            Task {
                                closeScreen()
                                do {
                                    let _: WorkbenchOK = try await scope.call("computer.disconnect")
                                    await load()
                                } catch { self.error = error.localizedDescription }
                            }
                        }
                    }
                    #endif
                    if offersTerminal {
                        Button(interfaceText("沙箱终端"), systemImage: "terminal") { Task { await showSurface(.terminal) } }
                            .accessibilityIdentifier("dapa.workbench.open-terminal")
                    }
                    if status.canWatchDesktop {
                        Button(role: .destructive) { stopRequested = true } label: {
                            Label(interfaceText("停止电脑"), systemImage: "stop.circle")
                        }
                        .disabled(status.controlledByOther == true || screen?.lease != nil)
                    }
                } label: {
                    Label(interfaceText("更多电脑操作"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .accessibilityIdentifier("dapa.workbench.more-actions")
                .disabled(busy)
            }
        }
    }

    private var shouldStartWatching: Bool {
        watchOnFirstLoad && !busy && visible && scenePhase == .active && surface == .desktop && status?.canWatchDesktop == true
    }

    private var readinessPollInterval: Duration? {
        guard visible, scenePhase == .active, screen == nil, !busy, let status else { return nil }
        if status.state == "booting" ||
            (surface == .desktop && status.state == "running" && status.nativeControlsAvailable == true && !status.screenAvailable) {
            return .seconds(2)
        }
        // Another paired device or a Bot task can start a stopped desktop.
        if surface == .desktop, status.canStartDesktop { return .seconds(5) }
        return nil
    }

    private var shouldObserveBrowser: Bool {
        visible && scenePhase == .active && surface == .desktop && status?.canWatchDesktop == true &&
            (watchOnFirstLoad || busy || screen != nil || error != nil)
    }

    private var previewPoll: PreviewPoll {
        PreviewPoll(enabled: shouldObserveBrowser, screenID: screen?.id, receivedFrame: connection == .connected)
    }

    private var portraitViewerHeight: CGFloat? {
        #if os(iOS)
        guard horizontalSizeClass == .compact, verticalSizeClass == .regular, surface == .desktop,
              let screen, screen.lease == nil, let desktopAspectRatio,
              viewportSize.width > 0, viewportSize.height > 0 else { return nil }
        return min(viewportSize.width / desktopAspectRatio, viewportSize.height * 0.65)
        #else
        return nil
        #endif
    }

    private var desktopStillPage: WorkbenchBrowserPreview.Page? {
        guard shouldObserveBrowser, screen == nil || connection != .connected,
              case .visible(let page) = browserPreview else { return nil }
        return page
    }

    private var watchedScreenID: UUID? {
        guard visible, scenePhase == .active, !busy, let screen, screen.lease == nil else { return nil }
        return screen.id
    }

    private var viewerControl: WorkbenchViewerControlStatus {
        WorkbenchViewerControlStatus(controlledByOther: status?.controlledByOther)
    }

    private func desktopStill(_ page: WorkbenchBrowserPreview.Page) -> some View {
        Image(page.image, scale: 1, label: Text(interfaceText("Chromium 最近画面")))
            .resizable().scaledToFit()
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background)
            .overlay(alignment: .topLeading) {
                Label(interfaceText("Chromium 最近画面"), systemImage: "camera")
                    .scaledFont(.caption)
                    .padding(8)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .padding(10)
            }
            .accessibilityIdentifier("dapa.workbench.desktop-still")
    }

    @ViewBuilder
    private func browserPreviewCard(_ preview: WorkbenchBrowserPreview, showsThumbnail: Bool) -> some View {
        switch preview {
        case .visible(let page):
            Divider()
            HStack(spacing: 10) {
                if showsThumbnail {
                    Image(page.image, scale: 1, label: Text(interfaceText("前台 Chromium 缩略图")))
                        .resizable().scaledToFit()
                        .frame(width: 84, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .accessibilityIdentifier("dapa.workbench.browser-thumbnail")
                }
                VStack(alignment: .leading, spacing: 2) {
                    Label(interfaceText("前台 Chromium"), systemImage: "globe")
                        .scaledFont(.caption2).foregroundStyle(.secondary)
                    Text(verbatim: page.title.isEmpty ? interfaceText("未命名页面") : page.title)
                        .scaledFont(.caption, weight: .semibold).lineLimit(1)
                        .accessibilityIdentifier("dapa.workbench.browser-title")
                    if let origin = page.origin {
                        Text(verbatim: origin).scaledFont(.caption2).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                            .accessibilityIdentifier("dapa.workbench.browser-origin")
                    }
                }
                Spacer(minLength: 0)
                Text(page.capturedAt, style: .time).scaledFont(.caption2, monospacedDigit: true).foregroundStyle(.secondary)
                    .accessibilityLabel(interfaceText("画面采集时间 \(page.capturedAt.formatted(date: .omitted, time: .shortened))"))
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
        case .empty:
            browserPreviewNotice(interfaceText("当前没有可预览的前台 Chromium 页面。"))
        case .unavailable:
            browserPreviewNotice(interfaceText("暂时无法读取前台 Chromium 预览。"))
        }
    }

    @ViewBuilder
    private func browserPreviewNotice(_ notice: String) -> some View {
        Divider()
        Text(notice).scaledFont(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .accessibilityIdentifier("dapa.workbench.browser-preview-status")
    }

    private var desktopSetup: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label(status?.kind == "docker" ? interfaceText("Docker 隔离电脑") : interfaceText("实时画面"), systemImage: "desktopcomputer")
                    .scaledFont(.subheadline, weight: .medium)
                Spacer()
                Text(status?.stateLabel ?? interfaceText("状态待确认")).scaledFont(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            VStack(spacing: 12) {
                if let page = desktopStillPage {
                    desktopStill(page)
                } else if busy || status?.state == "booting" || (status == nil && error == nil) {
                    ProgressView()
                } else {
                    Image(systemName: "display")
                        .font(.system(size: 28)).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                Text(desktopTitle)
                    .scaledFont(.headline)
                    .accessibilityIdentifier("dapa.workbench.desktop-stage")
                #if os(macOS)
                if status?.canConnectDocker == true, status?.connectedDocker != true {
                    Button(interfaceText("连接已关联的工作区电脑"), systemImage: "desktopcomputer") {
                        Task { await setState("computer.connect") }
                    }
                    .disabled(busy)
                }
                #endif
                if let error { Text(error).scaledFont(.callout).foregroundStyle(.secondary) }
                if let status, status.canWatchDesktop {
                    Button(error == nil ? interfaceText("查看实时画面") : interfaceText("重试实时画面"), systemImage: "eye") {
                        Task { await open(interactive: false) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)
                    .accessibilityIdentifier("dapa.workbench.watch")
                } else if let status, status.canStartDesktop {
                    Button(interfaceText("启动隔离电脑"), systemImage: "play") { Task { await setState("computer.boot") } }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy)
                }
            }
            .multilineTextAlignment(.center)
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.quaternary.opacity(0.28))
            .layoutPriority(1)
            Divider()
            HStack(spacing: 12) {
                Button(interfaceText("刷新状态"), systemImage: "arrow.clockwise") { Task { await load() } }
                    .disabled(busy)
                Spacer(minLength: 4)
                if let status, status.canWatchDesktop {
                    Button(interfaceText("接管电脑"), systemImage: "hand.raised") { controlRequested = true }
                        .disabled(busy || status.controlledByOther == true)
                        .accessibilityIdentifier("dapa.workbench.takeover")
                }
                moreActions
            }
            .padding(10)
        }
    }

    private var desktopTitle: String {
        guard let status else { return error == nil ? interfaceText("正在读取电脑状态") : interfaceText("无法连接工作区电脑") }
        if status.canConnectDocker == true && status.connectedDocker != true { return interfaceText("工作区电脑尚未连接") }
        guard status.kind == "docker" else { return interfaceText("此工作区没有 Docker 隔离电脑") }
        guard status.nativeControlsAvailable == true else { return interfaceText("当前服务无法提供原生实时画面") }
        if status.state == "booting" || (status.canStartDesktop && busy) { return interfaceText("正在启动隔离电脑") }
        if status.canStartDesktop { return interfaceText("隔离电脑") + status.stateLabel }
        guard status.screenAvailable else { return interfaceText("实时画面尚未就绪") }
        if busy { return interfaceText("正在打开实时画面") }
        if error != nil { return interfaceText("实时画面未连接") }
        return interfaceText("工作区实时画面")
    }

    @ViewBuilder
    private func controls(_ state: WorkbenchComputerStatus) -> some View {
        if state.state == "running" {
            if state.terminalAvailable {
                Button(interfaceText("打开隔离终端"), systemImage: "terminal") { controlRequested = true }
                    .disabled(busy || state.controlledByOther == true)
                    .accessibilityIdentifier("dapa.workbench.takeover")
            } else {
                Text(interfaceText("此电脑未提供终端。")).foregroundStyle(.secondary)
            }
            if state.controlledByOther == true {
                Text(interfaceText("另一台设备当前持有控制权。")).foregroundStyle(.secondary)
            }
        } else if state.state != "booting" {
            Button(interfaceText("启动隔离电脑"), systemImage: "play") { Task { await setState("computer.boot") } }.disabled(busy)
        }
    }

    private func load() async {
        do {
            let reply: WorkbenchComputerStatus = try await scope.call("computer.status")
            try Task.checkCancellation()
            status = reply
            error = nil
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            self.error = error.localizedDescription
            status = nil
        }
    }

    private func setState(_ operation: String) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            status = try await scope.call(operation)
            await load()
        } catch { self.error = error.localizedDescription }
    }

    private func open(interactive: Bool) async {
        guard !busy, visible, scenePhase == .active else { return }
        let openingPresentation = presentationID
        let isRequested = { visible && scenePhase == .active && presentationID == openingPresentation }
        busy = true
        error = nil
        defer { busy = false }
        do {
            if interactive { pendingLease = try await scope.takeControl(isRequested: isRequested) }
            guard isRequested() else { throw CancellationError() }
            let operation = surface == .terminal ? "computer.terminalUrl" : "computer.screenUrl"
            let result: WorkbenchScreenPath = try await scope.call(operation,
                surface == .terminal ? [:] : ["viewOnly": .bool(!interactive)])
            guard isRequested() else { throw CancellationError() }
            guard let raw = result.url else { throw WorkbenchScreenError.unavailable }
            let request = try await scope.client.screenRequest(raw)
            let store = try await scope.client.screenDataStore()
            guard isRequested() else { throw CancellationError() }
            guard let url = request.url,
                  url.path.split(separator: "/").dropFirst(2).first == (interactive ? "control" : "view") else {
                throw NativeWorkbenchClient.Failure.invalid
            }
            if surface == .terminal, url.lastPathComponent != "terminal.html" {
                throw NativeWorkbenchClient.Failure.unsupported
            }
            let rules = try await WorkbenchCapabilityPolicy.rules(for: url)
            guard isRequested(), scope.isCurrent else { throw CancellationError() }
            connection = .loading
            desktopAspectRatio = nil
            screen = WorkbenchScreenSession(request: request, dataStore: store, rules: rules, lease: pendingLease)
            pendingLease = nil
        } catch {
            if let lease = pendingLease {
                pendingLease = nil
                await WorkbenchControlCoordinator.shared.release(lease)
            }
            if isRequested(), !(error is CancellationError) {
                if case NativeWorkbenchClient.Failure.rejected("unsupported_screen_route") = error {
                    self.error = interfaceText("隔离电脑正在运行，服务未能提供可用的画面入口。")
                } else {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private func returnControl() async {
        guard !busy, let lease = screen?.lease else { return }
        screen = nil
        busy = true
        await WorkbenchControlCoordinator.shared.release(lease)
        busy = false
        guard visible else { return }
        await load()
        if surface == .desktop, status?.state == "running", status?.screenAvailable == true {
            await open(interactive: false)
        }
    }

    private func showSurface(_ next: Surface) async {
        guard !busy, visible, surface != next else { return }
        busy = true
        defer { busy = false }
        let switchingPresentation = presentationID
        let lease = screen?.lease
        screen = nil
        browserPreview = nil
        error = nil
        if let lease { await WorkbenchControlCoordinator.shared.release(lease) }
        guard visible, presentationID == switchingPresentation else { return }
        surface = next
        watchOnFirstLoad = next == .desktop
    }

    private func closeScreen(clearPreview: Bool = true) {
        if clearPreview { browserPreview = nil }
        guard let current = screen else { return }
        screen = nil
        guard let lease = current.lease else { return }
        Task { await WorkbenchControlCoordinator.shared.release(lease) }
    }

    private func endPresentation() {
        presentationID = UUID()
        controlRequested = false
        stopRequested = false
        closeScreen()
        guard let lease = pendingLease else { return }
        pendingLease = nil
        Task { await WorkbenchControlCoordinator.shared.release(lease) }
    }
}

private enum WorkbenchScreenError: LocalizedError {
    case unavailable
    var errorDescription: String? { interfaceText("实时画面尚未就绪。") }
}

@MainActor
private enum WorkbenchCapabilityPolicy {
    static func rules(for url: URL) async throws -> WKContentRuleList {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = parts.host else { throw NativeWorkbenchClient.Failure.invalid }
        let capability = "/" + url.path.split(separator: "/").prefix(4).joined(separator: "/") + "/"
        let prefix = NSRegularExpression.escapedPattern(for: capability)
        let authority = NSRegularExpression.escapedPattern(for: host + (parts.port.map { ":" + String($0) } ?? ""))
        let schemes = url.scheme == "https" ? ["https", "wss"] : ["http", "ws"]
        let rules: [[String: [String: String]]] = [
            ["trigger": ["url-filter": "^http"], "action": ["type": "block"]],
            ["trigger": ["url-filter": "^ws"], "action": ["type": "block"]]
        ] + schemes.map { scheme in
            ["trigger": ["url-filter": "^" + scheme + "://" + authority + prefix],
             "action": ["type": "ignore-previous-rules"]]
        }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: rules), as: UTF8.self)
        let identifier = "DAPA.native-workspace." + UUID().uuidString
        guard let store = WKContentRuleListStore.default(),
              let compiled = try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) else {
            throw NativeWorkbenchClient.Failure.invalid
        }
        try await store.removeContentRuleList(forIdentifier: identifier)
        return compiled
    }
}

#if os(macOS)
private struct WorkbenchCapabilityWebView: NSViewRepresentable {
    let session: WorkbenchScreenSession
    let onConnection: (WorkbenchScreenConnection, CGFloat?) -> Void

    func makeCoordinator() -> WorkbenchCapabilityNavigation {
        WorkbenchCapabilityNavigation(session: session, onConnection: onConnection)
    }

    func makeNSView(context: Context) -> WKWebView { context.coordinator.makeWebView() }
    func updateNSView(_ webView: WKWebView, context: Context) {}
    static func dismantleNSView(_ webView: WKWebView, coordinator: WorkbenchCapabilityNavigation) { coordinator.stop(webView) }
}
#else
private struct WorkbenchCapabilityWebView: UIViewRepresentable {
    let session: WorkbenchScreenSession
    let onConnection: (WorkbenchScreenConnection, CGFloat?) -> Void

    func makeCoordinator() -> WorkbenchCapabilityNavigation {
        WorkbenchCapabilityNavigation(session: session, onConnection: onConnection)
    }

    func makeUIView(context: Context) -> WKWebView { context.coordinator.makeWebView() }
    func updateUIView(_ webView: WKWebView, context: Context) {}
    static func dismantleUIView(_ webView: WKWebView, coordinator: WorkbenchCapabilityNavigation) { coordinator.stop(webView) }
}
#endif

@MainActor
private final class WorkbenchCapabilityNavigation: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private let session: WorkbenchScreenSession
    private let onConnection: (WorkbenchScreenConnection, CGFloat?) -> Void
    private var failed = false

    init(session: WorkbenchScreenSession, onConnection: @escaping (WorkbenchScreenConnection, CGFloat?) -> Void) {
        self.session = session
        self.onConnection = onConnection
    }

    func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = session.dataStore
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(session.rules)
        configuration.userContentController.add(self, name: "dapaScreenState")
        let desktop = session.request.url?.lastPathComponent != "terminal.html"
        configuration.userContentController.addUserScript(WKUserScript(source: """
            (() => {
                const desktop = \(desktop ? "true" : "false");
                const send = (state) => window.webkit.messageHandlers.dapaScreenState.postMessage(state);
                let generation = 0;

                // noVNC's connect signal precedes painting. The first opaque framebuffer
                // pixel confirms a rendered frame, including a legitimately black desktop.
                const paintedFrame = () => {
                    const canvas = document.querySelector("#screen canvas, #noVNC_container canvas");
                    if (!canvas?.width || !canvas.height) return null;
                    const rect = canvas.getBoundingClientRect();
                    if (!rect.width || !rect.height) return null;
                    try {
                        const context = canvas.getContext("2d");
                        const painted = [0.25, 0.5, 0.75].some((point) =>
                            context?.getImageData(Math.floor(canvas.width * point),
                                Math.floor(canvas.height * point), 1, 1).data[3] > 0);
                        return painted ? { state: "connected", width: canvas.width, height: canvas.height } : null;
                    } catch {
                        return null;
                    }
                };
                const waitForFrame = (attempt, until) => {
                    if (generation !== attempt) return;
                    const frame = paintedFrame();
                    if (frame) {
                        requestAnimationFrame(() => requestAnimationFrame(() => {
                            if (generation === attempt) send(frame);
                        }));
                    } else if (performance.now() >= until) {
                        send("frameTimedOut");
                    } else {
                        setTimeout(() => waitForFrame(attempt, until), 100);
                    }
                };

                window.ReactNativeWebView = {
                    postMessage(value) {
                        try {
                            const state = JSON.parse(value).rakazoScreen;
                            if (!["loading", "connecting", "connected", "failed", "disconnected"].includes(state)) return;
                            const attempt = ++generation;
                            if (desktop && state === "connected") {
                                send("waitingForFrame");
                                waitForFrame(attempt, performance.now() + 15000);
                            } else {
                                send(state);
                            }
                        } catch {
                        }
                    }
                };
            })();
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.load(session.request)
        return view
    }

    func stop(_ view: WKWebView) {
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "dapaScreenState")
        view.stopLoading()
        view.loadHTMLString("", baseURL: nil)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !failed, message.frameInfo.isMainFrame, allows(message.frameInfo.request.url) else { return }
        if let raw = message.body as? String, let state = WorkbenchScreenConnection(rawValue: raw) {
            guard state != .connected || session.request.url?.lastPathComponent == "terminal.html" else { return }
            onConnection(state, nil)
        } else if let frame = message.body as? [String: Any], frame["state"] as? String == "connected",
                  let width = frame["width"] as? Int, let height = frame["height"] as? Int,
                  (1...8192).contains(width), (1...8192).contains(height) {
            let ratio = CGFloat(width) / CGFloat(height)
            onConnection(.connected, (0.4...4).contains(ratio) ? ratio : nil)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame == true, !action.shouldPerformDownload,
              action.request.httpMethod == "GET", allows(action.request.url) else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard response.isForMainFrame, allows(response.response.url),
              let http = response.response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              response.canShowMIMEType else {
            Task { @MainActor in self.reportFailure() }
            return .cancel
        }
        return .allow
    }

    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { reportFailure(error) }
    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { reportFailure(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { reportFailure() }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }

    private func allows(_ url: URL?) -> Bool {
        guard let url, let approved = session.request.url else { return false }
        return url == approved
    }

    private func reportFailure(_ error: Error? = nil) {
        guard !failed, (error as? URLError)?.code != .cancelled else { return }
        failed = true
        onConnection(.failed, nil)
    }
}

private struct WorkbenchModel: Decodable, Identifiable, Sendable {
    let id: String
    let name: String
    var taskTools: [String]? = nil

    var taskToolLabel: String? {
        guard let taskTools, !taskTools.isEmpty else { return nil }
        let labels = ["calculator": interfaceText("计算器"), "datetime": interfaceText("日期与时间"), "browser_navigate": interfaceText("打开网页"),
                      "browser_observe": interfaceText("读取网页"), "browser_search": interfaceText("网页搜索"), "browser_click": interfaceText("点击网页控件"),
                      "browser_type": interfaceText("填写网页"), "browser_scroll": interfaceText("滚动网页"), "browser_show": interfaceText("交给用户接管浏览器")]
        return taskTools.map { labels[$0] ?? $0 }.joined(separator: "、")
    }

    var supportsFlightBrowser: Bool {
        guard let taskTools else { return true }
        return ["browser_navigate", "browser_observe", "browser_click", "browser_type"].allSatisfy(taskTools.contains)
    }
}

#if os(macOS)
private struct WorkbenchModelOptions: Decodable {
    let connected: [WorkbenchModel]
    let attachable: [WorkbenchModel]
}
#endif

private struct WorkbenchRunProgress: Decodable {
    let privacy: HostPrivacyEvidence?
    let masking: HostMaskingEvidence?
    typealias Approval = WorkbenchApprovalCard
    let workspaceApprovalVersion: Int?
    let approvalMode: WorkspaceApprovalMode?

    struct Artifact: Decodable, Identifiable {
        let id: String
        let name: String
        let mimeType: String
        let size: Int
    }

    struct Transfer: Decodable {
        let state: String
        let location: String
        let sentBytes: Int?
        let receivedBytes: Int?
        let confirmedDevice: String?
        let confirmedEngine: String?

        var locationLabel: String {
            switch location {
            case "local": interfaceText("本地")
            case "cloud": interfaceText("云端")
            default: interfaceText("未知")
            }
        }

        var stateLabel: String {
            switch state {
            case "pending", "queued": interfaceText("等待")
            case "started", "running", "streaming": interfaceText("传输中")
            case "completed", "succeeded", "success": interfaceText("已完成")
            case "cancelled", "canceled": interfaceText("已取消")
            case "interrupted", "incomplete": interfaceText("记录中断")
            case "failed", "error": interfaceText("失败")
            default: interfaceText("未知")
            }
        }

        func bytes(_ value: Int?) -> String {
            guard let value, value >= 0 else { return interfaceText("未知") }
            if value < 1_000 { return "\(value) B" }
            return ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .decimal)
        }
    }

    let runId: String
    let status: String
    let model: String?
    let modelId: String?
    let steps: [NativeWorkspaceStep]
    let externalToolActivity: Bool?
    let output: String?
    let request: String?
    let legacyArchive: Bool?
    let legacyStatusVerified: Bool?
    let approvals: [Approval]?
    let artifacts: [Artifact]?
    let transfer: Transfer?
    let executionEnvironment: String?
    let browserAvailable: Bool?

    var finished: Bool {
        ["completed", "succeeded", "failed", "cancelled", "canceled", "stopped", "error", "aborted", "interrupted"].contains(status)
    }

    var label: String {
        switch status {
        case "queued", "pending", "leased": interfaceText("排队中")
        case "running": interfaceText("运行中")
        case "completed", "succeeded": interfaceText("已完成")
        case "failed", "error": interfaceText("失败")
        case "cancelled", "canceled", "stopped", "aborted": interfaceText("已停止")
        case "waiting_for_approval", "waiting_approval", "waiting_input", "waiting_takeover": interfaceText("等待处理")
        case "interrupted" where legacyArchive == true && legacyStatusVerified != true: interfaceText("历史状态待核对")
        case "interrupted": interfaceText("已中断")
        default: interfaceText("状态待确认")
        }
    }

    var transferState: ChatTransferRecord.State {
        switch status {
        case "completed", "succeeded": .completed
        case "failed", "error": .failed
        case "cancelled", "canceled", "stopped", "aborted": .cancelled
        case "interrupted": .interrupted
        case "running", "waiting_for_approval", "waiting_approval", "waiting_input", "waiting_takeover": .generating
        default: .pending
        }
    }
}

private struct WorkbenchPendingRun: Codable {
    enum Engine: String, Codable {
        case legacy, native

        var displayName: String {
            switch self {
            case .legacy: interfaceText("旧工作台")
            case .native: interfaceText("Mac 原生任务服务")
            }
        }
    }

    let digest: String
    let nonce: String
    let modelID: String
    let modelName: String?
    let privacyPreview: PrivacySummary?
    let engine: Engine?
    var approvalMode: WorkspaceApprovalMode? = nil
    var publicBrowsing: Bool? = nil
    var publicWebSearchEnabled: Bool? = nil
    var webMultiSourceSearch: Bool? = nil
    var webParallelSearch: Bool? = nil

    var submittedEngine: Engine { engine ?? .legacy }
}

private struct WorkbenchSubmittedRun: Codable, Identifiable {
    let id: String
    let nonce: String?
    let modelID: String?
    let modelName: String?
    let submittedAt: Date
    let privacyPreview: PrivacySummary?
    var approvalMode: WorkspaceApprovalMode? = nil
    var webEnabled: Bool? = nil
}

private enum WorkbenchTaskIdentityError: LocalizedError {
    case modelMismatch

    var errorDescription: String? { interfaceText("无法确认任务使用了所选模型。") }
}

private func workbenchExecutionLabel(_ environment: String?) -> String? {
    switch environment {
    case "mac": interfaceText("Mac 本机")
    case "docker": interfaceText("Docker 工作区")
    default: nil
    }
}

@MainActor
private extension NativeWorkbenchScope {
    func recordFileDownload(name: String, bytes: Int) {
        guard let conversationID = conversation?.id else { return }
        var record = ChatTransferRecord(id: UUID())
        record.workspaceOperation = .fileDownload
        record.executedOn = .mac
        record.receivedBytes = bytes
        record.state = .completed
        record.statusDetail = "文件已获取"
        container.nativeWorkspace.recordWorkspaceTask(record, conversationID: conversationID)
        container.nativeWorkspace.updateTaskPreview(recordID: record.id, request: name)
    }

    var lumiTaskKey: String {
        var scopeID = request.workspaceID + "\n" + request.botID
        if let conversationID = request.conversationID { scopeID += "\n" + conversationID.uuidString }
        let digest = SHA256.hash(data: Data(scopeID.utf8)).map { String(format: "%02x", $0) }.joined()
        return "dapa.workbench.lumi." + digest
    }

    func storedRuns() -> [WorkbenchSubmittedRun] {
        if let bytes = UserDefaults.standard.data(forKey: lumiTaskKey + ".runs"),
           let runs = try? JSONDecoder().decode([WorkbenchSubmittedRun].self, from: bytes) {
            return runs
        }
        guard let legacyID = UserDefaults.standard.string(forKey: lumiTaskKey + ".run") else { return [] }
        return [.init(id: legacyID, nonce: nil, modelID: nil, modelName: nil, submittedAt: .now, privacyPreview: nil)]
    }

    func taskStatus(_ run: WorkbenchSubmittedRun) async throws -> WorkbenchRunProgress {
        let id = run.id
        let result: WorkbenchRunProgress = try await call("task.status", ["runId": .string(id)])
        try Task.checkCancellation()
        guard result.runId == id else { throw NativeWorkbenchClient.Failure.invalid }
        if let modelID = run.modelID, result.modelId != modelID { throw WorkbenchTaskIdentityError.modelMismatch }
        guard result.approvalMode == run.approvalMode,
              result.workspaceApprovalVersion == (run.approvalMode == nil ? nil : 1) else {
            throw NativeWorkbenchClient.Failure.invalid
        }
        #if os(macOS)
        if run.approvalMode != nil {
            guard result.executionEnvironment == "mac" else { throw NativeWorkbenchClient.Failure.invalid }
            if let cards = result.approvals, !cards.isEmpty {
                guard result.status == "waiting_input", cards.count == 1,
                      let waiting = result.steps.last, cards[0].matches(waiting) else {
                    throw NativeWorkbenchClient.Failure.invalid
                }
            }
        }
        #endif
        for step in result.steps where step.type == "tool_receipt" {
            guard let tool = step.tool, let receipt = step.receipt,
                  receipt.matches(workspaceID: request.workspaceID, botID: request.botID,
                                  conversationID: nil, runID: id),
                  receipt.deviceId == "local-mac", receipt.operation == "task." + tool,
                  run.approvalMode == nil || receipt.callId == step.callId else {
                throw NativeWorkbenchClient.Failure.invalid
            }
        }
        return result
    }

    func updateTransfer(_ nonce: String, model: String?, change: (inout ChatTransferRecord) -> Void) {
        guard let id = UUID(uuidString: nonce), let conversationID = conversation?.id else { return }
        let workspace = container.nativeWorkspace
        let previous = workspace.workspaceTaskRecords(conversationID: conversationID).first { $0.id == id }
        var record = previous ?? ChatTransferRecord(id: id, model: model)
        record.workspaceTaskOriginID = request.workspaceID
        record.workspaceTaskBotID = request.botID
        change(&record)
        guard record != previous else { return }
        record.updatedAt = .now
        workspace.recordWorkspaceTask(record, conversationID: conversationID)
    }

    func recordTaskStatus(_ result: WorkbenchRunProgress, for run: WorkbenchSubmittedRun) {
        guard let nonce = run.nonce else { return }
        #if os(macOS)
        if result.finished { WorkspaceTaskWebGrants.shared.finish(nonce) }
        #endif
        let environment = workbenchExecutionLabel(result.executionEnvironment)
        updateTransfer(nonce, model: run.modelName) { record in
            guard record.workspaceStatusFinal != true || result.finished else { return }
            if result.legacyArchive == true {
                if let observedModel = result.model { record.model = observedModel }
                if result.legacyStatusVerified != true, record.workspaceStatusFinal == true { return }
            }
            record.modelID = run.modelID ?? result.modelId
            record.state = result.transferState
            record.privacyInspection = result.privacy?.summary
            record.masking = result.masking?.summary
            record.statusDetail = result.label
            record.workspaceStatusFinal = result.finished
            if let environment { record.executionEnvironment = environment }
            if result.transfer?.confirmedDevice == "mac" { record.executedOn = .mac }
            if result.transfer?.confirmedDevice == "iphone" { record.executedOn = .iPhone }
            if result.transfer?.confirmedEngine?.lowercased() == "lumi" { record.engine = "LUMI" }
            else if result.transfer?.confirmedDevice == "iphone" { record.engine = result.transfer?.confirmedEngine }
            if result.legacyArchive != true {
                if record.firstOutputAt == nil, let output = result.output, !output.isEmpty { record.firstOutputAt = .now }
                record.updateWorkspaceSteps(result.steps, destination: environment, externalToolActivity: result.externalToolActivity)
            }
        }
        if let id = UUID(uuidString: nonce), conversation != nil,
           result.output != nil || result.request != nil {
            container.nativeWorkspace.updateTaskPreview(recordID: id, request: result.request, response: result.output)
        }
    }

    func recordTaskStatusUnavailable(for run: WorkbenchSubmittedRun, modelMismatch: Bool = false) {
        guard let nonce = run.nonce else { return }
        updateTransfer(nonce, model: run.modelName) { record in
            guard record.workspaceStatusFinal != true else { return }
            record.state = .interrupted
            record.statusDetail = modelMismatch ? WorkbenchTaskIdentityError.modelMismatch.errorDescription : "等待重新连接"
        }
    }
}

extension AppContainer {
    func connectWorkbenchTransferMonitor() {
        #if os(macOS)
        settings.onWorkspaceWebDisabled = {
            let grants = WorkspaceTaskWebGrants.shared
            grants.withdraw()
            Task { await grants.cancelPending() }
        }
        #endif
        nativeWorkspace.readAutomationPermissions = { [weak self] in
            guard let self, let id = self.nativeWorkspace.workspaceID else { throw NativeWorkbenchClient.Failure.offline }
            let result: NativeAutomationPermissions = try await NativeWorkbenchClient().call(
                "automation.status", workspaceID: id, botID: "automation"
            )
            guard self.nativeWorkspace.workspaceID == id else { throw NativeWorkbenchClient.Failure.changed }
            return result
        }
        nativeWorkspace.updateAutomationPermission = { [weak self] permission, allowed in
            guard let self, let id = self.nativeWorkspace.workspaceID else { throw NativeWorkbenchClient.Failure.offline }
            let result: NativeAutomationPermissions = try await NativeWorkbenchClient().call(
                "automation.set", workspaceID: id, botID: "automation",
                input: ["scope": .string(permission.rawValue), "allowed": .bool(allowed)]
            )
            guard self.nativeWorkspace.workspaceID == id else { throw NativeWorkbenchClient.Failure.changed }
            return result
        }
        nativeWorkspace.refreshWorkspaceTaskTransfer = { [weak self] conversationID, recordID in
            guard let self, let conversation = chat.conversation(id: conversationID) else { return nil }
            let evidence = self.nativeWorkspace.workspaceTaskRecords(conversationID: conversationID).first { $0.id == recordID }
            guard let workspaceID = evidence?.workspaceTaskOriginID ?? conversation.hostWorkspaceID,
                  let botID = evidence?.workspaceTaskBotID ?? conversation.botID else { return nil }
            let scope = NativeWorkbenchScope(container: self, request: .init(workspaceID: workspaceID, botID: botID,
                                                                            panel: .workspaceTask, conversationID: conversationID,
                                                                            recoverAccountRoute: evidence?.workspaceTaskBotID != nil))
            guard scope.isCurrent, let run = scope.storedRuns().first(where: { $0.nonce.flatMap(UUID.init(uuidString:)) == recordID }) else {
                return nil
            }
            do {
                let result = try await scope.taskStatus(run)
                scope.recordTaskStatus(result, for: run)
                return result.finished ? nil : .seconds(3)
            } catch {
                guard !Task.isCancelled, scope.isCurrent else { return nil }
                scope.recordTaskStatusUnavailable(for: run, modelMismatch: error is WorkbenchTaskIdentityError)
                return .seconds(12)
            }
        }
    }
}

private struct WorkbenchSubmission: Sendable {
    let model: WorkbenchModel
    let phoneModel: JSONValue?
    let approvalMode: WorkspaceApprovalMode?
    let web: NativeTaskWebAccess
    let webEpoch: UUID?
    let prompt: String
    let files: [WorkbenchTaskAttachment]
    let privacy: PrivacySummary
}

private struct WorkbenchTaskAttachment: Identifiable, Sendable {
    static let countLimit = 4
    static let byteLimit = 8 * 1_048_576
    let id = UUID()
    let name: String
    let mimeType: String
    let data: Data

    var wireValue: JSONValue {
        .object(["name": .string(name), "mimeType": .string(mimeType), "contentBase64": .string(data.base64EncodedString())])
    }

    let readableText: String?

    var contentSource: PrivacySource { mimeType.lowercased().hasPrefix("image/") ? .image : .attachmentText }

    init(name: String, mimeType: String, data: Data) {
        self.name = name
        self.mimeType = mimeType
        self.data = data
        self.readableText = readableWorkbenchText(data, mimeType: mimeType)
    }

    static func acceptsName(_ name: String) -> Bool {
        !name.isEmpty && name.utf16.count <= 160 && name != "." && name != ".." &&
            !name.contains("/") && !name.contains("\\") && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func read(_ url: URL, remainingBytes: Int) throws -> Self {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .contentTypeKey])
        let name = url.lastPathComponent
        guard values.isRegularFile == true, acceptsName(name) else { throw WorkbenchTaskAttachmentError.invalid }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var bytes = Data()
        while let chunk = try input.read(upToCount: min(65_536, remainingBytes - bytes.count + 1)), !chunk.isEmpty {
            bytes.append(chunk)
            guard bytes.count <= remainingBytes else { throw WorkbenchTaskAttachmentError.tooLarge }
        }
        guard !bytes.isEmpty else { throw WorkbenchTaskAttachmentError.invalid }
        let mime = values.contentType?.preferredMIMEType ?? UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
        let supportedMIME = mime.flatMap { value in
            value.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9.+-]*\/[a-zA-Z0-9][a-zA-Z0-9.+-]*/) != nil ? value : nil
        }
        return Self(name: name, mimeType: supportedMIME ?? "application/octet-stream", data: bytes)
    }
}

private enum WorkbenchTaskAttachmentError: LocalizedError {
    case tooMany, tooLarge, invalid, duplicate

    var errorDescription: String? {
        switch self {
        case .tooMany: interfaceText("每个任务最多添加 4 个附件。")
        case .tooLarge: interfaceText("附件总大小上限为 8 MiB。")
        case .invalid: interfaceText("请选取非空的普通文件，并确认文件名有效。")
        case .duplicate: interfaceText("附件文件名须各不相同。")
        }
    }
}

private struct WorkbenchTaskArtifact: Decodable {
    let name: String
    let mimeType: String
    let contentBase64: String
}

private struct WorkbenchArtifactSelection {
    let file: WorkbenchRunProgress.Artifact
    let runID: String
}

private struct WorkbenchApprovalReview: Identifiable {
    enum Decision: String {
        case allow, deny
        var title: String { self == .allow ? interfaceText("允许一次") : interfaceText("拒绝") }
    }

    let runID: String
    let approval: WorkbenchRunProgress.Approval
    let decision: Decision
    var id: String { approval.id }
}

private struct WorkbenchLumiTaskView: View {
    let scope: NativeWorkbenchScope
    @Environment(\.scenePhase) private var scenePhase
    @State private var taskInputFocused = false
    @State private var models: [WorkbenchModel]?
    @State private var preferredWorkModelID: String?
    #if os(macOS)
    @State private var modelOptions: [WorkbenchModel] = []
    @State private var attachingModel = false
    @State private var modelAttachmentError: String?
    #endif
    @State private var text = ""
    @State private var pending: WorkbenchPendingRun?
    @State private var lastAttemptedDraft: (nonce: String, prompt: String, files: [UUID])?
    @State private var submittedRuns: [WorkbenchSubmittedRun] = []
    @State private var loadedRuns = false
    @State private var runID: String?
    @State private var progress: WorkbenchRunProgress?
    @State private var submitting = false
    @State private var submissionError: String?
    @State private var pollingError: String?
    @State private var readingRunIDs: Set<String> = []
    @State private var confirmAbandon = false
    @State private var recovering = false
    @State private var approvalReview: WorkbenchApprovalReview?
    @State private var approvalFields: [String: String] = [:]
    @State private var approvalError: String?
    @State private var answering = false
    @State private var answeredApprovals: Set<String> = []
    @State private var attachments: [WorkbenchTaskAttachment] = []
    @State private var openAttachmentPicker = false
    @State private var loadingAttachments = false
    @State private var attachmentError: String?
    @State private var artifactError: String?
    @State private var selectedArtifact: WorkbenchArtifactSelection?
    @State private var previewArtifact: WorkbenchFilePreview?
    @State private var downloadingArtifact = false
    @State private var exportArtifact = false
    @State private var artifactDocument: WorkbenchExport?
    @State private var artifactName = "file"
    @State private var artifactType = UTType.data
    @State private var showingFlightPlan = false
    #if os(macOS)
    @Environment(\.openMacWorkspaceTab) private var openMacWorkspaceTab
    #else
    @State private var showingWorkspaceBrowser = false
    #endif
    @State private var flightPlan: FlightWorkspaceDraft?
    @State private var generatedFlightDraft: String?
    @State private var attemptedAutomaticFlight = false
    @State private var attemptedAutomaticBrowsing = false
    @State private var shownFlightApprovals: Set<String> = []

    private func openTaskBrowser(_ runID: String? = nil) {
        #if os(macOS)
        if let runID { openMacWorkspaceTab?(.taskBrowser(botID: scope.request.botID, runID: runID)) }
        else { openMacWorkspaceTab?(.browser) }
        #else
        showingWorkspaceBrowser = true
        #endif
    }

    init(scope: NativeWorkbenchScope) {
        self.scope = scope
        guard let draft = scope.request.composerDraft, scope.conversation != nil else { return }
        _text = State(initialValue: Self.flightPrompt(for: draft) ?? draft.text)
        var names = Set<String>()
        let files = draft.attachments.map { attachment in
            let original = attachment.filename
            let useOriginal = WorkbenchTaskAttachment.acceptsName(original) && names.insert(original).inserted
            let suffix = attachment.mimeType == "image/jpeg" ? "jpg" : "txt"
            let name = useOriginal ? original : "chat-\(attachment.id.uuidString).\(suffix)"
            names.insert(name)
            return WorkbenchTaskAttachment(name: name, mimeType: attachment.mimeType, data: attachment.data)
        }
        _attachments = State(initialValue: files)
    }

    private static func flightPrompt(for draft: NativeWorkbenchComposerDraft) -> String? {
        guard let task = draft.accountTask, task.usesWorkbenchModel else { return nil }
        let goal = task == .flightPurchase
            ? """
              仅当用户已明确选择航班和舱位时才进入预订流程。完成订单页核对及安全的预填，提交订单和付款各使用单独一步，等待针对该航班、日期、旅客人数、舱位及含税总价的一次性确认。出现变更时重新核对。需要登录、证件、验证码或付款验证时交给用户处理。结果不明时先检查订单，不重复提交或付款。区分待支付、已支付和已出票。
              """
            : "只查询和比较航班，列出实际显示的航班号、起降机场、时间、舱位、行李、退改及含税价格。"
        return """
            从 \(FlightWorkspaceSearch.operatorPage.absoluteString) 查询携程国内机票。使用页面控件核对航线、日期和人数。缺少出发地、目的地、日期或人数时，一次列出缺失项。\(goal)
            用户的指令：
            \(draft.text)
            """
    }

    var body: some View {
        ScrollViewReader { scroll in
            taskForm
                .task(id: [runID, progress?.finished == true ? runID : nil]) {
                    guard let runID else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    scroll.scrollTo(runID, anchor: .top)
                }
        }
    }

    private var taskForm: some View {
        taskFields
            .formStyle(.grouped)
            .onChange(of: submittedText.isEmpty) { _, empty in
                if empty { generatedFlightDraft = nil }
            }
            .sheet(isPresented: $showingFlightPlan) {
                WorkbenchFlightPlanView(previous: flightPlan?.validated()) { plan in
                    guard canFillFlightDraft else { return }
                    flightPlan = plan
                    if let data = try? JSONEncoder().encode(plan) {
                        UserDefaults.standard.set(data, forKey: key + ".flight-plan")
                    }
                    let prompt = plan.taskDraft
                    generatedFlightDraft = prompt
                    text = prompt
                }
                #if os(macOS)
                .frame(minWidth: 450, minHeight: 520)
                #endif
            }
            #if os(iOS)
            .sheet(isPresented: $showingWorkspaceBrowser) {
                NavigationStack {
                    VStack(spacing: 0) {
                        if let plan = flightPlan?.validated() {
                            DisclosureGroup(interfaceText("上次机票行程")) {
                                SensitiveChatText.plain(plan.handoffSummary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .accessibilityIdentifier("dapa.flight.handoff-details")
                            }
                            .scaledFont(.subheadline)
                            .padding(12)
                            Divider()
                        }
                        if let runID, progress?.browserAvailable == true {
                            WorkbenchNativeBrowserHandoff(scope: scope, runID: runID)
                        } else {
                            WorkbenchComputerView(scope: scope)
                        }
                    }
                        .navigationTitle(interfaceText("工作区浏览器"))
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(interfaceText("返回任务")) { showingWorkspaceBrowser = false }
                            }
                        }
                }
            }
            #endif
            .confirmationDialog(discardPendingTitle + "？", isPresented: $confirmAbandon, titleVisibility: .visible) {
                if let pending {
                    Button(discardPendingTitle, role: .destructive) {
                        clearPending(pending.nonce)
                        submissionError = nil
                    }
                    .accessibilityIdentifier("dapa.workbench.discard-pending.confirm")
                }
            } message: {
                Text(pendingCrossesEngines
                     ? interfaceText("请先到原服务核对订单、会议或其他操作结果。清除只移除此设备的提交记录。需要重做时，请发起新任务。")
                     : interfaceText("旧请求可能已经启动。放弃只会清除这台设备上的重试记录。"))
            }
            .fileImporter(isPresented: $openAttachmentPicker, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): Task { await addAttachments(urls) }
                case .failure(let error):
                    if (error as? CocoaError)?.code != .userCancelled { attachmentError = interfaceText("无法读取所选附件。") }
                }
            }
            .fileExporter(isPresented: $exportArtifact, document: artifactDocument, contentTypes: [artifactType],
                          defaultFilename: artifactName) { result in
                artifactDocument = nil
                if case .failure = result { artifactError = interfaceText("无法保存任务文件。") }
            } onCancellation: {
                artifactDocument = nil
            }
            .sheet(item: $previewArtifact) { file in WorkbenchFilePreviewView(file: file) }
            .confirmationDialog(interfaceText("任务文件"), isPresented: Binding(get: { selectedArtifact != nil },
                                set: { if !$0 { selectedArtifact = nil } }), titleVisibility: .visible,
                                presenting: selectedArtifact) { selection in
                Button(interfaceText("预览文件")) { Task { await download(selection, preview: true) } }
                Button(interfaceText("下载文件")) { Task { await download(selection, preview: false) } }
            } message: { selection in Text(selection.file.name) }
            .sheet(item: $approvalReview, onDismiss: { if approvalReview == nil { approvalFields.removeAll() } }) { approvalSheet($0) }
            .onChange(of: scope.isCurrent) { _, current in
                if !current { approvalReview = nil; approvalFields.removeAll(); progress = nil }
            }
            .task {
                submittedRuns = storedRuns()
                if let recordID = scope.request.taskRecordID {
                    runID = submittedRuns.first { $0.nonce.flatMap(UUID.init(uuidString:)) == recordID }?.id
                } else if !automatedFlight {
                    runID = submittedRuns.first?.id
                }
                loadedRuns = true
                guard scope.request.taskRecordID == nil else { return }
                pending = storedPending()
                if let data = UserDefaults.standard.data(forKey: key + ".flight-plan") {
                    flightPlan = (try? JSONDecoder().decode(FlightWorkspaceDraft.self, from: data))?.validated()
                }
            }
            .task(id: scope.isCurrent) {
                guard scope.isCurrent, scope.request.taskRecordID == nil else { return }
                await loadModels()
                if !attemptedAutomaticBrowsing, taskEngine == .native,
                   let draft = scope.request.composerDraft, draft.startsPublicBrowsing,
                   draft.text == text, attachments.isEmpty, storedPending() == nil, canSubmit {
                    attemptedAutomaticBrowsing = true
                    await submitDraft()
                    return
                }
                if !attemptedAutomaticFlight, let draft = scope.request.composerDraft,
                   let prompt = Self.flightPrompt(for: draft), text == prompt,
                   storedPending() == nil, canSubmit {
                    attemptedAutomaticFlight = true
                    await submitDraft()
                }
            }
            .task(id: scenePhase == .active && scope.isCurrent ? runID : nil) {
                guard scenePhase == .active, scope.isCurrent, let runID else { return }
                await poll(runID)
            }
            .task(id: scenePhase == .active && scope.isCurrent && !submitting ? pending?.nonce : nil) {
                guard scenePhase == .active, scope.isCurrent, !submitting, pending != nil else { return }
                await recoverPending()
            }
    }

    private func needsWebAccess(_ selection: WorkbenchApprovalReview) -> Bool {
        selection.approval.kind == "web" && selection.decision == .allow &&
            (!scope.container.settings.publicWebSearchEnabled || !scope.container.nativeWorkspace.supportsWorkbenchWebSearchTool)
    }

    private func approvalField(_ name: String) -> Binding<String> {
        Binding(get: { approvalFields[name] ?? "" }, set: { approvalFields[name] = $0 })
    }

    private var mailFields: [(PrivacySource, String)] {
        approvalFields.map { ($0.key == "recipient" ? .recipient : .toolArguments, $0.value) }
    }

    private var mailNeedsEditing: Bool {
        Set(approvalFields.keys) != Set(["sender", "recipient", "subject", "body"])
            || approvalFields.values.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            || BusinessFieldReview.needsEditing(mailFields)
    }

    private func approvalSheet(_ selection: WorkbenchApprovalReview) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: selection.approval.title).scaledFont(.headline)
                    if selection.approval.fields != nil && selection.decision == .allow {
                        Group {
                            TextField(interfaceText("邮件账号"), text: approvalField("sender"))
                            TextField(interfaceText("收件人"), text: approvalField("recipient"))
                            TextField(interfaceText("主题"), text: approvalField("subject"))
                            TextField(interfaceText("正文"), text: approvalField("body"), axis: .vertical)
                        }
                        .textFieldStyle(.roundedBorder).disabled(answering)
                        ChatDraftPrivacyAdvisory(fields: mailFields)
                        if BusinessFieldReview.needsEditing(mailFields) {
                            Text(BusinessFieldReview.warning).scaledFont(.caption).foregroundStyle(.red)
                        }
                    } else {
                        if let detail = selection.approval.detail, !detail.isEmpty {
                            Text(verbatim: detail).textSelection(.enabled)
                        }
                        ChatDraftPrivacyAdvisory(fields: [(.toolArguments, selection.approval.title),
                                                          (.toolArguments, selection.approval.detail ?? "")])
                    }
                    if needsWebAccess(selection) {
                        Text(interfaceText("当前未授权联网，无法批准本次请求。")).foregroundStyle(.secondary)
                    }
                    if let approvalError {
                        Text(approvalError).scaledFont(.caption).foregroundStyle(.red)
                    }
                    if answering { ProgressView() }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle(selection.approval.isPurchase ? interfaceText("付款明细") : interfaceText("确认\(selection.decision.title)"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(interfaceText("取消")) { approvalReview = nil }.disabled(answering)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(selection.approval.isPurchase && selection.decision == .allow
                           ? interfaceText("确认本次付款") : selection.decision.title) { answer(selection) }
                        .disabled(answering || !scope.isCurrent || needsWebAccess(selection)
                                  || (selection.approval.fields != nil && selection.decision == .allow && mailNeedsEditing))
                        .accessibilityIdentifier("dapa.workbench.lumi-approval.confirm")
                }
            }
        }
        .interactiveDismissDisabled(answering)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 300)
        #endif
    }

    private var taskFields: some View {
        Form {
            if taskEngine == .native && scope.container.nativeWorkspace.supportsWorkbenchWebSearchTool {
                Section {
                    #if os(macOS)
                    SharedWebAccessControl(settings: scope.container.settings, requiresExplicitConsent: true)
                    #else
                    SharedWebAccessControl(settings: scope.container.settings)
                    #endif
                } footer: {
                    #if os(macOS)
                    Text(interfaceText("关闭联网将停止本机已授权联网的 Bot 对话和工作区任务。断线时会在重连后请求停止。"))
                    #else
                    Text(interfaceText("关闭会停止已获联网权限的 Bot 对话，并阻止新任务联网和新的联网审批。已批准的工作区操作可能继续执行。"))
                    #endif
                }
            }
            if scope.request.taskRecordID == nil {
                Section(interfaceText("提交任务")) {
                    Button(interfaceText("查看工作区浏览器"), systemImage: "desktopcomputer") { openTaskBrowser() }
                        .disabled(!scope.isCurrent)
                        .accessibilityIdentifier("dapa.workbench.browser-handoff")
                    #if os(macOS)
                    if scope.isCurrent && !modelOptions.isEmpty {
                        let labels = ModelDisplayLabel.pickerLabels(modelOptions.map { (id: $0.id, label: $0.name) })
                        Menu(interfaceText("连接本机模型"), systemImage: "link") {
                            ForEach(modelOptions) { model in
                                Button(labels[model.id] ?? model.name) { Task { await attachModel(model) } }
                            }
                        }
                        .disabled(attachingModel || submitting || pending != nil)
                        .accessibilityIdentifier("espa.workbench.attach-model")
                    }
                    if attachingModel { ProgressView(interfaceText("正在连接本机模型")) }
                    if let modelAttachmentError {
                        Text(modelAttachmentError).scaledFont(.caption).foregroundStyle(.red)
                    }
                    #endif
                    if let workModels, !workModels.isEmpty {
                        let labels = ModelDisplayLabel.pickerLabels(workModels.map { (id: $0.id, label: $0.name) })
                        Picker(workModels.contains { $0.id.hasPrefix("phone:") } ? interfaceText("本地模型") : interfaceText("本地 LUMI 模型"),
                               selection: Binding(get: { workModelOverride ?? "" }, set: { selectTaskModel($0) })) {
                            if let chatModelID {
                                if let name = labels[chatModelID] {
                                    Text(interfaceText("跟随当前聊天模型（\(name)）")).tag("")
                                } else {
                                    Text(interfaceText("跟随当前聊天模型（当前模型不可用于任务）")).tag("")
                                }
                            } else {
                                Text(interfaceText("跟随当前聊天模型")).tag("")
                            }
                            if let workModelOverride, !workModels.contains(where: { $0.id == workModelOverride }) {
                                Text(interfaceText("已选模型当前不可用")).tag(workModelOverride)
                            }
                            ForEach(workModels) { model in Text(labels[model.id] ?? model.name).tag(model.id) }
                        }.disabled(submitting || pending != nil)
                        if let tools = selectedTaskModel?.taskToolLabel {
                            Text(interfaceText("这款模型目前可在工作区使用\(tools)。"))
                                .scaledFont(.caption).foregroundStyle(.secondary)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            PrivacyMarkedTextEditor(text: $text, focused: $taskInputFocused, placeholder: interfaceText("输入本次任务"),
                                                    identifier: "dapa.workbench.lumi-text")
                                .disabled(submitting)
                            let readable = attachments.compactMap(\.readableText)
                            ChatDraftPrivacyAdvisory(fields: [(.workspace, submittedText)]
                                + attachments.map { (.attachmentName, $0.name) }
                                + readable.map { (.attachmentText, $0) },
                                missing: attachments.filter { $0.readableText == nil }.map(\.contentSource))
                        }
                        if scope.conversation?.id == scope.container.chat.activeID,
                           scope.request.conversationID != nil, text.isEmpty {
                            Button(interfaceText("填入当前聊天草稿"), systemImage: "text.insert") {
                                guard scope.conversation?.id == scope.container.chat.activeID, text.isEmpty else { return }
                                text = scope.container.chat.draft
                            }.disabled(scope.container.chat.draft.isEmpty || submitting)
                        }
                        attachmentRows
                        Button(interfaceText("国内机票"), systemImage: "airplane") { showingFlightPlan = true }
                            .disabled(!canFillFlightDraft)
                            .accessibilityIdentifier("dapa.workbench.flights")
                        if flightModelNeedsBrowser {
                            Text(interfaceText("选择支持打开、读取、点击和填写网页的工作模型，即可执行机票任务。"))
                                .scaledFont(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("dapa.workbench.flights.capability")
                        }
                        #if os(macOS)
                        if let mode = submissionMode {
                            LabeledContent(interfaceText("执行方式"), value: interfaceText(mode == .ask ? "每步确认" : "自动执行"))
                                .accessibilityIdentifier("dapa.workbench.approval-mode")
                        } else if !pendingCrossesEngines {
                            Text(interfaceText("当前服务无法验证工作区审批。请更新 Mac 服务，旧请求请先查询原回执。"))
                                .foregroundStyle(.secondary)
                        }
                        #endif
                        if !pendingCrossesEngines {
                            Button(pending == nil ? interfaceText("提交工作区任务") : interfaceText("重试同一请求")) { Task { await submitDraft() } }
                                .disabled(!canSubmit)
                                .accessibilityIdentifier("dapa.workbench.lumi-submit")
                        }
                        if submitting { ProgressView() }
                    } else if scope.isCurrent, workModels != nil {
                        Text(interfaceText("工作区还没有可用的本地模型。")).foregroundStyle(.secondary)
                        Button(interfaceText("重新读取模型")) { Task { await loadModels() } }
                    } else if scope.isCurrent {
                        ProgressView()
                    }
                    if let pending, !submitting {
                        Text(pendingCrossesEngines
                             ? interfaceText("上次提交来自\(pending.submittedEngine.displayName)，结果待核对。")
                             : interfaceText("上次提交结果待确认。可以查询原请求，或使用原模型、原文及原附件重试。"))
                            .scaledFont(.caption).foregroundStyle(.secondary)
                        Button(interfaceText("查询原请求"), systemImage: "arrow.clockwise") { Task { await recoverPending() } }
                            .disabled(recovering || !scope.isCurrent)
                        Button(discardPendingTitle, role: .destructive) { confirmAbandon = true }
                            .disabled(recovering)
                        if recovering { ProgressView() }
                    }
                    if let submissionError { Text(submissionError).scaledFont(.caption).foregroundStyle(.red) }
                }
            }
            if scope.request.taskRecordID != nil, runID == nil {
                if loadedRuns {
                    Text(interfaceText("此设备上的任务回执已不可用。")).foregroundStyle(.secondary)
                } else {
                    ProgressView(interfaceText("正在读取任务"))
                }
            }
                if let runID {
                    Section(interfaceText("任务记录")) {
                        if submittedRuns.count > 1 {
                            Picker(interfaceText("任务"), selection: Binding(get: { self.runID ?? runID }, set: { selectRun($0) })) {
                                ForEach(submittedRuns) { run in
                                    Text("\(run.modelName ?? "工作区任务") · \(run.submittedAt.formatted(date: .abbreviated, time: .shortened))")
                                        .tag(run.id)
                                }
                            }
                            .disabled(answering)
                        }
                        LabeledContent(interfaceText("状态"), value: progress?.label ?? (scope.isCurrent && pollingError == nil ? interfaceText("正在读取") : interfaceText("状态待确认")))
                            .accessibilityIdentifier("dapa.workbench.lumi-status")
                            .id(runID)
                        if let mode = progress?.approvalMode {
                            LabeledContent(interfaceText("执行方式"), value: interfaceText(mode == .ask ? "每步确认" : "自动执行"))
                        }
                        if progress?.legacyArchive == true, let request = progress?.request, !request.isEmpty {
                            DisclosureGroup(interfaceText("任务请求")) {
                                SensitiveChatText.plain(request).textSelection(.enabled)
                            }
                        }
                        if progress?.browserAvailable == true {
                            WorkbenchLiveBrowser(scope: scope, runID: runID, finished: progress?.finished == true)
                        }
                        if let output = progress?.output, !output.isEmpty {
                            SensitiveChatText.linkedText(output).textSelection(.enabled)
                                .accessibilityIdentifier("dapa.workbench.lumi-output")
                        }
                        if let environment = workbenchExecutionLabel(progress?.executionEnvironment) {
                            LabeledContent(interfaceText("运行环境"), value: environment)
                        }
                        if let model = progress?.model, !model.isEmpty {
                            LabeledContent(interfaceText("模型"), value: model)
                        }
                        if let transfer = progress?.transfer {
                            LabeledContent(interfaceText("模型位置"), value: transfer.locationLabel)
                            LabeledContent(interfaceText("传输状态"), value: transfer.stateLabel)
                            LabeledContent(interfaceText("模型端发送载荷"), value: transfer.bytes(transfer.sentBytes))
                            LabeledContent(interfaceText("模型端接收载荷"), value: transfer.bytes(transfer.receivedBytes))
                        }
                        if let preview = submittedRuns.first(where: { $0.id == runID })?.privacyPreview {
                            LabeledContent(interfaceText("本机预览")) { PrivacySummaryLabel(preview) }
                        }
                        LabeledContent(interfaceText("请求检查")) {
                            PrivacySummaryLabel(progress?.runId == runID ? progress?.privacy?.summary : nil)
                        }
                        MaskingReceiptLabel(progress?.runId == runID ? progress?.masking?.summary : nil)
                        if let steps = progress?.steps, !steps.isEmpty {
                            ForEach(Array(steps.suffix(8))) { step in
                                LabeledContent(workbenchDateLabel(step.at), value: step.label)
                            }
                        }
                        if let pollingError { Text(pollingError).scaledFont(.caption).foregroundStyle(.red) }
                        Button(interfaceText("刷新任务状态")) { Task { await refresh(runID) } }
                            .disabled(!scope.isCurrent || readingRunIDs.contains(runID))
                        if progress?.executionEnvironment == "mac", progress?.finished == false {
                            Button(interfaceText("停止任务"), role: .destructive) { Task { await stopNativeTask(runID) } }
                                .disabled(!scope.isCurrent)
                        }
                        if progress?.browserAvailable == true {
                            Button(interfaceText("查看任务浏览器"), systemImage: "globe") { openTaskBrowser(runID) }
                                .disabled(!scope.isCurrent)
                        }
                    }
                    if let artifacts = progress?.artifacts, !artifacts.isEmpty {
                        artifactRows(artifacts, runID: runID)
                    }
                    let approvals = (progress?.approvals ?? []).filter { canAnswer($0, run: runID) }
                    if !approvals.isEmpty {
                        Section(interfaceText("待审批")) {
                            ForEach(approvals) { approval in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(verbatim: approval.title).scaledFont(.headline)
                                    HStack {
                                        Button(approval.isPurchase ? interfaceText("审核付款") : interfaceText("允许一次")) {
                                            review(approval, for: runID, decision: .allow)
                                        }
                                        Button(interfaceText("拒绝"), role: .destructive) { review(approval, for: runID, decision: .deny) }
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(answering || !scope.isCurrent)
                                }
                            }
                        }
                    }
                }
        }
    }

    private var key: String { scope.lumiTaskKey }
    #if os(iOS)
    private var localPhoneModels: [NativePhoneWorkModel] {
        let workspace = scope.container.nativeWorkspace
        guard workspace.supportsNativePhoneInference else { return [] }
        return NativePhoneWorkModel.choices(in: scope.container, includingInactive: workspace.supportsNativePhoneWorkSelections)
    }
    #endif

    private var workModels: [WorkbenchModel]? {
        #if os(iOS)
        let phoneModels = localPhoneModels
        if !phoneModels.isEmpty { return (models ?? []) + phoneModels.map { WorkbenchModel(id: $0.id, name: $0.name) } }
        #endif
        return models
    }

    private var chatModelID: String? {
        if let id = scope.conversation?.hostModel?.id { return id }
        #if os(iOS)
        if let conversation = scope.conversation {
            let variantID = conversation.variantID
            let choices = localPhoneModels.filter { $0.model == conversation.modelID }
            if let exact = choices.first(where: { $0.variant == variantID }) { return exact.id }
            let matching = choices.filter { choice in
                scope.container.models.pairedWorkspaceModel(modelID: choice.model, variantID: choice.variant)?
                    .variant.matchesPersistedID(variantID) == true
            }
            if matching.count == 1 { return matching.first?.id }
        }
        #endif
        return nil
    }

    private var workModelOverride: String? { pending?.modelID ?? preferredWorkModelID }
    private var modelID: String { workModelOverride ?? chatModelID ?? "" }
    private var selectedTaskModel: WorkbenchModel? { workModels?.first { $0.id == modelID } }

    private func selectTaskModel(_ id: String) {
        guard pending == nil, id.isEmpty || workModels?.contains(where: { $0.id == id }) == true else { return }
        preferredWorkModelID = id.isEmpty ? nil : id
        UserDefaults.standard.set(preferredWorkModelID, forKey: key + ".model")
    }

    private var automatedFlight: Bool { scope.request.composerDraft?.accountTask?.usesWorkbenchModel == true }
    private var pendingKey: String {
        guard let draft = scope.request.composerDraft, let action = draft.accountTask,
              action.usesWorkbenchModel else { return key + ".pending" }
        let fingerprint = SHA256.hash(data: Data((action.rawValue + "\n" + draft.text).utf8))
            .map { String(format: "%02x", $0) }.joined()
        return key + ".pending." + fingerprint
    }

    private var submittedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var taskEngine: WorkbenchPendingRun.Engine {
        scope.container.nativeWorkspace.supportsLocalTaskEngine ? .native : .legacy
    }
    private var pendingCrossesEngines: Bool {
        scope.isCurrent && (pending.map { $0.submittedEngine != taskEngine } ?? false)
    }
    private var discardPendingTitle: String {
        pendingCrossesEngines ? interfaceText("清除旧提交记录") : interfaceText("放弃此待确认提交")
    }
    private var flightModelNeedsBrowser: Bool { selectedTaskModel?.supportsFlightBrowser == false }
    private var isFlightDraft: Bool { automatedFlight || generatedFlightDraft != nil }

    private var canFillFlightDraft: Bool {
        scope.isCurrent && pending == nil && !submitting && !recovering && !loadingAttachments && !flightModelNeedsBrowser
            && (submittedText.isEmpty || text == generatedFlightDraft) && attachments.isEmpty
    }

    #if os(macOS)
    private var submissionMode: WorkspaceApprovalMode? {
        let workspace = scope.container.nativeWorkspace
        guard taskEngine == .native, workspace.workspaceApprovalVersion == 1,
              workspace.supportsToolReceipts, workspace.privacyMaskingVersion == 1 else { return nil }
        if let pending { return pending.approvalMode }
        return WorkspaceApprovalMode(rawValue: scope.container.settings.agentApprovalMode)
    }
    #endif

    private var canSubmit: Bool {
        #if os(macOS)
        guard submissionMode != nil else { return false }
        #endif
        return scope.isCurrent && !pendingCrossesEngines && !submitting && !recovering && !loadingAttachments && attachmentLimitError == nil
            && !submittedText.isEmpty
            && selectedTaskModel != nil && !(isFlightDraft && flightModelNeedsBrowser)
    }

    private var attachmentLimitError: String? {
        if attachments.count > WorkbenchTaskAttachment.countLimit {
            return WorkbenchTaskAttachmentError.tooMany.localizedDescription
        }
        if attachments.reduce(0, { $0 + $1.data.count }) > WorkbenchTaskAttachment.byteLimit {
            return WorkbenchTaskAttachmentError.tooLarge.localizedDescription
        }
        return nil
    }

    @ViewBuilder private var attachmentRows: some View {
        ForEach(attachments) { attachment in
            HStack {
                Label { SensitiveChatText.plain(attachment.name).lineLimit(1) } icon: { Image(systemName: "paperclip") }
                Spacer(minLength: 8)
                Button(interfaceText("移除附件"), systemImage: "xmark.circle") {
                    attachments.removeAll { $0.id == attachment.id }
                    attachmentError = nil
                }
                .buttonStyle(.borderless)
                .labelStyle(.iconOnly)
                .accessibilityLabel(interfaceText("移除附件 \(attachment.name)"))
                .disabled(submitting || loadingAttachments)
            }
        }
        Button(interfaceText("添加附件"), systemImage: "paperclip") { openAttachmentPicker = true }
            .disabled(submitting || loadingAttachments || attachments.count >= WorkbenchTaskAttachment.countLimit)
            .accessibilityIdentifier("dapa.workbench.lumi-attachments")
        if loadingAttachments { ProgressView() }
        if let error = attachmentLimitError ?? attachmentError { Text(error).scaledFont(.caption).foregroundStyle(.red) }
    }

    private func artifactRows(_ artifacts: [WorkbenchRunProgress.Artifact], runID: String) -> some View {
        Section(interfaceText("任务文件")) {
            ForEach(artifacts) { artifact in
                Button {
                    selectedArtifact = .init(file: artifact, runID: runID)
                } label: {
                    HStack {
                        Label(artifact.name, systemImage: "arrow.down.document").lineLimit(1)
                        Spacer(minLength: 8)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(artifact.size), countStyle: .file))
                            .scaledFont(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(!scope.isCurrent || downloadingArtifact || exportArtifact)
            }
            if downloadingArtifact { ProgressView() }
            if let artifactError { Text(artifactError).scaledFont(.caption).foregroundStyle(.red) }
        }
    }

    private func storedPending() -> WorkbenchPendingRun? {
        guard let bytes = UserDefaults.standard.data(forKey: pendingKey) else { return nil }
        return try? JSONDecoder().decode(WorkbenchPendingRun.self, from: bytes)
    }

    private func storedRuns() -> [WorkbenchSubmittedRun] { scope.storedRuns() }

    private func selectRun(_ id: String) {
        guard runID != id else { return }
        progress = nil
        pollingError = nil
        answeredApprovals.removeAll()
        approvalReview = nil
        runID = id
    }

    private func clearPending(_ nonce: String) {
        if storedPending()?.nonce == nonce { UserDefaults.standard.removeObject(forKey: pendingKey) }
        pending = storedPending()
    }

    private func loadModels() async {
        preferredWorkModelID = UserDefaults.standard.string(forKey: key + ".model")
        do {
            let available: [WorkbenchModel]
            #if os(macOS)
            let options: WorkbenchModelOptions? = try? await scope.call("task.modelOptions")
            try Task.checkCancellation()
            modelOptions = options?.attachable ?? []
            if let options { available = options.connected }
            else { available = try await scope.call("task.models") }
            #else
            available = try await scope.call("task.models")
            #endif
            models = available
            if pending == nil { submissionError = nil }
        } catch is CancellationError {} catch {
            models = []
            submissionError = error.localizedDescription
        }
    }

    #if os(macOS)
    private func attachModel(_ option: WorkbenchModel) async {
        guard scope.isCurrent, !attachingModel, !submitting, pending == nil,
              modelOptions.contains(where: { $0.id == option.id }) else { return }
        attachingModel = true
        modelAttachmentError = nil
        defer { attachingModel = false }
        do {
            let connected: WorkbenchModel = try await scope.call("task.attachModel", ["modelId": .string(option.id)])
            guard scope.isCurrent, connected.id == option.id else { return }
            let current = (models ?? []).filter { $0.id != connected.id } + [connected]
            models = current
            modelOptions.removeAll { $0.id == connected.id }
            selectTaskModel(connected.id)
            submissionError = nil
        } catch is CancellationError {} catch {
            if scope.isCurrent { modelAttachmentError = error.localizedDescription }
        }
    }
    #endif

    private func addAttachments(_ urls: [URL]) async {
        guard !urls.isEmpty, !submitting, !loadingAttachments else { return }
        guard attachments.count + urls.count <= WorkbenchTaskAttachment.countLimit else {
            attachmentError = WorkbenchTaskAttachmentError.tooMany.localizedDescription
            return
        }
        loadingAttachments = true
        attachmentError = nil
        defer { loadingAttachments = false }
        let existingNames = Set(attachments.map(\.name))
        let available = WorkbenchTaskAttachment.byteLimit - attachments.reduce(0) { $0 + $1.data.count }
        do {
            let newFiles = try await Task.detached(priority: .userInitiated) {
                var names = existingNames
                var remaining = available
                var result: [WorkbenchTaskAttachment] = []
                for url in urls {
                    let file = try WorkbenchTaskAttachment.read(url, remainingBytes: remaining)
                    guard names.insert(file.name).inserted else { throw WorkbenchTaskAttachmentError.duplicate }
                    remaining -= file.data.count
                    result.append(file)
                }
                return result
            }.value
            attachments.append(contentsOf: newFiles)
        } catch let error as WorkbenchTaskAttachmentError {
            attachmentError = error.localizedDescription
        } catch {
            attachmentError = interfaceText("无法读取所选附件。")
        }
    }

    private func download(_ selection: WorkbenchArtifactSelection, preview: Bool) async {
        let (file, id) = (selection.file, selection.runID)
        guard !downloadingArtifact, !exportArtifact, runID == id else { return }
        guard (0...WorkbenchTaskAttachment.byteLimit).contains(file.size) else {
            artifactError = interfaceText("此任务文件超出了 8 MiB 下载上限。")
            return
        }
        downloadingArtifact = true
        artifactError = nil
        defer { downloadingArtifact = false }
        do {
            let result: WorkbenchTaskArtifact = try await scope.call("task.artifact", [
                "runId": .string(id), "artifactId": .string(file.id)
            ])
            guard runID == id, result.name == file.name, result.mimeType == file.mimeType,
                  WorkbenchTaskAttachment.acceptsName(result.name),
                  result.contentBase64.utf8.count == ((file.size + 2) / 3) * 4,
                  let bytes = Data(base64Encoded: result.contentBase64), bytes.count == file.size else {
                throw NativeWorkbenchClient.Failure.invalid
            }
            let mimeType = result.mimeType == "application/octet-stream" ? nil : UTType(mimeType: result.mimeType)
            let type = mimeType ?? UTType(filenameExtension: (result.name as NSString).pathExtension) ?? .data
            if !preview { scope.recordFileDownload(name: result.name, bytes: bytes.count) }
            if preview {
                previewArtifact = try WorkbenchFilePreview(name: result.name, type: type, data: bytes)
            } else {
                artifactDocument = WorkbenchExport(data: bytes)
                artifactName = result.name
                artifactType = type
                exportArtifact = true
            }
        } catch {
            artifactError = error.localizedDescription
        }
    }

    private func submitDraft() async {
        guard canSubmit, let model = selectedTaskModel else { return }
        #if os(iOS)
        let phoneModel = localPhoneModels.first(where: { $0.id == model.id })?.wireValue
        #else
        let phoneModel: JSONValue? = nil
        #endif
        let prompt = submittedText
        let approvalMode: WorkspaceApprovalMode?
        let webEpoch: UUID?
        #if os(macOS)
        approvalMode = submissionMode
        webEpoch = WorkspaceTaskWebGrants.shared.epoch
        let webEnabled = scope.container.settings.hasWebSearchPreference && scope.container.settings.publicWebSearchEnabled
        #else
        approvalMode = nil
        webEpoch = nil
        let webEnabled = scope.container.settings.publicWebSearchEnabled
        #endif
        let web = NativeTaskWebAccess(prompt: prompt, enabled: webEnabled,
                                      supported: scope.container.nativeWorkspace.supportsWorkbenchWebSearchTool,
                                      hasAttachments: !attachments.isEmpty)
        let files = attachments.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
        taskInputFocused = false
        submitting = true
        submissionError = nil
        let privacy = await Task.detached(priority: .utility) {
            var parts = [PrivacyDetector.scan(prompt, source: .workspace).summary]
            for (index, file) in files.enumerated() {
                parts.append(PrivacyDetector.scan(file.name, source: .attachmentName, field: index).summary)
                parts.append(file.readableText.map {
                    PrivacyDetector.scan($0, source: .attachmentText, field: index).summary
                } ?? .missing(file.contentSource))
            }
            return PrivacySummary.combine(parts)
        }.value
        submitting = false
        guard !Task.isCancelled, scope.isCurrent else { return }
        let request = WorkbenchSubmission(model: model, phoneModel: phoneModel, approvalMode: approvalMode, web: web, webEpoch: webEpoch,
                                          prompt: prompt, files: files, privacy: privacy)
        await submit(request)
    }

    private func submit(_ request: WorkbenchSubmission) async {
        guard scope.isCurrent, !submitting, !recovering else { return }
        submitting = true
        submissionError = nil
        defer { submitting = false }
        let prompt = request.prompt
        let selectedModel = request.model.id
        let files = request.files
        let prepared = await Task.detached(priority: .utility) {
            var hasher = SHA256()
            if let mode = request.approvalMode {
                hasher.update(data: Data(("workspace-v1:" + mode.rawValue + "\n").utf8))
            }
            if files.isEmpty {
                hasher.update(data: Data((selectedModel + "\n" + prompt).utf8))
            } else {
                func include(_ bytes: Data) {
                    var size = UInt64(bytes.count).bigEndian
                    withUnsafeBytes(of: &size) { hasher.update(bufferPointer: $0) }
                    hasher.update(data: bytes)
                }
                include(Data(selectedModel.utf8))
                include(Data(prompt.utf8))
                for file in files {
                    include(Data(file.name.utf8))
                    include(Data(file.mimeType.utf8))
                    include(file.data)
                }
            }
            let fingerprint = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            return (fingerprint, files.map(\.wireValue))
        }.value
        guard scope.isCurrent, !Task.isCancelled else { return }
        let prior = storedPending()
        let web = request.web
        #if os(macOS)
        guard submissionMode != nil, request.approvalMode != nil else {
            submissionError = NativeWorkbenchClient.Failure.unsupported.localizedDescription
            return
        }
        if web.search == true && (request.webEpoch != WorkspaceTaskWebGrants.shared.epoch ||
            !scope.container.settings.publicWebSearchEnabled || !scope.container.nativeWorkspace.supportsWorkbenchWebSearchTool) {
            submissionError = interfaceText("当前未授权联网，无法批准本次请求。")
            return
        }
        #endif
        #if os(macOS)
        let multiSource = web.search == true && scope.container.nativeWorkspace.supportsMacMultiSourceSearch &&
            scope.container.settings.macMultiSourceSearchAllowed
        let parallel = multiSource && scope.container.nativeWorkspace.supportsMacParallelSearch &&
            scope.container.settings.macParallelSearchAllowed
        #else
        let multiSource = false, parallel = false
        #endif
        let attempt: WorkbenchPendingRun
        if let prior {
            guard prior.submittedEngine == taskEngine else {
                pending = prior
                submissionError = interfaceText("请到原服务核对此次结果，清除旧提交记录后再发起新任务。")
                return
            }
            guard prior.approvalMode == request.approvalMode, prior.digest == prepared.0 else {
                submissionError = interfaceText("请用上次尝试的模型、任务文本及附件重试。")
                return
            }
            guard web.permitsRetry(search: prior.publicWebSearchEnabled, browse: prior.publicBrowsing),
                  prior.webMultiSourceSearch != true || multiSource,
                  prior.webParallelSearch != true || parallel else {
                submissionError = interfaceText("原任务的联网许可已失效。请先核对提交回执，必要时清除旧提交记录并重新发起。")
                return
            }
            attempt = prior
        } else {
            attempt = WorkbenchPendingRun(digest: prepared.0, nonce: UUID().uuidString, modelID: selectedModel,
                                          modelName: request.model.name, privacyPreview: request.privacy, engine: taskEngine,
                                          approvalMode: request.approvalMode,
                                          publicBrowsing: taskEngine == .native && web.browse ? true : nil, publicWebSearchEnabled: web.search,
                                          webMultiSourceSearch: multiSource ? true : nil, webParallelSearch: parallel ? true : nil)
            guard let bytes = try? JSONEncoder().encode(attempt) else { return }
            UserDefaults.standard.set(bytes, forKey: pendingKey)
            #if os(macOS)
            if attempt.publicWebSearchEnabled == true {
                WorkspaceTaskWebGrants.shared.track(attempt.nonce, workspace: scope.request.workspaceID,
                    bot: scope.request.botID, conversation: scope.request.conversationID)
            }
            #endif
        }
        pending = attempt
        lastAttemptedDraft = (attempt.nonce, prompt, files.map(\.id))
        scope.updateTransfer(attempt.nonce, model: request.model.name) { record in
            record.modelID = attempt.modelID
            record.state = .pending
            record.statusDetail = "等待工作区回执"
            record.privacyPreview = request.privacy
            record.privacyInspection = nil
            record.masking = nil
        }
        if let id = UUID(uuidString: attempt.nonce), scope.conversation != nil {
            let draft = scope.request.composerDraft
            let preview = draft?.accountTask?.usesWorkbenchModel == true ? draft?.originalText ?? prompt : prompt
            scope.container.nativeWorkspace.updateTaskPreview(recordID: id, request: preview)
        }
        do {
            var input: [String: JSONValue] = [
                "modelId": .string(selectedModel), "text": .string(prompt), "clientNonce": .string(attempt.nonce)
            ]
            #if os(macOS)
            if prior != nil {
                let saved: WorkbenchRunReceipt? = try await scope.call("task.receipt", ["clientNonce": .string(attempt.nonce)])
                if let saved {
                    try acceptReceipt(saved, attempt: attempt, privacy: attempt.privacyPreview, payload: nil)
                    return
                }
            }
            #endif
            if let mode = attempt.approvalMode { input.merge(mode.fields) { _, new in new } }
            if let phoneModel = request.phoneModel {
                input["phoneModel"] = phoneModel
                #if os(iOS)
                NativePhoneWorkApproval.record(workspaceID: scope.request.workspaceID, nonce: attempt.nonce, modelID: selectedModel)
                #endif
            }
            if !prepared.1.isEmpty { input["attachments"] = .array(prepared.1) }
            if attempt.publicBrowsing == true { input["publicBrowsing"] = .bool(true) }
            if let enabled = attempt.publicWebSearchEnabled { input["publicWebSearchEnabled"] = .bool(enabled) }
            if attempt.webMultiSourceSearch == true { input["webMultiSourceSearch"] = .bool(true) }
            if attempt.webParallelSearch == true { input["webParallelSearch"] = .bool(true) }
            var payload: (sent: Int, received: Int)?
            let receipt: WorkbenchRunReceipt = try await scope.call("task.start", input, beforeSend: {
                #if os(macOS)
                guard scope.isCurrent, submissionMode == attempt.approvalMode,
                      storedPending()?.nonce == attempt.nonce, scope.submissionIsCurrent,
                      attempt.webMultiSourceSearch != true || (scope.container.settings.macMultiSourceSearchAllowed &&
                        scope.container.nativeWorkspace.supportsMacMultiSourceSearch),
                      attempt.webParallelSearch != true || (scope.container.settings.macParallelSearchAllowed &&
                        scope.container.nativeWorkspace.supportsMacParallelSearch),
                      attempt.publicWebSearchEnabled != true || WorkspaceTaskWebGrants.shared.allows(attempt.nonce) else {
                    throw NativeWorkbenchClient.Failure.changed
                }
                #endif
            }, payloadReceipt: { sent, received in
                payload = (sent, received)
            })
            try acceptReceipt(receipt, attempt: attempt, privacy: request.privacy, payload: payload)
            if let draft = scope.request.composerDraft, draft.accountTask?.usesWorkbenchModel == true {
                scope.container.chat.clearSubmittedAccountDraft(draft)
            }
            text = ""
            attachments.removeAll()
            taskInputFocused = false
            lastAttemptedDraft = nil
        } catch {
            var rejected = false
            if let failure = error as? NativeWorkbenchClient.Failure, case .rejected(let code) = failure,
               ["workbench_task_busy", "automation_permission_required"].contains(code) || (prior == nil &&
               ["invalid_workbench_request", "invalid_workbench_attachments", "lumi_workbench_model_unavailable",
                "workbench_upgrade_required", "workbench_not_linked", "workbench_not_found"].contains(code)) {
                clearPending(attempt.nonce)
                #if os(macOS)
                WorkspaceTaskWebGrants.shared.finish(attempt.nonce)
                #endif
                rejected = true
                #if os(iOS)
                NativePhoneWorkApproval.revoke(attempt.nonce)
                #endif
            }
            scope.updateTransfer(attempt.nonce, model: request.model.name) { record in
                record.state = rejected ? .failed : .interrupted
                record.statusDetail = rejected ? "提交被拒绝" : "请求待核对"
            }
            if error is DecodingError || (error as? URLError) != nil || error is CancellationError {
                submissionError = interfaceText("提交结果待确认。可以重试同一请求。")
            } else {
                submissionError = error.localizedDescription
            }
        }
    }

    private func recoverPending() async {
        guard !submitting, !recovering, scope.isCurrent, let attempt = storedPending() else { return }
        guard attempt.submittedEngine == taskEngine else { return }
        #if os(macOS)
        guard taskEngine == .native else { return }
        #endif
        recovering = true
        defer { recovering = false }
        do {
            let receipt: WorkbenchRunReceipt? = try await scope.call("task.receipt", ["clientNonce": .string(attempt.nonce)])
            guard storedPending()?.nonce == attempt.nonce else { return }
            if let receipt {
                try acceptReceipt(receipt, attempt: attempt, privacy: attempt.privacyPreview, payload: nil)
                if let draft = lastAttemptedDraft, draft.nonce == attempt.nonce, draft.prompt == submittedText,
                   modelID == attempt.modelID, Set(draft.files) == Set(attachments.map(\.id)) {
                    text = ""
                    attachments.removeAll()
                    taskInputFocused = false
                }
                lastAttemptedDraft = nil
            } else {
                submissionError = attempt.submittedEngine == taskEngine
                    ? interfaceText("工作区尚未记录此请求。可以重试同一请求。")
                    : interfaceText("当前任务服务没有这次提交的回执。请到原服务核对结果，清除旧提交记录后再发起新任务。")
            }
        } catch is CancellationError {} catch {
            guard storedPending()?.nonce == attempt.nonce else { return }
            submissionError = error.localizedDescription
        }
    }

    private func acceptReceipt(_ receipt: WorkbenchRunReceipt, attempt: WorkbenchPendingRun,
                               privacy: PrivacySummary?, payload: (sent: Int, received: Int)?) throws {
        guard receipt.matches(attempt.approvalMode), storedPending()?.nonce == attempt.nonce,
              attempt.submittedEngine == taskEngine else { throw NativeWorkbenchClient.Failure.invalid }
        guard receipt.modelId == attempt.modelID else { throw WorkbenchTaskIdentityError.modelMismatch }
        submittedRuns = Array(([WorkbenchSubmittedRun(id: receipt.runId, nonce: attempt.nonce, modelID: attempt.modelID,
                                                      modelName: attempt.modelName,
                                                      submittedAt: .now, privacyPreview: privacy, approvalMode: attempt.approvalMode,
                                                      webEnabled: attempt.publicWebSearchEnabled)]
                               + storedRuns().filter { $0.id != receipt.runId }).prefix(30))
        let bytes = try JSONEncoder().encode(submittedRuns)
        UserDefaults.standard.set(bytes, forKey: key + ".runs")
        UserDefaults.standard.removeObject(forKey: key + ".run")
        #if os(macOS)
        let grants = WorkspaceTaskWebGrants.shared
        grants.bind(attempt.nonce, run: receipt.runId)
        Task { await grants.cancelPending() }
        #endif
        selectRun(receipt.runId)
        scope.updateTransfer(attempt.nonce, model: attempt.modelName) { record in
            record.modelID = attempt.modelID
            record.state = .pending
            record.statusDetail = "已收到工作区回执"
            record.workspaceStatusFinal = false
            record.executionEnvironment = workbenchExecutionLabel(receipt.executionEnvironment)
            if let payload {
                record.sentBytes = payload.sent
                record.receivedBytes = payload.received
            }
            record.privacyPreview = privacy
            record.privacyInspection = receipt.privacy?.summary
            record.masking = receipt.masking?.summary
        }
        clearPending(attempt.nonce)
        submissionError = nil
    }

    private func poll(_ id: String) async {
        while !Task.isCancelled, runID == id {
            await refresh(id)
            if progress?.runId == id, progress?.finished == true { return }
            do { try await Task.sleep(for: .seconds(pollingError == nil ? 3 : 12)) } catch { return }
        }
    }

    private func stopNativeTask(_ id: String) async {
        do {
            let reply: WorkbenchOK = try await scope.call("task.cancel", ["runId": .string(id)])
            guard reply.ok else { throw NativeWorkbenchClient.Failure.invalid }
            await refresh(id)
        } catch { pollingError = error.localizedDescription }
    }

    private func refresh(_ id: String) async {
        guard readingRunIDs.insert(id).inserted else { return }
        defer { readingRunIDs.remove(id) }
        do {
            guard let run = submittedRuns.first(where: { $0.id == id }) else { return }
            let result = try await scope.taskStatus(run)
            guard runID == id else { return }
            progress = result
            if let selection = approvalReview, result.finished || result.approvals?.contains(selection.approval) != true {
                approvalReview = nil
            }
            pollingError = nil
            scope.recordTaskStatus(result, for: run)
            #if os(iOS)
            if result.finished, let nonce = run.nonce { NativePhoneWorkApproval.revoke(nonce) }
            #endif
            if scope.request.composerDraft?.accountTask == .flightPurchase,
               result.approvals?.count == 1, let approval = result.approvals?.first, approval.isPurchase,
               approvalReview == nil, shownFlightApprovals.insert(approval.id).inserted {
                review(approval, for: id, decision: .allow)
            }
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, runID == id else { return }
            let modelMismatch = error is WorkbenchTaskIdentityError
            if modelMismatch || progress?.approvals?.isEmpty == false {
                progress = nil
                approvalReview = nil
                approvalFields.removeAll()
            }
            pollingError = modelMismatch ? error.localizedDescription : interfaceText("暂时无法读取任务状态。")
            if let run = submittedRuns.first(where: { $0.id == id }), progress?.finished != true {
                scope.recordTaskStatusUnavailable(for: run, modelMismatch: modelMismatch)
            }
        }
    }

    private func canAnswer(_ card: WorkbenchApprovalCard, run id: String) -> Bool {
        guard scope.isCurrent, scope.submissionIsCurrent, runID == id, let progress, progress.runId == id,
              !progress.finished, progress.approvals?.contains(card) == true,
              !answeredApprovals.contains(card.id) else { return false }
        #if os(macOS)
        guard let run = submittedRuns.first(where: { $0.id == id }), let nonce = run.nonce,
              run.approvalMode != nil, progress.approvalMode == run.approvalMode,
              scope.container.nativeWorkspace.workspaceApprovalVersion == 1,
              scope.container.nativeWorkspace.supportsToolReceipts,
              scope.container.nativeWorkspace.privacyMaskingVersion == 1,
              let waiting = progress.steps.last, card.matches(waiting) else { return false }
        if run.webEnabled == true {
            return scope.container.settings.publicWebSearchEnabled && WorkspaceTaskWebGrants.shared.allows(nonce)
        }
        #endif
        return true
    }

    private func review(_ approval: WorkbenchRunProgress.Approval, for id: String, decision: WorkbenchApprovalReview.Decision) {
        guard canAnswer(approval, run: id) else { return }
        approvalError = nil
        approvalFields = approval.fields ?? [:]
        approvalReview = WorkbenchApprovalReview(runID: id, approval: approval, decision: decision)
    }

    private func answer(_ selection: WorkbenchApprovalReview) {
        guard !answering, scope.isCurrent, runID == selection.runID, !needsWebAccess(selection),
              approvalReview?.id == selection.id, approvalReview?.decision == selection.decision,
              canAnswer(selection.approval, run: selection.runID) else {
            approvalError = interfaceText("此审批已更新，请关闭后查看当前任务。")
            return
        }
        var input: [String: JSONValue] = [
            "runId": .string(selection.runID), "messageId": .string(selection.approval.id),
            "decision": .string(selection.decision.rawValue)
        ]
        if selection.decision == .allow && selection.approval.fields != nil {
            guard !mailNeedsEditing else { approvalError = BusinessFieldReview.warning; return }
            input["fields"] = .object(approvalFields.mapValues(JSONValue.string))
        }
        answering = true
        approvalError = nil
        Task { await submitAnswer(selection, input: input) }
    }

    private func submitAnswer(_ selection: WorkbenchApprovalReview, input: [String: JSONValue]) async {
        defer { answering = false }
        guard runID == selection.runID, approvalReview?.id == selection.id else { return }
        var dispatched = false
        do {
            let reply: WorkbenchOK = try await scope.call("task.answer", input, beforeSend: {
                guard approvalReview?.id == selection.id, !needsWebAccess(selection),
                      canAnswer(selection.approval, run: selection.runID) else {
                    throw NativeWorkbenchClient.Failure.rejected("workbench_approval_changed")
                }
                dispatched = true
            })
            guard reply.ok else { throw NativeWorkbenchClient.Failure.invalid }
            answeredApprovals.insert(selection.approval.id)
            approvalReview = nil
            await refresh(selection.runID)
        } catch {
            await refresh(selection.runID)
            let message = dispatched ? interfaceText("审批回复待核实，请查看任务状态。") : interfaceText("审批回复未送达")
            if approvalReview?.id == selection.id { approvalError = message }
            else if runID == selection.runID { pollingError = message }
        }
    }
}

private struct WorkbenchLiveBrowser: View {
    let scope: NativeWorkbenchScope
    let runID: String
    let finished: Bool
    @State private var page: WorkbenchNativeBrowserHandoff.Page?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(finished ? interfaceText("最后浏览的网页") : interfaceText("任务浏览器 · 实时预览"), systemImage: "globe")
                .scaledFont(.subheadline, weight: .semibold)
            if let page {
                Text(verbatim: page.title.isEmpty ? page.url : page.title).scaledFont(.caption).lineLimit(1)
                if let image = page.image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                        .frame(maxHeight: 240).frame(maxWidth: .infinity)
                } else {
                    Text(verbatim: page.text).scaledFont(.caption).lineLimit(5)
                }
            } else if !finished {
                ProgressView(interfaceText("正在读取网页"))
            }
        }
        .accessibilityIdentifier("dapa.workbench.live-browser")
        .task(id: runID + (finished ? "-done" : "-live")) {
            while !Task.isCancelled, scope.isCurrent {
                do {
                    let latest: WorkbenchNativeBrowserHandoff.Page = try await scope.call("task.browserPreview", ["runId": .string(runID)])
                    try Task.checkCancellation()
                    page = latest
                } catch is CancellationError { return }
                catch { /* A navigation may be in progress. Keep the last committed page visible. */ }
                if finished { return }
                do { try await Task.sleep(for: .milliseconds(1200)) }
                catch { return }
            }
        }
    }
}

private struct WorkbenchNativeBrowserHandoff: View {
    struct Page: Decodable {
        struct Target: Decodable, Identifiable {
            let target: String
            let label: String
            let kind: String
            var id: String { target }
            var acceptsText: Bool { kind == "search" || kind == "text" }
        }

        let title: String
        let url: String
        let text: String
        let targets: [Target]
        let jpegBase64: String?
        let handedOff: Bool?

        var image: CGImage? {
            guard let jpegBase64, jpegBase64.count < 44_000, let data = Data(base64Encoded: jpegBase64),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...1024).contains(width),
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...1024).contains(height)
            else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
    }

    let scope: NativeWorkbenchScope
    let runID: String
    @State private var page: Page?
    @State private var controlled = false
    @State private var busy = false
    @State private var selected: Page.Target?
    @State private var value = ""
    @State private var notice: String?

    var body: some View {
        Form {
            if let page {
                Section {
                    Text(verbatim: page.title.isEmpty ? page.url : page.title).scaledFont(.headline)
                    Text(verbatim: page.url).scaledFont(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    if let image = page.image {
                        Image(decorative: image, scale: 1).resizable().scaledToFit()
                    } else {
                        Text(verbatim: page.text).lineLimit(12).textSelection(.enabled)
                    }
                }
                if controlled {
                    Section(interfaceText("页面上的操作")) {
                        ForEach(page.targets) { target in
                            Button(target.label) {
                                if target.acceptsText { selected = target; value = "" }
                                else { Task { await perform("click", target: target) } }
                            }.disabled(busy)
                        }
                    }
                }
            }
            Section {
                Button(interfaceText("刷新页面")) { Task { await refreshPage() } }.disabled(busy)
                Button(ownsPage ? interfaceText("归还浏览器控制") : interfaceText("接管页面")) {
                    Task { await setControl(!ownsPage) }
                }.disabled(busy)
                if busy { ProgressView() }
                if let notice { Text(notice).scaledFont(.caption) }
            }
        }
        .formStyle(.grouped)
        .task { await refreshPage() }
        .task(id: controlled) {
            guard controlled else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                if selected == nil { await refreshPage() }
            }
        }
        .onDisappear {
            if controlled && page?.handedOff != true { Task { await setControl(false) } }
        }
        .alert(interfaceText("填写页面字段"), isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
            TextField(interfaceText("内容"), text: $value)
            Button(interfaceText("填写")) {
                guard let target = selected else { return }
                let text = value
                selected = nil
                Task { await perform("type", target: target, text: text) }
            }
            Button(interfaceText("取消"), role: .cancel) { selected = nil }
        } message: { Text(selected?.label ?? "") }
    }

    private var address: [String: JSONValue] { ["runId": .string(runID)] }
    private var ownsPage: Bool { controlled || page?.handedOff == true }

    private func refreshPage() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do { page = try await scope.call("task.browserPreview", address) }
        catch is CancellationError {} catch { notice = error.localizedDescription }
    }

    private func setControl(_ enabled: Bool) async {
        do {
            let _: WorkbenchOK = try await scope.call(enabled ? "task.browserTakeover" : "task.browserRelease", address)
            controlled = enabled
            if !enabled { page = nil }
            notice = nil
            await refreshPage()
        } catch { notice = error.localizedDescription }
    }

    private func perform(_ action: String, target: Page.Target? = nil, text: String? = nil) async {
        struct Reply: Decodable { let output: String }
        guard !busy, controlled else { return }
        if let text, !PrivacyMasker.isPublicText(text) {
            notice = interfaceText("请只填写公开内容。涉及登录或验证码时，请在本机接管。")
            return
        }
        busy = true
        var input = address
        input["action"] = .string(action)
        if let target { input["target"] = .string(target.id) }
        if let text { input["text"] = .string(text) }
        do {
            let response: Reply = try await scope.call("task.browserAction", input)
            notice = response.output
        } catch { notice = error.localizedDescription }
        busy = false
        await refreshPage()
    }
}

private struct WorkbenchFlightPlanView: View {
    private enum Stage: String, CaseIterable, Identifiable {
        case search = "查询比价"
        case selection = "准备预订"
        var id: Self { self }
        var title: String { self == .search ? interfaceText("查询比价") : interfaceText("准备预订") }
    }

    private enum Field: Hashable { case departureCity, arrivalCity, flightNumber, reviewedPrice }

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?
    @State private var stage = Stage.search
    @State private var departureCity: String
    @State private var arrivalCity: String
    @State private var departureDate: Date
    @State private var adults: Int
    @State private var children: Int
    @State private var infants: Int
    @State private var flightNumber = ""
    @State private var cabin = FlightWorkspaceSelection.Cabin.economy
    @State private var reviewedPrice = ""
    let useDraft: (FlightWorkspaceDraft) -> Void

    init(previous: FlightWorkspaceDraft?, useDraft: @escaping (FlightWorkspaceDraft) -> Void) {
        let today = FlightWorkspaceSearch.operatorCalendar.startOfDay(for: .now)
        let search = previous?.search
        let selection = previous?.selection
        _stage = State(initialValue: selection == nil ? .search : .selection)
        _departureCity = State(initialValue: search?.departureCity ?? "")
        _arrivalCity = State(initialValue: search?.arrivalCity ?? "")
        _departureDate = State(initialValue: search?.departureDate ?? today)
        _adults = State(initialValue: search?.adults ?? 1)
        _children = State(initialValue: search?.children ?? 0)
        _infants = State(initialValue: search?.infants ?? 0)
        _flightNumber = State(initialValue: selection?.flightNumber ?? "")
        _cabin = State(initialValue: selection?.cabin ?? .economy)
        _reviewedPrice = State(initialValue: selection?.reviewedTotalCNY ?? "")
        self.useDraft = useDraft
    }

    private var search: FlightWorkspaceSearch? {
        FlightWorkspaceSearch(departureCity: departureCity, arrivalCity: arrivalCity, departureDate: departureDate,
                              adults: adults, children: children, infants: infants)
    }

    private var draft: FlightWorkspaceDraft? {
        guard let search else { return nil }
        if stage == .search { return .search(search) }
        return FlightWorkspaceSelection(search: search, flightNumber: flightNumber, cabin: cabin,
                                        reviewedTotalCNY: reviewedPrice).map(FlightWorkspaceDraft.selection)
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker(interfaceText("任务"), selection: $stage) {
                    ForEach(Stage.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented)
                Section(interfaceText("携程 · 国内单程")) {
                    TextField(interfaceText("出发城市"), text: $departureCity)
                        .focused($focusedField, equals: .departureCity)
                        .accessibilityIdentifier("dapa.flight.from")
                    TextField(interfaceText("到达城市"), text: $arrivalCity)
                        .focused($focusedField, equals: .arrivalCity)
                        .accessibilityIdentifier("dapa.flight.to")
                    DatePicker(interfaceText("出发日期"), selection: $departureDate,
                               in: FlightWorkspaceSearch.operatorCalendar.startOfDay(for: .now)...,
                               displayedComponents: .date)
                        .environment(\.calendar, FlightWorkspaceSearch.operatorCalendar)
                        .environment(\.timeZone, FlightWorkspaceSearch.timeZone)
                    Stepper(interfaceText("成人 \(adults)"), value: $adults, in: max(1, infants)...(9 - children - infants))
                    Stepper(interfaceText("儿童 \(children)"), value: $children, in: 0...(9 - adults - infants))
                    Stepper(interfaceText("婴儿 \(infants)"), value: $infants, in: 0...min(adults, 9 - adults - children))
                }
                if stage == .selection {
                    Section(interfaceText("你选定的方案")) {
                        TextField(interfaceText("航班号"), text: $flightNumber)
                            .focused($focusedField, equals: .flightNumber)
                            .accessibilityIdentifier("dapa.flight.number")
                        Picker(interfaceText("舱位"), selection: $cabin) {
                            ForEach(FlightWorkspaceSelection.Cabin.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .accessibilityIdentifier("dapa.flight.cabin")
                        TextField(interfaceText("全体旅客总价（元，选填）"), text: $reviewedPrice)
                            .focused($focusedField, equals: .reviewedPrice)
                            .accessibilityIdentifier("dapa.flight.total")
                        Text(interfaceText("请先核对页面上的航班、出发日期和舱位。提交订单前可接管浏览器。"))
                            .scaledFont(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .submitLabel(.done)
            .onSubmit { focusedField = nil }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: stage) { _, _ in focusedField = nil }
            .onChange(of: search) { _, _ in
                flightNumber = ""
                cabin = .economy
                reviewedPrice = ""
            }
            .onChange(of: flightNumber) { _, _ in reviewedPrice = "" }
            .onChange(of: cabin) { _, _ in reviewedPrice = "" }
            .navigationTitle(interfaceText("国内机票"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(interfaceText("取消")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(interfaceText("填入任务草稿")) {
                        guard let draft else { return }
                        useDraft(draft)
                        dismiss()
                    }
                    .disabled(draft == nil)
                    .accessibilityIdentifier("dapa.flight.prepare")
                }
            }
        }
    }
}
