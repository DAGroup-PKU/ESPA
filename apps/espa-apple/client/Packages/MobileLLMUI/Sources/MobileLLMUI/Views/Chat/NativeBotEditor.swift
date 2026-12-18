// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import SwiftUI
import AppUI
import CoreTransferable
import PhotosUI
import UniformTypeIdentifiers

private struct NativeBotPhotoTransfer: Transferable {
    let value: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { incoming in
            Self(value: try NativeBotPhoto.importFile(incoming.file))
        }
    }
}

struct NativeBotEditorTarget: Identifiable {
    let workspaceID: String?
    var botID: String? = nil
    let id = UUID()
}

struct NativeBotEditor: View {
    let workspace: NativeChatWorkspace
    let target: NativeBotEditorTarget
    var onSave: (NativeChatBot) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @State private var profile = NativeBotProfile()
    @State private var revision: String?
    @State private var savedDefaultModelId: String?
    @State private var loaded = false
    @State private var loading = false
    @State private var saving = false
    @State private var error: String?
    @State private var avatarTab: AvatarTab = .robot
    @State private var photoItem: PhotosPickerItem?
    @State private var importingFile = false
    @State private var photoSelection: PhotoSelection?
    @State private var photoError: String?

    private enum AvatarTab { case robot, photo }
    private struct PhotoSelection: Identifiable {
        enum Source { case library(PhotosPickerItem), file(URL) }
        let id = UUID()
        let source: Source
    }

    private static let colors = ["#FFFFFF", "#A97EFE", "#00C972", "#FF781C", "#1CC3B0", "#2A92FE",
                                 "#FFAF38", "#A27952", "#FF3E51", "#FF5EB1", "#94A3B8"]

    private var title: String { target.botID == nil ? interfaceText("新建 Bot") : interfaceText("编辑 Bot") }
    private var botID: String { target.botID ?? "native-" + target.id.uuidString.lowercased() }
    private var connected: Bool {
        target.workspaceID == workspace.workspaceID && target.workspaceID != nil && workspace.manageBot != nil
    }

    var body: some View {
        NavigationStack {
            Group {
                if loaded {
                    form.disabled(saving)
                } else if loading {
                    ProgressView(interfaceText("正在读取 Bot 资料…"))
                } else {
                    ContentUnavailableView {
                        Label(interfaceText("无法打开 Bot 编辑器"), systemImage: "person.crop.circle.badge.exclamationmark")
                    } description: {
                        Text(error ?? interfaceText("请在 DAPA Pairing 中启动或更新 Mac 原生 Bot 服务。"))
                    } actions: {
                        Button(interfaceText("重试")) { Task { await load() } }
                    }
                }
            }
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(interfaceText("取消")) { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? interfaceText("正在保存…") : interfaceText("保存")) { Task { await save() } }
                        .disabled(!loaded || saving || !connected || photoSelection != nil ||
                                  profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("chat.bot-editor.save")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 490, idealWidth: 580, minHeight: 580)
        #endif
        .interactiveDismissDisabled(saving)
        .task { await load() }
        .task(id: photoSelection?.id) {
            if let photoSelection { await preparePhoto(photoSelection) }
        }
        .fileImporter(isPresented: $importingFile, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url): photoSelection = PhotoSelection(source: .file(url))
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    photoError = NativeBotPhoto.ImportError.unsupported.localizedDescription
                }
            }
        }
        .onChange(of: photoItem) { _, item in
            if let item { photoSelection = PhotoSelection(source: .library(item)) }
        }
    }

    private var form: some View {
        Form {
            Section(interfaceText("头像")) {
                avatarControls
            }
            Section(interfaceText("基本资料")) {
                TextField(interfaceText("名称"), text: $profile.name, prompt: Text(interfaceText("例如：研究助手")))
                    .accessibilityIdentifier("chat.bot-editor.name")
                TextField(interfaceText("简介"), text: $profile.description, axis: .vertical).lineLimit(2...4)
                Toggle(interfaceText("在 Robotics 中标记为置顶"), isOn: $profile.pinned)
            }
            if workspace.supportsBotDefaultModel {
                Section(interfaceText("模型")) {
                    defaultModelPicker
                    Text(interfaceText("只用于之后创建的聊天。当前聊天仍可在输入框上方切换模型。"))
                        .scaledFont(.caption).foregroundStyle(.secondary)
                }
            }
            Section(interfaceText("行为")) {
                TextEditor(text: $profile.instructions).frame(minHeight: 86)
                    .accessibilityLabel(interfaceText("Bot 指令"))
                Toggle(interfaceText("Mac 日期与时间"), isOn: tool("datetime"))
                Toggle(interfaceText("计算器"), isOn: tool("calculator"))
            }
            Section {
                Text(interfaceText("修改仅保存到这个 Mac 的原生工作区，不会改写网页版 Bot，也不会同步聊天记录。"))
                    .scaledFont(.caption).foregroundStyle(.secondary)
                if !connected { Text(interfaceText("Mac 原生 Bot 服务暂不可用，连接恢复后才能保存。")) }
                if let error { Text(error).foregroundStyle(.red) }
            }
        }
        .formStyle(.grouped)
    }

    private var isPicture: Bool { NativeBotPhoto.isPicture(profile.color) }

    private var defaultModelPicker: some View {
        let selectedID = profile.defaultModelId ?? ""
        let selection = Binding(get: { profile.defaultModelId ?? "" }, set: { profile.defaultModelId = $0 })
        let models = workspace.botModels
        let labels = ModelDisplayLabel.pickerLabels(models.map { (id: $0.id, label: $0.displayLabel) })
        return Picker(interfaceText("Bot 默认模型"), selection: selection) {
            Text(interfaceText("跟随工作区默认")).tag("")
            if !selectedID.isEmpty && !models.contains(where: { $0.id == selectedID }) {
                Text(interfaceText("\(selectedID)（不可用）")).tag(selectedID)
            }
            ForEach(models) { model in
                Text(labels[model.id] ?? model.displayLabel).tag(model.id)
            }
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("chat.bot-editor.default-model")
    }

    @ViewBuilder private var avatarControls: some View {
        NativeBotAvatar(id: botID, bot: NativeChatBot(id: botID, name: profile.name,
                        color: profile.color, avatarSet: profile.avatarSet), size: 72)
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Space.xs)
        Picker(interfaceText("头像类型"), selection: $avatarTab) {
            Text(interfaceText("机器人")).tag(AvatarTab.robot)
            Text(interfaceText("图片")).tag(AvatarTab.photo)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityIdentifier("chat.bot-editor.avatar-type")
        .disabled(photoSelection != nil)
        switch avatarTab {
        case .robot:
            robotControls
        case .photo:
            if workspace.supportsAvatarPhotos {
                PhotosPicker(selection: $photoItem, matching: .images) {
                    Label(interfaceText("从照片选取"), systemImage: "photo.on.rectangle")
                }
                .disabled(photoSelection != nil)
                .accessibilityIdentifier("chat.bot-editor.avatar-library")
                Button(interfaceText("选择图片文件"), systemImage: "folder") { importingFile = true }
                    .disabled(photoSelection != nil)
                    .accessibilityIdentifier("chat.bot-editor.avatar-file")
            } else {
                Text(interfaceText("请在 Mac 的 DAPA Pairing 中更新原生服务后选图。"))
                    .scaledFont(.caption).foregroundStyle(.secondary)
            }
            if photoSelection != nil { ProgressView(interfaceText("正在预览图片…")) }
            if let photoError { Text(photoError).scaledFont(.caption).foregroundStyle(.red) }
        }
        if isPicture && photoSelection == nil {
            Button(interfaceText("恢复机器人头像"), systemImage: "arrow.counterclockwise") {
                profile.color = "#FF781C"
                photoError = nil
                avatarTab = .robot
            }
            .accessibilityIdentifier("chat.bot-editor.avatar-reset")
        }
    }

    @ViewBuilder private var robotControls: some View {
        Picker(interfaceText("自动轮廓风格"), selection: Binding(get: { profile.avatarSet }, set: { value in
            profile.color = shapeColor
            profile.avatarSet = value
        })) {
            Text(interfaceText("机器人")).tag("organic")
            Text(interfaceText("机器人徽章")).tag("rakazo")
        }
        .disabled(shapeSelection.wrappedValue != -1)
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 34), spacing: Theme.Space.xs)], spacing: Theme.Space.xs) {
            ForEach(Self.colors, id: \.self) { hex in
                Button { setColor(hex) } label: {
                    let rgb = UInt32(hex.dropFirst(), radix: 16) ?? 0
                    Circle().fill(Color(red: Double((rgb >> 16) & 255) / 255,
                                        green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255))
                        .overlay { Circle().strokeBorder(.primary, lineWidth: colorSelected(hex) ? 2 : 0) }
                        .frame(width: 20, height: 20)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(interfaceText("头像颜色 \(hex)"))
                .accessibilityAddTraits(colorSelected(hex) ? [.isSelected] : [])
            }
        }
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Theme.Space.xs), count: 3),
                  spacing: Theme.Space.xs) {
            ForEach(-1..<8) { index in shapeTile(index) }
        }
        .accessibilityIdentifier("chat.bot-editor.shapes")
    }

    private func colorSelected(_ color: String) -> Bool { !isPicture && shapeColor.uppercased() == color }
    private var baseColor: String { isPicture ? "#FF781C" : profile.color.components(separatedBy: "::shape_")[0] }
    private var shapeColor: String {
        let color = baseColor
        if color.hasPrefix("#"), [4, 7].contains(color.count),
           color.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }) {
            return color
        }
        return String(format: "#%06X", NativeBotAppearance(id: botID, color: color, avatarSet: profile.avatarSet).rgb)
    }

    private func shapeTile(_ index: Int) -> some View {
        let selected = !isPicture && index == shapeSelection.wrappedValue
        let title = index < 0 ? interfaceText("自动") : interfaceText("轮廓 \(index + 1)")
        let color = index < 0 ? shapeColor : "\(shapeColor)::shape_\(index)"
        return Button { shapeSelection.wrappedValue = index } label: {
            VStack(spacing: Theme.Space.xs) {
                NativeBotAvatar(id: botID, bot: NativeChatBot(id: botID, name: profile.name,
                                color: color, avatarSet: profile.avatarSet), size: 26, idleMotion: false)
                Text(title).scaledFont(.caption2).lineLimit(1)
            }
            .padding(.vertical, Theme.Space.xs)
            .frame(maxWidth: .infinity)
            .background(selected ? Theme.accentSoft : Theme.surface2, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityIdentifier("chat.bot-editor.shape.\(index)")
    }

    private var shapeSelection: Binding<Int> {
        Binding {
            if isPicture { return -1 }
            let parts = profile.color.components(separatedBy: "::shape_")
            return parts.count > 1 ? (Int(parts[1]).map { max(0, $0) % 8 } ?? 0) : -1
        } set: { index in
            profile.color = index == -1 ? shapeColor : "\(shapeColor)::shape_\(index)"
        }
    }

    private func setColor(_ color: String) {
        let shape = shapeSelection.wrappedValue
        profile.color = shape < 0 ? color : "\(color)::shape_\(shape)"
    }

    private func preparePhoto(_ selection: PhotoSelection) async {
        photoError = nil
        defer {
            if photoSelection?.id == selection.id {
                photoSelection = nil
                photoItem = nil
            }
        }
        do {
            let value: String
            switch selection.source {
            case .library(let item):
                guard let photo = try await item.loadTransferable(type: NativeBotPhotoTransfer.self)
                else { throw NativeBotPhoto.ImportError.unsupported }
                value = photo.value
            case .file(let url):
                let work = Task.detached(priority: .userInitiated) { try NativeBotPhoto.importFile(url) }
                value = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            }
            guard !Task.isCancelled, photoSelection?.id == selection.id, connected,
                  workspace.supportsAvatarPhotos else { return }
            profile.color = value
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, photoSelection?.id == selection.id else { return }
            photoError = (error as? NativeBotPhoto.ImportError ?? .unsupported).localizedDescription
        }
    }

    private func tool(_ id: String) -> Binding<Bool> {
        Binding { profile.enabledTools.contains(id) } set: { enabled in
            profile.enabledTools.removeAll { $0 == id }
            if enabled { profile.enabledTools.append(id) }
        }
    }

    private func load() async {
        guard !loading, !loaded else { return }
        guard let workspaceID = target.workspaceID, connected, let manage = workspace.manageBot else {
            error = interfaceText("请检查 Mac 原生 Bot 服务和这台设备的编辑权限。")
            return
        }
        guard target.botID != nil else { loaded = true; return }
        loading = true
        defer { loading = false }
        do {
            let receipt = try await manage(.init(action: .read, workspaceId: workspaceID, botId: botID))
            guard !Task.isCancelled else { return }
            profile = receipt.profile
            savedDefaultModelId = receipt.profile.defaultModelId
            avatarTab = NativeBotPhoto.isPicture(receipt.profile.color) ? .photo : .robot
            revision = receipt.revision
            loaded = true
        } catch is CancellationError {} catch { self.error = error.localizedDescription }
    }

    private func save() async {
        guard !saving, photoSelection == nil, loaded, connected,
              let workspaceID = target.workspaceID, let manage = workspace.manageBot else { return }
        guard profile.name.utf16.count <= 80, profile.description.utf16.count <= 4000,
              profile.instructions.utf16.count <= 20_000 else {
            error = interfaceText("名称、简介或指令超出长度限制（分别为 80、4,000、20,000）。")
            return
        }
        saving = true
        error = nil
        defer { saving = false }
        do {
            var outgoing = profile
            if (outgoing.defaultModelId ?? "") == (savedDefaultModelId ?? "") {
                outgoing.defaultModelId = nil
            }
            let receipt = try await manage(.init(action: target.botID == nil ? .create : .update,
                                                 workspaceId: workspaceID, botId: botID,
                                                 profile: outgoing, revision: revision))
            onSave(receipt.bot)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
