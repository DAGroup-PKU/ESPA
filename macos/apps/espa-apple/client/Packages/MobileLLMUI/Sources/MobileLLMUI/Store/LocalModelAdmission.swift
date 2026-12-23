// SPDX-License-Identifier: MIT
import Foundation
import LLMCore

extension AppSettings {
    var requiresConversationModel: Bool {
        #if os(iOS)
        return localOnly || unifiedSetup
        #else
        return localOnly
        #endif
    }
}

extension ModelManager {
    func ownsVariant(_ variant: LLMVariant, in model: LLMModel) -> Bool {
        #if os(iOS)
        // An artifact id alone cannot establish the model architecture or the import directory.
        guard let registered = self.model(id: model.id), registered.architecture == model.architecture else { return false }
        return model.variants.contains(variant) && registered.variants.contains(variant)
        #else
        return true
        #endif
    }

    func allowsLocalSelection(_ variant: LLMVariant, phoneCompute: Bool, unified: Bool) -> Bool {
        if variant.isSystemProvided { return !phoneCompute }
        #if os(iOS)
        #if targetEnvironment(simulator)
        if variant.engine == .mlx { return false }
        #endif
        if unified { return isInstalled(variant) }
        #endif
        return true
    }

    func restoredVariant(modelID: String, persistedID: String, allowFallback: Bool) -> LLMVariant? {
        guard let model = model(id: modelID) else { return nil }
        let installed = model.variants.filter { isChatReady($0) }
        if let exact = installed.first(where: { $0.id == persistedID }) { return exact }
        // One historical repository alias may name several quants. Pick independently of residency.
        let stable = installed.sorted { $0.id < $1.id }
        guard !persistedID.isEmpty else { return stable.first }
        if let legacy = stable.first(where: { $0.matchesPersistedID(persistedID) }) { return legacy }
        return allowFallback ? stable.first : nil
    }

    #if os(iOS)
    enum InstalledModelAction {
        case load, verifyFlash, unavailable
    }

    func installedAction(for variant: LLMVariant) -> InstalledModelAction {
        guard isInstalled(variant), allowsLocalSelection(variant, phoneCompute: false, unified: true) else {
            return .unavailable
        }
        if isChatReady(variant) { return .load }
        #if !targetEnvironment(simulator)
        if QwenFlashCheckpoint.matches(variant), variant.source.localDirectory != nil,
           variant.backend != .llamaCppFTW || hasFlashFTWRuntime {
            return .verifyFlash
        }
        #endif
        return .unavailable
    }

    var transferredQwen36: URL? {
        let url = URL.applicationSupportDirectory.appending(path: "ESPA2-Dev/Qwen36Pager").appending(path: Qwen36GGUF.fileName)
        guard FileManager.default.fileExists(atPath: url.path),
              !localLibrary.models.contains(where: { Qwen36GGUF.matches($0.defaultVariantValue)
                  && $0.defaultVariantValue.source.localDirectory?.standardizedFileURL == url.deletingLastPathComponent().standardizedFileURL })
        else { return nil }
        return url
    }

    var stagedPhoneFTW: URL? {
        guard hasFlashFTWRuntime,
              let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let directory = documents.appendingPathComponent(QwenFlashCheckpoint.ftwDirectory, isDirectory: true)
        guard !allModels.contains(where: { model in model.variants.contains {
            $0.source.localDirectory?.standardizedFileURL == directory.standardizedFileURL
        } }) else { return nil }
        func complete(_ folder: URL) -> Bool {
            QwenFlashCheckpoint.installationStamp(in: folder, firstFile: QwenFlashCheckpoint.ftwManifest) != nil
        }
        if complete(directory) { return directory }
        let incoming = documents.appendingPathComponent(QwenFlashTransferStage.incomingDirectory, isDirectory: true)
        guard FileManager.default.fileExists(atPath: incoming.appendingPathComponent(QwenFlashTransferStage.receiptFile).path),
              complete(incoming) else { return nil }
        return incoming
    }

    func importStagedPhoneFTW(_ staged: URL) async throws {
        try Task.checkCancellation()
        let directory = try await Task.detached(priority: .utility) {
            if staged.lastPathComponent == QwenFlashTransferStage.incomingDirectory {
                return try QwenFlashTransferStage.promote(in: staged.deletingLastPathComponent())
            }
            return staged
        }.value
        try Task.checkCancellation()
        try await importFlashFTW(directory)
    }
    #endif
}
