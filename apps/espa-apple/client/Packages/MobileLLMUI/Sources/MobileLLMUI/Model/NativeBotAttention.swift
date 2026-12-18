// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import Observation

struct NativeBotAttention: Codable, Equatable, Sendable {
    var unread = false
    var snoozedUntil: Date?
    var unreadMessages: [UUID: UUID]?
    var replyPreferences: NativeBotReplyPreferences?

    func isSnoozed(at now: Date) -> Bool { snoozedUntil.map { $0 > now } ?? false }
    func hasWoken(at now: Date) -> Bool { snoozedUntil.map { $0 <= now } ?? false }
}

struct NativeBotReplyPreferences: Codable, Equatable, Sendable {
    var notifyOnFinish = false
    var autoSpeak = false
    var voiceID: String?
}

struct NativeUnreadVisit: Equatable {
    let location: NativeChatMessageLocation
    var reveal: Bool
}

enum NativeBotSnoozePreset: CaseIterable, Identifiable {
    case hour, threeHours, tomorrow, nextWeek

    var id: Self { self }
    var title: String {
        switch self {
        case .hour: "1 小时"
        case .threeHours: "3 小时"
        case .tomorrow: "明天上午 9:00"
        case .nextWeek: "下周一上午 9:00"
        }
    }

    func wakeTime(from now: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case .hour: return now.addingTimeInterval(3600)
        case .threeHours: return now.addingTimeInterval(10800)
        case .tomorrow, .nextWeek:
            let weekday = calendar.component(.weekday, from: now)
            let days = self == .tomorrow ? 1 : (8 - weekday) % 7 + 1
            guard let day = calendar.date(byAdding: .day, value: days, to: now),
                  let wake = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day) else {
                return now.addingTimeInterval(TimeInterval(days) * 86400)
            }
            return wake
        }
    }
}

@MainActor @Observable
final class NativeBotAttentionStore {
    private static let key = "dapa.native.bot-attention.v1"
    private let defaults: UserDefaults
    private var workspaces: [String: [String: NativeBotAttention]]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        workspaces = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([String: [String: NativeBotAttention]].self, from: $0) } ?? [:]
    }

    func status(workspaceID: String, botID: String) -> NativeBotAttention {
        workspaces[workspaceID]?[botID] ?? .init()
    }

    var activitySnapshot: [String: [String: NativeBotAttention]] { workspaces }

    func nextWake(workspaceID: String, botIDs: Set<String>, after now: Date) -> Date? {
        workspaces[workspaceID]?.compactMap { botID, state in
            botIDs.contains(botID) && state.isSnoozed(at: now) ? state.snoozedUntil : nil
        }.min()
    }

    func setUnread(_ unread: Bool, workspaceID: String, botID: String) {
        update(workspaceID: workspaceID, botID: botID) {
            $0.unread = unread
            if !unread { $0.unreadMessages = nil }
        }
    }

    func markUnread(_ location: NativeChatMessageLocation, workspaceID: String, botID: String) {
        update(workspaceID: workspaceID, botID: botID) {
            $0.unread = true
            var messages = $0.unreadMessages ?? [:]
            messages[location.conversationID] = location.messageID
            $0.unreadMessages = messages
        }
    }

    func setSnoozed(until: Date?, workspaceID: String, botID: String) {
        update(workspaceID: workspaceID, botID: botID) { $0.snoozedUntil = until }
    }

    func setReplyPreferences(_ preferences: NativeBotReplyPreferences, workspaceID: String, botID: String) {
        update(workspaceID: workspaceID, botID: botID) {
            $0.replyPreferences = preferences == .init() ? nil : preferences
        }
    }

    func viewed(workspaceID: String, botID: String, conversationID: UUID? = nil, at now: Date = Date()) {
        update(workspaceID: workspaceID, botID: botID) { state in
            if let conversationID, var messages = state.unreadMessages {
                messages[conversationID] = nil
                state.unreadMessages = messages.isEmpty ? nil : messages
                state.unread = !messages.isEmpty
            } else {
                state.unreadMessages = nil
                state.unread = false
            }
            if state.hasWoken(at: now) { state.snoozedUntil = nil }
        }
    }

    func discardUnread(conversationID: UUID, workspaceID: String, botID: String) {
        discardUnread(conversationIDs: [conversationID], workspaceID: workspaceID, botID: botID)
    }

    func discardUnread(conversationIDs: Set<UUID>, workspaceID: String, botID: String,
                       clearLegacyUnread: Bool = false) {
        update(workspaceID: workspaceID, botID: botID) { state in
            if let messages = state.unreadMessages {
                let remaining = messages.filter { !conversationIDs.contains($0.key) }
                state.unreadMessages = remaining.isEmpty ? nil : remaining
                state.unread = !remaining.isEmpty
            } else if clearLegacyUnread {
                state.unread = false
            }
        }
    }

    func restoreUnread(_ previous: NativeBotAttention, conversationIDs: Set<UUID>, workspaceID: String, botID: String) {
        let recovered = previous.unreadMessages?.filter { conversationIDs.contains($0.key) } ?? [:]
        guard !recovered.isEmpty || (previous.unread && previous.unreadMessages == nil) else { return }
        update(workspaceID: workspaceID, botID: botID) { state in
            let messages = (state.unreadMessages ?? [:]).merging(recovered) { current, _ in current }
            state.unreadMessages = messages.isEmpty ? nil : messages
            state.unread = true
        }
    }

    func reset(keepingReplyPreferences: Bool = false) {
        if keepingReplyPreferences {
            workspaces = workspaces.compactMapValues { bots in
                let retained = bots.compactMapValues { state -> NativeBotAttention? in
                    guard let preferences = state.replyPreferences else { return nil }
                    return NativeBotAttention(replyPreferences: preferences)
                }
                return retained.isEmpty ? nil : retained
            }
            persist()
        } else {
            workspaces.removeAll()
            defaults.removeObject(forKey: Self.key)
        }
    }

    private func update(workspaceID: String, botID: String, change: (inout NativeBotAttention) -> Void) {
        let old = status(workspaceID: workspaceID, botID: botID)
        var next = old
        change(&next)
        guard next != old else { return }
        var bots = workspaces[workspaceID] ?? [:]
        bots[botID] = next == .init() ? nil : next
        workspaces[workspaceID] = bots.isEmpty ? nil : bots
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(workspaces) { defaults.set(data, forKey: Self.key) }
    }
}
