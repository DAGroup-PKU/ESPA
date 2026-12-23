// SPDX-License-Identifier: MIT
import AppUI
import SwiftUI

struct WebStepDetails: View {
    let step: ChatTransferRecord.Step

    var body: some View {
        if let progress = step.webProgress {
            if let detail = step.detail, !detail.isEmpty { Text(verbatim: detail) }
            Text(verbatim: progress.summary)
        }
    }
}

/// The coding steps of one assistant turn: command cards with live output, file edits as diffs, reads and
/// searches as compact rows, and the turn's file changes with "undo". Plain (non-coding) steps keep the
/// simple name/status row.
struct CodingActivityView: View {
    let record: ChatTransferRecord
    /// Undo this turn's file changes; nil when undo is not available here (e.g. a paired phone).
    var revert: (() async throws -> [String])?

    @State private var reverting = false
    @State private var confirmRevert = false
    @State private var revertError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            ForEach(record.steps) { step in
                if step.isCodingStep {
                    CodingStepCard(step: step)
                } else {
                    plainRow(step)
                }
            }
            if let changes = record.codeChanges, !changes.files.isEmpty {
                changesCard(changes)
            }
        }
        .accessibilityIdentifier("chat.coding-activity")
    }

    @ViewBuilder private func plainRow(_ step: ChatTransferRecord.Step) -> some View {
        Label(ChatTransferRecord.Step.stepName(step.name) + " · " + step.statusLabel,
              systemImage: "wrench.and.screwdriver")
            .scaledFont(.caption)
            .foregroundStyle(Theme.textSecondary)
        if step.webProgress != nil {
            WebStepDetails(step: step)
                .scaledFont(.caption)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private func changesCard(_ changes: ChatTransferRecord.CodeChanges) -> some View {
        let added = changes.files.reduce(0) { $0 + $1.additions }
        let removed = changes.files.reduce(0) { $0 + $1.deletions }
        return VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.xs) {
                Image(systemName: changes.reverted == true ? "arrow.uturn.backward.circle" : "doc.on.doc")
                    .foregroundStyle(changes.reverted == true ? Theme.textTertiary : Theme.accent)
                Text(changes.reverted == true
                     ? interfaceText("已撤销本轮对 \(changes.files.count) 个文件的改动")
                     : interfaceText("本轮改动了 \(changes.files.count) 个文件"))
                    .scaledFont(.caption, weight: .semibold)
                    .foregroundStyle(Theme.textPrimary)
                if changes.reverted != true { DiffStat(additions: added, deletions: removed) }
                Spacer(minLength: 0)
                if let revert, changes.reverted != true, changes.turnID != nil {
                    Button {
                        confirmRevert = true
                    } label: {
                        if reverting { ProgressView().controlSize(.small) }
                        else { Label(interfaceText("撤销本轮改动"), systemImage: "arrow.uturn.backward") }
                    }
                    .buttonStyle(.borderless)
                    .scaledFont(.caption, weight: .medium)
                    .disabled(reverting)
                    .accessibilityIdentifier("chat.coding.revert")
                    .confirmationDialog(interfaceText("撤销本轮对文件的改动？"), isPresented: $confirmRevert) {
                        Button(interfaceText("撤销改动"), role: .destructive) {
                            reverting = true
                            revertError = nil
                            Task {
                                do {
                                    let kept = try await revert()
                                    if !kept.isEmpty {
                                        revertError = interfaceText("这些文件在这一轮之后被你改过，已保留原样：\(kept.joined(separator: "、"))")
                                    }
                                } catch { revertError = error.localizedDescription }
                                reverting = false
                            }
                        }
                    } message: {
                        Text(interfaceText("这一轮及之后各轮修改过的文件会恢复到这一轮开始前的内容。"))
                    }
                }
            }
            if let folder = changes.directory {
                Label(folder, systemImage: "folder")
                    .scaledFont(.caption2)
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if changes.reverted != true {
                ForEach(changes.files) { file in FileDiffDisclosure(file: file) }
            }
            if let revertError {
                Text(verbatim: revertError).scaledFont(.caption).foregroundStyle(Theme.fitAmber)
            }
        }
        .padding(Theme.Space.sm)
        .background(Theme.surface2.opacity(0.6), in: RoundedRectangle(cornerRadius: Theme.Radius.field))
        .accessibilityIdentifier("chat.coding.changes")
    }
}

/// One tool call as a card. Commands show the command and its output; edits show the diff.
struct CodingStepCard: View {
    let step: ChatTransferRecord.Step
    @State private var expanded: Bool?

    private var kind: CodingStepKind { step.kind ?? .other }
    private var isRunning: Bool { step.status == "running" }
    private var failed: Bool { ["failed", "未获授权", "未获确认"].contains(step.status) || (step.exitCode ?? 0) != 0 }
    /// Commands and edits open by default; reads and searches stay folded.
    private var isExpanded: Bool { expanded ?? (kind == .command || ((kind == .edit || kind == .write) && step.files != nil)) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Button {
                expanded = !isExpanded
            } label: {
                HStack(spacing: Theme.Space.xs) {
                    Image(systemName: icon).frame(width: 16).foregroundStyle(failed ? Theme.danger : Theme.accent)
                    Text(ChatTransferRecord.Step.stepName(step.name))
                        .scaledFont(.caption, weight: .semibold)
                        .foregroundStyle(Theme.textPrimary)
                    if let subtitle {
                        Text(verbatim: subtitle)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let files = step.files, !files.isEmpty {
                        DiffStat(additions: files.reduce(0) { $0 + $1.additions },
                                 deletions: files.reduce(0) { $0 + $1.deletions })
                    }
                    Spacer(minLength: 0)
                    statusBadge
                    if hasBody {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .scaledFont(.caption2)
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasBody)
            if isExpanded && hasBody { content }
        }
        .padding(Theme.Space.sm)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.field))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.field).strokeBorder(Theme.hairline.opacity(0.7)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.coding.step." + kind.rawValue)
    }

    private var icon: String {
        switch kind {
        case .command: "terminal"
        case .write: "doc.badge.plus"
        case .edit: "pencil.line"
        case .read: "doc.text"
        case .search: "magnifyingglass"
        case .other: "wrench.and.screwdriver"
        }
    }

    private var subtitle: String? {
        switch kind {
        case .command: (step.command ?? step.detail).map { $0.split(separator: "\n").first.map(String.init) ?? $0 }
        default: step.path ?? step.detail
        }
    }

    private var hasBody: Bool {
        switch kind {
        case .command: step.command != nil || !(step.output ?? "").isEmpty
        case .edit, .write: !(step.files ?? []).isEmpty || !(step.output ?? "").isEmpty
        default: !(step.output ?? "").isEmpty
        }
    }

    @ViewBuilder private var statusBadge: some View {
        if isRunning {
            ProgressView().controlSize(.mini)
        } else if step.status == "done" && !failed {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.fitGreen).scaledFont(.caption)
        } else if failed {
            HStack(spacing: 3) {
                Image(systemName: "xmark.circle.fill")
                if let code = step.exitCode, code != 0 { Text(verbatim: "exit \(code)") }
                else { Text(ChatTransferRecord.Step.stepStatus(step.status)) }
            }
            .scaledFont(.caption2)
            .foregroundStyle(Theme.danger)
        } else {
            Text(ChatTransferRecord.Step.stepStatus(step.status))
                .scaledFont(.caption2)
                .foregroundStyle(Theme.fitAmber)
        }
    }

    @ViewBuilder private var content: some View {
        switch kind {
        case .command:
            VStack(alignment: .leading, spacing: 0) {
                if let command = step.command {
                    Text(verbatim: "$ " + command)
                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .textSelection(.enabled)
                        .padding(.bottom, 4)
                }
                if let output = step.output, !output.isEmpty {
                    TerminalOutput(text: output)
                }
            }
        case .edit, .write:
            if let files = step.files, !files.isEmpty {
                ForEach(files) { file in DiffBlock(file: file) }
            } else if let output = step.output {
                Text(verbatim: output).scaledFont(.caption).foregroundStyle(Theme.textSecondary)
            }
        default:
            TerminalOutput(text: step.output ?? "", maxHeight: 160)
        }
    }
}

/// Monospaced, scrollable, selectable output that keeps the latest lines in view while a command runs.
struct TerminalOutput: View {
    let text: String
    var maxHeight: CGFloat = 240

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(verbatim: text)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Space.xs)
                Color.clear.frame(height: 1).id("end")
            }
            .frame(maxHeight: maxHeight)
            .fixedSize(horizontal: false, vertical: true)
            .background(Theme.surface2.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
            .onChange(of: text) { proxy.scrollTo("end", anchor: .bottom) }
        }
        .accessibilityIdentifier("chat.coding.output")
    }
}

struct DiffStat: View {
    let additions: Int
    let deletions: Int
    var body: some View {
        HStack(spacing: 4) {
            Text(verbatim: "+\(additions)").foregroundStyle(Theme.fitGreen)
            Text(verbatim: "−\(deletions)").foregroundStyle(Theme.danger)
        }
        .font(.system(.caption2, design: .monospaced).weight(.semibold))
    }
}

/// A file entry in the turn's change list; its diff opens on demand.
struct FileDiffDisclosure: View {
    let file: CodeFileChange
    @State private var open = false
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { open.toggle() } label: {
                HStack(spacing: Theme.Space.xs) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").scaledFont(.caption2)
                    Text(verbatim: statusLetter).font(.system(.caption2, design: .monospaced).weight(.bold))
                        .foregroundStyle(file.status == .deleted ? Theme.danger : Theme.accent)
                    Text(verbatim: file.path).font(.system(.caption, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    DiffStat(additions: file.additions, deletions: file.deletions)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Theme.textPrimary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open { DiffBlock(file: file, showsHeader: false) }
        }
    }
    private var statusLetter: String {
        switch file.status { case .added: "A"; case .deleted: "D"; case .modified: "M" }
    }
}

/// A unified diff with old/new line numbers, green additions and red deletions.
struct DiffBlock: View {
    let file: CodeFileChange
    var showsHeader = true
    private static let lineLimit = 400

    var body: some View {
        let lines = file.diffLines
        VStack(alignment: .leading, spacing: 0) {
            if showsHeader {
                HStack(spacing: Theme.Space.xs) {
                    Text(verbatim: file.path).font(.system(.caption, design: .monospaced).weight(.semibold))
                        .lineLimit(1).truncationMode(.middle)
                    if file.status == .added { Text(interfaceText("新文件")).scaledFont(.caption2).foregroundStyle(Theme.accent) }
                    if file.status == .deleted { Text(interfaceText("已删除")).scaledFont(.caption2).foregroundStyle(Theme.danger) }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Theme.Space.xs)
                .padding(.vertical, 4)
            }
            ScrollView([.horizontal, .vertical]) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(lines.prefix(Self.lineLimit)) { line in row(line) }
                    if lines.count > Self.lineLimit {
                        Text(interfaceText("其余 \(lines.count - Self.lineLimit) 行未显示"))
                            .scaledFont(.caption2).foregroundStyle(Theme.textTertiary).padding(4)
                    }
                }
                .textSelection(.enabled)
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
        }
        .background(Theme.surface2.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("chat.coding.diff")
    }

    private func row(_ line: DiffLine) -> some View {
        HStack(spacing: 0) {
            Text(verbatim: line.oldNumber.map(String.init) ?? "").frame(width: 36, alignment: .trailing)
            Text(verbatim: line.newNumber.map(String.init) ?? "").frame(width: 36, alignment: .trailing)
            Text(verbatim: marker(line.kind)).frame(width: 16)
            Text(verbatim: line.text.isEmpty ? " " : line.text).fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
        }
        .font(.system(.caption, design: .monospaced))
        .foregroundStyle(line.kind == .hunk || line.kind == .note ? Theme.textTertiary : Theme.textPrimary)
        .padding(.vertical, 1)
        .background(background(line.kind))
    }

    private func marker(_ kind: DiffLine.Kind) -> String {
        switch kind { case .added: "+"; case .removed: "−"; default: "" }
    }

    private func background(_ kind: DiffLine.Kind) -> Color {
        switch kind {
        case .added: Theme.fitGreen.opacity(0.16)
        case .removed: Theme.danger.opacity(0.14)
        case .hunk: Theme.accentSoft
        default: .clear
        }
    }
}
