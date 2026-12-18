// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import SwiftUI
import AppUI

struct ChatReplyQuoteView: View {
    let quote: MessageReplyQuote
    let author: String
    var onJump: (() -> Void)?
    var onClear: (() -> Void)?

    private var clearSize: CGFloat {
        #if os(iOS)
        44
        #else
        28
        #endif
    }

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            if let onJump {
                Button(action: onJump) { preview }
                    .buttonStyle(.plain)
                    .accessibilityHint(interfaceText("跳回原消息"))
                    .accessibilityIdentifier("chat.quote.jump")
            } else {
                preview
            }
            if let onClear {
                Button(action: onClear) {
                    Image(systemName: "xmark")
                        .frame(width: clearSize, height: clearSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(interfaceText("移除引用"))
                .accessibilityIdentifier("composer.quote.clear")
            }
        }
        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: Theme.Radius.field))
    }

    private var preview: some View {
        HStack(spacing: Theme.Space.sm) {
            RoundedRectangle(cornerRadius: 2)
                .fill(Theme.accent.opacity(0.75))
                .frame(width: 3)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(interfaceText("引用 · \(author)"))
                    .scaledFont(.caption, weight: .semibold)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                SensitiveChatText.plain(quote.excerpt)
                    .scaledFont(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(onClear == nil ? 2 : 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, Theme.Space.xs)
        .padding(.horizontal, Theme.Space.sm)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
