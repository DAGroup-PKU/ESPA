// SPDX-License-Identifier: MIT
import AppUI
import SwiftUI

/// The composer's context ring: how full the model's context window was on the latest step. Clicking it
/// shows what filled it (system prompt, tool descriptions, conversation, tool results) and the room kept
/// for the reply.
struct ContextRing: View {
    let usage: ChatTransferRecord.ContextUsage
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            ZStack {
                Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 2.5)
                Circle()
                    .trim(from: 0, to: usage.used == 0 ? 0 : max(0.02, usage.fraction))
                    .stroke(ringColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 16, height: 16)
            .padding(4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(interfaceText("上下文已用 \(Self.percent(usage.fraction))"))
        .accessibilityLabel(interfaceText("上下文已用 \(Self.percent(usage.fraction))"))
        .accessibilityIdentifier("composer.context-ring")
        .popover(isPresented: $showing, arrowEdge: Self.arrowEdge) {
            ContextBreakdown(usage: usage).padding(16).frame(width: 300)
                #if os(iOS)
                // A real popover beside the ring on iPhone too, not a full-screen sheet around a 300-pt card.
                .presentationCompactAdaptation(.popover)
                #endif
        }
    }

    private var ringColor: Color {
        usage.fraction >= 0.9 ? .red : usage.fraction >= 0.75 ? .orange : .accentColor
    }

    /// The ring sits at the top of the Mac's composer but on the bottom model row on iPhone: open toward the room.
    #if os(iOS)
    private static let arrowEdge: Edge = .bottom
    #else
    private static let arrowEdge: Edge = .top
    #endif

    static func percent(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }

    static func tokens(_ value: Int) -> String {
        value >= 1000 ? String(format: "%.1fK", Double(value) / 1000) : "\(value)"
    }
}

struct ContextBreakdown: View {
    let usage: ChatTransferRecord.ContextUsage

    private struct Row: Identifiable {
        let id: String
        let label: String
        let tokens: Int
        let color: Color
    }

    private var rows: [Row] {
        usage.parts.enumerated().map { index, part in
            Row(id: part.key, label: Self.label(part.key), tokens: part.tokens, color: Self.color(part.key, index))
        }
    }

    private var reserve: Int { min(max(0, usage.reserve ?? 0), max(0, usage.limit - usage.used)) }
    private var free: Int { max(0, usage.limit - usage.used - reserve) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(interfaceText("上下文")).scaledFont(.headline)
            HStack {
                Text(interfaceText("已用 \(ContextRing.percent(usage.fraction))")).scaledFont(.title3, weight: .semibold)
                Spacer()
                Text("\(ContextRing.tokens(usage.used)) / \(ContextRing.tokens(usage.limit))")
                    .scaledFont(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            bar
            VStack(spacing: 6) {
                ForEach(rows) { row in
                    line(row.label, row.tokens, row.color, unmeasured: row.id == ChatTransferRecord.ContextUsage.unmeasuredKey)
                }
            }
            Divider()
            VStack(spacing: 6) {
                if reserve > 0 { line(interfaceText("预留给回复"), reserve, Color.secondary.opacity(0.45)) }
                line(interfaceText("剩余空间"), free, Color.secondary.opacity(0.15))
            }
            Text(usage.estimated ? Self.estimatedNote
                                 : interfaceText("按模型本次实际处理的 token 数统计，最近一步。"))
                .scaledFont(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let count = usage.compactedMessages, count > 0 {
                Label(interfaceText("已自动整理历史消息") + " · \(count)", systemImage: "text.alignleft")
                    .scaledFont(.caption).foregroundStyle(.secondary)
            }
        }
    }

    #if os(iOS)
    // iPhone estimates count characters (TokenEstimate) until the model reports its real input.
    private static var estimatedNote: String { interfaceText("按字数估算；模型处理后显示实际 token 数。") }
    #else
    private static var estimatedNote: String { interfaceText("按发送的字节数估算（约 3 字节 / token）。") }
    #endif

    private var bar: some View {
        GeometryReader { proxy in
            HStack(spacing: 1.5) {
                ForEach(rows) { row in
                    Capsule().fill(row.color).frame(width: width(row.tokens, proxy.size.width))
                }
                if reserve > 0 { Capsule().fill(Color.secondary.opacity(0.45)).frame(width: width(reserve, proxy.size.width)) }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Capsule().fill(Color.secondary.opacity(0.15)))
        }
        .frame(height: 6)
    }

    private func width(_ tokens: Int, _ total: CGFloat) -> CGFloat {
        guard usage.limit > 0, tokens > 0 else { return 0 }
        return max(3, total * CGFloat(tokens) / CGFloat(usage.limit))
    }

    private func line(_ label: String, _ tokens: Int, _ color: Color, unmeasured: Bool = false) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
            Text(label).scaledFont(.callout)
            Spacer()
            Text(unmeasured ? "—" : ContextRing.tokens(tokens)).scaledFont(.callout).monospacedDigit()
            Text(unmeasured ? "" : ContextRing.percent(usage.limit > 0 ? Double(tokens) / Double(usage.limit) : 0))
                .scaledFont(.callout).foregroundStyle(.secondary).monospacedDigit()
                .frame(width: 44, alignment: .trailing)
        }
    }

    static func label(_ key: String) -> String {
        switch key {
        case "system": interfaceText("系统提示")
        case "tools": interfaceText("工具说明")
        case "messages": interfaceText("对话消息")
        case "toolResults": interfaceText("工具结果")
        case "input": interfaceText("输入（系统提示、工具与对话）")
        case ChatTransferRecord.ContextUsage.unmeasuredKey: interfaceText("Mac 的系统提示与工具说明（首次回复后测量）")
        default: key
        }
    }

    static func color(_ key: String, _ index: Int) -> Color {
        switch key {
        case "system": .orange
        case "tools": .teal
        case "messages", "input": .blue
        case "toolResults": .purple
        case ChatTransferRecord.ContextUsage.unmeasuredKey: Color.secondary.opacity(0.3)
        default: [Color.pink, .green, .yellow, .indigo][index % 4]
        }
    }
}
