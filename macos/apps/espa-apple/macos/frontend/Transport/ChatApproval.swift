// SPDX-License-Identifier: MIT
import Foundation
import MobileLLMUI

/// Only host-issued identities cross from a pending card into an approval reply.
struct ChatApprovalOwner: Decodable, Equatable {
    let chatApprovalVersion: Int?
    var projectApprovalVersion: Int?
    var workspaceApprovalVersion: Int?
    var projectMode, projectDirectory, engineSessionId: String?
    let approvalMode, workspaceId, deviceId: String
    let requestId, conversationId, runId: UUID
    let botId: String?

    func matches(_ turn: NativeChatRequest, runID: String, deviceID: String?) -> Bool {
        guard workspaceApprovalVersion == nil else { return false }
        if turn.mail != nil || turn.task != nil {
            guard turn.usesMacChatRun, turn.coding == nil, botId == nil, deviceID == "local-mac",
                  turn.approvalMode != nil else { return false }
        }
        if let coding = turn.coding {
            guard chatApprovalVersion == nil, projectApprovalVersion == 1, turn.projectApprovalVersion == 1,
                  projectMode == coding.mode.rawValue, !turn.restoresMacChatRun, !turn.usesMacChatRun,
                  deviceId == "local-mac", deviceID == deviceId, runId == requestId,
                  let projectDirectory, projectDirectory.hasPrefix("/"),
                  engineSessionId?.isEmpty == false else { return false }
            if let folder = coding.directory, folder != projectDirectory { return false }
        } else {
            guard chatApprovalVersion == 1, projectApprovalVersion == nil, projectMode == nil,
                  projectDirectory == nil, engineSessionId == nil else { return false }
        }
        guard ["ask", "auto"].contains(approvalMode),
              requestId == turn.id, conversationId == turn.conversationID, workspaceId == turn.workspaceID,
              botId == turn.botID, runId == UUID(uuidString: runID),
              deviceID.map({ $0 == deviceId }) ?? (UUID(uuidString: deviceId) != nil)
        else { return false }
        if turn.restoresMacChatRun, turn.approvalMode == nil { return true }
        return approvalMode == (turn.approvalMode ?? "auto")
    }
}

/// Task progress can explain a step, but never counts as a tool receipt.
struct ChatTaskStep: Decodable {
    let taskVersion, taskRevision: Int
    let taskStepId: UUID
    let operation, status: String

    var valid: Bool {
        taskVersion == 1 && taskRevision == 1 &&
            ["understand", "web_search", "web_fetch", "compose", "mail_send"].contains(operation) &&
            ["running", "completed", "blocked", "failed", "cancelled", "uncertain"].contains(status)
    }

    var isRead: Bool { operation == "web_search" || operation == "web_fetch" }

    func apply(to record: inout ChatTransferRecord) throws {
        guard valid else { throw URLError(.cannotParseResponse) }
        let name = "task." + operation
        if let index = record.steps.firstIndex(where: { $0.id == taskStepId }) {
            guard record.steps[index].name == name, record.steps[index].status == "running",
                  status != "running" else { throw URLError(.cannotParseResponse) }
            let final = status == "completed" ? "done" : status
            record.steps[index].status = final
            // A clarification has no tool effect or receipt. Only its own step can close the reply.
            if operation == "understand", let reply = record.steps.lastIndex(where: {
                $0.name == operation && $0.isApprovalProgress == true &&
                    $0.callID.flatMap(UUID.init(uuidString:)) == taskStepId
            }), ["acknowledged", "running"].contains(record.steps[reply].status) {
                record.steps[reply].status = final
            }
        } else {
            guard status == "running" || status == "blocked" || status == "cancelled"
            else { throw URLError(.cannotParseResponse) }
            record.steps.append(.init(id: taskStepId, name: name, status: status))
        }
    }
}

struct ChatApprovalEvent: Decodable {
    let callId, operation: String
    let phase, reason, decision: String?
    let approvalId: UUID?
    let expiresAt: Int64?
    var taskVersion, taskRevision: Int?
    var taskStepId: UUID?
    var engineStepId: String?
    var engineMessageId: String?
    var callbackId, permissionId, disposition: String?

    func matches(_ other: ChatApprovalEvent) -> Bool {
        operation == other.operation && callId == other.callId &&
            taskVersion == other.taskVersion && taskRevision == other.taskRevision && taskStepId == other.taskStepId &&
            engineStepId == other.engineStepId && engineMessageId == other.engineMessageId
    }

    var unexpired: Bool {
        guard let expiresAt else { return false }
        return Double(expiresAt) > Date.now.timeIntervalSince1970 * 1000
    }

    var status: String? {
        switch phase {
        case "waiting": "awaiting_approval"
        case "handoff": "awaiting_handoff"
        case "received": decision == "deny" ? "denied" : decision == "allow" ? "acknowledged" : nil
        case "expired": reason == "cancelled" ? "cancelled" : reason == "revoked" ? "revoked" : "expired"
        case "executing": "running"
        case "denied":
            switch reason {
            case "user_denied": "denied"
            case "no_channel": "no_channel"
            case "invalid_target": "invalid_target"
            case "privacy": "privacy_blocked"
            case "requires_user": "requires_user"
            case "revoked": "revoked"
            case "expired": "expired"
            case "cancelled": "cancelled"
            default: "blocked"
            }
        default: nil
        }
    }

    static let robotOperations: Set<String> = ["robot_submit_task", "robot_get_task", "robot_cancel_task"]
    static let operations: Set<String> = [
        "web_search", "web_fetch", "find_in_page", "browser_open", "browser_observe",
        "browser_scroll", "browser_click", "browser_type", "browser_press", "browser_ask_user",
        "mail_send", "wechat_send", "meeting_schedule", "mac_reminder_create"
    ]

    static let projectReads: Set<String> = ["coding.read", "coding.glob", "coding.grep"]
    static let projectWrites: Set<String> = ["coding.edit", "coding.write", "coding.shell"]

    func update(_ record: inout ChatTransferRecord, status: String) throws {
        let index: Int
        if let existing = record.steps.lastIndex(where: { $0.callID == callId }) {
            guard record.steps[existing].name == operation else { throw URLError(.cannotParseResponse) }
            guard record.steps[existing].isApprovalProgress == true else { return }
            record.steps[existing].status = status
            index = existing
        } else {
            var step = ChatTransferRecord.Step(name: operation, status: status)
            step.callID = callId
            step.isApprovalProgress = true
            index = record.steps.count
            record.steps.append(step)
        }
        if let approvalId { record.steps[index].approvalID = approvalId.uuidString.lowercased() }
        record.steps[index].engineStepID = engineStepId
        record.steps[index].engineMessageID = engineMessageId
        if ["privacy_blocked", "requires_user", "no_channel", "invalid_target", "revoked", "blocked", "expired", "denied"].contains(status),
           status != "denied" || record.steps[index].approvalReason == nil {
            record.steps[index].approvalReason = status
        }
    }
}

/// Run sequence and transport retries are independent of the host's one-use approval IDs.
struct ChatApprovals {
    let owner: ChatApprovalOwner
    private var waiting: [UUID: ChatApprovalEvent] = [:]
    private var cardCalls: [UUID: String] = [:]
    private var calls: [String: ChatApprovalEvent] = [:]

    private var projectAttempts: [String: ChatApprovalEvent] = [:]
    private var callbacks: [String: String] = [:]
    private var permissions: [String: String] = [:]

    init(_ owner: ChatApprovalOwner) { self.owner = owner }

    mutating func track(_ attempt: ChatApprovalEvent) throws {
        guard owner.projectApprovalVersion == 1,
              let callback = attempt.callbackId, !callback.isEmpty,
              let message = attempt.engineMessageId, let step = attempt.engineStepId,
              callbacks[callback].map({ $0 == attempt.callId }) ?? true,
              ["new", "pending", "replayed"].contains(attempt.disposition ?? "") else {
            throw URLError(.cannotParseResponse)
        }
        if let prior = projectAttempts[attempt.callId] {
            guard prior.matches(attempt) else { throw URLError(.cannotParseResponse) }
        } else {
            guard projectCallID(message: message, step: step) == nil else { throw URLError(.cannotParseResponse) }
            projectAttempts[attempt.callId] = attempt
        }
        callbacks[callback] = attempt.callId
    }

    func projectCallID(message: String, step: String) -> String? {
        projectAttempts.first { $0.value.engineMessageId == message && $0.value.engineStepId == step }?.key
    }

    private func accepts(_ event: ChatApprovalEvent) -> Bool {
        let operation = event.operation
        if operation == "understand" {
            return owner.chatApprovalVersion == 1 && owner.deviceId == "local-mac" && owner.botId == nil &&
                event.taskVersion == 1 && event.taskRevision == 1 && event.taskStepId != nil
        }
        if ChatApprovalEvent.robotOperations.contains(operation) {
            return owner.chatApprovalVersion == 1 && owner.projectApprovalVersion == nil &&
                owner.deviceId == "local-mac" && event.taskStepId == nil
        }
        guard owner.projectApprovalVersion == 1 else { return ChatApprovalEvent.operations.contains(operation) }
        if event.phase == "denied" { return true }
        guard let attempt = projectAttempts[event.callId], event.matches(attempt),
              event.callbackId.map({ callbacks[$0] == event.callId }) ?? true else { return false }
        if ChatApprovalEvent.projectReads.contains(operation) || ["web_search", "web_fetch"].contains(operation) { return true }
        return owner.projectMode == "build" && (ChatApprovalEvent.projectWrites.contains(operation) ||
            ChatApprovalEvent.operations.contains(operation) && !["find_in_page", "mac_reminder_create"].contains(operation))
    }

    mutating func apply(_ event: ChatApprovalEvent, to record: inout ChatTransferRecord) throws {
        func validID(_ id: String) -> Bool {
            id.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9.:_-]{0,255}\z"#, options: .regularExpression) != nil
        }
        guard let status = event.status, accepts(event),
              validID(event.callId), (event.engineStepId == nil) == (event.engineMessageId == nil),
              event.engineStepId.map(validID) != false, event.engineMessageId.map(validID) != false,
              calls[event.callId]?.matches(event) != false
        else { throw URLError(.cannotParseResponse) }
        if let permission = event.permissionId {
            guard owner.projectApprovalVersion == 1, validID(permission),
                  permissions[permission].map({ $0 == event.callId }) ?? true else { throw URLError(.cannotParseResponse) }
            permissions[permission] = event.callId
        }
        let previous = calls[event.callId]
        if event.phase == "executing", let previous {
            guard previous.phase == "executing" || (previous.phase == "received" && previous.decision == "allow")
            else { return }
        }
        if event.phase == "waiting" || event.phase == "handoff" {
            // A login handoff and a later business confirmation share a call, never a pending card.
            guard let id = event.approvalId, event.expiresAt != nil, cardCalls[id] == nil,
                  previous == nil || previous?.phase == "executing"
            else { throw URLError(.cannotParseResponse) }
            cardCalls[id] = event.callId
            waiting[id] = event
        } else if let id = event.approvalId {
            guard cardCalls[id] == event.callId else { throw URLError(.cannotParseResponse) }
            guard previous?.approvalId == id else { return }
            if event.phase == "received" || event.phase == "expired" {
                guard previous?.phase == "waiting" || previous?.phase == "handoff" else { return }
                guard event.expiresAt == previous?.expiresAt else { throw URLError(.cannotParseResponse) }
            }
            waiting.removeValue(forKey: id)
        } else if event.phase == "received" || event.phase == "expired" {
            throw URLError(.cannotParseResponse)
        }
        calls[event.callId] = event
        try event.update(&record, status: status)
    }

    mutating func take(_ action: ChatApprovalEvent, id: UUID, handoff: Bool) -> Bool {
        guard id == action.approvalId, let pending = waiting[id],
              calls[action.callId]?.approvalId == id, pending.matches(action),
              pending.expiresAt == action.expiresAt, (pending.phase == "handoff") == handoff else { return false }
        waiting.removeValue(forKey: id)
        return true
    }

    func matches(callID: String, operation: String, deviceID: String?) -> Bool {
        owner.deviceId == deviceID && (calls[callID].map { $0.operation == operation } ?? true) &&
            (owner.projectApprovalVersion == nil || projectAttempts[callID]?.operation == operation)
    }
}
