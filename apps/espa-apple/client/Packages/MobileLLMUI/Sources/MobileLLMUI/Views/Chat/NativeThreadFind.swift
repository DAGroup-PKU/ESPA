// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import SwiftUI
import AppUI

struct NativeFindBlockAnchor: Hashable, Sendable {
    let messageID: UUID
    let block: Int
}

struct NativeFindHit: Equatable, Sendable {
    struct Fragment: Hashable, Sendable {
        let block: Int
        var row = 0
        var column = 0
    }

    let messageID: UUID
    let fragment: Fragment?
    let range: Range<Int>

    var blockAnchor: NativeFindBlockAnchor? {
        fragment.map { NativeFindBlockAnchor(messageID: messageID, block: $0.block) }
    }
}

struct NativeThreadFindResults: Sendable {
    let ordered: [NativeFindHit]
    let byMessage: [UUID: [NativeFindHit.Fragment?: [NativeFindHit]]]

    static func find(in messages: [Message], term: String, liveMessageID: UUID?) -> Self {
        var hits: [NativeFindHit] = []
        for message in messages where message.id != liveMessageID && message.role != .system {
            if Task.isCancelled { break }
            if message.role == .user {
                hits += ranges(in: message.answer, term: term).map {
                    NativeFindHit(messageID: message.id, fragment: nil, range: $0)
                }
                continue
            }
            for block in MarkdownBlock.parse(message.answer) {
                if Task.isCancelled { break }
                for (fragment, text) in visibleText(in: block) {
                    hits += ranges(in: text, term: term).map {
                        NativeFindHit(messageID: message.id, fragment: fragment, range: $0)
                    }
                }
            }
        }
        let messages = Dictionary(grouping: hits, by: \.messageID)
        return Self(ordered: hits, byMessage: messages.mapValues { Dictionary(grouping: $0, by: \.fragment) })
    }

    /// Find over rendered text, so inline styling and link URLs do not become invisible hits.
    private static func visibleText(in block: MarkdownBlock) -> [(NativeFindHit.Fragment, String)] {
        let first = NativeFindHit.Fragment(block: block.id)
        switch block.kind {
        case .prose(let raw), .heading(_, let raw):
            return [(first, rendered(raw))]
        case .code(_, let code):
            return [(first, code)]
        case .quote(let lines):
            return [(first, rendered(lines.joined(separator: "\n")))]
        case .list(let rows):
            return rows.enumerated().map { row, item in
                (NativeFindHit.Fragment(block: block.id, row: row), rendered(item.text))
            }
        case .table(let header, let rows):
            return ([header] + rows).enumerated().flatMap { row, cells in
                cells.enumerated().map { column, value in
                    (NativeFindHit.Fragment(block: block.id, row: row, column: column), rendered(value))
                }
            }
        }
    }

    private static func rendered(_ raw: String) -> String {
        String(MarkdownInline.parsed(raw).characters)
    }

    private static func ranges(in text: String, term: String) -> [Range<Int>] {
        guard !term.isEmpty else { return [] }
        var ranges: [Range<Int>] = []
        var cursor = text.startIndex
        var offset = 0
        while cursor < text.endIndex, !Task.isCancelled,
              let match = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                     range: cursor..<text.endIndex, locale: .current), !match.isEmpty {
            let start = offset + text[cursor..<match.lowerBound].utf16.count
            offset = start + text[match].utf16.count
            ranges.append(start..<offset)
            cursor = match.upperBound
        }
        return ranges
    }
}

struct NativeFindMarks {
    let fragments: [NativeFindHit.Fragment?: [NativeFindHit]]
    let selected: NativeFindHit?

    func apply(to text: AttributedString, fragment: NativeFindHit.Fragment? = nil) -> AttributedString {
        guard let matching = fragments[fragment] else { return text }
        let visible = String(text.characters)
        var result = text
        for hit in matching {
            guard let range = Range(NSRange(location: hit.range.lowerBound, length: hit.range.count), in: visible),
                  let lower = AttributedString.Index(range.lowerBound, within: result),
                  let upper = AttributedString.Index(range.upperBound, within: result) else { continue }
            if hit == selected {
                result[lower..<upper].backgroundColor = Color.yellow.opacity(0.8)
                result[lower..<upper].foregroundColor = Color.black
            } else {
                result[lower..<upper].backgroundColor = Color.yellow.opacity(0.32)
            }
        }
        return result
    }
}

struct NativeThreadFindPresentation {
    let conversationID: UUID
    let results: NativeThreadFindResults
    let selected: NativeFindHit?
    let jumpID: UUID?

    func marks(for messageID: UUID) -> NativeFindMarks? {
        results.byMessage[messageID].map { NativeFindMarks(fragments: $0, selected: selected) }
    }
}

struct NativeChatFindBar: View {
    let conversation: Conversation
    let liveMessageID: UUID?
    let focusRequest: Int
    let onUpdate: (NativeThreadFindPresentation?) -> Void
    let onClose: () -> Void

    @FocusState private var focused: Bool
    @State private var query = ""
    @State private var searchedTerm = ""
    @State private var found = NativeThreadFindResults(ordered: [], byMessage: [:])
    @State private var index = 0

    private struct Request: Equatable {
        let term: String
        let indexEntry: ConversationIndexEntry
        let liveMessageID: UUID?
    }

    var body: some View {
        let term = NativeChatSearchResults.term(from: query)
        let request = Request(term: term, indexEntry: conversation.indexEntry, liveMessageID: liveMessageID)
        let renderedCount = term.isEmpty || searchedTerm != term ? 0 : found.ordered.count
        HStack(spacing: Theme.Space.xs) {
            TextField(interfaceText("在此聊天中查找"), text: $query)
                .textFieldStyle(.plain)
                .focused($focused)
                .frame(minWidth: 96, maxWidth: 188)
                .padding(.leading, Theme.Space.sm)
                .accessibilityIdentifier("chat.find.query")
                .submitLabel(.search)
                .onSubmit { step(1) }
                .onKeyPress(keys: [.return]) { press in
                    guard press.modifiers == .shift else { return .ignored }
                    step(-1)
                    return .handled
                }
            if !term.isEmpty {
                Text("\(renderedCount == 0 ? 0 : index + 1)/\(renderedCount)")
                    .scaledFont(.caption, monospacedDigit: true)
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityIdentifier("chat.find.count")
                    .accessibilityLabel(renderedCount == 0 ? interfaceText("暂无匹配") : interfaceText("第 \(index + 1) 项，共 \(renderedCount) 项"))
                    .fixedSize()
            }
            findButton(interfaceText("上一项"), icon: "chevron.up", id: "previous") { step(-1) }
                .disabled(renderedCount == 0)
            findButton(interfaceText("下一项"), icon: "chevron.down", id: "next") { step(1) }
                .disabled(renderedCount == 0)
            findButton(interfaceText("关闭查找"), icon: "xmark", id: "close", action: onClose)
                .keyboardShortcut(.cancelAction)
        }
        .padding(Theme.Space.xs)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.field))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.field).strokeBorder(Theme.hairline))
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        .task(id: focusRequest) { focused = true }
        .task(id: request) { await search(request) }
    }

    private func findButton(_ title: String, icon: String, id: String, action: @escaping () -> Void) -> some View {
        #if os(iOS)
        let size: CGFloat = 44
        #else
        let size: CGFloat = 38
        #endif
        return Button(title, systemImage: icon, action: action)
            .labelStyle(.iconOnly)
            .frame(width: size, height: size)
            .contentShape(Rectangle())
            .buttonStyle(.borderless)
            .accessibilityIdentifier("chat.find." + id)
            .help(title)
    }

    private func step(_ direction: Int) {
        guard !found.ordered.isEmpty, searchedTerm == NativeChatSearchResults.term(from: query) else { return }
        index = (index + direction + found.ordered.count) % found.ordered.count
        publish(jump: true)
    }

    private func search(_ request: Request) async {
        if request.term.isEmpty {
            searchedTerm = ""
            found = .init(ordered: [], byMessage: [:])
            index = 0
            onUpdate(nil)
            return
        }
        let termChanged = searchedTerm != request.term
        if termChanged { onUpdate(nil) }
        do {
            try await Task.sleep(for: .milliseconds(130))
            let messages = conversation.messages
            let work = Task.detached(priority: .userInitiated) {
                NativeThreadFindResults.find(in: messages, term: request.term, liveMessageID: request.liveMessageID)
            }
            let next = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            try Task.checkCancellation()
            guard NativeChatSearchResults.term(from: query) == request.term else { return }
            let previous = found.ordered.indices.contains(index) ? found.ordered[index] : nil
            let kept = previous.flatMap { next.ordered.firstIndex(of: $0) }
            index = termChanged ? 0 : kept ?? min(index, max(0, next.ordered.count - 1))
            searchedTerm = request.term
            found = next
            // Only query edits and the arrow controls move the viewport.
            publish(jump: termChanged)
        } catch { return }
    }

    private func publish(jump: Bool) {
        guard found.ordered.indices.contains(index) else { onUpdate(nil); return }
        onUpdate(.init(conversationID: conversation.id, results: found, selected: found.ordered[index],
                       jumpID: jump ? UUID() : nil))
    }
}
