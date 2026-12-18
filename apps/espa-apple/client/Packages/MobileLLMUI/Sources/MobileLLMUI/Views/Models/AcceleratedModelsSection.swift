// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import SwiftUI
import AppUI

/// A model whose LUMI acceleration on Mac is built for one specific weight release (see the README's model and device
/// support matrix). The download link opens that exact release.
struct AcceleratedModel: Identifiable, Hashable {
    let id: String          // the chat model id, "lumi-managed:dapa/…"
    let name: String
    let version: String
    let download: URL

    static let mac: [AcceleratedModel] = [
        .init(id: "lumi-managed:dapa/qwen3.8-flash-next", name: "Qwen3.8 Flash-Next", version: "GSQ-RCO Q2_0 GGUF",
              download: URL(string: "https://huggingface.co/ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF/tree/main/Q2_0")!),
        .init(id: "lumi-managed:dapa/qwen36-35b-a3b-4bit", name: "Qwen3.6-35B-A3B 4-bit", version: "MLX 4-bit",
              download: URL(string: "https://huggingface.co/mlx-community/Qwen3.6-35B-A3B-4bit/tree/main")!),
        .init(id: "lumi-managed:dapa/qwen36-35b-a3b-bf16", name: "Qwen3.6-35B-A3B", version: "Official BF16",
              download: URL(string: "https://huggingface.co/Qwen/Qwen3.6-35B-A3B/tree/main")!),
        .init(id: "lumi-managed:dapa/minicpm-v-4.7-35b-a3b", name: "MiniCPM-V 4.7 35B-A3B", version: "GGUF · Q3_K LES",
              download: URL(string: "https://huggingface.co/tc-mb/MiniCPM-V-Apps-gguf/tree/main/MiniCPM-V-4.7-35B-A3B")!),
        .init(id: "lumi-managed:dapa/deepseek-v4.1-flash-1017-2bit", name: "DeepSeek V4.1 Flash-1017 2-bit",
              version: "GSQ-RCO IQ2_XXS · 2.00 bpw",
              download: URL(string: "https://huggingface.co/ISTA-DASLab/DeepSeek-V4.1-Flash-1017-GSQ-RCO-GGUF/tree/main")!),
        .init(id: "lumi-managed:dapa/deepseek-v4.1-flash-1017", name: "DeepSeek V4.1 Flash-1017",
              version: "Official FP8 · MXFP4 experts",
              download: URL(string: "https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1017/tree/main")!),
        .init(id: "lumi-managed:dapa/deepseek-v4-flash", name: "DeepSeek V4 Flash-0731", version: "Official FP4 / FP8",
              download: URL(string: "https://huggingface.co/deepseek-ai/DeepSeek-V4-Flash-0731/tree/main")!),
        .init(id: "lumi-managed:dapa/deepseek-v4-pro", name: "DeepSeek V4 Pro-0813", version: "Official MXFP8 · MXFP4 experts",
              download: URL(string: "https://huggingface.co/deepseek-ai/DeepSeek-V4-Pro-0813/tree/main")!),
        .init(id: "lumi-managed:dapa/glm-5.3", name: "GLM-5.3", version: "Official FP8",
              download: URL(string: "https://huggingface.co/zai-org/GLM-5.3/tree/main")!),
        .init(id: "lumi-managed:dapa/glm-5.3-flash", name: "GLM-5.3-Flash", version: "GGUF · IQ2_XXS / Q2_K",
              download: URL(string: "https://huggingface.co/antirez/glm-5.3-flash-gguf/blob/main/GLM-5.3-Flash-Q2.gguf")!),
    ]
}

/// The accelerated models with their weight versions: Ready when this Mac has them prepared, else a download link.
struct AcceleratedModelsSection: View {
    let readyIDs: Set<String>
    var query: String = ""

    var body: some View {
        Section {
            ForEach(AcceleratedModel.mac.filter(matches)) { model in
                HStack(spacing: Theme.Space.md) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.name)
                        Text(interfaceText("加速适配版本：") + model.version)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: Theme.Space.md)
                    if readyIDs.contains(model.id) {
                        Label(interfaceText("已就绪"), systemImage: "checkmark.circle.fill")
                            .scaledFont(.caption, weight: .semibold)
                            .foregroundStyle(.green)
                            .accessibilityIdentifier("dapa.models.accelerated.ready." + model.id)
                    } else {
                        Link(destination: model.download) {
                            Label(interfaceText("下载"), systemImage: "arrow.down.circle")
                        }
                        .buttonStyle(.bordered)
                        .help(model.download.absoluteString)
                        .accessibilityIdentifier("dapa.models.accelerated.download." + model.id)
                    }
                }
            }
        } header: {
            Text(interfaceText("LUMI 加速模型"))
        } footer: {
            Text(interfaceText("加速只适配上面列出的权重版本。下载后用“选择模型文件夹…”导入，准备完成后显示已就绪。"))
        }
    }

    private func matches(_ model: AcceleratedModel) -> Bool {
        let text = query.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || model.name.localizedCaseInsensitiveContains(text) || model.version.localizedCaseInsensitiveContains(text)
    }
}
