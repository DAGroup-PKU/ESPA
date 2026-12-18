// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AppUI
import Foundation
import Observation
import AppRuntime
import LLMCore

/// Owns references and read-only access grants, never the external model files.
@MainActor @Observable
public final class LocalModelLibrary {
    private struct Record: Codable, Sendable {
        let model: LLMModel
        let bookmark: Data
    }
    public private(set) var models: [LLMModel] = []
    public private(set) var unavailableIDs: Set<String> = []
    public var presentedModels: [LLMModel] {
        var paths = Set<String>()
        return models.filter { model in
            guard !unavailableIDs.contains(model.id),
                  let path = DeepSeek41Checkpoint.storagePath(model.defaultVariantValue) else { return true }
            return paths.insert(path).inserted
        }
    }

    @ObservationIgnored private let store: DurableStore<Record>
    @ObservationIgnored private var records: [Record] = []
    @ObservationIgnored private var scopes: [String: URL] = [:]
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var mutationInProgress = false

    public init(directory: URL) {
        store = DurableStore(fileURL: directory.appendingPathComponent("local-model-references.json"))
    }

    public func load() async {
        if let loadTask { await loadTask.value; return }
        guard !loaded else { return }
        let task = Task { @MainActor in await loadRecords() }
        loadTask = task
        await task.value
        loadTask = nil
    }

    private func loadRecords() async {
        loaded = true
        records = await store.load()
        var refreshed = records
        var bookmarksChanged = false
        for (index, record) in records.enumerated() {
            do {
                var stale = false
                #if os(macOS)
                let url = try URL(resolvingBookmarkData: record.bookmark, options: [.withSecurityScope, .withoutUI],
                                  relativeTo: nil, bookmarkDataIsStale: &stale)
                #else
                let url = try URL(resolvingBookmarkData: record.bookmark, options: [],
                                  relativeTo: nil, bookmarkDataIsStale: &stale)
                #endif
                let acquired = url.startAccessingSecurityScopedResource()
                do {
                    let identity = String(record.model.id.dropFirst("local-".count))
                    let refreshBookmark = stale
                    let (model, replacement) = try await Task.detached(priority: .userInitiated) {
                        try LocalModelInspector.coordinatedRead(at: url) { readableURL in
                            let model = try LocalModelInspector.inspect(readableURL, identity: identity, restoring: record.model.defaultVariantValue)
                            let replacement = refreshBookmark ? try? Self.makeBookmark(readableURL) : nil
                            return (model, replacement)
                        }
                    }.value
                    if acquired { scopes[model.id] = url }
                    models.append(model)
                    if replacement != nil || (DeepSeek41Checkpoint.matches(model.defaultVariantValue) && model != record.model) {
                        refreshed[index] = Record(model: model, bookmark: replacement ?? record.bookmark)
                        bookmarksChanged = true
                    }
                } catch {
                    if acquired { url.stopAccessingSecurityScopedResource() }
                    throw error
                }
            } catch {
                #if os(iOS)
                if let recovered = await recoverContainerRelativeModel(record: record) {
                    models.append(recovered.model)
                    refreshed[index] = recovered
                    bookmarksChanged = true
                    continue
                }
                #endif
                models.append(record.model)
                unavailableIDs.insert(record.model.id)
            }
        }
        #if os(iOS)
        // Auto-discover pre-staged Qwen3.8 Flash-Next Strata weights inside Application Support/DAPA/Qwen38SpeedAssets
        // if not already present in local-model-references.json.
        let qwen38Dir = URL.applicationSupportDirectory.appending(path: "DAPA/Qwen38SpeedAssets")
        if FileManager.default.fileExists(atPath: qwen38Dir.path) {
            let alreadyLoaded = models.contains { model in
                model.variants.contains { variant in
                    !unavailableIDs.contains(model.id) && variant.backend == .llamaCppGGUF
                        && variant.source.localDirectory?.standardizedFileURL.path == qwen38Dir.standardizedFileURL.path
                }
            }
            if !alreadyLoaded,
               let discovered = try? await Task.detached(priority: .userInitiated, operation: {
                   try LocalModelInspector.inspect(qwen38Dir)
               }).value {
                models.append(discovered)
                if let bookmark = try? Self.makeBookmark(qwen38Dir) {
                    refreshed.append(Record(model: discovered, bookmark: bookmark))
                    bookmarksChanged = true
                }
            }
        }
        var deepSeekDir = URL.applicationSupportDirectory.appending(path: "DAPA")
            .appending(path: DeepSeek41Checkpoint.installedDirectory)
        let hasStagedDeepSeek = FileManager.default.fileExists(atPath: deepSeekDir.path)
        if hasStagedDeepSeek {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? deepSeekDir.setResourceValues(values)
        }
        let deepSeekPath = deepSeekDir.resolvingSymlinksInPath().standardizedFileURL.path
        if hasStagedDeepSeek,
           !models.contains(where: {
               !unavailableIDs.contains($0.id) && DeepSeek41Checkpoint.storagePath($0.defaultVariantValue) == deepSeekPath
           }),
           let discovered = try? await Task.detached(priority: .userInitiated, operation: {
               try LocalModelInspector.inspect(deepSeekDir)
           }).value,
           DeepSeek41Checkpoint.matches(discovered.defaultVariantValue) {
            models.append(discovered)
            if let bookmark = try? Self.makeBookmark(deepSeekDir) {
                refreshed.append(Record(model: discovered, bookmark: bookmark))
                bookmarksChanged = true
            }
        }
        // Folders staged from the paired Mac into Application Support/DAPA/StagedModels. Each one is
        // registered exactly as if it had been selected in Model Management; folders the inspector does
        // not recognize (incomplete transfers included) are left alone.
        let stagedRoot = URL.applicationSupportDirectory.appending(path: "DAPA/StagedModels")
        let stagedFolders = (try? FileManager.default.contentsOfDirectory(
            at: stagedRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        for folder in stagedFolders.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
            let registered = models.contains { model in
                !unavailableIDs.contains(model.id) && model.variants.contains {
                    $0.source.localDirectory?.resolvingSymlinksInPath().standardizedFileURL.path == path
                }
            }
            guard !registered, let discovered = try? await Task.detached(priority: .userInitiated, operation: {
                try LocalModelInspector.inspect(folder)
            }).value else { continue }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var excluded = folder
            try? excluded.setResourceValues(values)
            models.append(discovered)
            if let bookmark = try? Self.makeBookmark(folder) {
                refreshed.append(Record(model: discovered, bookmark: bookmark))
                bookmarksChanged = true
            }
        }
        #endif
        if bookmarksChanged {
            do {
                try await store.save(refreshed)
                records = refreshed
            } catch {
                // The recovered access grant is usable for this session.
            }
        }
    }

    #if os(iOS)
    private func recoverContainerRelativeModel(record: Record) async -> Record? {
        guard let oldPath = record.model.variants.first?.source.localDirectory?.path else { return nil }
        let candidate: URL?
        if let range = oldPath.range(of: "/Library/Application Support/") {
            let relative = String(oldPath[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            candidate = URL.applicationSupportDirectory.appending(path: relative)
        } else if let range = oldPath.range(of: "/Documents/") {
            let relative = String(oldPath[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            candidate = URL.documentsDirectory.appending(path: relative)
        } else {
            candidate = nil
        }
        guard let url = candidate, FileManager.default.fileExists(atPath: url.path) else { return nil }
        let identity = String(record.model.id.dropFirst("local-".count))
        return try? await Task.detached(priority: .userInitiated) {
            try LocalModelInspector.coordinatedRead(at: url) { readableURL in
                let model = try LocalModelInspector.inspect(readableURL, identity: identity, restoring: record.model.defaultVariantValue)
                let bookmark = try Self.makeBookmark(readableURL)
                return Record(model: model, bookmark: bookmark)
            }
        }.value
    }
    #endif

    public enum ImportSelection: Sendable {
        case any, phoneQwen, qwenFTW
    }

    public func add(_ url: URL, requiringQwenFTW: Bool = false) async throws -> LLMModel {
        try await add(url, selection: requiringQwenFTW ? .qwenFTW : .any)
    }

    public func add(_ url: URL, selection: ImportSelection) async throws -> LLMModel {
        await load()
        try beginMutation()
        defer { mutationInProgress = false }
        let acquired = url.startAccessingSecurityScopedResource()
        do {
            let (model, bookmark) = try await Task.detached(priority: .userInitiated) {
                try LocalModelInspector.coordinatedRead(at: url) { readableURL in
                    let model = try LocalModelInspector.inspect(readableURL)
                    let variant = model.defaultVariantValue
                    if selection == .phoneQwen && !Qwen36GGUF.matches(variant) &&
                        !QwenFlashCheckpoint.matches(variant) && !Qwen36FTW.matches(variant) {
                        throw LocalModelImportError.invalid(interfaceText("请选择 Qwen3.6 UD-Q2_K_XL GGUF、Qwen3.8 Q2_0 模型文件夹或已有 FTW 文件夹。"))
                    }
                    if selection == .qwenFTW, !Qwen36FTW.isPhoneFTW(variant) {
                        throw LocalModelImportError.invalid(interfaceText("请选择完整的 Qwen3.6 或 Qwen3.8 FTW 文件夹。"))
                    }
                    return (model, try Self.makeBookmark(readableURL))
                }
            }.value
            try Task.checkCancellation()
            let imported = model.defaultVariantValue
            if selection != .any, let directory = imported.source.localDirectory,
               let existing = models.first(where: { model in
                   let variant = model.defaultVariantValue
                   return !unavailableIDs.contains(model.id) && variant.backend == imported.backend
                       && variant.source.fileName == imported.source.fileName
                       && (variant.source.revision == imported.source.revision || Qwen36GGUF.matches(variant))
                       && variant.source.localDirectory?.standardizedFileURL == directory.standardizedFileURL
               }) {
                if acquired { url.stopAccessingSecurityScopedResource() }
                return existing
            }
            let updated = records + [Record(model: model, bookmark: bookmark)]
            try await store.save(updated)
            records = updated
            models.append(model)
            if acquired { scopes[model.id] = url }
            return model
        } catch {
            if acquired { url.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    private nonisolated static func makeBookmark(_ url: URL) throws -> Data {
        #if os(macOS)
        return try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                    includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        return try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
        #endif
    }

    public func isAccessible(_ variant: LLMVariant) -> Bool {
        guard let model = models.first(where: { $0.variants.contains(where: { $0.id == variant.id }) }),
              !unavailableIDs.contains(model.id), let directory = variant.source.localDirectory else { return false }
        if Qwen36GGUF.matches(variant) {
            return Qwen36GGUF.isComplete(in: directory)
        }
        if QwenFlashCheckpoint.matches(variant), let first = variant.source.fileName {
            return QwenFlashCheckpoint.installationStamp(in: directory, firstFile: first) != nil
        }
        let file = variant.source.fileName.map { directory.appendingPathComponent($0) }
            ?? directory.appendingPathComponent("config.json")
        return FileManager.default.isReadableFile(atPath: file.path)
    }

    /// The caller unloads a resident model before releasing its access scope.
    public func remove(variantID: String) async throws {
        await load()
        try beginMutation()
        defer { mutationInProgress = false }
        let ids = Set(models.filter { $0.variants.contains(where: { $0.id == variantID }) }.map(\.id))
        let updated = records.filter { !ids.contains($0.model.id) }
        try await store.save(updated)
        records = updated
        models.removeAll { ids.contains($0.id) }
        for id in ids {
            scopes.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
            unavailableIDs.remove(id)
        }
    }

    public func forgetAll() async throws {
        await load()
        try beginMutation()
        defer { mutationInProgress = false }
        try await store.save([])
        for url in scopes.values { url.stopAccessingSecurityScopedResource() }
        scopes = [:]; records = []; models = []; unavailableIDs = []
    }

    private func beginMutation() throws {
        guard !mutationInProgress else { throw LocalModelImportError.invalid(interfaceText("本地模型列表正在更新，请稍后重试。")) }
        mutationInProgress = true
    }
}
