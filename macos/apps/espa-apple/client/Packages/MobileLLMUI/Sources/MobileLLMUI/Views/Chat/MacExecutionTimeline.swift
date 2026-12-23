// SPDX-License-Identifier: MIT
#if os(macOS)
import SwiftUI
import AppUI
import LLMCore

struct MacExecutionTimeline: View {
    let record: ChatTransferRecord
    var compactChat = false
    var chatStats: Stats? = nil

    private var chatLabel: String {
        let completed = record.steps.filter { $0.status == "done" && $0.webProgress != nil }
        let reads = completed.filter { $0.name == "web_fetch" }.count
        let searches = completed.filter { $0.name == "web_search" }.count
        if record.isActive {
            switch record.webAnswerPhase {
            case "verify": return interfaceText("正在核对资料")
            case "compose", "revise": return interfaceText("正在整理回答")
            case "analyze": return interfaceText("正在综合分析")
            default: break
            }
            if record.steps.contains(where: { $0.webProgress != nil }) {
                return interfaceText(reads > 0 ? "正在阅读网页" : "正在搜索网页")
            }
            return record.state.title
        }
        guard record.state == .completed else { return record.state.title }
        return [
            searches > 0 ? interfaceText("搜索次数") + " \(searches)" : nil,
            reads > 0 ? interfaceText("网页读取次数") + " \(reads)" : nil,
        ].compactMap { $0 }.joined(separator: " · ")
    }
    @State private var expanded = false

    struct Event: Identifiable {
        let id: String
        let at: Date
        let label: String
        var step: ChatTransferRecord.Step?
    }

    static func events(_ record: ChatTransferRecord) -> [Event] {
        var rows = [Event(id: "start", at: record.startedAt, label: interfaceText("开始请求"))]
        if let time = record.firstOutputAt {
            rows.append(Event(id: "output", at: time, label: interfaceText("首次输出")))
        }
        for step in record.steps {
            let label = ChatTransferRecord.Step.stepName(step.name) + " · " + step.statusLabel
            rows.append(Event(id: step.id.uuidString, at: step.at, label: label, step: step))
        }
        if !record.isActive {
            rows.append(Event(id: "end", at: record.updatedAt, label: record.state.title))
        }
        return rows.sorted { $0.at < $1.at }
    }

    private var usage: ChatTransferRecord.RunUsage? {
        guard let usage = record.runUsage, usage.isValid else { return nil }
        return usage
    }

    private var color: Color {
        switch record.state {
        case .completed: .green
        case .failed: .red
        case .cancelled, .interrupted: .orange
        default: Theme.accent
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").frame(width: 10)
                    if compactChat && !expanded {
                        Text(chatLabel.isEmpty ? interfaceText("执行详情") : chatLabel).fontWeight(.medium)
                    } else {
                        Text(interfaceText("执行时间线")).fontWeight(.medium)
                        Circle().fill(color).frame(width: 6, height: 6)
                        Text(record.state.title)
                        if !record.isActive, record.updatedAt >= record.startedAt {
                            Text(String(format: "%.1f s", record.updatedAt.timeIntervalSince(record.startedAt)))
                        }
                        if !record.steps.isEmpty {
                            Label(String(record.steps.count), systemImage: "list.bullet")
                        }
                        if let usage { Text("\(usage.output) tok") }
                    }
                }
                .padding(.vertical, 4).contentShape(Rectangle())
                .accessibilityElement(children: .combine)
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? interfaceText("已展开") : interfaceText("已折叠"))
            .accessibilityIdentifier("espa.timeline.toggle")
            if expanded {
                if compactChat, let chatStats {
                    Text(Format.statsFooter(chatStats, modelName: record.model ?? "Model"))
                        .accessibilityIdentifier("assistant.stats")
                }
                if let model = record.modelDisplayLabel ?? record.model {
                    Label(model, systemImage: "cpu").lineLimit(2)
                }
                ForEach(Self.events(record)) { event in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(event.at.formatted(date: .omitted, time: .standard))
                        Image(systemName: event.step == nil ? "circle.fill" : "wrench.and.screwdriver")
                            .font(.caption2).foregroundStyle(Theme.accent).frame(width: 12)
                        VStack(alignment: .leading) {
                            Text(event.label)
                            if let step = event.step, !step.isCodingStep { WebStepDetails(step: step) }
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                if let usage {
                    HStack {
                        if let input = usage.input { Text(interfaceText("输入") + " \(input)") }
                        Text(interfaceText("输出") + " \(usage.output)")
                        if let cached = usage.cacheRead { Text(interfaceText("缓存读取") + " \(cached)") }
                        Text("tokens")
                    }.foregroundStyle(.secondary)
                }
            }
        }
        .scaledFont(.caption).monospacedDigit()
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9))
    }
}
#endif
