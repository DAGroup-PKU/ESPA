// SPDX-License-Identifier: MIT

#if os(macOS)
import AppKit
#else
import PhotosUI
import UIKit
#endif
import ImageIO
import AppUI
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct FrankaDrawingView: View {
    static let windowID = "franka-drawing"
    private static let pendingReceipt = "?"

    @AppStorage("dapa.franka.job-receipt") private var receipt = ""
    @Environment(\.scenePhase) private var scenePhase
    @State private var gateway = FrankaGateway.lab
    @State private var token = ""
    @State private var client: FrankaDrawingClient?
    @State private var status: FrankaDrawingClient.Status?
    @State private var selectedImage: (data: Data, name: String, thumbnail: CGImage)?
    @State private var autoLineart = false
    @State private var preview: (info: FrankaDrawingClient.Preview, image: CGImage)?
    @State private var job: FrankaDrawingClient.Job?
    @State private var result: (data: Data, image: CGImage)?
    @State private var importing = false
    @State private var working = false
    @State private var errorMessage: String?
    @State private var notice: String?
    @State private var pollingError: String?
    @State private var confirmingStart = false
    @State private var confirmingStop = false
    #if os(iOS)
    private enum CredentialState: Equatable {
        case checking, missing, saved, unavailable(String)
    }
    @State private var credentialState = CredentialState.checking
    @State private var replacingCredential = false
    @State private var pickingPhoto = false
    @State private var photo: PhotosPickerItem?
    @State private var exporting = false
    #endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(interfaceText("Franka 机械臂绘图")).font(.title2.bold())
                connectionPanel
                sketchPanel
                jobPanel
                if working { ProgressView().controlSize(.small) }
                if let notice { Text(notice).foregroundStyle(.secondary) }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red).textSelection(.enabled) }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        #if os(macOS)
        .frame(minWidth: 540, minHeight: 500)
        #else
        .task(id: scenePhase) {
            if scenePhase == .active { restoreCredential() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            restoreCredential()
        }
        .photosPicker(isPresented: $pickingPhoto, selection: $photo, matching: .images)
        .task(id: photo) {
            guard let photo else { return }
            defer { if self.photo == photo { self.photo = nil } }
            errorMessage = nil
            do {
                guard let picked = try await photo.loadTransferable(type: FrankaPickedImage.self) else {
                    throw FrankaDrawingClient.Failure.image
                }
                try Task.checkCancellation()
                try applyImage(picked.data, name: picked.name)
            } catch where !Task.isCancelled {
                errorMessage = error.localizedDescription
            } catch {}
        }
        .fileExporter(isPresented: $exporting,
                      document: result.map { FrankaJPEG(data: $0.data) },
                      contentType: .jpeg,
                      defaultFilename: "Franka-\(job?.jobId ?? "drawing").jpg") { outcome in
            if case .failure(let error) = outcome { errorMessage = error.localizedDescription }
        }
        #endif
        .fileImporter(isPresented: $importing, allowedContentTypes: [.png, .jpeg, .webP]) { result in
            do { try loadImage(result.get()) }
            catch { errorMessage = error.localizedDescription }
        }
        .onChange(of: autoLineart) { _, _ in preview = nil }
        .alert(interfaceText("确认让机械臂开始绘制？"), isPresented: $confirmingStart) {
            Button(interfaceText("取消"), role: .cancel) {}
            Button(interfaceText("开始真机绘制")) { run { try await startDrawing() } }
        } message: {
            Text(interfaceText("将绘制「\(selectedImage?.name ?? "")」。请确认现场人员已布置白板和笔、绘制区域无人，并能立即使用实体急停。"))
        }
        .alert(interfaceText("停止当前绘制？"), isPresented: $confirmingStop) {
            Button(interfaceText("取消"), role: .cancel) {}
            Button(interfaceText("发送软件停止"), role: .destructive) { run { try await stopDrawing() } }
        } message: {
            Text(interfaceText("此操作会请求中止网关当前任务。有即时危险时，请使用现场实体急停。"))
        }
        .task(id: pollingJobID) {
            guard let trackedJobID = pollingJobID, let client else { return }
            await poll(client, id: trackedJobID)
        }
    }

    private var connectionPanel: some View {
        GroupBox(interfaceText("机械臂连接")) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Picker(interfaceText("网关"), selection: $gateway) {
                        ForEach(FrankaGateway.allCases) { gateway in
                            Text(gateway.label).tag(gateway)
                        }
                    }
                    .disabled(client != nil || working)
                    Text("\(gateway.address):8785").foregroundStyle(.secondary).monospaced()
                    Spacer()
                }
                if client == nil {
                    #if os(iOS)
                    credentialControls
                    #else
                    VStack(alignment: .leading, spacing: 8) {
                        SecureField("Franka API Token", text: $token)
                            .accessibilityIdentifier("franka.token")
                        Button(interfaceText("连接并查状态")) { run { try await connect() } }
                            .disabled(token.isEmpty || working)
                    }
                    #endif
                } else {
                    HStack {
                        if let status {
                            Label(status.busy ? interfaceText("正忙") : (status.ready ? interfaceText("已就绪") : interfaceText("未就绪")),
                                  systemImage: status.canStart ? "checkmark.circle" : "info.circle")
                            Text(status.motionArmed ? interfaceText("已允许运动") : interfaceText("运动已暂停")).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(interfaceText("刷新状态")) { run { try await refreshStatus() } }
                        Button(interfaceText("断开")) { disconnect() }
                    }
                    .disabled(working)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    #if os(iOS)
    private var credentialControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if replacingCredential || credentialState == .missing {
                SecureField("Franka API Token", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("franka.token")
                Button(interfaceText("保存并连接")) { run { try await connect() } }
                    .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if replacingCredential {
                    Button(interfaceText("取消更换")) {
                        token = ""
                        replacingCredential = false
                        errorMessage = nil
                    }
                }
            } else {
                switch credentialState {
                case .checking:
                    ProgressView(interfaceText("正在读取凭证…"))
                case .saved:
                    Label(interfaceText("已保存凭证"), systemImage: "lock")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("franka.credential-saved")
                    HStack {
                        Button(interfaceText("连接并查状态")) { run { try await connect() } }
                        Spacer()
                        Menu(interfaceText("凭证")) {
                            Button(interfaceText("更换凭证")) { replacingCredential = true }
                            Button(interfaceText("移除已保存的凭证"), role: .destructive) {
                                do {
                                    try FrankaCredential.remove()
                                    credentialState = .missing
                                    errorMessage = nil
                                } catch { errorMessage = error.localizedDescription }
                            }
                        }
                        .accessibilityLabel(interfaceText("管理 Franka 凭证"))
                    }
                case .unavailable(let message):
                    Text(message).foregroundStyle(.secondary)
                    Button(interfaceText("重新读取凭证")) { restoreCredential() }
                case .missing:
                    EmptyView()
                }
            }
        }
        .disabled(working)
    }

    private func restoreCredential() {
        do {
            credentialState = try FrankaCredential.load() == nil ? .missing : .saved
        } catch {
            credentialState = .unavailable(error.localizedDescription)
        }
    }
    #endif

    private var sketchPanel: some View {
        GroupBox(interfaceText("线稿")) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    #if os(iOS)
                    Menu(interfaceText("选择图片…"), systemImage: "photo") {
                        Button(interfaceText("照片")) { pickingPhoto = true }
                        Button(interfaceText("文件")) { importing = true }
                    }
                    .accessibilityIdentifier("franka.choose-image")
                    #else
                    Button(interfaceText("选择图片…")) { importing = true }
                    #endif
                    if let selectedImage {
                        imageView(selectedImage.thumbnail, label: interfaceText("已选线稿"), height: 52)
                        Text(selectedImage.name).lineLimit(1)
                            .accessibilityIdentifier("franka.selected-image")
                    } else {
                        Text(interfaceText("白底黑线 · PNG、JPEG 或 WebP · 最多 4 MiB"))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                #if os(iOS)
                if photo != nil { ProgressView(interfaceText("正在读取照片…")) }
                #endif
                Toggle(interfaceText("将普通照片或黑底图片转为线稿"), isOn: $autoLineart)
                HStack {
                    Button(interfaceText("空跑预览")) { run { try await previewDrawing() } }
                        .disabled(client == nil || selectedImage == nil)
                    Button(interfaceText("真机开画…")) { confirmingStart = true }
                        .disabled(preview == nil || status?.canStart != true || receipt == Self.pendingReceipt ||
                                  job?.status == .running)
                }
                if let preview {
                    Text(interfaceText("\(preview.info.strokeCount) 笔 · 预计 \(preview.info.estimatedDurationS.formatted(.number.precision(.fractionLength(0)))) 秒"))
                    imageView(preview.image, label: interfaceText("空跑笔画预览"), height: 260)
                    ForEach(Array((preview.info.warnings ?? []).enumerated()), id: \.offset) { _, warning in
                        Text(warning).foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(working || importingPhoto)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private var jobPanel: some View {
        GroupBox(interfaceText("绘制任务")) {
            VStack(alignment: .leading, spacing: 10) {
                if let job {
                    Text(job.status.label + (job.stage.map { " · " + $0 } ?? ""))
                    Text(job.jobId).monospaced().foregroundStyle(.secondary).textSelection(.enabled)
                    if let elapsed = job.elapsedS {
                        Text(interfaceText("已用 \(elapsed.formatted(.number.precision(.fractionLength(0)))) 秒"))
                    }
                } else if receipt == Self.pendingReceipt {
                    Text(interfaceText("上次提交未收到确认。请刷新状态并核对现场。"))
                    Button(interfaceText("已核对现场，清除待确认记录")) { receipt = "" }
                        .disabled(working || client == nil || status?.busy != false)
                } else if !receipt.isEmpty {
                    Text(receipt).monospaced().foregroundStyle(.secondary).textSelection(.enabled)
                } else {
                    Text(interfaceText("暂无任务")).foregroundStyle(.secondary)
                }
                if let pollingError { Text(pollingError).foregroundStyle(.secondary) }
                HStack {
                    Button(interfaceText("软件停止…"), role: .destructive) { confirmingStop = true }
                        .disabled(working || client == nil ||
                                  (status?.busy != true && job?.status != .running && receipt != Self.pendingReceipt))
                    if job?.hasResultImage == true, result == nil {
                        Button(interfaceText("获取实拍图")) { run { try await loadResult() } }.disabled(working)
                    }
                    if let result {
                        Button(interfaceText("存储实拍图…")) { saveImage(result.data) }.disabled(working)
                    }
                }
                if let result { imageView(result.image, label: interfaceText("绘制完成后的白板实拍图"), height: 300) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private var trackedJobID: String? {
        guard client != nil, FrankaDrawingClient.Job.isValidID(receipt) else { return nil }
        return receipt
    }

    private var pollingJobID: String? {
        #if os(iOS)
        guard scenePhase == .active else { return nil }
        #endif
        return trackedJobID
    }

    private var importingPhoto: Bool {
        #if os(iOS)
        photo != nil
        #else
        false
        #endif
    }

    private var sketch: FrankaDrawingClient.Sketch? {
        selectedImage.map { .init(data: $0.data, name: $0.name, autoLineart: autoLineart) }
    }

    private func imageView(_ image: CGImage, label: String, height: CGFloat) -> some View {
        Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxHeight: height)
            .accessibilityLabel(label)
    }

    private func loadImage(_ url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try applyImage(Self.readImage(url), name: url.lastPathComponent)
    }

    fileprivate nonisolated static func readImage(_ url: URL) throws -> Data {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, let size = info.fileSize,
              size > 0, size <= FrankaDrawingClient.inputLimit else { throw FrankaDrawingClient.Failure.image }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: FrankaDrawingClient.inputLimit + 1) ?? Data()
        guard !data.isEmpty, data.count <= FrankaDrawingClient.inputLimit else { throw FrankaDrawingClient.Failure.image }
        return data
    }

    private func applyImage(_ data: Data, name: String) throws {
        guard let thumbnail = Self.thumbnail(data) else { throw FrankaDrawingClient.Failure.image }
        selectedImage = (data, name, thumbnail)
        preview = nil
        errorMessage = nil
    }

    fileprivate nonisolated static func supportedImageType(_ source: CGImageSource) -> Bool {
        guard let format = CGImageSourceGetType(source) as String? else { return false }
        return [UTType.png.identifier, UTType.jpeg.identifier, UTType.webP.identifier].contains(format)
    }

    private static func thumbnail(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              supportedImageType(source),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1024,
              ] as CFDictionary) else { return nil }
        return image
    }

    private func connect() async throws {
        #if os(iOS)
        if replacingCredential || credentialState == .missing {
            try FrankaCredential.save(token)
            token = ""
            replacingCredential = false
            credentialState = .saved
        }
        guard let enteredToken = try FrankaCredential.load() else {
            credentialState = .missing
            throw FrankaDrawingClient.Failure.token
        }
        #else
        let enteredToken = token
        #endif
        let connection = try FrankaDrawingClient(gateway: gateway, token: enteredToken)
        let current = try await connection.status()
        client = connection
        token = ""
        applyStatus(current)
    }

    private func disconnect() {
        client = nil
        status = nil
        preview = nil
        job = nil
        result = nil
        notice = nil
        errorMessage = nil
        pollingError = nil
    }

    private func refreshStatus() async throws {
        guard let client else { return }
        status = nil
        applyStatus(try await client.status())
    }

    private func applyStatus(_ current: FrankaDrawingClient.Status) {
        status = current
        if current.busy, let id = current.activeJobId,
           FrankaDrawingClient.Job.isValidID(id), receipt != id {
            job = nil
            result = nil
            receipt = id
        }
    }

    private func previewDrawing() async throws {
        guard let client, let sketch else { return }
        preview = nil
        let value = try await client.preview(sketch)
        guard let imageURL = value.previewImageDataUrl,
              let delimiter = imageURL.firstIndex(of: ","),
              imageURL[..<delimiter] == "data:image/png;base64",
              let data = Data(base64Encoded: String(imageURL[imageURL.index(after: delimiter)...])),
              let image = Self.thumbnail(data) else { throw FrankaDrawingClient.Failure.emptyPreview }
        preview = (value, image)
    }

    private func startDrawing() async throws {
        guard let client, let sketch, preview != nil, receipt != Self.pendingReceipt else { return }
        try await refreshStatus()
        guard status?.canStart == true else { throw FrankaDrawingClient.Failure.notReady }
        #if os(iOS)
        guard scenePhase == .active else { return }
        #endif
        receipt = Self.pendingReceipt
        status = nil
        preview = nil
        job = nil
        result = nil
        let started = try await client.start(sketch)
        job = started
        receipt = started.jobId
    }

    private func stopDrawing() async throws {
        guard let client else { return }
        try await client.stop()
        notice = interfaceText("已发送软件停止请求，请核对任务状态。")
        try await refreshStatus()
    }

    private func poll(_ client: FrankaDrawingClient, id: String) async {
        while !Task.isCancelled {
            do {
                let update = try await client.job(id)
                guard !Task.isCancelled, trackedJobID == id else { return }
                job = update
                pollingError = nil
                if update.status != .running {
                    if let current = try? await client.status(), !Task.isCancelled, trackedJobID == id {
                        applyStatus(current)
                    }
                    if update.hasResultImage == true, !Task.isCancelled, trackedJobID == id {
                        do { try await loadResult() }
                        catch where !Task.isCancelled { pollingError = error.localizedDescription }
                        catch {}
                    }
                    return
                }
            } catch {
                guard !Task.isCancelled, trackedJobID == id else { return }
                pollingError = error.localizedDescription
                if let failure = error as? FrankaDrawingClient.Failure,
                   case .http(let code) = failure, [401, 403, 404].contains(code) { return }
            }
            do { try await Task.sleep(for: .seconds(3)) }
            catch { return }
        }
    }

    private func loadResult() async throws {
        guard let client, let id = trackedJobID else { return }
        let data = try await client.result(id)
        guard !Task.isCancelled, trackedJobID == id else { return }
        guard let image = Self.thumbnail(data) else { throw FrankaDrawingClient.Failure.invalidResponse }
        result = (data, image)
    }

    private func saveImage(_ data: Data) {
        #if os(macOS)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.jpeg]
        panel.nameFieldStringValue = "Franka-\(job?.jobId ?? "drawing").jpg"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { try data.write(to: url, options: .atomic) }
            catch { errorMessage = error.localizedDescription }
        }
        #else
        exporting = true
        #endif
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        working = true
        errorMessage = nil
        notice = nil
        Task { @MainActor in
            defer { working = false }
            do { try await operation() }
            catch { errorMessage = error.localizedDescription }
        }
    }
}

#if os(iOS)
private struct FrankaPickedImage: Transferable {
    let data: Data
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { file in
            try Self.loadPhoto(file.file)
        }
    }

    private static func loadPhoto(_ url: URL) throws -> Self {
        guard let source = CGImageSourceCreateWithURL(url as CFURL,
                      [kCGImageSourceShouldCache: false] as CFDictionary)
        else { throw FrankaDrawingClient.Failure.image }
        if FrankaDrawingView.supportedImageType(source), let data = try? FrankaDrawingView.readImage(url) {
            return Self(data: data, name: url.lastPathComponent)
        }
        // Camera originals such as HEIC and large photos become bounded, upright JPEGs.
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
        ] as CFDictionary) else { throw FrankaDrawingClient.Failure.image }
        let bytes = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw FrankaDrawingClient.Failure.image }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(output), bytes.length <= FrankaDrawingClient.inputLimit
        else { throw FrankaDrawingClient.Failure.image }
        return Self(data: bytes as Data, name: url.deletingPathExtension().lastPathComponent + ".jpg")
    }
}

private struct FrankaJPEG: FileDocument {
    static let readableContentTypes: [UTType] = [.jpeg]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
#endif

#if os(macOS)
struct FrankaDrawingCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu("Robotics") {
            Button(interfaceText("机器人 API 连接…")) { openWindow(id: RobotConnectionsView.windowID) }
            Button(interfaceText("Franka 机械臂绘图…")) { openWindow(id: FrankaDrawingView.windowID) }
        }
    }
}
#endif
