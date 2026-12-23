// SPDX-License-Identifier: MIT
#if os(macOS)
import AppUI
import SwiftUI

/// Every file this conversation's coding session changed, newest state, as diffs.
struct CodingChangesSheet: View {
    let chat: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var result: NativeCodingResult?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                Text(interfaceText("本对话的全部改动")).font(.headline)
                if let files = result?.files, !files.isEmpty {
                    DiffStat(additions: files.reduce(0) { $0 + $1.additions }, deletions: files.reduce(0) { $0 + $1.deletions })
                }
                Spacer()
                Button(interfaceText("完成")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if let folder = result?.directory {
                Label(folder, systemImage: "folder").scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            if let error {
                Text(verbatim: error).foregroundStyle(Theme.textSecondary)
            } else if let result {
                if result.files.isEmpty {
                    Text(interfaceText("还没有改动任何文件。")).foregroundStyle(Theme.textSecondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Theme.Space.sm) {
                            ForEach(result.files) { file in DiffBlock(file: file) }
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .padding(20)
        .frame(width: 720, height: 560)
        .task {
            do { result = try await chat.codingChanges() }
            catch { self.error = error.localizedDescription }
        }
        .accessibilityIdentifier("coding.changes-sheet")
    }
}
#endif
