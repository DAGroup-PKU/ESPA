// SPDX-License-Identifier: MIT
import SwiftUI
import AgentContracts
import AppUI
import AppRuntime
import LLMCore
import Darwin

struct ChatTransferSummary: View {
    let conversation: Conversation?
    let workspace: NativeChatWorkspace
    let open: () -> Void
    @AppStorage("dapa.monitor.hideSensitive.v1") private var hideSensitive = true

    var body: some View {
        let record = primaryTransfer(in: transferEntries(in: conversation, workspace: workspace))?.record
        let route = record?.route ?? interfaceText("传输")
        let state = record.map { record in
            guard let detail = record.statusDetail,
                  !hideSensitive || TransferPreview.canDisplay(detail) else { return record.state.title }
            return detail
        } ?? interfaceText("待命")
        // Arrows mean bytes over a network (cloud model, paired device, websites), never chat on this same device.
        let network = record?.networkBytes
        let counts = [Self.trafficLabel("↑", network?.sent, incomplete: record?.websiteTraffic?.sentIncomplete == true),
                      Self.trafficLabel("↓", network?.received, incomplete: record?.websiteTraffic?.receivedIncomplete == true)]
            .compactMap { $0 }
        let activity = record?.hasNetworkToolActivity == true ? [interfaceText("工具联网")] : []
        let brief = ([route, state] + activity).joined(separator: " · ")
        Button(action: open) {
            ViewThatFits(in: .horizontal) {
                #if os(iOS)
                Label("Monitor", systemImage: "waveform.path.ecg").fixedSize()
                Image(systemName: "waveform.path.ecg")
                #else
                HStack(spacing: 5) {
                    Image(systemName: "waveform.path.ecg")
                    Text(([brief] + counts).joined(separator: " · "))
                }.fixedSize()
                Text(brief).lineLimit(1)
                #endif
            }
            .scaledFont(.caption).lineLimit(1).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(interfaceText("传输监测"))
        .accessibilityValue(([brief] + counts).joined(separator: "，"))
        .accessibilityIdentifier("chat.transfer-summary")
    }

    static func trafficLabel(_ direction: String, _ bytes: Int?, incomplete: Bool) -> String? {
        guard let bytes else { return incomplete ? direction + " " + interfaceText("未知") : nil }
        return direction + " " + (incomplete ? interfaceText("已知 ") : "") + ChatTransferRecord.bytes(bytes)
    }
}

private struct TransferEntry: Identifiable {
    let record: ChatTransferRecord
    let message: Message?
    var id: UUID { record.id }
    var isFileTransfer: Bool { record.workspaceOperation == .fileUpload || record.workspaceOperation == .fileDownload }
}

private func primaryTransfer(in entries: [TransferEntry]) -> TransferEntry? {
    entries.first(where: { $0.record.isActive }) ?? entries.first
}

@MainActor
private func transferEntries(in conversation: Conversation?, workspace: NativeChatWorkspace) -> [TransferEntry] {
    guard let conversation else { return [] }
    let recentChat = conversation.messages.reversed().lazy.compactMap { message in
        message.transfer.map { TransferEntry(record: $0, message: message) }
    }.prefix(20)
    let recentWorkspace = workspace.workspaceTaskRecords(conversationID: conversation.id)
        .map { TransferEntry(record: $0, message: nil) }
    return (Array(recentChat) + recentWorkspace).sorted { $0.record.startedAt > $1.record.startedAt }
}

struct ChatTransferDetails: View {
    #if os(macOS)
    @AppStorage("espa2.workspace.v3") private var modern = true
    #endif
    private struct WebsiteDisclosure: Hashable {
        let record: UUID
        let isUpload: Bool
    }

    let conversation: Conversation?
    let messageID: UUID?
    let usesHost: Bool
    let workspace: NativeChatWorkspace
    let composerHostModel: NativeHostModel?
    let localModelName: String?
    let close: (() -> Void)?
    let resetScope: () -> Void
    let onShowMessage: (UUID) -> Void
    @AppStorage("dapa.monitor.hideSensitive.v1") private var hideSensitive = true
    @State private var expandedRecords: Set<UUID> = []
    @State private var expandedWebsiteTransfers: Set<WebsiteDisclosure> = []

    private var usesMacResources: Bool {
        #if os(macOS)
        true
        #else
        usesHost
        #endif
    }

    // A new draft can select a live model before it has a conversation or host binding.
    private var draftModel: NativeHostModel? {
        guard usesHost, conversation?.hostWorkspaceID == nil, conversation?.botID == nil,
              conversation?.messages.isEmpty != false, let model = composerHostModel else { return nil }
        return workspace.models.first { $0.id == model.id }
    }

    private var matchesHost: Bool {
        guard workspace.online, let current = workspace.workspaceID else { return false }
        return conversation?.hostWorkspaceID == current || draftModel != nil || (!usesHost && usesMacResources)
    }

    private var resourceSource: ChatResourceMonitor.Source {
        guard usesMacResources else { return .phone }
        guard matchesHost else { return .offline }
        return workspace.supportsHostResources ? .mac : .unsupported
    }

    var body: some View {
        let entries = transferEntries(in: conversation, workspace: workspace)
        let interface = InterfaceLocalization.shared
        let language = interface.language
        let target: TransferEntry? = if let messageID {
            conversation?.messages.first { $0.id == messageID }.flatMap { message in
                message.transfer.map { TransferEntry(record: $0, message: message) }
            }
        } else { primaryTransfer(in: entries) }
        let timeline = if messageID != nil {
            target.map { [$0] } ?? []
        } else if let target {
            [target] + entries.filter { $0.id != target.id }
        } else { entries }
        VStack(spacing: 0) {
            HStack {
                Label(interfaceText("传输监测"), systemImage: "waveform.path.ecg").scaledFont(.headline)
                Spacer()
                if messageID != nil { Button(interfaceText("返回实时"), action: resetScope) }
                if let close { Button(interfaceText("关闭"), action: close).accessibilityIdentifier("chat.close-transfer") }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            HStack(spacing: 12) {
                Toggle(interfaceText("Sensitive · 隐藏敏感信息"), isOn: $hideSensitive)
                    .scaledFont(.caption)
                    .toggleStyle(.switch)
                    .accessibilityLabel(interfaceText("Sensitive · 隐藏敏感信息"))
                    .accessibilityIdentifier("chat.transfer.hide-sensitive")
                    .accessibilityHint(interfaceText("隐藏传输监测中的敏感原文"))
                Button(language.other.name) { interface.language = language.other }
                    .scaledFont(.caption)
                    .buttonStyle(.bordered)
                    .fixedSize()
                    .accessibilityLabel(interfaceText("界面语言"))
                    .accessibilityValue(language.name)
                    .accessibilityIdentifier("chat.transfer.interface-language")
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
            Text(interfaceText("开关只影响监测显示。本机聊天保留原文，已移除的工具详情无法恢复。"))
                .scaledFont(.caption2).foregroundStyle(.secondary).padding(.horizontal, 14).padding(.bottom, 8)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    statusCards(target?.record.workspaceOperation != nil
                                ? entries.first(where: { $0.record.workspaceOperation == nil }) : target)
                    if messageID == nil {
                        ChatResourceMonitor(source: resourceSource,
                            hostScope: [workspace.resourceHostID, conversation?.hostWorkspaceID ?? workspace.workspaceID],
                            loadMac: workspace.loadResources)
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Label(interfaceText("传输记录"), systemImage: "doc.text")
                            .scaledFont(.subheadline, weight: .semibold)
                            .accessibilityIdentifier("chat.transfer-history")
                        if timeline.isEmpty {
                            Text(interfaceText("暂无收发记录")).scaledFont(.caption).foregroundStyle(.secondary)
                        } else {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(timeline) { entry in
                                    timelineEntry(entry)
                                }
                            }
                        }
                    }
                }
                .padding(14)
            }
            .accessibilityIdentifier("chat.transfer-scroll")
        }
        .onChange(of: conversation?.id) { _, _ in
            expandedRecords.removeAll()
            expandedWebsiteTransfers.removeAll()
        }
        .onChange(of: messageID) { _, _ in
            expandedWebsiteTransfers.removeAll()
        }
    }

    @ViewBuilder private func statusCards(_ entry: TransferEntry?) -> some View {
        let record = entry?.record
        let selected = conversation?.hostModel ?? draftModel
        let model = entry.flatMap(modelLabel) ?? (usesHost ? selected?.displayLabel : localModelName)
            ?? interfaceText("未选择模型")
        let usesAPI = isAPIModel(entry)
        let server = usesAPI ? interfaceText("API 服务") : (usesHost ? "Mac" : interfaceText("本机"))
        let online = usesAPI || !usesHost || matchesHost
        let detail = usesAPI ? interfaceText("API 接口") : (usesHost ? (online ? interfaceText("已连接") : interfaceText("离线")) : interfaceText("本机推理"))
        #if os(macOS)
        if modern {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(server, systemImage: "server.rack").fontWeight(.semibold)
                    Spacer()
                    Text(detail).foregroundStyle(online ? Color.green : Color.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("chat.transfer.server")
                Divider()
                Label(protected(model), systemImage: "cpu")
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat.transfer.model")
                Text(record?.route ?? interfaceText("等待执行回执")).foregroundStyle(.secondary)
            }
            .scaledFont(.callout)
            .padding(12)
            .background(.quaternary.opacity(0.36), in: RoundedRectangle(cornerRadius: 10))
        } else {
            statusPair(server, online, detail, protected(model), record)
        }
        #else
        statusPair(server, online, detail, protected(model), record)
        #endif
    }

    private func statusPair(_ server: String, _ online: Bool, _ detail: String,
                            _ model: String, _ record: ChatTransferRecord?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            statusCard("Server", symbol: "server.rack", value: server, detail: detail,
                       tint: online ? .accentColor : .secondary)
                .accessibilityIdentifier("chat.transfer.server")
            statusCard("AI", symbol: "cpu", value: model,
                       detail: record?.route ?? interfaceText("等待执行回执"), tint: .accentColor)
                .accessibilityIdentifier("chat.transfer.model")
        }
    }

    private func statusCard(_ title: String, symbol: String, value: String, detail: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: symbol).foregroundStyle(tint).scaledFont(.subheadline, weight: .semibold)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).scaledFont(.caption, weight: .medium).foregroundStyle(.secondary)
                Text(value).scaledFont(.subheadline, weight: .semibold)
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail).scaledFont(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(8)
        .background(.quaternary.opacity(0.36), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

    private func progressLabel(_ entry: TransferEntry) -> String {
        protected(entry.record.statusDetail ?? entry.record.state.title)
    }

    private func isAPIModel(_ entry: TransferEntry?) -> Bool {
        if let engine = entry?.message?.generatedBy?.engine { return engine == .online }
        if let engine = entry?.record.engine { return engine == EngineKind.online.rawValue }
        guard !usesHost, entry == nil || entry?.message != nil, let conversation else { return false }
        return OnlineModelIdentity.serviceParts(fromConversationModelID: conversation.modelID) != nil
    }

    private func isOnDeviceChat(_ entry: TransferEntry) -> Bool {
        let record = entry.record
        return entry.message != nil && !isAPIModel(entry) && record.executionEnvironment == nil
            && record.executedOn == record.source && record.sentBytes == nil && record.receivedBytes == nil
    }

    private func modelLabel(_ entry: TransferEntry) -> String? {
        if let label = entry.record.modelDisplayLabel { return protected(label) }
        let actual = entry.message?.generatedBy
        guard let name = entry.record.model ?? actual?.displayName else { return nil }
        let matching = workspace.models.filter { $0.name == name }
        let modelID = entry.record.modelID ?? actual?.modelID ?? (matching.count == 1 ? matching.first?.id : nil)
        let sanitizedName = protected(name)
        return sanitizedName == name ? ModelDisplayLabel.formatted(name, id: modelID) : sanitizedName
    }

    private func protected(_ text: String, storedLimit: Int? = nil) -> String {
        TransferPreview.detail(text, hideSensitive: hideSensitive, storedLimit: storedLimit)
    }


    private func timelineEntry(_ entry: TransferEntry) -> some View {
        let record = entry.record
        let user = entry.message?.parentID.flatMap { parentID in
            conversation?.messages.first { $0.id == parentID && $0.role == .user }
        }
        let isUpload = record.workspaceOperation == .fileUpload
        let isDownload = record.workspaceOperation == .fileDownload
        let service = record.workspaceOperation?.serviceTitle
        let local = isOnDeviceChat(entry)
        let isCloud = isAPIModel(entry) || record.executedOn == .cloud
        let location = record.executionLocation(confirmedCloudModel: entry.message?.generatedBy?.engine == .online)
        let files = user?.documents?.map(\.name) ?? []
        let imageCount = user?.attachments?.count ?? 0
        let filename = entry.isFileTransfer ? workspace.taskPreview(entry.id)?.request : nil
        let request = (user?.answer ?? filename ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let response = TransferPreview.response(entry.message?.answer ?? "", state: record.state, hideSensitive: hideSensitive)
        let userBytes = transferBytes(record.sentBytes)
        let modelBytes = transferBytes(record.receivedBytes)
        let separatesWebsiteTraffic = record.websiteTraffic != nil && userBytes == nil
        let requestSize = local || separatesWebsiteTraffic || (service != nil && userBytes == nil)
            ? nil : userBytes ?? (modelBytes == nil ? interfaceText("本次无收发计量") : nil)
        let family = ModelDisplayLabel.family(record.model ?? entry.message?.generatedBy?.displayName ?? record.modelDisplayLabel,
                                              id: record.modelID ?? entry.message?.generatedBy?.modelID) ?? interfaceText("未知系列")
        let requestText = if !request.isEmpty { request }
            else if isUpload { interfaceText("工作区文件") }
            else if isDownload { interfaceText("工作区文件") }
            else if let service { interfaceText("\(service)操作") }
            else if entry.message == nil { interfaceText("工作区任务") }
            else if files.isEmpty && imageCount == 0 { interfaceText("暂无请求原文") }
            else { "" }
        // Upload/download only when bytes really cross a network: to a cloud model or between paired devices.
        // A model on this same device gets "本机" (the request never leaves it).
        let crossesNetwork = isCloud || record.crossesDevices
        let userDirection: String? = isDownload ? "下载"
            : isUpload ? "上传"
            : userBytes != nil ? (crossesNetwork ? "上传" : "本机") : nil
        let modelDirection: String? = modelBytes == nil ? nil : (crossesNetwork ? "下载" : "本机")
        // Where the event happened: the device the request came from, and where it went.
        let userAction = if isUpload || isDownload { location }
            else if isCloud { record.source.name + " → " + interfaceText("云端") }
            else if record.crossesDevices { record.route }
            else { record.source.locationTitle }
        // The request payload carries the conversation history and settings, not only the typed text.
        let payloadNote = !isUpload && !isDownload && requestSize != nil && userBytes != nil
            && entry.message != nil ? " · " + interfaceText("含上下文与设置") : ""
        return VStack(alignment: .leading, spacing: 5) {
            if entry.message != nil {
                Text(interfaceText("本机聊天原文")).scaledFont(.caption2).foregroundStyle(.secondary)
            }
            timelineRow("User", direction: userDirection,
                        action: userAction, tint: .blue, text: requestText,
                        time: user?.createdAt ?? record.startedAt,
                        size: isDownload ? modelBytes ?? "" : (requestSize.map { $0 + payloadNote } ?? ""),
                        status: isUpload || isDownload ? progressLabel(entry) : nil, files: files, imageCount: imageCount)
            websiteTraffic(record)
            if !isUpload && !isDownload {
                timelineRow(service == nil ? "Model" : "App", direction: modelDirection,
                            action: (service ?? family) + " · " + location,
                            tint: .green, text: response,
                            time: record.isActive ? record.firstOutputAt ?? record.startedAt : record.updatedAt,
                            size: modelBytes ?? "", status: progressLabel(entry))
            }
            timelineDetails(entry)
        }
        .padding(.bottom, 6)
        #if os(macOS)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(interfaceText("传输记录"))
        .accessibilityIdentifier("chat.transfer.entry")
        #endif
    }

    private func transferBytes(_ bytes: Int?) -> String? {
        bytes.flatMap { $0 < 0 ? nil : ChatTransferRecord.bytes($0) }
    }

    private func timelineRow(_ role: String, direction: String?, action: String, tint: Color, text: String, time: Date, size: String,
                             status: String?, files: [String] = [], imageCount: Int = 0) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            sensitiveNotice(in: [text] + files)
            HStack(spacing: 6) {
                Text(time.formatted(date: .numeric, time: .standard))
                    .scaledFont(.caption2, monospacedDigit: true)
                    .foregroundStyle(.secondary)
                Text(role)
                    .scaledFont(.caption, weight: .semibold)
                    .foregroundStyle(tint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(tint.opacity(0.17), in: RoundedRectangle(cornerRadius: 4))
                    .fixedSize()
                if let direction {
                    let icon = direction == "上传" ? "arrow.up.to.line"
                        : direction == "下载" ? "arrow.down.to.line"
                        : (ChatTransferRecord.Device.current == .mac ? "desktopcomputer" : "iphone")
                    let title = switch direction {
                    case "上传": interfaceText("上传")
                    case "下载": interfaceText("下载")
                    default: interfaceText("本机")
                    }
                    Label(title, systemImage: icon)
                        .scaledFont(.caption2, weight: .medium)
                        .fixedSize()
                }
                if !size.isEmpty {
                    Text(verbatim: size).scaledFont(.caption2, monospacedDigit: true).foregroundStyle(.secondary)
                }
            }
            Label {
                inlinePreview(text, prefix: action)
            } icon: {
                Image(systemName: role == "App" ? "checkmark.circle" : "text.bubble")
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(files.indices, id: \.self) { index in
                    Label {
                        inlinePreview(files[index], prefix: interfaceText("附件"))
                    } icon: {
                        Image(systemName: "doc").foregroundStyle(.blue)
                    }
                }
                if imageCount > 0 {
                    Label(interfaceText("图片 × \(imageCount)"), systemImage: "photo").foregroundStyle(.secondary)
                }
                if let status {
                    Text(verbatim: status)
                        .scaledFont(.caption2, weight: .medium)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("chat.transfer.progress-state")
                }
            }
        }
        .scaledFont(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(7)
        .background(tint.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.transfer." + role.lowercased() + "-flow")
    }

    @ViewBuilder
    private func sensitiveNotice(in texts: [String]) -> some View {
        let preview = PrivacyPreviewInput(texts.map { (.message, $0) }).inspect()
        if preview.needsNotice {
            PrivacySummaryLabel(preview.summary)
                .accessibilityIdentifier("chat.transfer.sensitive-notice")
        }
    }

    private func inlinePreview(_ text: String, prefix: String?, limit: Int = 240, storedLimit: Int? = nil) -> some View {
        var content = AttributedString()
        if let prefix {
            content = AttributedString(protected(prefix) + (text.isEmpty ? "" : "  "))
            content.foregroundColor = .secondary
        }
        content += TransferPreview.render(text, limit: limit, hideSensitive: hideSensitive, storedLimit: storedLimit)
        #if os(macOS)
        // A selection made before re-hiding must not survive in the field editor.
        return Text(content).textSelection(.enabled).id(hideSensitive)
        #else
        return Text(content)
        #endif
    }

    @ViewBuilder
    private func websiteTraffic(_ record: ChatTransferRecord) -> some View {
        if let traffic = record.websiteTraffic, !traffic.entries.isEmpty {
            if traffic.legacyUnverified == true {
                Text(interfaceText("旧版网站流量未核验，未计入合计。")).scaledFont(.caption2).foregroundStyle(.secondary)
            }
            let uploads = traffic.entries.filter { $0.kind == .request }
            let replies = traffic.entries.filter { $0.kind == .response }
            let excerpts = traffic.entries.filter { $0.kind == .excerpt }
            let uploadCount = traffic.totalUploads ?? uploads.count
            let replyCount = traffic.totalDownloads ?? replies.count
            let counts = [replies.isEmpty ? nil : interfaceText("\(replyCount) 笔下载计量"),
                          excerpts.isEmpty ? nil : interfaceText("\(excerpts.count) 条摘录")].compactMap { $0 }
            websiteDisclosure(record.id, upload: true,
                              summary: uploads.isEmpty ? interfaceText("未记录请求") : interfaceText("\(uploadCount) 次请求"), entries: uploads)
            websiteDisclosure(record.id, upload: false,
                              summary: counts.isEmpty ? (record.isActive ? interfaceText("等待网站响应") : interfaceText("未记录响应"))
                                                      : counts.joined(separator: " · "),
                              entries: excerpts + replies)
            if traffic.sentIncomplete || traffic.receivedIncomplete {
                Text(interfaceText("部分字节数未知，合计仅含已知部分。")).scaledFont(.caption2).foregroundStyle(.secondary)
            }
            if traffic.omittedEntries {
                Text(interfaceText("部分网站明细已省略")).scaledFont(.caption2).foregroundStyle(.secondary)
            }
        } else if record.hasNetworkToolActivity {
            Label(interfaceText("工具联网 · 未记录收发明细"), systemImage: "globe")
                .scaledFont(.caption).foregroundStyle(.secondary)
        }
    }

    private func websiteDisclosure(_ id: UUID, upload: Bool, summary: String,
                                   entries: [ChatTransferRecord.WebsiteTraffic.Entry]) -> some View {
        let title = upload ? interfaceText("上传到网站") : interfaceText("从网站下载")
        let tint: Color = upload ? .blue : .green
        let symbol = upload ? "arrow.up.to.line" : "arrow.down.to.line"
        let key = WebsiteDisclosure(record: id, isUpload: upload)
        return DisclosureGroup(isExpanded: Binding(
            get: { expandedWebsiteTransfers.contains(key) },
            set: { if $0 { expandedWebsiteTransfers.insert(key) } else { expandedWebsiteTransfers.remove(key) } }
        )) {
            VStack(alignment: .leading, spacing: 7) {
                if entries.isEmpty {
                    Text(verbatim: summary).foregroundStyle(.secondary)
                }
                ForEach(entries) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        sensitiveNotice(in: [entry.site, entry.title, entry.text ?? ""])
                        let site = protected(entry.site, storedLimit: entry.transferID == nil ? 120 : nil)
                        let title = entry.kind == .excerpt ? interfaceText("网页摘录") : protected(entry.title, storedLimit: 160)
                        Text(verbatim: [site, title,
                                        transferBytes(entry.bytes) ?? (entry.kind == .excerpt ? nil : interfaceText("字节数未知"))]
                            .compactMap { $0 }.joined(separator: " · "))
                            .scaledFont(.caption2, weight: .medium)
                            .foregroundStyle(.secondary)
                        if entry.kind == .excerpt {
                            inlinePreview(entry.title, prefix: nil, limit: 150, storedLimit: 140)
                                .fontWeight(.semibold)
                        }
                        if let text = entry.text {
                            let storedLimit = entry.kind == .excerpt ? 420 : entry.kind == .request ? 400 : 600
                            inlinePreview(text, prefix: nil, limit: 430, storedLimit: storedLimit)
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.top, 6)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                if !expandedWebsiteTransfers.contains(key) {
                    sensitiveNotice(in: entries.flatMap { [$0.site, $0.title, $0.text ?? ""] })
                }
                Label(title, systemImage: symbol).foregroundStyle(tint)
                Text(verbatim: summary).scaledFont(.caption2).foregroundStyle(.secondary)
            }
        }
        .scaledFont(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(7)
        .background(tint.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityIdentifier(upload ? "chat.transfer.website-upload" : "chat.transfer.website-download")
    }

    private func usageText(_ usage: ChatTransferRecord.RunUsage) -> String {
        var fields = [interfaceText("模型步骤") + " \(usage.steps)"]
        if let n = usage.input { fields.append(interfaceText("输入") + " \(n)") }
        fields.append(interfaceText("输出") + " \(usage.output)")
        if let n = usage.cacheRead { fields.append(interfaceText("缓存读取") + " \(n)") }
        if let n = usage.cacheWrite { fields.append(interfaceText("缓存写入") + " \(n)") }
        return fields.joined(separator: " · ") + " tokens"
    }

    @ViewBuilder
    private func timelineDetails(_ entry: TransferEntry) -> some View {
        let record = entry.record
        if let usage = record.runUsage, usage.isValid {
            Text(verbatim: usageText(usage))
                .scaledFont(.caption2, monospacedDigit: true)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("chat.transfer.run-usage")
        }
        if let preview = record.privacyPreview {
            HStack(alignment: .firstTextBaseline) {
                Text(interfaceText("本机预览")).scaledFont(.caption2)
                PrivacySummaryLabel(preview).accessibilityIdentifier("chat.transfer.privacy-preview")
            }
        }
        HStack(alignment: .firstTextBaseline) {
            Text(interfaceText("请求检查")).scaledFont(.caption2)
            PrivacySummaryLabel(record.privacyInspection).accessibilityIdentifier("chat.transfer.privacy-inspection")
        }
        if record.workspaceOperation == nil {
            MaskingReceiptLabel(record.masking)
        }
        if let scope = record.privacyInspection?.sources, !scope.isEmpty {
            let names = scope.map(\.scopeLabel).joined(separator: interfaceText("、"))
            Text(interfaceText("检查范围") + " · " + names)
                .scaledFont(.caption2).foregroundStyle(.secondary)
        }
        if let environment = record.executionEnvironment {
            Label(protected(environment), systemImage: "shippingbox").scaledFont(.caption).foregroundStyle(.secondary)
        }
        let hasSteps = !record.steps.isEmpty || entry.message?.toolRuns?.isEmpty == false
        if hasSteps {
            DisclosureGroup(interfaceText("工具步骤"), isExpanded: Binding(
                get: { expandedRecords.contains(entry.id) },
                set: { expanded in
                    if expanded { expandedRecords.insert(entry.id) }
                    else { expandedRecords.remove(entry.id) }
                }
            )) {
                taskSteps(entry)
            }
            .scaledFont(.caption)
        }
        showMessage(entry)
    }

    @ViewBuilder
    private func showMessage(_ entry: TransferEntry) -> some View {
        if let message = entry.message, message.hasVisibleContent {
            Button {
                close?()
                onShowMessage(message.id)
            } label: {
                Label(interfaceText("在聊天中查看"), systemImage: "bubble.left")
                    .scaledFont(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .accessibilityIdentifier("chat.transfer.show-message")
        }
    }

    @ViewBuilder
    private func taskSteps(_ entry: TransferEntry) -> some View {
        let steps = entry.record.steps
        ForEach(steps) { step in
            VStack(alignment: .leading, spacing: 2) {
                LabeledContent(protected(ChatTransferRecord.Step.stepName(step.name)),
                               value: protected(step.statusLabel))
                    .scaledFont(.caption)
                if let summary = step.privacyInspection {
                    PrivacySummaryLabel(summary).accessibilityIdentifier("chat.transfer.privacy-step")
                }
                if let masking = step.masking { MaskingReceiptLabel(masking) }
                if let progress = step.webProgress {
                    Text(verbatim: protected(progress.summary)).scaledFont(.caption2).foregroundStyle(.secondary)
                }
                if let detail = step.detail, !detail.isEmpty {
                    HStack(alignment: .top, spacing: 4) {
                        Image(systemName: step.destination == "network" ? "globe" : "magnifyingglass")
                            .scaledFont(.caption2)
                            .foregroundStyle(step.destination == "network" ? .orange : .secondary)
                        Text(protected(detail))
                            .scaledFont(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .padding(.leading, 8)
                }
            }
        }
        if steps.isEmpty, let toolRuns = entry.message?.toolRuns {
            ForEach(toolRuns) { run in
                VStack(alignment: .leading, spacing: 2) {
                    LabeledContent(protected(ChatTransferRecord.Step.stepName(run.name)),
                                   value: run.result == nil ? interfaceText("执行中") : interfaceText("已返回"))
                        .scaledFont(.caption)
                }
            }
        }
    }


}

private struct ChatResourceMonitor: View {
    enum Source: Equatable { case phone, mac, offline, unsupported }

    let source: Source
    let hostScope: [String?]
    let loadMac: (@MainActor () async throws -> NativeResourceSnapshot)?
    @Environment(\.scenePhase) private var scenePhase
    @State private var sample: NativeResourceSnapshot?
    @State private var sampleScope: [String?]?
    @State private var connectionLost = false
    @State private var missingSample = false
    #if os(macOS)
    @AppStorage("espa2.workspace.v3") private var modern = true
    @State private var history = MacResourceHistory()
    #endif

    private var usesMac: Bool { source != .phone }
    private var scope: [String?] {
        usesMac ? ["mac"] + hostScope : ["iphone"]
    }

    private var current: NativeResourceSnapshot? { sampleScope == scope ? sample : nil }

    var body: some View {
        let snapshot = current
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(deviceTitle).scaledFont(.caption, weight: .medium)
                    .accessibilityIdentifier("chat.resources.device")
                Spacer(minLength: 2)
                if !usesMac {
                    Text(interfaceText("热状态 ") + thermalLabel(snapshot?.thermal))
                        .scaledFont(.caption2).foregroundStyle(.secondary)
                }
                Text(status).scaledFont(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("chat.resources.status")
            }
            if let time = snapshot?.sampledAt, status != interfaceText("实时") {
                Text(interfaceText("上次采样 ") + time.formatted(date: .omitted, time: .shortened))
                    .scaledFont(.caption2).foregroundStyle(.secondary)
            }
            #if os(macOS)
            if modern && usesMac {
                MacResourceTrends(current: snapshot, history: sampleScope == scope ? history : .init())
            } else {
                gauges(snapshot)
            }
            #else
            gauges(snapshot)
            #endif
        }
        .task(id: PollKey(scope: scope, active: scenePhase == .active, source: source)) {
            #if os(macOS)
            if sampleScope != scope {
                sample = nil
                sampleScope = nil
            }
            #endif
            connectionLost = false
            missingSample = false
            #if os(macOS)
            if sampleScope != scope || source != .mac || scenePhase != .active { history = .init() }
            #endif
            guard scenePhase == .active, source == .phone || source == .mac else { return }
            await poll(scope: scope, source: source)
        }
    }

    private func gauges(_ snapshot: NativeResourceSnapshot?) -> some View {
        HStack(spacing: 4) {
            ResourceGauge(title: "CPU", spokenTitle: usesMac ? "CPU" : "App CPU",
                          value: snapshot?.value("cpu", unit: "%"))
                .accessibilityIdentifier("chat.resources.cpu")
            if usesMac {
                ResourceGauge(title: "GPU", spokenTitle: "GPU", value: snapshot?.value("gpu", unit: "%"))
                    .accessibilityIdentifier("chat.resources.gpu")
            }
            ResourceGauge(title: interfaceText("内存"), spokenTitle: usesMac ? interfaceText("内存") : interfaceText("App 内存额度"), value: memoryPercent(snapshot))
                .accessibilityIdentifier("chat.resources.memory")
            ResourceGauge(title: interfaceText("磁盘"), spokenTitle: usesMac ? interfaceText("磁盘用量") : interfaceText("App 所在卷"),
                          value: snapshot?.value("diskUsedPercent", unit: "%"))
                .accessibilityIdentifier("chat.resources.storage")
        }
    }

    private struct PollKey: Equatable {
        let scope: [String?]
        let active: Bool
        let source: Source
    }

    private var deviceTitle: String {
        if usesMac { return interfaceText("Mac 主机") }
        #if targetEnvironment(simulator)
        return interfaceText("iPhone 模拟器")
        #else
        return interfaceText("此 iPhone")
        #endif
    }

    private var status: String {
        if source == .offline || connectionLost { return interfaceText("离线") }
        if source == .unsupported || current?.state == .unsupported { return interfaceText("旧版服务未提供仪表") }
        guard let snapshot = current, snapshot.state != .unavailable else { return interfaceText("暂无采样") }
        let expired = snapshot.sampledAt.map { Date.now.timeIntervalSince($0) > 15 } ?? true
        return missingSample || snapshot.state == .stale || expired ? interfaceText("数据已过期") : interfaceText("实时")
    }

    private func thermalLabel(_ state: String?) -> String {
        switch state {
        case "nominal", "正常": interfaceText("正常")
        case "fair", "轻度热压力": interfaceText("轻度热压力")
        case "serious", "严重热压力": interfaceText("严重热压力")
        case "critical", "临界热压力": interfaceText("临界热压力")
        default: interfaceText("缺测")
        }
    }

    private func memoryPercent(_ snapshot: NativeResourceSnapshot?) -> Double? {
        guard let used = snapshot?.value("memory", unit: "GB"),
              let total = snapshot?.value("memoryTotal", unit: "GB"), total > 0, used <= total else { return nil }
        return 100 * used / total
    }

    @MainActor
    private func poll(scope startedScope: [String?], source: Source) async {
        var previousCPU: LocalChatResourceSampler.CPU?
        while !Task.isCancelled {
            let takingPhoneBaseline = source == .phone && previousCPU == nil
            do {
                let received: NativeResourceSnapshot
                if source == .mac {
                    guard let loadMac else {
                        if !Task.isCancelled { connectionLost = true }
                        return
                    }
                    received = try await loadMac()
                } else {
                    let previous = previousCPU
                    let (snapshot, cpu) = await Task.detached {
                        LocalChatResourceSampler.capture(previous: previous)
                    }.value
                    received = snapshot
                    previousCPU = cpu
                }
                try Task.checkCancellation()
                connectionLost = false
                #if os(macOS)
                if source == .mac { history.append(received) }
                #endif
                if received.state == .unavailable, sampleScope == startedScope, sample?.state != .unavailable {
                    missingSample = true
                } else {
                    sample = received
                    sampleScope = startedScope
                    missingSample = false
                }
            } catch {
                if Task.isCancelled { return }
                #if os(macOS)
                history = .init()
                #endif
                connectionLost = true
            }
            let delay: Duration = takingPhoneBaseline && previousCPU != nil ? .milliseconds(350) : .seconds(5)
            do { try await Task.sleep(for: delay) } catch { return }
        }
    }
}

private struct ResourceGauge: View {
    let title: String
    let spokenTitle: String
    let value: Double?

    private var percent: Double? {
        guard let value, (0...100).contains(value) else { return nil }
        return value
    }

    private var measurement: String {
        percent.map { String(format: "%.0f%%", $0) } ?? interfaceText("缺测")
    }

    var body: some View {
        VStack(spacing: 2) {
            ZStack(alignment: .bottom) {
                Arc(progress: 1).stroke(.secondary.opacity(0.2), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                if let percent, percent > 0 {
                    Arc(progress: percent / 100)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                }
                Text(measurement)
                    .scaledFont(.caption2, weight: .semibold, monospacedDigit: true)
                    .lineLimit(1).minimumScaleFactor(0.65)
                    .padding(.horizontal, 5)
            }
            .frame(width: 47, height: 25)
            Text(title).scaledFont(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenTitle)
        .accessibilityValue(measurement)
    }

    private struct Arc: Shape {
        let progress: Double

        func path(in rect: CGRect) -> Path {
            var path = Path()
            let radius = min(rect.width / 2 - 2, rect.height - 2)
            path.addArc(center: CGPoint(x: rect.midX, y: rect.maxY - 2),
                        radius: max(0, radius), startAngle: .degrees(180),
                        endAngle: .degrees(180 + 180 * progress), clockwise: false)
            return path
        }
    }
}

enum LocalChatResourceSampler {
    struct CPU: Sendable {
        let seconds: Double
        let uptime: Double
    }

    static func capture(previous: CPU?) -> (NativeResourceSnapshot, CPU?) {
        let process = ProcessInfo.processInfo
        var metrics: [NativeResourceSnapshot.Metric] = []
        var usage = rusage()
        let cpu: CPU? = if getrusage(RUSAGE_SELF, &usage) == 0 {
            CPU(seconds: Double(usage.ru_utime.tv_sec) + Double(usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000,
                uptime: process.systemUptime)
        } else { nil }
        if let cpu, let previous, cpu.uptime > previous.uptime, cpu.seconds >= previous.seconds {
            let cores = Double(max(1, process.activeProcessorCount))
            let utilization = 100 * (cpu.seconds - previous.seconds) / (cpu.uptime - previous.uptime) / cores
            metrics.append(.init(key: "cpu", value: min(100, utilization), unit: "%"))
        }

        #if os(iOS) && !targetEnvironment(simulator)
        let used = MemoryProbe.residentBytes()
        let available = MemoryProbe.availableBytes()
        if used > 0, available != .max {
            let gb = 1_000_000_000.0
            metrics.append(.init(key: "memory", value: Double(used) / gb, unit: "GB"))
            metrics.append(.init(key: "memoryTotal", value: (Double(used) + Double(available)) / gb, unit: "GB"))
        }
        #endif

        let volume = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
        if let size = (volume?[.systemSize] as? NSNumber)?.doubleValue,
           let free = (volume?[.systemFreeSize] as? NSNumber)?.doubleValue,
           size > 0, (0...size).contains(free) {
            metrics.append(.init(key: "diskUsedPercent", value: 100 * (size - free) / size, unit: "%"))
        }
        let thermal: String? = switch process.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: nil
        }
        return (NativeResourceSnapshot(state: .live, at: Date.now.formatted(.iso8601), metrics: metrics,
                                       thermal: thermal), cpu)
    }
}

// Keep the monitor preference confined to its visible attributed text.
enum TransferPreview {
    static func response(_ text: String, state: ChatTransferRecord.State, hideSensitive: Bool) -> String {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // A partial reply can end in the middle of a sensitive value.
        guard hideSensitive, !value.isEmpty, state != .completed else { return value }
        return interfaceText("答复尚不完整，已隐藏")
    }

    static func canDisplay(_ text: String) -> Bool {
        let scan = PrivacyPreviewInput.scan(text, source: .message)
        return scan.coverage == .checked && scan.hits.isEmpty
    }

    // Older bounded excerpts have no evidence about values crossing the stored cut.
    private static func mayBeClipped(_ text: String, storedLimit: Int?) -> Bool {
        guard let storedLimit else { return false }
        return text.count >= storedLimit
    }

    static func detail(_ text: String, hideSensitive: Bool, storedLimit: Int? = nil) -> String {
        guard hideSensitive, mayBeClipped(text, storedLimit: storedLimit) || !canDisplay(text) else { return text }
        return interfaceText("敏感内容已隐藏")
    }

    static func render(_ text: String, limit: Int, hideSensitive: Bool, storedLimit: Int? = nil) -> AttributedString {
        let hidden = interfaceText("[已隐藏]")
        if hideSensitive && mayBeClipped(text, storedLimit: storedLimit) { return AttributedString(hidden) }
        let scan = PrivacyPreviewInput.scan(text, source: .message)
        if hideSensitive && scan.coverage != .checked { return AttributedString(hidden) }
        let end = text.prefix(limit).utf16.count
        let source = text as NSString
        var result = AttributedString()
        var cursor = 0
        func appendPlain(to next: Int) {
            guard next > cursor else { return }
            result += AttributedString(source.substring(with: NSRange(location: cursor, length: next - cursor)))
        }
        for hit in scan.hits where hit.start < end {
            appendPlain(to: hit.start)
            let range = NSRange(location: hit.start, length: min(hit.end, end) - hit.start)
            var mark = AttributedString(hideSensitive ? hidden : source.substring(with: range))
            mark.foregroundColor = hideSensitive ? .secondary : .red
            mark.backgroundColor = .red.opacity(0.14)
            mark.inlinePresentationIntent = .stronglyEmphasized
            result += mark
            let names = hit.categories.map(\.displayName).joined(separator: interfaceText("、"))
            var badge = AttributedString(interfaceText(" [敏感：\(names)]"))
            badge.foregroundColor = .black
            badge.backgroundColor = .yellow.opacity(0.83)
            badge.inlinePresentationIntent = .stronglyEmphasized
            result += badge
            cursor = hit.end
        }
        appendPlain(to: end)
        if end < source.length { result += AttributedString("…") }
        return result
    }
}
