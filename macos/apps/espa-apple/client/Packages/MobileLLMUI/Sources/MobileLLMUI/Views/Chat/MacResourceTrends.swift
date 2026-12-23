// SPDX-License-Identifier: MIT
#if os(macOS)
import SwiftUI
import AppUI

struct MacResourceHistory {
    private(set) var samples: [NativeResourceSnapshot] = []

    mutating func append(_ sample: NativeResourceSnapshot, now: Date = .now) {
        guard sample.state == .live, let time = sample.sampledAt,
              (-1...15).contains(now.timeIntervalSince(time)) else {
            samples.removeAll()
            return
        }
        if let last = samples.last?.sampledAt {
            guard time > last else { return }
            if time.timeIntervalSince(last) > 15 { samples.removeAll() }
        }
        samples.append(sample)
        if samples.count > 12 { samples.removeFirst() }
    }

    enum Metric: String, CaseIterable {
        case cpu, gpu, memory, storage

        var title: String {
            switch self {
            case .cpu: "CPU"
            case .gpu: "GPU"
            case .memory: interfaceText("内存")
            case .storage: interfaceText("磁盘")
            }
        }

        func percentage(_ sample: NativeResourceSnapshot?) -> Double? {
            guard let sample else { return nil }
            if self == .memory {
                guard let used = sample.value("memory", unit: "GB"),
                      let total = sample.value("memoryTotal", unit: "GB"),
                      total > 0, used <= total else { return nil }
                return used / total * 100
            }
            let key = self == .storage ? "diskUsedPercent" : rawValue
            guard let value = sample.value(key, unit: "%"), value <= 100 else { return nil }
            return value
        }
    }
}

struct MacResourceTrends: View {
    let current: NativeResourceSnapshot?
    let history: MacResourceHistory

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(MacResourceHistory.Metric.allCases, id: \.self) { metric in
                let value = metric.percentage(current)
                let color: Color = metric == .memory ? .purple : Theme.accent
                HStack(spacing: 8) {
                    Text(metric.title).frame(minWidth: 36, alignment: .leading)
                    sparkline(metric).stroke(color, lineWidth: 1.6)
                        .frame(height: 16)
                        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
                    Text(value.map { String(format: "%.0f%%", $0) } ?? "—")
                        .monospacedDigit().frame(minWidth: 42, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("chat.resources." + metric.rawValue)
            }
            if MacResourceHistory.Metric.memory.percentage(current) != nil,
               let used = current?.value("memory", unit: "GB"), let total = current?.value("memoryTotal", unit: "GB") {
                Text(interfaceText("内存") + String(format: "  %.1f / %.1f GiB", used, total))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            Text(interfaceText("每 5 秒采样 · 最多保留 12 次"))
                .scaledFont(.caption2).foregroundStyle(.secondary)
        }
        .scaledFont(.caption)
    }

    private func sparkline(_ metric: MacResourceHistory.Metric) -> Trace {
        Trace(values: history.samples.map { metric.percentage($0) })
    }

    private struct Trace: Shape {
        let values: [Double?]

        func path(in rect: CGRect) -> Path {
            var path = Path()
            var connected = false
            for (index, value) in values.enumerated() {
                guard let value else {
                    connected = false
                    continue
                }
                let x = rect.minX + rect.width * CGFloat(12 - values.count + index) / 11
                let y = rect.maxY - 1 - (rect.height - 2) * CGFloat(value / 100)
                if !connected { path.move(to: CGPoint(x: max(rect.minX, x - 2), y: y)) }
                path.addLine(to: CGPoint(x: x, y: y))
                connected = true
            }
            return path
        }
    }
}
#endif
