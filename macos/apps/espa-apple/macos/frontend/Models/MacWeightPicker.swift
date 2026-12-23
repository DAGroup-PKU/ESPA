// SPDX-License-Identifier: MIT
#if os(macOS)
import AppKit
import AppUI
import UniformTypeIdentifiers

@MainActor
enum MacWeightPicker {
    case folder, file

    func makePanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = self == .folder
        panel.canChooseFiles = self == .file
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = interfaceText("确认导入")
        panel.message = self == .folder ? interfaceText("选择包含完整权重和配置的文件夹。") :
            interfaceText("选择 SafeTensors 或 GGUF 文件。分片模型请选择首片。")
        if self == .file {
            panel.allowedContentTypes = ["safetensors", "gguf"].compactMap { UTType(filenameExtension: $0) }
        }
        return panel
    }

    func accepts(_ url: URL, isDirectory: Bool) -> Bool {
        guard url.isFileURL else { return false }
        if self == .folder { return isDirectory }
        return !isDirectory && ["safetensors", "gguf"].contains(url.pathExtension.lowercased())
    }

    func choose() async throws -> URL? {
        let panel = makePanel()
        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = await panel.begin()
        }
        guard response == .OK, let url = panel.url else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let isDirectory: Bool
        do {
            isDirectory = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        } catch {
            throw PickerFailure(reason: interfaceText("无法读取所选项目，请检查文件是否存在以及访问权限。"))
        }
        guard accepts(url, isDirectory: isDirectory) else {
            throw PickerFailure(reason: interfaceText("请选择模型文件夹或 SafeTensors、GGUF 权重文件。"))
        }
        return url
    }

    private struct PickerFailure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }
}
#endif
