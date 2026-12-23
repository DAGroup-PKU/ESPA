// SPDX-License-Identifier: MIT

import Foundation

public enum PrivacyDestination: String, Codable, Hashable, Sendable {
    case local, cloud, monitor
}

public struct PrivacyMaskingSummary: Codable, Hashable, Sendable {
    public let version: Int
    public let destination: PrivacyDestination
    public let removed: Int
    public let replaced: Int

    public init(destination: PrivacyDestination, removed: Int, replaced: Int) {
        self.version = 1
        self.destination = destination
        self.removed = removed
        self.replaced = replaced
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let removed = try fields.decode(Int.self, forKey: .removed)
        let replaced = try fields.decode(Int.self, forKey: .replaced)
        guard try fields.decode(Int.self, forKey: .version) == 1,
              (0...Int(Int32.max)).contains(removed), (0...Int(Int32.max)).contains(replaced)
        else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: fields, debugDescription: "Invalid masking receipt")
        }
        self.init(destination: try fields.decode(PrivacyDestination.self, forKey: .destination),
                  removed: removed, replaced: replaced)
    }
}

public extension PrivacyCategory {
    var isHighSensitivity: Bool {
        switch self {
        case .credential, .verificationCode, .cardSecurityCode, .nationalID, .passport, .travelPermit,
             .driverLicense, .bankCard, .bankAccount, .socialSecurity: true
        default: false
        }
    }

    // These tokens are part of the model input protocol, independent of the UI locale.
    fileprivate var token: String {
        switch self {
        case .credential: "凭据"
        case .verificationCode: "验证码"
        case .cardSecurityCode: "银行卡安全码"
        case .nationalID: "身份证"
        case .passport: "护照"
        case .travelPermit: "通行证"
        case .driverLicense: "驾驶证"
        case .bankCard: "银行卡号"
        case .bankAccount: "银行账户"
        case .socialSecurity: "社保号"
        case .email: "邮箱"
        case .mobile: "手机号"
        case .landline: "固定电话"
        case .account: "账号"
        case .username: "用户名"
        case .privateInfo: "私密信息"
        case .medicalID: "医疗识别号"
        case .taxID: "税号"
        case .creditCode: "统一社会信用代码"
        case .employeeID: "工号"
        case .studentID: "学号"
        case .memberID: "会员号"
        case .customerID: "客户号"
        case .orderID: "订单号"
        case .trackingID: "运单号"
        case .invoiceID: "发票号"
        case .contractID: "合同号"
        case .policyID: "保单号"
        case .meetingID: "会议号"
        case .licensePlate: "车牌号"
        case .vin: "车辆识别代码"
        }
    }
}

// Keep one value per request. No original or reverse mapping is exported or serialized.
public struct PrivacyMasker: Sendable {
    public let destination: PrivacyDestination
    private var identifiers: [PrivacyCategory: [StableDigest: Int]] = [:]
    private var removed = 0
    private var replaced = 0

    public init(destination: PrivacyDestination) { self.destination = destination }

    public var receipt: PrivacyMaskingSummary {
        PrivacyMaskingSummary(destination: destination, removed: removed, replaced: replaced)
    }

    public mutating func mask(_ text: String, source: PrivacySource, category: PrivacyCategory? = nil) -> String {
        let scan = PrivacyDetector.scan(text, source: source, category: category)
        guard scan.coverage == .checked else { return "[未检查]" }
        guard !scan.hits.isEmpty else { return text }
        let units = Array(text.utf16)
        var result = ""
        var offset = 0
        for hit in scan.hits {
            result += String(decoding: units[offset..<hit.start], as: UTF16.self)
            offset = hit.end
            if destination == .monitor {
                replaced += 1
                result += "[已隐藏]"
            } else if let high = hit.categories.first(where: \.isHighSensitivity) {
                removed += 1
                result += "[\(high.token)已移除]"
            } else if destination == .cloud, let kind = hit.categories.first {
                replaced += 1
                let value = String(decoding: units[hit.start..<hit.end], as: UTF16.self)
                let digest = StableDigest.sha256(Data(value.utf8))
                let index = identifiers[kind]?[digest] ?? ((identifiers[kind]?.count ?? 0) + 1)
                identifiers[kind, default: [:]][digest] = index
                result += "[\(kind.token)\(index)]"
            } else {
                result += String(decoding: units[hit.start..<hit.end], as: UTF16.self)
            }
        }
        result += String(decoding: units[offset...], as: UTF16.self)
        return result
    }

    private static let placeholders: NSRegularExpression = {
        let labels = PrivacyCategory.allCases.map(\.token).joined(separator: "|")
        let pattern = #"\[(?:[^\]\n]{1,32}已移除|已隐藏[^\]\n]*|未检查|(?:\#(labels)|手机|电话|私密字段|个人信息|[a-z]+)[0-9]+|密码已由 ESPA 保管，不显示)\]"#
        return try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    }()

    public static func containsPlaceholder(_ value: String) -> Bool {
        let text = value.precomposedStringWithCompatibilityMapping
        return placeholders.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    public static func isPublicText(_ value: String) -> Bool {
        permits(value, source: .toolArguments, business: false)
    }

    public static func isBusinessText(_ value: String, source: PrivacySource) -> Bool {
        permits(value, source: source, business: true)
    }

    private static func permits(_ value: String, source: PrivacySource, business: Bool) -> Bool {
        var text = value.precomposedStringWithCompatibilityMapping
        for _ in 0...4 {
            let scan = PrivacyDetector.scan(text, source: source)
            guard scan.coverage == .checked, !containsPlaceholder(text),
                  !scan.hits.contains(where: { !business || $0.categories.contains(where: \.isHighSensitivity) })
            else { return false }
            guard text.range(of: "%[a-fA-F0-9]{2}", options: .regularExpression) != nil else { return true }
            guard let decoded = text.replacingOccurrences(of: "+", with: " ").removingPercentEncoding else { return false }
            text = decoded.precomposedStringWithCompatibilityMapping
        }
        return false
    }

    private static let generated: NSRegularExpression = {
        let labels = PrivacyCategory.allCases.map(\.token).joined(separator: "|")
        return try! NSRegularExpression(pattern: #"\[(?:\#(labels))(?:已移除|[0-9]+)\]"#)
    }()

    @_spi(AgentRuntime)
    public static func markerRanges(_ value: String) -> [NSRange] {
        guard value.contains("[") else { return [] }
        return generated.matches(in: value, range: NSRange(location: 0, length: value.utf16.count)).map(\.range)
    }

    @_spi(AgentRuntime)
    public static func residualText(_ value: String) -> String {
        guard value.contains("[") else { return value }
        // A blank alone could make the label match the next word after a protected value.
        let full = NSRange(location: 0, length: value.utf16.count)
        if generated.firstMatch(in: value, range: full)?.range == full { return "" }
        return generated.stringByReplacingMatches(in: value, range: full, withTemplate: ";")
    }
}
