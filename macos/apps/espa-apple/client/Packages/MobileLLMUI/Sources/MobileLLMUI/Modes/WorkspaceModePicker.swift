// SPDX-License-Identifier: MIT
#if os(macOS)
import AppUI
import SwiftUI

struct WorkspaceModePicker: View {
    let store: ChatStore
    let select: (ESPAMode) -> Void
    var compact = false

    var body: some View {
        Menu {
            ForEach(ESPAMode.allCases, id: \.self) { mode in
                Button {
                    select(mode)
                } label: {
                    Label(mode.title, systemImage: mode == store.workspaceMode ? "checkmark" : mode.symbol)
                }
                .accessibilityIdentifier("workspace.mode." + mode.rawValue)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: store.workspaceMode.symbol).foregroundStyle(Theme.accent)
                if !compact {
                    Text(store.workspaceMode.title).font(.headline).lineLimit(1)
                }
            }
            .frame(minHeight: 26)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize()
        .padding(.horizontal, compact ? 2 : 6).padding(.vertical, 3)
        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 7))
        .accessibilityLabel("切换模式").accessibilityValue(store.workspaceMode.title)
        .accessibilityIdentifier("workspace.mode")
        .disabled(store.isStreaming)
        .help(store.isStreaming ? "请等待当前回复结束或先停止生成" : "切换模式")
    }
}
#endif
