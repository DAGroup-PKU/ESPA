// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import SwiftUI
import AppUI

struct NativeWebSearchPresentation: Identifiable {
    let id = UUID()
    let selection: NativeWebSearchSelection
    let modelLabel: String
}

struct NativeWebSearchSheet: View {
    let chat: ChatStore
    let presentation: NativeWebSearchPresentation
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var failureMessage: String?
    @State private var searchTask: Task<Void, Never>?

    private var selection: NativeWebSearchSelection { presentation.selection }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(interfaceText("搜索网页并回答")).scaledFont(.headline)
            if PhoneWebSearch.marketOverview(query) {
                Text(interfaceText("将从 Yahoo Finance 获取上证、恒生和标普 500 指数的历史收盘价，由所选模型根据来源回答。")).foregroundStyle(.secondary)
            } else { Text(interfaceText("确认后会将检索词发送给必应，无可用结果时会尝试 Mwmbl，中文检索也可使用中文维基百科。已连接的 Mac 可代为搜索。由 \(presentation.modelLabel) 根据来源回答。"))
                .foregroundStyle(.secondary) }
            TextField(interfaceText("输入检索词"), text: $query)
                .textFieldStyle(.roundedBorder)
                .disabled(searchTask != nil)
                .accessibilityIdentifier("composer.web-search.query")
            if let failureMessage {
                Text(failureMessage).foregroundStyle(.red).accessibilityIdentifier("composer.web-search.error")
            }
            HStack {
                if searchTask != nil { ProgressView(interfaceText("正在搜索网页…")) }
                Spacer()
                Button(interfaceText("取消"), role: .cancel) {
                    searchTask?.cancel()
                    dismiss()
                }
                Button(interfaceText("搜索网页并回答"), action: submit)
                    .buttonStyle(.borderedProminent)
                    .disabled(searchTask != nil || chat.webSearchSelection != selection
                              || NativeWebSearchEvidence.confirmedQuery(query) == nil)
                    .accessibilityIdentifier("composer.web-search.confirm")
            }
        }
        .padding(24)
        #if os(macOS)
        .frame(width: 460)
        #endif
        .onChange(of: chat.webSearchSelection) { _, current in
            if current != selection, chat.isStreaming == false {
                searchTask?.cancel()
                failureMessage = NativeWebSearchError.selectionChanged.errorDescription
            }
        }
        .onAppear { query = NativeWebSearchEvidence.confirmedQuery(selection.suggestedQuery) ?? "" }
        .onDisappear { searchTask?.cancel() }
    }

    private func submit() {
        guard searchTask == nil else { return }
        failureMessage = nil
        let confirmed = query
        searchTask = Task { @MainActor in
            defer { searchTask = nil }
            do {
                try await chat.searchWebAndSend(query: confirmed, selection: selection)
                dismiss()
            } catch is CancellationError {
                return
            } catch {
                failureMessage = (error as? LocalizedError)?.errorDescription
                    ?? NativeWebSearchError.unavailable.errorDescription
            }
        }
    }
}
