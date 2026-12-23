// SPDX-License-Identifier: MIT

import Foundation

public enum PrivacyCategory: String, CaseIterable, Sendable {
    case credential, verificationCode, cardSecurityCode, nationalID, passport, travelPermit
    case driverLicense, bankCard, bankAccount, socialSecurity
    case email, mobile, landline, account, username, privateInfo, medicalID
    case taxID, creditCode, employeeID, studentID, memberID, customerID
    case orderID, trackingID, invoiceID, contractID, policyID, meetingID, licensePlate, vin
}

public enum PrivacySource: String, Codable, CaseIterable, Sendable {
    case draft, message, history, quote, attachmentName, attachmentText, image
    case system, bot, memory, toolArguments, toolResult, recipient, model, workspace
}

public enum PrivacyCoverage: String, Codable, Sendable {
    case checked, partial, unchecked
}

// Only this aggregate crosses the wire. Field ordinals and offsets belong to one text revision.
public struct PrivacySummary: Codable, Hashable, Sendable {
    public let version: Int
    public let coverage: PrivacyCoverage
    public let count: Int
    public let categories: [String: Int]
    public let sources: [PrivacySource]
    public let unchecked: Int

    fileprivate init(_ coverage: PrivacyCoverage, count: Int, categories: [String: Int],
                     sources: [PrivacySource], unchecked: Int) {
        self.version = PrivacyDetector.version
        self.coverage = coverage
        self.count = count
        self.categories = categories
        self.sources = sources
        self.unchecked = unchecked
    }

    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        let version = try box.decode(Int.self, forKey: .version)
        let coverage = try box.decode(PrivacyCoverage.self, forKey: .coverage)
        let count = try box.decode(Int.self, forKey: .count)
        let categories = try box.decode([String: Int].self, forKey: .categories)
        let sources = try box.decode([PrivacySource].self, forKey: .sources)
        let unchecked = try box.decode(Int.self, forKey: .unchecked)
        guard version == PrivacyDetector.version, (0...Int(Int32.max)).contains(count),
              (0...Int(Int32.max)).contains(unchecked), Set(sources).count == sources.count,
              categories.allSatisfy({ PrivacyCategory(rawValue: $0.key) != nil && $0.value > 0 && $0.value <= count }),
              categories.values.reduce(0, +) >= count,
              coverage == .unchecked ? count == 0 : !sources.isEmpty,
              coverage == .checked ? unchecked == 0 : unchecked > 0 || sources.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: box, debugDescription: "Invalid privacy summary")
        }
        self.init(coverage, count: count, categories: categories, sources: sources, unchecked: unchecked)
    }

    public static func missing(_ source: PrivacySource) -> Self {
        Self(.unchecked, count: 0, categories: [:], sources: [source], unchecked: 1)
    }

    public static func combine(_ parts: [Self]) -> Self {
        var counts = [String: Int]()
        var sources = Set<PrivacySource>()
        var count = 0
        var unchecked = 0
        var anyChecked = false
        for part in parts {
            count += part.count
            unchecked += part.unchecked
            sources.formUnion(part.sources)
            for (name, value) in part.categories { counts[name, default: 0] += value }
            anyChecked = anyChecked || part.coverage != .unchecked
        }
        let coverage: PrivacyCoverage = anyChecked ? (unchecked == 0 ? .checked : .partial) : .unchecked
        return Self(coverage, count: count, categories: counts,
                    sources: sources.sorted { $0.rawValue < $1.rawValue }, unchecked: unchecked)
    }
}

public struct PrivacyHit: Hashable, Sendable {
    public let start: Int
    public let end: Int
    public let categories: [PrivacyCategory]
}

public struct PrivacyScan: Hashable, Sendable {
    public var version: Int { summary.version }
    public var coverage: PrivacyCoverage { summary.coverage }
    public let source: PrivacySource
    public let field: Int
    public let revision: Int
    public let hits: [PrivacyHit]
    public let summary: PrivacySummary

    // Use on the full field before clipping a UTF-16 prefix.
    public func prefixEnd(_ limit: Int) -> Int {
        hits.first { $0.start < limit && limit < $0.end }?.start ?? max(0, limit)
    }
}

public enum PrivacyDetector {
    public static let version = 1

    private static func fieldKey(_ key: String) -> String {
        key.lowercased().filter { $0 != "_" && $0 != "-" }
    }

    public static func isRecipient(_ key: String) -> Bool {
        ["recipient", "recipients", "to", "cc", "bcc", "contact", "attendees", "收件人", "接收方"].contains(fieldKey(key))
    }

    public static func category(forField key: String) -> PrivacyCategory? {
        switch fieldKey(key) {
        case "password", "pin", "passcode", "passwd", "pwd", "apikey", "secret", "token", "accesstoken", "refreshtoken", "privatekey", "clientsecret", "authtoken", "密码", "口令", "令牌", "密钥": .credential
        case "otp", "verificationcode", "验证码": .verificationCode
        case "cvv", "cvv2", "cvc", "cvc2", "cardsecuritycode", "银行卡安全码": .cardSecurityCode
        case "nationalid", "身份证号": .nationalID
        case "passport", "passportnumber", "护照号": .passport
        case "visanumber", "签证号", "travelpermit", "通行证号": .travelPermit
        case "驾驶执照号", "driverlicense", "驾驶证号": .driverLicense
        case "bankcard", "cardnumber", "银行卡号": .bankCard
        case "bankaccount", "银行账号", "银行账户": .bankAccount
        case "ssn", "社保卡号", "socialsecuritynumber", "社保号": .socialSecurity
        case "mobile", "mobilephone", "手机号": .mobile
        case "landline", "固定电话": .landline
        case "account", "账号": .account
        case "username", "登录名", "loginid", "用户名": .username
        case "mailingaddress", "私密内容", "隐私内容", "保密内容", "homeaddress", "streetaddress", "healthinfo", "invitelink", "家庭住址", "健康信息", "邀请链接": .privateInfo
        case "medicalrecordnumber", "medicalid", "医疗识别号": .medicalID
        case "taxid", "税号": .taxID
        case "工商注册号", "creditcode", "统一社会信用代码": .creditCode
        case "employeeid", "工号": .employeeID
        case "学籍号", "studentid", "学号": .studentID
        case "memberid", "会员号": .memberID
        case "customerid", "客户号": .customerID
        case "orderid", "订单号": .orderID
        case "trackingid", "trackingnumber", "运单号": .trackingID
        case "发票代码", "invoiceid", "发票号": .invoiceID
        case "contractid", "合同号": .contractID
        case "policyid", "保单号": .policyID
        case "meetingcode", "meetingid", "会议号": .meetingID
        case "车辆号牌", "licenseplate", "车牌号": .licensePlate
        case "vin", "车辆识别代码": .vin
        case "email", "emailaddress", "邮箱": .email
        default: nil
        }
    }

    public static func scan(_ text: String, source: PrivacySource, field: Int = 0,
                            revision: Int = 0, limit: Int? = nil, category: PrivacyCategory? = nil) -> PrivacyScan {
        let length = text.utf16.count
        let budget = min(length, max(0, limit ?? length))
        if source == .image || (budget == 0 && length > 0) {
            return PrivacyScan(source: source, field: field, revision: revision, hits: [], summary: .missing(source))
        }
        // Fold only one-to-one code units. Unicode case conversion and NFKC can move offsets.
        let folded = text.utf16.prefix(budget).map { value -> UInt16 in
            let ascii = (0xFF01...0xFF5E).contains(value) ? value - 0xFEE0 : value
            if ascii == 0x3000 { return 32 }
            return (65...90).contains(ascii) ? ascii + 32 : ascii
        }
        let input = String(decoding: folded, as: UTF16.self)
        var hits = [PrivacyHit]()
        var counts = [String: Int]()
        var matches = PrivacyRules.matches(in: input, recipient: source == .recipient)
        if let category, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            matches.append(PrivacyHit(start: 0, end: budget, categories: [category]))
        }
        for hit in matches.sorted(by: { $0.start < $1.start }) {
            if let last = hits.last, hit.start < last.end {
                let categories = Set(last.categories + hit.categories).sorted { $0.rawValue < $1.rawValue }
                hits[hits.count - 1] = PrivacyHit(start: last.start, end: max(hit.end, last.end), categories: categories)
            } else {
                hits.append(hit)
            }
        }
        for hit in hits {
            for category in hit.categories { counts[category.rawValue, default: 0] += 1 }
        }
        let partial = budget < length
        let summary = PrivacySummary(partial ? .partial : .checked, count: hits.count, categories: counts,
                                     sources: [source], unchecked: partial ? 1 : 0)
        return PrivacyScan(source: source, field: field, revision: revision, hits: hits, summary: summary)
    }
}
