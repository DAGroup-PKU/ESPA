// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation
import AgentContracts

struct NativeChatActivity {
    enum Section: Int, CaseIterable, Identifiable, Sendable {
        case attention, working, unread, recent

        var id: Self { self }
        var title: String {
            switch self {
            case .attention: "待处理"
            case .working: "进行中"
            case .unread: "未读"
            case .recent: "近期"
            }
        }
    }

    enum Status: String, CaseIterable, Identifiable, Sendable {
        case working, approval, input, paused, review, unread, completed, failed, interrupted, stopped

        var id: Self { self }
        var title: String {
            switch self {
            case .working: "进行中"
            case .approval: "等待批准"
            case .input: "等待补充"
            case .paused: "等待恢复"
            case .review: "需要确认结果"
            case .unread: "未读"
            case .completed: "已完成"
            case .failed: "失败"
            case .interrupted: "已中断"
            case .stopped: "已停止"
            }
        }

        var section: Section {
            switch self {
            case .approval, .input, .paused, .review: .attention
            case .working: .working
            case .unread: .unread
            case .completed, .failed, .interrupted, .stopped: .recent
            }
        }

        init(runState: AgentRunState) {
            switch runState {
            case .waitingForApproval: self = .approval
            case .waitingForUser: self = .input
            case .paused, .waitingForForeground: self = .paused
            case .waitingForReconciliation: self = .review
            case .completed: self = .completed
            case .failed: self = .failed
            case .cancelled: self = .stopped
            default: self = .working
            }
        }

        init(transferState: ChatTransferRecord.State, live: Bool) {
            switch transferState {
            case .pending, .generating: self = live ? .working : .interrupted
            case .completed: self = .completed
            case .cancelled: self = .stopped
            case .failed: self = .failed
            case .interrupted: self = .interrupted
            }
        }

        init(workflow: WorkflowMessageRecord) {
            // Cached workflows may still say "running" while the current app has yet to attach.
            switch workflow.dynamic?.state {
            case .waitingForLaunchApproval: self = .approval
            case .waitingForReconciliation: self = .review
            case .paused, .waitingForForeground: self = .paused
            case .completed: self = .completed
            case .failed: self = .failed
            case .cancelled: self = .stopped
            case .generatingCandidate, .queued, .running, .pausing:
                self = workflow.isAttachedInCurrentProcess == true ? .working : .paused
            case nil:
                switch workflow.status {
                case .running: self = .working
                case .completed: self = .completed
                case .failed: self = .failed
                case .cancelled: self = .stopped
                }
            }
        }
    }

    struct Filter: Equatable, Sendable {
        var query = ""
        var status: Status?
        var days: Int?
    }

    struct Row: Identifiable, Equatable, Sendable {
        let conversationID: UUID
        let messageID: UUID?
        let botID: String?
        let bot: NativeChatBot?
        let botName: String?
        let title: String
        let preview: String
        let updatedAt: Date
        let status: Status
        let section: Section
        let recoverableRunID: AgentRunID?

        var id: UUID { conversationID }
    }

    struct Run: Sendable {
        let messageID: UUID?
        let state: AgentRunState
        let updatedAt: Date
        var recoverableRunID: AgentRunID? = nil
    }

    struct Snapshot: Sendable {
        let conversations: [Conversation]
        let workspaceID: String?
        let bots: [NativeChatBot]
        let attention: [String: [String: NativeBotAttention]]
        let activeMessageID: UUID?
        let agentRuns: [UUID: Run]

        private struct BotScope: Hashable {
            let workspaceID: String
            let botID: String
        }

        func rows(matching filter: Filter, now: Date) -> [Row] {
            let botsByID = Dictionary(bots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let cutoff = filter.days.flatMap { days in
                Calendar.current.date(byAdding: .day, value: 1 - days, to: Calendar.current.startOfDay(for: now))
            }
            var legacyUnreadHandled: Set<BotScope> = []
            var rows: [Row] = []
            for conversation in conversations.sorted(by: { $0.updatedAt > $1.updatedAt }) {
                if Task.isCancelled { return [] }
                let bot = conversation.hostWorkspaceID == workspaceID ? conversation.botID.flatMap { botsByID[$0] } : nil
                guard bot?.archived != true else { continue }
                var unreadMessage: UUID?
                if let space = conversation.hostWorkspaceID, let botID = conversation.botID,
                   let state = attention[space]?[botID] {
                    guard !state.isSnoozed(at: now) else { continue }
                    unreadMessage = state.unreadMessages?[conversation.id]
                    if unreadMessage == nil, state.unread, state.unreadMessages == nil,
                       let reply = conversation.messages.last(where: {
                           $0.role == .assistant && !$0.answer.isEmpty && $0.id != activeMessageID
                       }), legacyUnreadHandled.insert(.init(workspaceID: space, botID: botID)).inserted {
                        unreadMessage = reply.id
                    }
                }
                if let row = row(for: conversation, bot: bot, unreadMessage: unreadMessage,
                                 filter: filter, cutoff: cutoff) {
                    rows.append(row)
                }
            }
            return rows.sorted {
                if $0.section != $1.section { return $0.section.rawValue < $1.section.rawValue }
                if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                return $0.id.uuidString < $1.id.uuidString
            }
        }

        private func row(for conversation: Conversation, bot: NativeChatBot?, unreadMessage: UUID?,
                         filter: Filter, cutoff: Date?) -> Row? {
            let messages = conversation.messages
            let task = agentRuns[conversation.id]
            let taskMessage = task?.messageID ?? (task == nil ? nil : messages.last(where: { $0.role == .assistant })?.id)
            let title = conversation.displayTitle == "New Chat" ? "新聊天" : conversation.displayTitle
            let botName = bot?.name ?? conversation.botName
            let matchesChat = filter.query.isEmpty || title.localizedStandardContains(filter.query)
                || botName?.localizedStandardContains(filter.query) == true
            var best: Row?

            func consider(messageID: UUID?, preview: @autoclosure () -> String, at date: Date, status: Status,
                          recoverableRunID: AgentRunID? = nil) {
                guard filter.status == nil || filter.status == status, cutoff.map({ date >= $0 }) ?? true else { return }
                let section: Section = status == .failed && messageID != nil && messageID == unreadMessage
                    ? .attention : status.section
                if let best {
                    guard section.rawValue < best.section.rawValue || (section == best.section && date > best.updatedAt)
                    else { return }
                }
                let snippet = preview()
                guard matchesChat || snippet.localizedStandardContains(filter.query) else { return }
                best = Row(conversationID: conversation.id, messageID: messageID, botID: conversation.botID, bot: bot,
                           botName: botName, title: title, preview: snippet, updatedAt: date, status: status,
                           section: section, recoverableRunID: recoverableRunID)
            }

            // Match filters before choosing a representative activity. An older attempt can still
            // be found even when another attempt from the same chat finished more recently.
            if let task, taskMessage == nil {
                consider(messageID: nil, preview: "", at: task.updatedAt, status: .init(runState: task.state),
                         recoverableRunID: task.recoverableRunID)
            }
            for index in messages.indices.reversed() {
                if Task.isCancelled { return nil }
                let message = messages[index]
                if message.id == unreadMessage {
                    consider(messageID: message.id, preview: ConversationText.preview(message.answer),
                             at: message.createdAt, status: .unread)
                }
                let owningTask = message.id == taskMessage && message.workflowRecord == nil ? task : nil
                guard let activity = activity(of: message, task: owningTask) else { continue }
                consider(messageID: message.id, preview: Self.prompt(for: index, in: messages),
                         at: activity.date, status: activity.status, recoverableRunID: owningTask?.recoverableRunID)
            }
            return best
        }

        private func activity(of message: Message, task: Run?) -> (status: Status, date: Date)? {
            if let workflow = message.workflowRecord {
                return (.init(workflow: workflow), workflow.endTime ?? workflow.startTime)
            }
            if let task { return (.init(runState: task.state), task.updatedAt) }
            guard message.role == .assistant else { return nil }
            if let transfer = message.transfer {
                let status = Status(transferState: transfer.state, live: message.id == activeMessageID)
                return (status, status == .working ? transfer.startedAt : transfer.updatedAt)
            }
            let status: Status
            if message.id == activeMessageID { status = .working }
            else if message.emptyOutcome == .failed { status = .failed }
            else if message.emptyOutcome == .stopped { status = .stopped }
            else if message.hasVisibleContent || message.emptyOutcome == .noReply { status = .completed }
            else { return nil }
            return (status, message.createdAt)
        }

        private static func prompt(for index: Int, in messages: [Message]) -> String {
            let message = messages[index]
            if let workflow = message.workflowRecord { return ConversationText.preview(workflow.title) }
            let preceding = messages[..<index]
            var request: Message?
            if let parentID = message.parentID {
                request = preceding.last { $0.role == .user && $0.id == parentID }
            }
            request = request ?? preceding.last { $0.role == .user }
            let text = request?.textOrDocumentName ?? message.answer
            return text.isEmpty && !(request?.attachments?.isEmpty ?? true) ? "图片" : ConversationText.preview(text)
        }
    }
}
