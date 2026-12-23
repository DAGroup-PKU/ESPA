// SPDX-License-Identifier: MIT

import SwiftUI
import AppUI

struct ChatDocumentBadge: View {
    let document: ChatDocument
    var onRemove: (() -> Void)?
    let onPreview: () -> Void

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            Button(action: onPreview) {
                Label {
                    SensitiveChatText.plain(document.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } icon: {
                    Image(systemName: "doc.text")
                        .foregroundStyle(Theme.accent)
                }
                .scaledFont(.subheadline, weight: .medium)
                .padding(.horizontal, Theme.Space.sm)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(interfaceText("查看已读取的文字"))
            .accessibilityIdentifier("chat.document.preview")

            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(interfaceText("移除 \(document.name)"))
                .accessibilityIdentifier("composer.document.remove")
            }
        }
        .foregroundStyle(Theme.textPrimary)
        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: Theme.Radius.field))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.field).strokeBorder(Theme.hairline)
        }
    }
}

struct ChatDocumentPreview: View {
    let document: ChatDocument
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                Label { SensitiveChatText.plain(document.name) } icon: { Image(systemName: "doc.text") }
                    .scaledFont(.headline)
                    .lineLimit(2)
                    .accessibilityIdentifier("chat.document.title")
                Spacer()
                Button(interfaceText("完成")) { dismiss() }
            }
            if let count = document.pagesWithoutText {
                Label(interfaceText("有 \(count) 页没有可读取的文字，未检查。"), systemImage: "exclamationmark.triangle")
                    .scaledFont(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            }
            ScrollView {
                SensitiveChatText.plain(document.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("chat.document.content")
            }
            .defaultScrollAnchor(.top)
        }
        .padding(Theme.Space.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 390)
        #endif
    }
}
