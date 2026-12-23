// SPDX-License-Identifier: MIT
#if os(macOS)
import AgentContracts
import CryptoKit
import DAPACore
import MobileLLMUI
import Foundation

/// One local host run. Its event subscription can be replaced without starting another generation.
@MainActor
final class MacChatRun {
    struct Receipt: Decodable {
        let runId: UUID
        let requestId: UUID
        let conversationId: UUID
        let workspaceId: String
        let status: String
        let hostQueued: Bool?
        let queuePosition: Int?
        let replayAvailable: Bool?
        let lastSequence: Int
        let webEnabled: Bool?
        let webRevoked: Bool?
        let pendingActionIds: [UUID]?
    }

    private struct Confirmation: Decodable { let ok: Bool }
    private struct Rejection: Decodable { let error: String }
    enum Conflict: Error, LocalizedError {
        case runRequest

        var errorDescription: String? { "原请求的执行方式或内容已变更，无法复用此次运行。" }
    }
    private struct RunList: Decodable { let runs: [Receipt] }
    private struct Event: Decodable {
        let sequence: Int
        let type, webNetworkMode: String?
        let requestId, conversationId: String?
        let modelId, device, engine: String?
        let privacy: HostPrivacyEvidence?
        let masking: HostMaskingEvidence?
        let webParallelSearch: Bool?
        let webMultiSourceSearch: Bool?
        let chatOperations, chatTaskOperations: [String]?
        let chatTaskVersion: Int?
        let chatTaskSourcesVersion: Int?
        let chatMailAccountVersion, chatMailRevision: Int?
        let chatMailAccountId: String?
        let chatMailChannel, chatMailVerificationId: String?
        let chatMailChannelVersion: Int?
    }

    private struct TaskReceipt: Decodable {
        let receipt: NativeToolReceipt
        let taskVersion, taskRevision: Int?
        let taskStepId: UUID?
    }

    typealias Request = @MainActor (String) async throws -> URLRequest
    let requestID: UUID
    private let conversationID: UUID
    private let workspaceID: String
    private let exactLookup: Bool
    private let request: Request
    private let session: URLSession
    private var creation: Task<Receipt, Error>?
    private var webRevocation: Task<Void, Error>?
    private var recoveredThrough = 0
    var pendingProposalID: UUID?
    private(set) var webRevoked = false
    private(set) var pendingWebRevocation = false
    private var stopping = false
    private var restoring = false
    private(set) var followsMacNetwork = false
    private(set) var parallelSearch = false
    private(set) var multiSourceSearch = false
    private(set) var mail: NativeChatMail?
    private var chatTask: NativeChatTask?
    private var taskOwner: ChatApprovalOwner?
    private var taskModelID: String?
    private var stepReceipt: NativeToolReceipt.Status?
    private var approvedRecipientStep: UUID?
    private var stepIDs = Set<UUID>()
    private var runningStep: ChatTaskStep?
    private var finishedSteps = Set<String>()
    private var ordinaryActions = false
    private var taskStopped = false
    private var originallyOnline = false
    private(set) var hostQueued = false
    private(set) var queuePosition: Int?
    private(set) var runID: UUID?
    private(set) var sequence = 0
    private(set) var inspection: PrivacySummary?
    private(set) var masking: PrivacyMaskingSummary?

    init(requestID: UUID, conversationID: UUID, workspaceID: String, session: URLSession, exactLookup: Bool = false, request: @escaping Request) {
        self.exactLookup = exactLookup
        self.requestID = requestID
        self.conversationID = conversationID
        self.workspaceID = workspaceID
        self.session = session
        self.request = request
    }

    private func lookup() async throws -> Receipt {
        var lookup = try await request("runs")
        var query = [URLQueryItem(name: "conversationId", value: conversationID.uuidString)]
        if exactLookup {
            query.append(URLQueryItem(name: "workspaceId", value: workspaceID))
            query.append(URLQueryItem(name: "requestId", value: requestID.uuidString))
        }
        lookup.url?.append(queryItems: query)
        let list: RunList = try await json(lookup)
        guard !exactLookup || list.runs.count == 1, let receipt = list.runs.first(where: matches),
              receipt.lastSequence >= 0 else { throw URLError(.resourceUnavailable) }
        recoveredThrough = receipt.lastSequence
        return receipt
    }

    func prepare(body: Data, restoring: Bool, webEnabled: Bool, followMacNetwork: Bool = false,
                 parallelSearch: Bool = false, multiSourceSearch: Bool = false,
                 mail: NativeChatMail? = nil, task: NativeChatTask? = nil) async throws {
        guard (mail == nil && task == nil) || followMacNetwork || restoring else { throw URLError(.badURL) }
        if let task {
            guard mail == nil, task.scope.isSupported, task.scope.workspaceID == workspaceID else { throw URLError(.badURL) }
        }
        if let binding = mail?.binding {
            guard binding.workspaceId == workspaceID, binding.smtpVerificationID == nil,
                  restoring || binding.isValid else { throw URLError(.badURL) }
        }
        self.chatTask = task
        self.mail = task?.mail ?? mail
        guard (!parallelSearch || followMacNetwork), !followMacNetwork || (webEnabled && !restoring) else { throw URLError(.badURL) }
        self.restoring = restoring
        followsMacNetwork = followMacNetwork
        guard !multiSourceSearch || followMacNetwork || restoring else { throw URLError(.badURL) }
        self.multiSourceSearch = multiSourceSearch
        self.parallelSearch = parallelSearch
        let task = Task {
            if restoring { return try await lookup() }
            var create = try await request("runs")
            if stopping { throw CancellationError() }
            create.httpMethod = "POST"
            create.httpBody = body
            create.setValue("application/json", forHTTPHeaderField: "Content-Type")
            // A lost response may follow a committed create. The same request ID and bytes are idempotent.
            let receipt: Receipt
            do { receipt = try await json(create) }
            catch where Self.retryable(error) {
                // A lost response does not prove creation. After stop, only look up the original request.
                if stopping { return try await lookup() }
                receipt = try await json(create)
            }
            guard matches(receipt) else { throw URLError(.cannotParseResponse) }
            return receipt
        }
        creation = task
        let receipt = try await task.value
        runID = receipt.runId
        originallyOnline = receipt.webEnabled == true
        hostQueued = receipt.status == "queued" && receipt.hostQueued == true
        queuePosition = hostQueued ? receipt.queuePosition : nil
        if receipt.webRevoked == true { webRevoked = true }
        if restoring && !webEnabled && receipt.webEnabled != false { try await revokeWeb() }
    }

    func stopSubmitting() {
        stopping = true
    }

    func revokeWeb() async throws {
        if let webRevocation { return try await webRevocation.value }
        stopSubmitting()
        let task = Task {
            guard let receipt = try await creation?.value else { throw URLError(.resourceUnavailable) }
            guard receipt.webEnabled != false, receipt.webRevoked != true else { return }
            pendingWebRevocation = true
            var revoke = try await request("runs/" + receipt.runId.uuidString.lowercased() + "/revoke-web")
            revoke.httpMethod = "POST"
            let result: Receipt
            do { result = try await json(revoke) }
            catch where Self.retryable(error) {
                do { result = try await json(revoke) }
                catch where Self.retryable(error) {
                    // Cancellation can stop work but cannot authorize replay of the old event log.
                    _ = try? await cancel()
                    throw error
                }
            }
            guard matches(result), result.runId == receipt.runId, result.webRevoked == true else {
                throw URLError(.cannotParseResponse)
            }
            webRevoked = true
            pendingWebRevocation = false
        }
        webRevocation = task
        try await task.value
    }

    func cancel() async throws -> Bool {
        stopSubmitting()
        guard let receipt = try await creation?.value else { throw URLError(.resourceUnavailable) }
        var cancel = try await request("runs/" + receipt.runId.uuidString.lowercased() + "/cancel")
        cancel.httpMethod = "POST"
        let result: Receipt = try await json(cancel)
        guard matches(result), result.runId == receipt.runId else { throw URLError(.cannotParseResponse) }
        return result.status == "cancelled"
    }

    func eventsRequest() async throws -> URLRequest {
        try await webRevocation?.value
        guard let receipt = try await creation?.value else { throw URLError(.resourceUnavailable) }
        guard receipt.replayAvailable != false else { throw ReplayExpired() }
        var events = try await request("runs/" + receipt.runId.uuidString.lowercased() + "/events")
        events.url?.append(queryItems: [URLQueryItem(name: "after", value: String(sequence))])
        events.setValue("application/x-ndjson", forHTTPHeaderField: "Accept")
        events.timeoutInterval = 600
        return events
    }

    struct ReplayExpired: LocalizedError {
        var errorDescription: String? { "这轮对话的回放已过期，未重新提交请求。" }
    }

    func shouldConsume(_ next: Int?) throws -> Bool {
        guard let next, next > 0 else { throw URLError(.cannotParseResponse) }
        if next <= sequence { return false }
        guard next == sequence + 1 else { throw URLError(.networkConnectionLost) }
        return true
    }

    func consume(_ line: Data) throws {
        let event = try JSONDecoder().decode(Event.self, from: line)
        guard event.sequence == sequence + 1 else { throw URLError(.cannotParseResponse) }
        if event.type == "start" {
            var accountKeys = Set<String>()
            let revision = chatTask?.scope.revision ?? mail?.binding?.revision
            let selectedID = chatTask?.scope.selectedID ?? mail?.binding?.selectedID
            let smtp = chatTask?.scope.smtpVerificationID
            if revision != nil {
                accountKeys = ["chatMailAccountVersion", "chatMailRevision"]
                if selectedID != nil { accountKeys.insert("chatMailAccountId") }
                if smtp != nil { accountKeys.formUnion(["chatMailChannel", "chatMailChannelVersion", "chatMailVerificationId"]) }
            }
            var taskKeys: Set<String> = chatTask == nil ? [] : ["chatTaskVersion", "chatTaskOperations"]
            if chatTask?.scope.sourcesVersion != nil { taskKeys.insert("chatTaskSourcesVersion") }
            // Optional decoding alone accepts a null selection or a misspelled account field on an old run.
            guard let start = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                  Set(start.keys.filter { $0.hasPrefix("chatMail") }) == accountKeys,
                  Set(start.keys.filter { $0.hasPrefix("chatTask") }) == taskKeys,
                  chatTask == nil || start["chatOperations"] == nil
            else { throw URLError(.cannotParseResponse) }
            let followed = event.webNetworkMode == "follow"
            let parallel = event.webParallelSearch == true
            let multi = event.webMultiSourceSearch == true
            guard event.sequence == 1, event.webNetworkMode == nil || followed,
                  event.webParallelSearch == nil || (parallel && followed),
                  event.webMultiSourceSearch == nil || (multi && followed),
                  (restoring && webRevoked) || multi == multiSourceSearch,
                  event.chatOperations == (chatTask != nil || mail == nil ? nil : ["mail_send"]),
                  event.chatTaskVersion == chatTask?.scope.version,
                  event.chatTaskSourcesVersion == chatTask?.scope.sourcesVersion,
                  event.chatTaskOperations == chatTask?.scope.operations,
                  event.chatMailAccountVersion == (revision == nil ? nil : 1),
                  event.chatMailRevision == revision,
                  event.chatMailAccountId == selectedID,
                  event.chatMailChannel == (smtp == nil ? nil : "smtp"),
                  event.chatMailChannelVersion == (smtp == nil ? nil : 1),
                  event.chatMailVerificationId == smtp,
                  (mail == nil && chatTask == nil) || (originallyOnline && followed),
                  restoring || (followed == followsMacNetwork && parallel == parallelSearch) else {
                throw URLError(.cannotParseResponse)
            }
            if chatTask != nil {
                let owner = try JSONDecoder().decode(ChatApprovalOwner.self, from: line)
                guard owner.chatApprovalVersion == 1, owner.projectApprovalVersion == nil,
                      owner.workspaceApprovalVersion == nil, owner.botId == nil, owner.deviceId == "local-mac",
                      owner.requestId == requestID, owner.conversationId == conversationID, owner.runId == runID,
                      owner.workspaceId == workspaceID, ["ask", "auto"].contains(owner.approvalMode),
                      event.modelId?.isEmpty == false, event.engine == "LUMI", event.device == "mac"
                else { throw URLError(.cannotParseResponse) }
                taskModelID = event.modelId
                taskOwner = owner
            }
            followsMacNetwork = followed
            parallelSearch = parallel
            multiSourceSearch = multi
        }
        if event.type == "taskStep" {
            let step = try JSONDecoder().decode(ChatTaskStep.self, from: line)
            guard let taskOwner, try JSONDecoder().decode(ChatApprovalOwner.self, from: line) == taskOwner,
                  step.operation != "web_fetch" || chatTask?.scope.sourcesVersion == 1,
                  step.valid, !ordinaryActions, event.modelId == taskModelID, event.engine == "LUMI", event.device == "mac"
            else { throw URLError(.cannotParseResponse) }
            if step.status == "running" {
                guard !taskStopped, runningStep == nil, !stepIDs.contains(step.taskStepId), canStart(step.operation)
                else { throw URLError(.cannotParseResponse) }
                stepIDs.insert(step.taskStepId)
                runningStep = step
                stepReceipt = nil
            } else {
                if let runningStep {
                    guard runningStep.taskStepId == step.taskStepId, runningStep.operation == step.operation,
                          step.status != "completed" || step.operation != "mail_send" || stepReceipt == .accepted,
                          step.status != "completed" || !step.isRead || stepReceipt == .succeeded
                    else { throw URLError(.cannotParseResponse) }
                } else {
                    // A failed dependency can block later steps before they run.
                    guard ["blocked", "cancelled"].contains(step.status), !stepIDs.contains(step.taskStepId),
                          canStart(step.operation) else { throw URLError(.cannotParseResponse) }
                    stepIDs.insert(step.taskStepId)
                }
                runningStep = nil
                taskStopped = step.status != "completed"
                finishedSteps.insert(step.operation)
            }
        }
        if chatTask != nil, event.type == "approval" || event.type == "localAction" {
            let owner = try JSONDecoder().decode(ChatApprovalOwner.self, from: line)
            let approval = try JSONDecoder().decode(ChatApprovalEvent.self, from: line)
            guard matchesStep(approval, owner: owner) else { throw URLError(.cannotParseResponse) }
            if approval.taskStepId == nil { ordinaryActions = true }
        }
        if event.type == "toolReceipt", chatTask != nil {
            let frame = try JSONDecoder().decode(TaskReceipt.self, from: line)
            let receipt = frame.receipt
            let bound = frame.taskVersion != nil || frame.taskRevision != nil || frame.taskStepId != nil
            if runningStep != nil || receipt.operation == "mail_send" || bound {
                guard let step = runningStep, receipt.operation == step.operation,
                      stepReceipt == nil, receipt.deviceId == "local-mac",
                      receipt.matches(workspaceID: workspaceID, botID: nil,
                                      conversationID: conversationID.uuidString, runID: runID?.uuidString ?? ""),
                      UUID(uuidString: receipt.callId) == step.taskStepId,
                      !bound || (frame.taskVersion == step.taskVersion && frame.taskRevision == step.taskRevision &&
                                  frame.taskStepId == step.taskStepId),
                      (step.isRead && receipt.effect == "read" && receipt.status != .accepted) ||
                      (step.operation == "mail_send" && receipt.effect == "write" && receipt.status != .succeeded)
                else { throw URLError(.cannotParseResponse) }
                stepReceipt = receipt.status
            } else {
                guard !taskStopped, finishedSteps == ["understand"] else { throw URLError(.cannotParseResponse) }
                ordinaryActions = true
            }
        }
        if event.type == "done" || event.type == "error" || event.type == "failed" {
            let owned = event.requestId == requestID.uuidString && event.conversationId == conversationID.uuidString
            inspection = owned ? event.privacy?.summary : nil
            masking = owned ? event.masking?.summary : nil
        }
        sequence = event.sequence
    }

    private func canStart(_ operation: String) -> Bool {
        // Dependencies belong to the agent. V1 delegates only one write, after initial understanding.
        if finishedSteps.isEmpty { return operation == "understand" }
        return operation != "understand" && !finishedSteps.contains("mail_send")
    }

    func matchesStep(_ event: ChatApprovalEvent, owner: ChatApprovalOwner) -> Bool {
        guard event.taskStepId != nil || event.taskRevision != nil || event.taskVersion != nil else {
            guard chatTask != nil else { return event.operation != "understand" }
            // Ordinary non-task reads keep protocol C. A mail action cannot use that path.
            return owner == taskOwner && !taskStopped && runningStep == nil && finishedSteps == ["understand"] &&
                event.operation != "mail_send" && event.operation != "understand"
        }
        guard let runningStep, owner == taskOwner, event.operation == runningStep.operation,
              runningStep.isRead || ["mail_send", "understand"].contains(event.operation) else { return false }
        return event.taskVersion == runningStep.taskVersion && event.taskRevision == runningStep.taskRevision &&
            event.taskStepId == runningStep.taskStepId && UUID(uuidString: event.callId) == runningStep.taskStepId
    }

    func rememberApprovedRecipient(_ output: String, event: ChatApprovalEvent) {
        let prefix = "allow-app-action-edited\n"
        guard !restoring, event.operation == "mail_send", runningStep?.operation == "mail_send",
              let step = event.taskStepId, step == runningStep?.taskStepId, stepReceipt == nil,
              let original = chatTask?.mail, output.hasPrefix(prefix),
              let fields = try? JSONDecoder().decode([String: String].self, from: Data(output.dropFirst(prefix.count).utf8)),
              fields["to"] == original.recipient, fields.count == 3, fields["subject"] != nil, fields["body"] != nil
        else { return }
        approvedRecipientStep = step
    }

    func acceptedRecipient(for turn: NativeChatRequest, now: ContinuousClock.Instant = .now) -> MacMailRecipientHint? {
        guard let approvedRecipientStep, approvedRecipientStep == runningStep?.taskStepId, stepReceipt == .accepted,
              !restoring, !stopping, !webRevoked, turn.id == requestID, turn.conversationID == conversationID,
              turn.workspaceID == workspaceID, turn.task?.mail == chatTask?.mail else { return nil }
        return MacMailRecipientHint(turn: turn, now: now)
    }

    func clarifiedMail(_ output: String, accounts: NativeMailAccounts?) -> NativeChatMail? {
        let prefix = "allow-app-action-edited\n"
        guard runningStep?.operation == "understand", mail == nil, output.hasPrefix(prefix),
              let fields = try? JSONDecoder().decode([String: String].self, from: Data(output.dropFirst(prefix.count).utf8)),
              fields.count == 1, let recipient = fields["to"] else { return nil }
        return chatTask?.clarifying(recipient: recipient, accounts: accounts)
    }

    // Only the local reply establishes a missing target. A replay from another client cannot add one.
    func rememberClarification(_ output: String, accounts: NativeMailAccounts?) {
        if let checked = clarifiedMail(output, accounts: accounts) { mail = checked }
    }

    var isHistoricalAction: Bool { sequence <= recoveredThrough }

    func replayAnswer(saved: String?, terminal: String) -> String {
        guard webRevoked, let saved, !saved.isEmpty else { return terminal }
        return saved.hasSuffix(terminal) ? saved : saved + "\n\n" + terminal
    }

    // Older chat-app cards can authorize web actions or a terminal command. Only the host can identify a local reminder.
    func allowsRestoredAction(_ capability: String, webEnabled: Bool, localReminder: Bool, enginePermission: Bool,
                              webLookup: Bool = false) -> Bool {
        guard !stopping, !webRevoked, !pendingWebRevocation, !enginePermission else { return false }
        if webLookup { return parallelSearch && followsMacNetwork && webEnabled && !webRevoked && capability == "chat-app" }
        if followsMacNetwork { return capability == "chat-app" && localReminder }
        switch capability {
        case "chat-app": return localReminder || webEnabled
        case "chat-browser": return webEnabled
        case "chat-handoff": return webEnabled && !isHistoricalAction
        default: return false
        }
    }

    func allowsRestoredAction(_ proposal: MacNativeToolState.Proposal, event: ChatApprovalEvent,
                              owner: ChatApprovalOwner, webEnabled: Bool, parallelConsent: Bool) -> Bool {
        guard !stopping, !webRevoked, !pendingWebRevocation, owner.runId == runID,
              owner.chatApprovalVersion == 1, owner.requestId == requestID, owner.conversationId == conversationID,
              owner.workspaceId == workspaceID, owner.botId == nil, owner.deviceId == "local-mac",
              matchesStep(event, owner: owner), event.approvalId == proposal.id, event.unexpired else { return false }
        if event.taskStepId != nil, stepReceipt != nil { return false }
        if event.operation == "understand" {
            return followsMacNetwork && originallyOnline && webEnabled && mail == nil && proposal.matchesClarification()
        }
        if followsMacNetwork, event.operation == "mail_send" {
            let researched = finishedSteps.contains("web_fetch")
            guard let mail, originallyOnline, webEnabled, let expires = event.expiresAt,
                  (proposal.sources != nil) == researched,
                  !finishedSteps.contains("web_search") || researched,
                  mail.binding?.smtpVerificationID == chatTask?.scope.smtpVerificationID,
                  expires <= (mail.binding?.expiresAt ?? Int64.max) else { return false }
            return proposal.matchesMail(sender: mail.sender, recipient: mail.recipient, binding: mail.binding)
        }
        guard proposal.matches(event.operation, approvalMode: owner.approvalMode, parallelSearch: parallelSearch)
        else { return false }
        if proposal.localReminder == true { return true }
        guard originallyOnline, webEnabled else { return false }
        if ChatApprovalEvent.robotOperations.contains(event.operation) { return mail == nil }
        if followsMacNetwork, event.operation.hasPrefix("browser_") || ["wechat_send", "meeting_schedule"].contains(event.operation) {
            guard mail == nil, !isHistoricalAction else { return false }
            if proposal.kind == "chat-handoff" { return ["browser_ask_user", "meeting_schedule"].contains(event.operation) }
            guard proposal.allowsAlways == false else { return false }
            switch event.operation {
            case "wechat_send": return proposal.fields?.map(\.key) == ["contact", "text"]
            case "meeting_schedule": return proposal.fields?.map(\.key) == ["subject", "start", "end"]
            default: return proposal.fields == nil
            }
        }
        if proposal.webLookup == true {
            return followsMacNetwork && (event.operation != "web_search" || !parallelSearch || parallelConsent)
        }
        return !followsMacNetwork && (proposal.kind != "chat-handoff" || !isHistoricalAction)
    }

    // Another subscriber may have consumed the card while this client was displaying a prior one.
    func isPending(_ id: UUID) async throws -> Bool {
        guard !stopping, !webRevoked, let runID else { return false }
        let status: Receipt = try await json(request("runs/" + runID.uuidString.lowercased()))
        guard matches(status), status.runId == runID, status.lastSequence >= sequence else {
            throw URLError(.cannotParseResponse)
        }
        if status.webRevoked == true {
            webRevoked = true
            stopSubmitting()
        }
        return !stopping && status.webRevoked == false && status.status == "running" &&
            status.pendingActionIds?.contains(id) == true
    }

    private func matches(_ receipt: Receipt) -> Bool {
        receipt.requestId == requestID && receipt.conversationId == conversationID && receipt.workspaceId == workspaceID
    }

    private func json<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (bytes, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if [502, 503, 504].contains(http.statusCode) { throw URLError(.cannotConnectToHost) }
        if http.statusCode == 409, http.mimeType == "application/json",
           (try? JSONDecoder().decode(Rejection.self, from: bytes))?.error == "run_request_conflict" {
            throw Conflict.runRequest
        }
        guard http.mimeType == "application/json", [200, 201].contains(http.statusCode) else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(T.self, from: bytes)
    }

    enum Delivery: Equatable { case acknowledged, unconfirmed, notSent, stopped }

    func answerProposal(_ body: Data, isCurrent: () -> Bool = { true }) async throws -> Delivery {
        // The event cursor already passed this card. Retry the final lookup without losing the choice.
        for attempt in 0..<3 {
            try Task.checkCancellation()
            guard !stopping, isCurrent() else { return .stopped }
            let answer: URLRequest
            do {
                if let pendingProposalID, !(try await isPending(pendingProposalID)) { return .stopped }
                answer = try await request("local-action-result")
            } catch where Self.retryable(error) {
                try Task.checkCancellation()
                guard !stopping, isCurrent() else { return .stopped }
                if attempt < 2 { try await Task.sleep(for: .seconds(1)) }
                continue
            }
            return try await Self.sendAnswer(body, to: answer, session: session) { !stopping && isCurrent() }
        }
        return .notSent
    }

    static func sendAnswer(_ body: Data, to request: URLRequest, session: URLSession,
                           isCurrent: () -> Bool) async throws -> Delivery {
        var answer = request
        answer.httpMethod = "POST"
        answer.timeoutInterval = min(answer.timeoutInterval, 5)
        answer.setValue("application/json", forHTTPHeaderField: "Content-Type")
        answer.httpBody = body
        // A consumed reply and a genuinely expired card both return mac_action_expired.
        // Keep reading the original event stream for evidence after a bounded retry.
        for attempt in 0..<3 {
            try Task.checkCancellation()
            guard isCurrent() else { return attempt == 0 ? .stopped : .unconfirmed }
            do {
                let (bytes, response) = try await session.data(for: answer)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                if http.statusCode == 409, http.mimeType == "application/json",
                   (try? JSONDecoder().decode(Rejection.self, from: bytes))?.error == "mac_action_expired" {
                    return .unconfirmed
                }
                if [502, 503, 504].contains(http.statusCode) { throw URLError(.cannotConnectToHost) }
                guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
                guard http.mimeType == "application/json",
                      (try? JSONDecoder().decode(Confirmation.self, from: bytes))?.ok == true else { return .unconfirmed }
                return .acknowledged
            } catch where retryable(error) {
                if attempt == 2 { return .unconfirmed }
                try await Task.sleep(for: .seconds(1))
            }
        }
        return .unconfirmed
    }

    static func purge(conversation: UUID, workspace: String, using base: URLRequest, session: URLSession) async throws {
        var deletion = base
        deletion.httpMethod = "DELETE"
        deletion.url?.append(queryItems: [URLQueryItem(name: "conversationId", value: conversation.uuidString),
                                          URLQueryItem(name: "workspaceId", value: workspace)])
        let (body, response) = try await session.data(for: deletion)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.mimeType == "application/json",
              try JSONDecoder().decode(Confirmation.self, from: body).ok else { throw URLError(.badServerResponse) }
    }

    static func retryable(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.networkConnectionLost, .timedOut, .cannotConnectToHost, .notConnectedToInternet].contains(error.code)
    }
}

/// A short-lived UI suggestion only. Retain a digest of the original instruction, never its body.
struct MacMailRecipientHint {
    private let conversation: UUID
    private let mail: NativeChatMail
    private let name: String
    private let original: SHA256.Digest
    private let expires: ContinuousClock.Instant

    private static func addressee(_ text: String) -> String? {
        let pattern = #"\A\s*(?:请)?(?:帮我)?(?:现在)?给\s*([\p{Han}a-zA-Z][\p{Han}a-zA-Z0-9._-]{1,30}?)\s*(?:再)?(?:发送?|寄)(?:一?封)?(?:电子)?邮件"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text),
              text.range(of: #"转述|引用|原文|示例|例子|之前|上次|抄送|密送|[“”「」‘’"<>]|\x60"#, options: .regularExpression) == nil
        else { return nil }
        let name = String(text[range])
        guard name.range(of: #"和|与|及|各位|大家|他们|她们|对方|收件人"#, options: .regularExpression) == nil else { return nil }
        return name
    }

    private static func identifies(_ name: String, recipient: String, in text: String) -> Bool {
        let suffix = #"(?:他|她|"# + NSRegularExpression.escapedPattern(for: name) +
            #")的邮箱(?:是|为|[：:])?\s*"# + NSRegularExpression.escapedPattern(for: recipient) + #"[。.!！\s]*\z"#
        return text.filter({ $0 == "@" }).count == 1 && text.range(of: suffix, options: .regularExpression) != nil
    }

    fileprivate init?(turn: NativeChatRequest, now: ContinuousClock.Instant) {
        guard turn.matchesTaskInput, turn.webNetworkMode == "follow", let mail = turn.task?.mail,
              mail.binding?.isValid == true, let text = turn.messages.last?.content,
              let name = Self.addressee(text), Self.identifies(name, recipient: mail.recipient, in: text) else { return nil }
        self.conversation = turn.conversationID
        self.mail = mail
        self.name = name
        self.original = SHA256.hash(data: Data(text.utf8))
        self.expires = now + .seconds(900)
    }

    func suggestion(for turn: NativeChatRequest, accounts: NativeMailAccounts?,
                    now: ContinuousClock.Instant = .now) -> String? {
        guard now < expires, turn.matchesTaskInput, turn.webNetworkMode == "follow",
              turn.conversationID == conversation, let text = turn.messages.last?.content,
              !text.contains("@"), Self.addressee(text) == name,
              turn.task?.clarifying(recipient: mail.recipient, accounts: accounts) == mail else { return nil }
        let history = turn.messages.dropLast().filter { $0.role == "user" }
        guard let prior = history.last, SHA256.hash(data: Data(prior.content.utf8)) == original,
              history.dropLast().allSatisfy({ !$0.content.contains("@") ||
                  (Self.addressee($0.content) == name && Self.identifies(name, recipient: mail.recipient, in: $0.content))
              }) else { return nil }
        return mail.recipient
    }
}

/// Only a locally answered task card can produce a submission. Replayed events cannot supply the approved text.
@MainActor
final class MacSMTPSubmission {
    struct Request: Encodable {
        let workspaceId, requestId, runId, callId, id, accountId, verificationId: String
        let revision: Int
        var action: String
        var from, to, subject, body, status: String?
    }

    struct Final {
        let from, to, subject, body: String
    }

    private let identity: Request
    private let final: Final
    private var started = false

    init?(owner: ChatApprovalOwner, event: ChatApprovalEvent, mail: NativeChatMail,
          proposal: MacNativeToolState.Proposal, output: String) {
        let prefix = "allow-app-action-edited\n"
        guard owner.deviceId == "local-mac", owner.botId == nil, owner.chatApprovalVersion == 1,
              owner.projectApprovalVersion == nil, owner.workspaceApprovalVersion == nil,
              ["ask", "auto"].contains(owner.approvalMode),
              event.operation == "mail_send", event.approvalId == proposal.id, event.unexpired,
              event.taskVersion == 1, event.taskRevision == 1,
              event.taskStepId?.uuidString.lowercased() == event.callId,
              let binding = mail.binding, binding.workspaceId == owner.workspaceId,
              let expiresAt = event.expiresAt, expiresAt <= binding.expiresAt,
              let verification = binding.smtpVerificationID,
              UUID(uuidString: verification)?.uuidString.lowercased() == verification,
              proposal.matchesMail(sender: mail.sender, recipient: mail.recipient, binding: binding),
              output.hasPrefix(prefix),
              let fields = try? JSONDecoder().decode([String: String].self, from: Data(output.dropFirst(prefix.count).utf8)),
              fields.count == 3, let to = fields["to"], let subject = fields["subject"], let body = fields["body"],
              MacNativeToolState.Proposal.validMailEdits(to: to, subject: subject, body: body) else { return nil }
        identity = Request(workspaceId: owner.workspaceId, requestId: owner.requestId.uuidString,
                           runId: owner.runId.uuidString.lowercased(), callId: event.callId,
                           id: proposal.id.uuidString.lowercased(), accountId: binding.id,
                           verificationId: verification, revision: binding.revision, action: "check")
        final = Final(from: mail.sender, to: to, subject: subject, body: body)
    }

    func execute(current: @escaping @MainActor () -> Bool,
                 post: @escaping @MainActor (Request) async throws -> Bool,
                 submit: @MainActor (Final, @escaping @Sendable () async -> Bool) async -> String) async {
        guard !started else { return }
        started = true
        guard current() else { return }
        var claim = identity
        claim.action = "claim"
        claim.from = final.from
        claim.to = final.to
        claim.subject = final.subject
        claim.body = final.body
        guard (try? await post(claim)) == true else { return }
        let check: @MainActor @Sendable () async -> Bool = { [identity] in
            guard current(), (try? await post(identity)) == true else { return false }
            return current()
        }
        let status = current() ? await submit(final, { await check() }) : "cancelled"
        var receipt = identity
        receipt.action = "complete"
        receipt.status = ["accepted", "failed", "cancelled"].contains(status) ? status : "uncertain"
        _ = try? await post(receipt)
    }
}
#endif
