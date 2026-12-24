// SPDX-License-Identifier: MIT
#if os(macOS)
import SwiftUI
import AppUI
import AppRuntime

struct MacEngineBudgetView: View {
    @AppStorage("lumiRAMPercent") private var percent = 65
    @State private var reading: EngineMemoryReading?
    @State private var saveError: String?

    private func size(_ bytes: UInt64) -> String {
        String(format: "%.2f GiB", Double(bytes) / 1_073_741_824)
    }

    var body: some View {
        let total = ProcessInfo.processInfo.physicalMemory
        let target = total * UInt64(min(80, max(25, percent))) / 100
        Section(interfaceText("本机 LUMI 推理配置")) {
            VStack(alignment: .leading, spacing: 9) {
                LabeledContent(interfaceText("物理内存"), value: size(total))
                LabeledContent(interfaceText("引擎预算上限 · \(percent)%"), value: size(target))
                Slider(value: Binding(get: { Double(percent) }, set: { percent = Int($0.rounded()) }),
                       in: 25...80, step: 1) { Text(interfaceText("引擎预算比例")) }
                    .accessibilityIdentifier("dapa.models.budget.percent")
                HStack { Text("25%"); Spacer(); Text("80%") }.scaledFont(.caption).foregroundStyle(.secondary)
                Text(interfaceText("本机推理进程共用此额度。可用内存减少时，引擎会降低实际预算。"))
                    .scaledFont(.caption).foregroundStyle(.secondary)
                if let saveError { Text(saveError).foregroundStyle(.red) }
                if let row = reading {
                    LabeledContent(interfaceText("当前有效预算"), value: size(row.effective(percent)))
                    LabeledContent(interfaceText("本机推理进程合计"), value: size(row.used))
                    let effective = row.effective(percent)
                    ProgressView(value: min(1, Double(row.used) / Double(max(1, effective))))
                    LabeledContent(row.used > effective ? interfaceText("超过当前预算") : interfaceText("可继续分配"),
                        value: size(row.used > effective ? row.used - effective : row.remaining(percent)))
                    if effective < row.target(percent) {
                        Text(interfaceText("当前预算受系统可用内存限制。"))
                            .scaledFont(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text(interfaceText("等待本机推理服务的内存采样…")).scaledFont(.caption)
                }
            }
        }
        .onChange(of: percent, initial: true) { _, value in
            do { try MemoryProbe.syncEnginePercent(value); saveError = nil }
            catch { saveError = interfaceText("无法保存引擎预算：") + error.localizedDescription }
        }
        .task {
            while !Task.isCancelled {
                reading = MemoryProbe.engineReading()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}
#endif
