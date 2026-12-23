// SPDX-License-Identifier: MIT
import Foundation
import LLMCore

public enum ModelDisplayLabel {
    private struct Specification {
        let name, size, precision: String
    }

    private static let known: [String: Specification] = [
        "qwen36-35b": .init(name: "Qwen3.6", size: "35B", precision: "4-bit"),
        "qwen36-35b-a3b-4bit": .init(name: "Qwen3.6", size: "35B", precision: "4-bit"),
        "qwen36-35b-a3b-bf16": .init(name: "Qwen3.6", size: "35B", precision: "Full"),
        "qwen3.6-35b-a3b": .init(name: "Qwen3.6", size: "35B", precision: "2-bit"),
        "qwen3.5-0.8b-4bit": .init(name: "Qwen3.5", size: "0.8B", precision: "4-bit"),
        "qwen3.5-2b-4bit": .init(name: "Qwen3.5", size: "2B", precision: "4-bit"),
        "qwen3.8-flash-next": .init(name: "Qwen3.8 Flash-Next", size: "177B", precision: "2-bit"),
        "glm-5.3": .init(name: "GLM-5.3", size: "743B", precision: "8-bit"),
        "glm-5.3-flash": .init(name: "GLM-5.3 Flash", size: "320B", precision: "2-bit"),
        "deepseek-v4-flash": .init(name: "DeepSeek V4 Flash", size: "256B", precision: "Full"),
        "deepseek-v4-pro": .init(name: "DeepSeek V4 Pro", size: "1.6T", precision: "Full"),
        "deepseek-v4.1-flash-1017": .init(name: "DeepSeek V4.1 Flash", size: "763B", precision: "4/8-bit"),
        "deepseek-v4.1-flash-1017-2bit": .init(name: "DeepSeek V4.1 Flash", size: "763B", precision: "2-bit"),
        "muse-spark-open": .init(name: "Muse Spark Open", size: "816B", precision: "4-bit"),
    ]

    private static let sizePattern = #"(?<![A-Za-z0-9.])(?:E)?([0-9]+(?:\.[0-9]+)?[MBTmbt])(?![A-Za-z0-9])(?:[- ]A[0-9]+(?:\.[0-9]+)?B\b)?"#
    private static let precisionPattern = #"(?i)(?<![a-z0-9])(?:([1-9][0-9]?(?:\.[0-9]+)?(?:/[1-9][0-9]?)?)[- ]?bit|(?:UD[-_])?(?:IQ|Q)([1-8])(?:gud)?(?:_[a-z0-9]+)*|(BF16|FP16|FP32|F16|F32|FP8|F8|FP4|NVFP4|Full))(?![a-z0-9])"#
    private static let trailingHashPattern = #"-[0-9a-f]{8,16}$"#

    static func family(_ name: String?, id: String? = nil) -> String? {
        let catalog = LLMFamily.allCases.filter { $0 != .unknown }.map { ($0.rawValue, $0.displayName) }
        let aliases = catalog + [("glm", "GLM"), ("gpt", "GPT"), ("claude", "Claude"),
                                 ("gemini", "Gemini"), ("grok", "Grok"), ("kimi", "Kimi"),
                                 ("mixtral", "Mistral"), ("yi", "Yi")]
        for source in [id?.split(whereSeparator: { $0 == ":" || $0 == "/" }).last.map(String.init), name].compactMap({ $0 }) {
            let identifier = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let match = aliases.first(where: { prefix, _ in
                identifier.hasPrefix(prefix) && identifier.dropFirst(prefix.count).first?.isLetter != true
            }) { return match.1 }
        }
        return nil
    }

    public static func local(_ model: LLMModel, variant: LLMVariant) -> String {
        if variant.isSystemProvided { return model.displayName }
        if DeepSeek41Checkpoint.matches(variant) {
            return joined("DeepSeek V4.1 Flash", size: "763B", precision: "2-bit")
        }
        if Qwen36GGUF.matches(variant) || Qwen36FTW.matches(variant) {
            return joined("Qwen3.6", size: "35B", precision: "2-bit")
        }
        if QwenFlashCheckpoint.matches(variant), let specification = known["qwen3.8-flash-next"] {
            return joined(specification.name, size: specification.size, precision: specification.precision)
        }
        return formatted(model.displayName, id: model.id,
                         precision: quantization(variant.source.fileName ?? "")
                             ?? quantization(variant.quant.displayName)
                             ?? quantization(model.displayName)
                             ?? "Full")
    }

    static func expertDetail(_ variant: LLMVariant) -> String? {
        switch DeepSeek41Checkpoint.expertCount(for: variant) {
        case 2: return "极速（2 专家）"
        case 4: return "均衡（4 专家）"
        case 6: return "完整（6 专家）"
        default: return nil
        }
    }

    /// Select one entry for each equivalent checkpoint while retaining distinct precision and expert modes.
    /// Only available implementations can displace one that is ready to use.
    static func preferredLocalChoices(
        _ choices: [(LLMModel, LLMVariant)],
        isReady: (LLMVariant) -> Bool
    ) -> [(LLMModel, LLMVariant)] {
        var result: [(LLMModel, LLMVariant)] = []
        var indices: [String: Int] = [:]
        for (model, variant) in choices {
            let key = localChoiceKey(model, variant: variant)
            guard let index = indices[key] else {
                indices[key] = result.count
                result.append((model, variant))
                continue
            }
            let existing = result[index].1
            let ready = isReady(variant)
            let existingReady = isReady(existing)
            if (ready && !existingReady)
                || (ready == existingReady && preferredRouteRank(variant) > preferredRouteRank(existing)) {
                result[index] = (model, variant)
            }
        }
        return result
    }

    private static func localChoiceKey(_ model: LLMModel, variant: LLMVariant) -> String {
        if let experts = DeepSeek41Checkpoint.expertCount(for: variant) { return "deepseek41-phone|\(experts)" }
        if Qwen36GGUF.matches(variant) || Qwen36FTW.matches(variant) { return "qwen36-phone-2bit" }
        if QwenFlashCheckpoint.matches(variant) { return "qwen38-phone-2bit" }
        if let directory = variant.source.localDirectory?.standardizedFileURL.path {
            return "path|\(directory)|\(variant.source.fileName ?? "")|\(local(model, variant: variant))"
        }
        return "variant|" + variant.id
    }

    private static func preferredRouteRank(_ variant: LLMVariant) -> Int {
        // Build 113, same iPhone and 48-token prompt: Qwen3.6 GGUF 5.52 vs FTW 5.05,
        // Qwen3.8 FTW 1.28 vs direct GGUF 1.26 tok/s.
        if Qwen36GGUF.matches(variant) || QwenFlashCheckpoint.matchesFTW(variant) { return 1 }
        return 0
    }

    #if os(macOS)
    public static func managed(_ name: String, precision: String? = nil) -> String {
        // A publisher name or a restored label can describe a different quantization of the same model.
        let base = name
            .replacingOccurrences(of: #"\s*-\s*(参数未知|精度未知)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: precisionPattern, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n-_·="))
        let trusted = precision.flatMap { value in
            value.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_./-]{0,23}\z"#, options: .regularExpression) != nil ? value : nil
        }
        return joined(base, size: nil, precision: trusted)
    }
    #endif

    public static func formatted(_ name: String, id: String? = nil, precision: String? = nil) -> String {
        #if os(macOS)
        if id?.hasPrefix("lumi-managed:") == true { return managed(name, precision: precision) }
        #endif
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSlug = id?.split(separator: ":").last?.split(separator: "/").last.map(String.init)?.lowercased()
        let canonicalSlug = rawSlug?.replacingOccurrences(of: trailingHashPattern, with: "", options: .regularExpression)
        if let slug = canonicalSlug ?? rawSlug, let spec = known[slug] {
            return joined(spec.name, size: spec.size, precision: precision ?? spec.precision)
        }
        if let spec = known[trimmed.lowercased()] {
            return joined(spec.name, size: spec.size, precision: precision ?? spec.precision)
        }
        if trimmed.range(of: #"(?i)\Aqwen\s*3\.8[- ]flash-next(?:\s*[·=-]\s*2-bit)?\z"#, options: .regularExpression) != nil,
           let spec = known["qwen3.8-flash-next"] {
            return joined(spec.name, size: spec.size, precision: precision ?? spec.precision)
        }

        // Preserve already-clean labels (without "参数未知"/"精度未知").
        let cleanedInput = trimmed
            .replacingOccurrences(of: #"\s*-\s*参数未知"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*-\s*精度未知"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)[\s·-]+(?:FTW|GGUF|MLX)\b"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " -_·="))

        let size = extractSize(from: cleanedInput) ?? extractSize(from: id ?? "")
        let quant = precision ?? quantization(cleanedInput) ?? quantization(id ?? "")

        var base = cleanedInput
            .replacingOccurrences(of: sizePattern, with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: precisionPattern, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)\b(?:FTW|GGUF|MLX|LUMI|GSQ[-_]?RCO)\b"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[\s·_=-]{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " -_·="))
        if base.isEmpty { base = cleanedInput.isEmpty ? "未命名模型" : cleanedInput }
        return joined(base, size: size, precision: quant ?? (size == nil ? nil : "Full"))
    }

    public static func pickerLabels(_ choices: [(id: String, label: String)]) -> [String: String] {
        let normalized: [(id: String, label: String)] = choices.map { choice in
            #if os(macOS)
            if choice.id.hasPrefix("lumi-managed:") { return choice }
            #endif
            return (id: choice.id, label: formatted(choice.label, id: choice.id))
        }
        return disambiguate(normalized)
    }

    public static func hostPickerLabels(_ models: [NativeHostModel]) -> [String: String] {
        disambiguate(models.map { (id: $0.id, label: $0.selectionLabel) })
    }

    private static func disambiguate(_ normalized: [(id: String, label: String)]) -> [String: String] {
        let groups = Dictionary(grouping: normalized, by: \.label)
        var labels: [String: String] = [:]
        for group in groups.values {
            let uniqueIDs = Array(NSOrderedSet(array: group.map(\.id))) as? [String] ?? group.map(\.id)
            if uniqueIDs.count == 1, let choice = group.first {
                labels[choice.id] = choice.label
                continue
            }
            for (index, id) in uniqueIDs.enumerated() {
                labels[id] = "\(group[0].label)（#\(index + 1)）"
            }
        }
        return labels
    }

    private static func joined(_ name: String, size: String?, precision: String?) -> String {
        var title = name.isEmpty ? "未命名模型" : name
        if let size, !size.isEmpty { title += " " + size }
        if let precision, !precision.isEmpty { title += " - " + precision }
        return title
    }

    private static func extractSize(from text: String) -> String? {
        if let raw = match(sizePattern, in: text, capture: 1) {
            return raw.uppercased()
        }
        return nil
    }

    private static func quantization(_ evidence: String) -> String? {
        if let bits = match(precisionPattern, in: evidence, capture: 1) ?? match(precisionPattern, in: evidence, capture: 2) {
            return bits + "-bit"
        }
        if let tag = match(precisionPattern, in: evidence, capture: 3) {
            switch tag.uppercased() {
            case "FP8", "F8": return "8-bit"
            case "FP4", "NVFP4": return "4-bit"
            default: return "Full"
            }
        }
        return nil
    }

    private static func match(_ pattern: String, in text: String, capture: Int) -> String? {
        guard let result = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            .firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
            capture < result.numberOfRanges,
            let range = Range(result.range(at: capture), in: text) else { return nil }
        return String(text[range])
    }
}
