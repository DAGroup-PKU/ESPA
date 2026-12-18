// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation
import Observation

public enum InterfaceLanguage: String, Sendable {
    case chinese = "zh-Hans"
    case english = "en"

    public var name: String {
        switch self {
        case .chinese: "中文"
        case .english: "English"
        }
    }

    public var other: Self { self == .chinese ? .english : .chinese }
}

public final class InterfaceLocalization: Observable, @unchecked Sendable {
    public static let shared = InterfaceLocalization(defaults: .standard)
    private static let preference = "dapa.interfaceLanguage"

    private static let english: [String: String] = {
        guard let url = Bundle.module.url(forResource: "English", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }()
    private static let placeholder = #/\{([1-9][0-9]*)\}/#

    private let registrar = ObservationRegistrar()
    private let defaults: UserDefaults

    init(defaults: UserDefaults) { self.defaults = defaults }

    public var language: InterfaceLanguage {
        get {
            registrar.access(self, keyPath: \.language)
            return defaults.string(forKey: Self.preference).flatMap(InterfaceLanguage.init(rawValue:)) ?? .chinese
        }
        set {
            guard language != newValue else { return }
            registrar.withMutation(of: self, keyPath: \.language) {
                defaults.set(newValue.rawValue, forKey: Self.preference)
            }
        }
    }

    public var locale: Locale {
        language == .english ? Locale(identifier: InterfaceLanguage.english.rawValue) : .current
    }

    func resolve(_ text: InterfacePhrase) -> String {
        guard language == .english, let translation = Self.english[text.key] else { return text.source }
        guard !text.values.isEmpty else { return translation }
        var result = ""
        var end = translation.startIndex
        for match in translation.matches(of: Self.placeholder) {
            guard let index = Int(match.output.1), text.values.indices.contains(index - 1) else { return text.source }
            result += translation[end..<match.range.lowerBound]
            result += text.values[index - 1]
            end = match.range.upperBound
        }
        return result + translation[end...]
    }
}

/// An explicitly localizable piece of interface text. Interpolated values retain their
/// original text and can be reordered by the translation. Pass user content directly to views.
public struct InterfacePhrase: ExpressibleByStringInterpolation, Sendable {
    public struct StringInterpolation: StringInterpolationProtocol, Sendable {
        fileprivate var key = ""
        fileprivate var source = ""
        fileprivate var values: [String] = []

        public init(literalCapacity: Int, interpolationCount: Int) {
            key.reserveCapacity(literalCapacity)
            source.reserveCapacity(literalCapacity)
            values.reserveCapacity(interpolationCount)
        }

        public mutating func appendLiteral(_ literal: String) {
            key += literal
            source += literal
        }

        public mutating func appendInterpolation<Value>(_ value: Value) {
            let text = String(describing: value)
            values.append(text)
            key += "{\(values.count)}"
            source += text
        }
    }

    fileprivate let key: String
    fileprivate let source: String
    fileprivate let values: [String]

    public init(stringLiteral value: String) {
        key = value
        source = value
        values = []
    }

    public init(stringInterpolation: StringInterpolation) {
        key = stringInterpolation.key
        source = stringInterpolation.source
        values = stringInterpolation.values
    }
}

public func interfaceText(_ phrase: InterfacePhrase) -> String {
    InterfaceLocalization.shared.resolve(phrase)
}
