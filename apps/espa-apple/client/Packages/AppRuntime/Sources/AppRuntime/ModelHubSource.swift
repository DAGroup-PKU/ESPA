// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation

/// Shared source policy for catalog metadata and model artifacts. Identity remains repo/revision/file.
public enum ModelHubSource: String, CaseIterable, Sendable {
    case mirror = "hf-mirror.com"
    case official = "huggingface.co"
    public static let preferenceKey = "dapa.modelHubSource"
    public static var selected: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: preferenceKey) ?? "") ?? .mirror
    }
    public var label: String { self == .mirror ? "HF Mirror" : "Hugging Face 官方" }
}
