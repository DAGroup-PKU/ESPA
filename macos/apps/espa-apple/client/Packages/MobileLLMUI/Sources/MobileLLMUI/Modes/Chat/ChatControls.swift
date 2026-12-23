// SPDX-License-Identifier: MIT
#if os(macOS)
import AppUI
import SwiftUI

struct ChatControls: View {
    let chat: ChatStore

    private var disclosure: String {
        guard chat.supportsChatMultiSource else {
            return interfaceText("搜索词按需依次发送给 Tavily、Exa、Parallel、Firecrawl。读取原文会访问对应网站。")
        }
        let primary = chat.supportsChatParallelSearch
            ? interfaceText("搜索词会同时发给必应中国和 360。")
            : interfaceText("搜索词会先发给必应中国，必要时再发给 360。")
        return primary + interfaceText("结果不足时依次补查搜狗、Exa、Parallel、Mwmbl、Tavily、Firecrawl。读取原文会访问对应网站。")
    }

    var body: some View {
        let available = chat.offersMacRunWebControl && chat.supportsMacRunWeb
        let notice = disclosure
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            Toggle(isOn: Binding(get: { chat.chatWebEnabled }, set: chat.setChatWeb)) {
                Label(interfaceText("联网搜索"), systemImage: "globe")
            }
            .toggleStyle(.button)
            .controlSize(.small)
            .fixedSize()
            .disabled(!chat.chatWebEnabled && (!available || chat.isStreaming))
            .help(interfaceText("仅搜索和读取公开网页。关闭开关可撤销当前联网授权，切换模式后默认关闭。"))
            .accessibilityHint(Text(notice))
            .accessibilityIdentifier("chat.web.toggle")
            if available || chat.chatWebEnabled {
                Text(notice)
                    .scaledFont(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat.web-providers")
            }
            Spacer(minLength: 0)
            if chat.chatWebEnabled, !chat.isStreaming,
               let receipt = ChatSearchReceipt(message: chat.activeConversation?.messages.last) {
                ChatSearchDetails(receipt: receipt).id(receipt.id)
            }
        }
    }
}

/// Describe the last turn from validated tool progress only. An assistant answer
/// can mention sources even if no search ran, or if the grant was withdrawn.
struct ChatSearchReceipt {
    let id: UUID
    let searches: [NativeWebProgress]
    let hasPage: Bool

    init?(message: Message?) {
        guard let message, message.role == .assistant, let record = message.transfer,
              record.id == message.id, record.state == .completed || record.state == .failed else { return nil }
        let steps = record.steps.filter {
            $0.isApprovalProgress != true && $0.callID != nil && ["done", "failed"].contains($0.status)
                && $0.webProgress?.valid(for: $0.name) == true
        }
        let searches = steps.filter { $0.name == "web_search" }.compactMap(\.webProgress)
        guard !searches.isEmpty else { return nil }
        self.id = message.id
        self.searches = searches
        self.hasPage = steps.contains { $0.name == "web_fetch" && $0.status == "done" }
    }

    var label: String {
        if hasPage { return interfaceText("已读网页") }
        let attempts = searches.flatMap { $0.searchSteps ?? [] }
        if attempts.contains(where: { $0.state == .hit }) { return interfaceText("搜索候选") }
        guard searches.allSatisfy({ $0.searchSteps != nil }), let first = attempts.first,
              attempts.allSatisfy({ $0.state == first.state }) else { return interfaceText("搜索详情") }
        return first.state.label
    }
}

private struct ChatSearchDetails: View {
    let receipt: ChatSearchReceipt
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Label(receipt.label, systemImage: "info.circle")
                .scaledFont(.caption)
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("chat.web.details")
        .popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text(interfaceText("上轮搜索详情")).scaledFont(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        ForEach(receipt.searches.indices, id: \.self) { index in
                            if index != 0 { Divider() }
                            Text(verbatim: receipt.searches[index].summary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .scaledFont(.caption)
                }
                .frame(maxHeight: 240)
            }
            .padding()
            .frame(width: 320)
        }
    }
}
#endif
