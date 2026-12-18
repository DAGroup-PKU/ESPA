// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation
import Observation
import UserNotifications

struct BotReplyNotificationRoute: Equatable, Sendable {
    let workspaceID: String
    let botID: String
    let location: NativeChatMessageLocation

    var userInfo: [String: String] {
        ["workspace": workspaceID, "bot": botID,
         "chat": location.conversationID.uuidString, "reply": location.messageID.uuidString]
    }

    init(workspaceID: String, botID: String, location: NativeChatMessageLocation) {
        self.workspaceID = workspaceID
        self.botID = botID
        self.location = location
    }

    init?(userInfo: [AnyHashable: Any]) {
        guard let workspace = userInfo["workspace"] as? String, !workspace.isEmpty,
              let bot = userInfo["bot"] as? String, !bot.isEmpty,
              let conversationID = (userInfo["chat"] as? String).flatMap(UUID.init(uuidString:)),
              let messageID = (userInfo["reply"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
        self.init(workspaceID: workspace, botID: bot,
                  location: .init(conversationID: conversationID, messageID: messageID))
    }
}

@MainActor @Observable
final class BotReplyNotifications: NSObject, UNUserNotificationCenterDelegate {
    nonisolated private static let category = "dapa.bot-reply"
    @ObservationIgnored private var center: UNUserNotificationCenter?
    @ObservationIgnored private var shouldShow: ((BotReplyNotificationRoute) -> Bool)?
    private(set) var openRequest: BotReplyNotificationRoute?

    func configure(shouldShow: @escaping (BotReplyNotificationRoute) -> Bool) {
        self.shouldShow = shouldShow
        guard center == nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        self.center = center
    }

    func requestPermission() async throws -> Bool {
        guard let center else { return false }
        return try await center.requestAuthorization(options: [.alert, .sound])
    }

    func post(_ route: BotReplyNotificationRoute, botName: String) {
        guard let center else { return }
        Task {
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional,
                  shouldShow?(route) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = botName
            content.body = "回复已完成"
            content.sound = .default
            content.categoryIdentifier = Self.category
            content.threadIdentifier = "\(route.workspaceID)/\(route.botID)"
            content.userInfo = route.userInfo
            try? await center.add(UNNotificationRequest(
                identifier: Self.category + "." + route.location.messageID.uuidString,
                content: content, trigger: nil
            ))
        }
    }

    func takeOpenRequest(_ expected: BotReplyNotificationRoute) -> Bool {
        guard openRequest == expected else { return false }
        openRequest = nil
        return true
    }

    func clear() {
        openRequest = nil
        guard let center else { return }
        let cutoff = Date()
        Task {
            let ids = await center.deliveredNotifications().compactMap {
                $0.date <= cutoff && $0.request.content.categoryIdentifier == Self.category
                    ? $0.request.identifier : nil
            }
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let content = notification.request.content
        guard content.categoryIdentifier == Self.category,
              let route = BotReplyNotificationRoute(userInfo: content.userInfo) else { return [] }
        let allowed = await MainActor.run { shouldShow?(route) == true }
        return allowed ? [.banner, .list, .sound] : []
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let content = response.notification.request.content
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              content.categoryIdentifier == Self.category,
              let route = BotReplyNotificationRoute(userInfo: content.userInfo) else { return }
        await MainActor.run { openRequest = route }
    }
}
