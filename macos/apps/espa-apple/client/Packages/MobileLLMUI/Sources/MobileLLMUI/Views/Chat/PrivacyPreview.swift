// SPDX-License-Identifier: MIT

import AgentContracts
import AppUI
import SwiftUI

extension PrivacyCategory {
    var displayName: String {
        switch self {
        case .credential: interfaceText("密码、密钥或令牌")
        case .verificationCode: interfaceText("验证码")
        case .cardSecurityCode: interfaceText("银行卡安全码")
        case .nationalID: interfaceText("身份证号")
        case .passport: interfaceText("护照号")
        case .travelPermit: interfaceText("通行证号")
        case .driverLicense: interfaceText("驾驶证号")
        case .bankCard: interfaceText("银行卡号")
        case .bankAccount: interfaceText("银行账户号")
        case .socialSecurity: interfaceText("社保号")
        case .email: interfaceText("邮箱")
        case .mobile: interfaceText("手机号")
        case .landline: interfaceText("固定电话")
        case .account: interfaceText("账号")
        case .username: interfaceText("用户名")
        case .privateInfo: interfaceText("私密字段或链接")
        case .medicalID: interfaceText("医疗识别号")
        case .taxID: interfaceText("税号")
        case .creditCode: interfaceText("统一社会信用代码")
        case .employeeID: interfaceText("工号")
        case .studentID: interfaceText("学号")
        case .memberID: interfaceText("会员号")
        case .customerID: interfaceText("客户号")
        case .orderID: interfaceText("订单号")
        case .trackingID: interfaceText("运单号")
        case .invoiceID: interfaceText("发票号")
        case .contractID: interfaceText("合同号")
        case .policyID: interfaceText("保单号")
        case .meetingID: interfaceText("会议号")
        case .licensePlate: interfaceText("车牌号")
        case .vin: interfaceText("车辆识别代码")
        }
    }
}

extension PrivacySource {
    var scopeLabel: String {
        switch self {
        case .draft: interfaceText("草稿")
        case .message: interfaceText("当前消息")
        case .history: interfaceText("历史消息")
        case .quote: interfaceText("引用")
        case .attachmentName: interfaceText("附件名")
        case .attachmentText: interfaceText("附件正文")
        case .image: interfaceText("图片（未检查）")
        case .system: interfaceText("系统指令")
        case .bot: interfaceText("Bot 指令")
        case .memory: interfaceText("记忆")
        case .toolArguments: interfaceText("工具参数")
        case .toolResult: interfaceText("工具结果")
        case .recipient: interfaceText("收件人")
        case .model: interfaceText("模型请求")
        case .workspace: interfaceText("工作区")
        }
    }
}

public struct MaskingReceiptLabel: View {
    private let receipt: PrivacyMaskingSummary?

    public init(_ receipt: PrivacyMaskingSummary?) { self.receipt = receipt }

    static func description(_ receipt: PrivacyMaskingSummary?) -> String {
        guard let receipt, receipt.destination != .monitor else { return interfaceText("处理情况未确认") }
        let model = receipt.destination == .cloud ? interfaceText("云模型") : interfaceText("本机模型")
        return model + " · " + interfaceText("已移除 \(receipt.removed) 处，已替换 \(receipt.replaced) 处")
    }

    public var body: some View {
        Text(verbatim: Self.description(receipt))
            .scaledFont(.caption2)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("chat.transfer.masking")
    }
}

public struct PrivacySummaryLabel: View {
    let summary: PrivacySummary?

    public init(_ summary: PrivacySummary?) { self.summary = summary }

    static func description(_ summary: PrivacySummary?) -> String {
        guard let summary else { return interfaceText("未记录") }
        guard summary.coverage != .unchecked else { return interfaceText("未检查") }
        let detail: String
        if summary.count > 0 {
            let categories = PrivacyCategory.allCases.compactMap { category -> String? in
                guard let count = summary.categories[category.rawValue] else { return nil }
                return interfaceText("\(category.displayName) \(count) 处")
            }
            detail = interfaceText("发现敏感信息 \(summary.count) 处") + " · " + categories.joined(separator: interfaceText("、"))
        } else {
            detail = summary.coverage == .partial ? interfaceText("已检查的部分未发现命中") : interfaceText("已检查，未发现命中")
        }
        guard summary.coverage == .partial else { return detail }
        return detail + " · " + interfaceText("部分未检查（\(summary.unchecked) 项）")
    }

    public var body: some View {
        let found = (summary?.count ?? 0) > 0
        Text(verbatim: Self.description(summary))
            .scaledFont(.caption, weight: found ? .semibold : .regular)
            .foregroundStyle(found ? Theme.danger : Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("chat.privacy.advisory")
    }
}

// Swift String equality folds canonical equivalents, which need not have identical UTF-16 offsets.
struct PrivacyPreviewInput: Equatable, Sendable {
    struct Field: Equatable, Sendable {
        let source: PrivacySource
        let text: String
        var documentID: UUID?

        static func == (lhs: Field, rhs: Field) -> Bool {
            lhs.source == rhs.source && lhs.documentID == rhs.documentID && lhs.text.utf8.elementsEqual(rhs.text.utf8)
        }
    }

    let fields: [Field]
    let missing: [PrivacySource]
    let owner: ChatAttachmentTarget?

    init(_ fields: [(PrivacySource, String)], missing: [PrivacySource] = [], owner: ChatAttachmentTarget? = nil) {
        self.fields = fields.map { Field(source: $0.0, text: $0.1) }
        self.missing = missing
        self.owner = owner
    }

    init(draft: String, quote: String?, documents: [ChatDocument], images: Int, owner: ChatAttachmentTarget) {
        var fields = [Field(source: .draft, text: draft)]
        if let quote { fields.append(Field(source: .quote, text: quote)) }
        var missing: [PrivacySource] = Array(repeating: .image, count: images)
        for document in documents {
            fields.append(Field(source: .attachmentName, text: document.name, documentID: document.id))
            fields.append(Field(source: .attachmentText, text: document.text, documentID: document.id))
            missing.append(contentsOf: repeatElement(.attachmentText, count: document.uncheckedTextCount))
        }
        self.owner = owner
        self.fields = fields
        self.missing = missing
    }

    static let byteLimit = 256 * 1024

    static func scan(_ text: String, source: PrivacySource, field: Int = 0, budget: Int = byteLimit) -> PrivacyScan {
        var limit: Int?
        if text.utf8.count > budget {
            var end = text.utf8.index(text.startIndex, offsetBy: budget)
            while end.samePosition(in: text.unicodeScalars) == nil { text.utf8.formIndex(before: &end) }
            limit = end.utf16Offset(in: text)
        }
        return PrivacyDetector.scan(text, source: source, field: field, limit: limit)
    }

    func inspect() -> PrivacyPreview {
        var remaining = Self.byteLimit
        var scans: [PrivacyScan] = []
        for (index, field) in fields.enumerated() where !field.text.isEmpty {
            scans.append(Self.scan(field.text, source: field.source, field: index, budget: remaining))
            remaining = max(0, remaining - field.text.utf8.count)
        }
        return PrivacyPreview(input: self, scans: scans, summary: .combine(scans.map(\.summary) + missing.map(PrivacySummary.missing)))
    }

    func debounced() async -> PrivacyPreview? {
        do { try await Task.sleep(for: .milliseconds(140)) } catch { return nil }
        let preview = await Task.detached(priority: .userInitiated) { inspect() }.value
        return Task.isCancelled ? nil : preview
    }
}

struct PrivacyPreview: Sendable {
    let input: PrivacyPreviewInput
    let scans: [PrivacyScan]
    let summary: PrivacySummary

    var needsNotice: Bool { summary.count > 0 || summary.unchecked > 0 }

    func transmissionPreview(to destination: PrivacyDestination) -> String {
        var masker = PrivacyMasker(destination: destination)
        return scans.map { scan in
            guard scan.coverage == .checked else { return interfaceText("未检查") }
            let value = masker.mask(input.fields[scan.field].text, source: scan.source)
            return scan.source.scopeLabel + " · " + value
        }.joined(separator: "\n")
    }

    func expectedChanges(to destination: PrivacyDestination) -> String {
        let removed = scans.flatMap(\.hits).filter { $0.categories.contains(where: \.isHighSensitivity) }.count
        let replaced = destination == .cloud ? summary.count - removed : 0
        return interfaceText("预计移除 \(removed) 处，替换 \(replaced) 处")
    }

    @ViewBuilder
    var notice: some View {
        if needsNotice {
            VStack(alignment: .leading, spacing: 2) {
                PrivacySummaryLabel(summary)
                let images = input.missing.filter { $0 == .image }.count
                if images > 0 { Text(interfaceText("\(images) 张图片未检查")) }
                if input.missing.contains(.attachmentText) {
                    Text(interfaceText("无可读文字的附件或页面未检查"))
                }
                if scans.contains(where: { $0.coverage != .checked }) {
                    Text(interfaceText("部分文本超出检查范围。"))
                }
            }
            .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct DraftTransmissionNotice: View {
    let cloud: String?
    let needsUpgrade: Bool
    let inspection: PrivacyPreview?
    let locate: (PrivacyPreview) -> Void
    @State var expanded = false

    var body: some View {
        let destination: PrivacyDestination = cloud == nil ? .local : .cloud
        return VStack(alignment: .leading, spacing: 4) {
            if needsUpgrade {
                Text(interfaceText("请更新 Mac 服务以保护隐私。")).scaledFont(.caption).foregroundStyle(Theme.danger)
            }
            if let cloud {
                Label(cloud, systemImage: "cloud").scaledFont(.caption)
                    .accessibilityIdentifier("composer.privacy.destination")
            }
            if let inspection, inspection.needsNotice || (cloud != nil && !inspection.scans.isEmpty) {
                HStack(alignment: .firstTextBaseline) {
                    inspection.notice
                    if inspection.summary.count > 0 {
                        Button { locate(inspection) } label: {
                            Label(interfaceText("定位"), systemImage: "scope").scaledFont(.caption)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("composer.privacy.locate")
                    }
                }
                DisclosureGroup(isExpanded: $expanded) {
                    Text(interfaceText("仅预览当前草稿。发送时会重新检查选入的历史和工具结果。"))
                        .foregroundStyle(.secondary)
                    ScrollView {
                        Text(verbatim: inspection.transmissionPreview(to: destination))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("composer.privacy.transmission")
                    }.frame(maxHeight: 128)
                } label: {
                    let target = cloud == nil ? interfaceText("本机模型") : interfaceText("云模型")
                    Text(verbatim: target + " · " + inspection.expectedChanges(to: destination))
                        #if os(macOS)
                        .contentShape(Rectangle())
                        .onTapGesture { expanded.toggle() }
                        #endif
                }
                .scaledFont(.caption)
                .accessibilityIdentifier("composer.privacy.preview")
            }
        }
    }
}

public enum BusinessFieldReview {
    public static func needsEditing(_ fields: [(PrivacySource, String)]) -> Bool {
        fields.contains { !PrivacyMasker.isBusinessText($0.1, source: $0.0) }
    }

    public static var warning: String {
        interfaceText("请移除高敏信息和占位符后重新核对。登录请使用账户界面。")
    }
}

public struct ChatDraftPrivacyAdvisory: View {
    private let input: PrivacyPreviewInput
    @State private var preview: PrivacyPreview?

    public init(text: [String], uninspectedAttachments: Bool = false) {
        self.init(fields: text.map { (.draft, $0) }, missing: uninspectedAttachments ? [.attachmentText] : [])
    }

    public init(fields: [(PrivacySource, String)], missing: [PrivacySource] = []) {
        self.input = PrivacyPreviewInput(fields, missing: missing)
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let preview, preview.input == input { preview.notice }
        }
        .task(id: input) {
            preview = nil
            if let current = await input.debounced(), !Task.isCancelled { preview = current }
        }
    }
}
