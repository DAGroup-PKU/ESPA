// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import AppUI
import SwiftUI

extension View {
    func confirmBotHistoryRemoval(_ removal: Binding<BotHistoryRemoval?>, chat: ChatStore) -> some View {
        alert(interfaceText("清空本机聊天？"), isPresented: Binding(
            get: { removal.wrappedValue != nil },
            set: { if !$0 { removal.wrappedValue = nil } }
        ), presenting: removal.wrappedValue) { request in
            Button(interfaceText("取消"), role: .cancel) {}
            Button(interfaceText("清空"), role: .destructive) {
                Task { await chat.clearBotHistory(request) }
            }
        } message: { request in
            Text(interfaceText("将从此设备移除「\(request.target.name)」的 \(request.chatIDs.count) 个聊天及其草稿和附件。可在提示中撤销。"))
        }
    }
}
