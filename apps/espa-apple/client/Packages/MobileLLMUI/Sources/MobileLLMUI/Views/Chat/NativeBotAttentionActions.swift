// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import AppUI
import SwiftUI

/// The same Bot-scoped attention controls are available from the roster and profile.
struct NativeBotAttentionActions: View {
    let chat: ChatStore
    let target: NativeBotProfileTarget
    var now = Date()
    var onSnoozeChanged: () -> Void = {}
    var onPinned: () -> Void = {}
    var pinDisabled = false

    private var workspace: NativeChatWorkspace { chat.nativeWorkspace }

    var body: some View {
        if let bot = target.resolve(in: workspace), !bot.archived {
            let attention = workspace.attention.status(workspaceID: target.workspaceID, botID: target.botID)
            if workspace.canPin(target) {
                Button(bot.pinned ? interfaceText("取消置顶") : interfaceText("置顶 Bot"), systemImage: bot.pinned ? "pin.slash" : "pin") {
                    let pinned = !bot.pinned
                    Task { @MainActor in
                        do {
                            guard try await workspace.setBotPinned(pinned, target: target) else {
                                chat.showToast(Toast(interfaceText("当前无法更改此 Bot 的置顶状态。"), kind: .error))
                                return
                            }
                            if pinned { onPinned() }
                        } catch is CancellationError {
                            return
                        } catch {
                            chat.showToast(Toast(error.localizedDescription, kind: .error))
                        }
                    }
                }
                .disabled(pinDisabled || workspace.isUpdatingPin(target))
                .accessibilityIdentifier("chat.bot-actions.pin")
            }
            Button(attention.unread ? interfaceText("标为已读") : interfaceText("标为未读"),
                   systemImage: attention.unread ? "envelope.open" : "envelope.badge") {
                chat.setBotUnread(!attention.unread, botID: target.botID, workspaceID: target.workspaceID)
            }
            .accessibilityIdentifier("chat.bot-actions.unread")
            if attention.isSnoozed(at: now) {
                Button(interfaceText("取消暂藏"), systemImage: "clock.arrow.circlepath") { setSnooze(nil) }
                    .accessibilityIdentifier("chat.bot-actions.unsnooze")
            } else {
                Menu(interfaceText("暂藏"), systemImage: "clock") {
                    ForEach(NativeBotSnoozePreset.allCases) { preset in
                        Button(preset.title) { setSnooze(preset) }
                    }
                }
                .accessibilityIdentifier("chat.bot-actions.snooze")
            }
        }
    }

    private func setSnooze(_ preset: NativeBotSnoozePreset?) {
        guard target.resolve(in: workspace)?.archived == false else { return }
        workspace.attention.setSnoozed(until: preset?.wakeTime(from: Date()), workspaceID: target.workspaceID, botID: target.botID)
        onSnoozeChanged()
    }
}
