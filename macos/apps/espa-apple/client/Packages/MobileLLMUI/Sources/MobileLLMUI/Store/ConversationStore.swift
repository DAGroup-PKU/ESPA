// SPDX-License-Identifier: MIT

import Foundation
import AppRuntime

public struct ConversationDataDeletionError: LocalizedError, Sendable {
    public let failures: [String]
    public var errorDescription: String? {
        "Some conversation data could not be removed:\n" + failures.joined(separator: "\n")
    }
}

public struct ConversationEraseInProgressError: LocalizedError, Sendable {
    public var errorDescription: String? {
        "Conversation data is being erased. Try again after the erase finishes."
    }
}

/// Durable chat persistence (DESIGN §2.4): one `conversation-<uuid>.json` record per thread plus a
/// lightweight `index.json` for fast list rendering. Both are `DurableStore`s so every write is
/// atomic and a corrupt manifest is backed up (never wiped) rather than losing a long chat. Being an
/// actor makes it the single writer (critique G1).
///
/// Soft-delete is a tombstone on the index entry — the conversation file is kept so a delete can be
/// undone; `hardDelete` (used by "Delete all data") removes the file for good.
public actor ConversationStore {

    /// The base directory holding the conversation records. Exposed (immutable → safe to read across the
    /// actor boundary) so a sibling on-device store can be placed *beside* it — e.g. the tool memory store.
    public nonisolated let directory: URL
    /// The index is one file holding every thread's light projection.
    private let index: DurableStore<ConversationIndexEntry>
    private struct MacRunDeletion: Codable, Hashable, Sendable {
        let workspace: String
        let conversation: UUID
    }
    private let macRunDeletions: DurableStore<MacRunDeletion>
    private let composer: DurableStore<ConversationDraft>
    private var composerCache: [UUID?: ConversationDraft]?
    private var deletedDraftScopes: Set<UUID> = []
    /// Actor isolation alone does not make a read-modify-write transaction atomic: every await into a
    /// `DurableStore` is a reentrancy point. This FIFO gate keeps record + index mutations linearized.
    private var mutationInProgress = false
    private var mutationWaiters: [CheckedContinuation<Void, Never>] = []
    /// Raised before `deleteAll` waits for the mutation lane. Mutations that start after an erase request
    /// are rejected instead of queueing behind it and recreating data after the empty index is committed.
    private var eraseInProgress = false

    /// Store under an explicit directory (tests pass a temp dir; the app passes Application Support).
    public init(directory: URL) {
        self.directory = directory
        self.macRunDeletions = DurableStore(fileURL: directory.appending(component: "mac-run-deletions.json"), version: 1)
        self.index = DurableStore(fileURL: directory.appending(component: "index.json"), version: 1)
        self.composer = DurableStore(fileURL: directory.appending(component: "composer-drafts.json"), version: 1)
    }

    /// Default app location: `<Application Support>/mobileLLM/Conversations`.
    public init() {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let dir = base.appending(component: "ESPA2-Dev").appending(component: "Conversations")
        self.init(directory: dir)
    }

    private func fileURL(for id: UUID) -> URL {
        directory.appending(component: "conversation-\(id.uuidString).json")
    }

    private func recordStore(for id: UUID) -> DurableStore<Conversation> {
        DurableStore(fileURL: fileURL(for: id), version: 1)
    }

    // MARK: - Attachments (image bytes stored as files, never inline in the conversation JSON)

    /// The directory holding attachment image files (`attachments/<uuid>.jpg`) beside the records.
    private var attachmentsDirectory: URL { directory.appending(component: "attachments") }

    private func attachmentURL(for id: UUID) -> URL {
        attachmentsDirectory.appending(component: "\(id.uuidString).jpg")
    }

    /// Persist one attachment's encoded (downscaled JPEG) bytes to disk, keyed by its `ImageRef.id`.
    /// Written before generation so history replay + follow-ups can reload it; kept out of the record
    /// JSON so a record load never drags multi-MB pixels through the decoder.
    public func writeAttachment(_ data: Data, id: UUID) async throws {
        try ensureMutationAllowed()
        await beginMutation()
        defer { endMutation() }
        try FileManager.default.createDirectory(at: attachmentsDirectory, withIntermediateDirectories: true)
        try data.write(to: attachmentURL(for: id), options: .atomic)
    }

    /// Load one attachment's bytes (nil if it was never written / already purged).
    public func attachmentData(_ id: UUID) -> Data? {
        try? Data(contentsOf: attachmentURL(for: id))
    }

    /// Remove the files backing a set of attachment refs. Best-effort — a missing file is already the
    /// desired state. Public because truncation flows (regenerate / edit-and-resend) drop image-bearing
    /// turns from LIVE threads and must purge their pixels too, not just hard-delete.
    public func removeAttachments(_ refs: [ImageRef]) async {
        guard !eraseInProgress else { return }
        await beginMutation()
        defer { endMutation() }
        removeAttachmentsLocked(refs)
    }

    private func removeAttachmentsLocked(_ refs: [ImageRef]) {
        for ref in refs { try? FileManager.default.removeItem(at: attachmentURL(for: ref.id)) }
    }

    // MARK: - Index

    /// The live (non-tombstoned) index entries, newest first, pinned on top — for list rendering.
    public func liveIndex() async -> [ConversationIndexEntry] {
        await index.load()
            .filter { !$0.isDeleted }
            .sorted { a, b in
                if a.pinned != b.pinned { return a.pinned }
                return a.updatedAt > b.updatedAt
            }
    }

    /// The full index, including tombstones (for consistency checks / recovery).
    public func allIndex() async -> [ConversationIndexEntry] { await index.load() }

    private func writeIndex(_ entries: [ConversationIndexEntry]) async throws {
        try await index.save(entries)
    }

    private func upsertIndex(_ entry: ConversationIndexEntry) async throws {
        var entries = await index.load()
        if let i = entries.firstIndex(where: { $0.id == entry.id }) {
            // Preserve any tombstone unless the caller is explicitly reviving it.
            var merged = entry
            merged.deletedAt = entry.deletedAt ?? entries[i].deletedAt
            entries[i] = merged
        } else {
            entries.append(entry)
        }
        try await writeIndex(entries)
    }

    // MARK: - CRUD

    func loadDrafts() async -> [ConversationDraft] {
        guard !eraseInProgress else { return [] }
        await beginMutation()
        defer { endMutation() }
        return Array(await composerRecords().values)
    }

    func saveDraftChanges(_ changes: [ConversationDraftChange]) async throws {
        try ensureMutationAllowed()
        await beginMutation()
        defer { endMutation() }
        try ensureMutationAllowed()
        try await writeDraftChanges(changes)
    }

    private func composerRecords() async -> [UUID?: ConversationDraft] {
        if let composerCache { return composerCache }
        let records = await composer.load()
        let scoped = Dictionary(records.map { ($0.conversationID, $0) }, uniquingKeysWith: { _, last in last })
        composerCache = scoped
        return scoped
    }

    private func writeDraftChanges(_ changes: [ConversationDraftChange]) async throws {
        let previous = await composerRecords()
        var current = previous
        for change in changes {
            let deleted = change.conversationID.map(deletedDraftScopes.contains) ?? false
            current[change.conversationID] = deleted ? nil : change.draft
        }
        guard current != previous else { return }
        try await composer.save(Array(current.values))
        composerCache = current
    }

    private func ensureMutationAllowed() throws {
        if eraseInProgress { throw ConversationEraseInProgressError() }
    }

    private func beginMutation() async {
        if !mutationInProgress {
            mutationInProgress = true
            return
        }
        await withCheckedContinuation { mutationWaiters.append($0) }
    }

    private func endMutation() {
        if mutationWaiters.isEmpty {
            mutationInProgress = false
        } else {
            mutationWaiters.removeFirst().resume()
        }
    }

    private func redactingRunDetails(_ conversation: Conversation) -> Conversation {
        guard conversation.macRunWorkspaces?.isEmpty == false || conversation.botID != nil
        else { return conversation }
        var copy = conversation
        for index in copy.messages.indices where copy.messages[index].role == .assistant {
            copy.messages[index].transfer?.redactLegacyWebDetails()
        }
        return copy
    }

    /// Load one full conversation (nil if missing or tombstoned-and-gone).
    public func load(_ id: UUID) async -> Conversation? {
        await recordStore(for: id).load().first.map(redactingRunDetails)
    }

    /// Load every live conversation, newest first. Bad/missing records are skipped (DurableStore
    /// drops undecodable elements), so one corrupt thread never blocks the rest.
    public func loadAllLive() async -> [Conversation] {
        var result: [Conversation] = []
        for entry in await liveIndex() {
            if let conversation = await load(entry.id) { result.append(conversation) }
        }
        return result
    }

    /// Atomically persist a conversation and refresh its index entry (single-writer autosave path).
    public func save(_ conversation: Conversation) async throws {
        try ensureMutationAllowed()
        await beginMutation()
        defer { endMutation() }
        guard !deletedDraftScopes.contains(conversation.id) else { return }
        try await recordStore(for: conversation.id).save([redactingRunDetails(conversation)])
        try await upsertIndex(conversation.indexEntry)
    }

    /// Soft-delete: tombstone the index entry, keeping the file so the delete can be undone.
    public func softDelete(_ id: UUID) async throws {
        try await setTombstones([id], deleted: true, requiresAll: false)
    }

    /// Undo a soft-delete: clear the tombstone. The full record was never removed.
    public func restore(_ id: UUID) async throws {
        try await setTombstones([id], deleted: false, requiresAll: false)
    }

    /// Commit a Bot's removal or undo with one index write.
    func setTombstones(_ ids: Set<UUID>, deleted: Bool, requiresAll: Bool = true) async throws {
        guard !ids.isEmpty else { return }
        try ensureMutationAllowed()
        await beginMutation()
        defer { endMutation() }
        try ensureMutationAllowed()
        var entries = await index.load()
        let matches = entries.indices.filter { ids.contains(entries[$0].id) && entries[$0].isDeleted != deleted }
        if requiresAll, matches.count != ids.count { throw CocoaError(.fileNoSuchFile) }
        guard !matches.isEmpty else { return }
        let stamp = deleted ? Date() : nil
        for position in matches { entries[position].deletedAt = stamp }
        try await writeIndex(entries)
    }

    /// An Undo can win while an expiry task is waiting for the mutation lane.
    @discardableResult
    func purgeTombstones(_ ids: Set<UUID>) async throws -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        try ensureMutationAllowed()
        await beginMutation()
        defer { endMutation() }
        try ensureMutationAllowed()
        let entries = await index.load()
        let eligible = Set(entries.filter { ids.contains($0.id) && $0.isDeleted }.map(\.id))
        try await hardDeleteLocked(eligible, entries: entries)
        return eligible
    }

    /// Permanently remove a conversation's file, its attachment images, and its index entry (irreversible
    /// — used by "Delete all" and the tombstone sweep). Purging the attachment files with the thread is
    /// the privacy promise: a hard-deleted chat leaves no pixels behind.
    public func hardDelete(_ id: UUID) async throws {
        try ensureMutationAllowed()
        await beginMutation()
        defer { endMutation() }
        try await hardDeleteLocked([id], entries: await index.load())
    }

    /// Only IDs survive local erasure. An offline host can acknowledge its own deletes after relaunch.
    private func queueMacRunDeletions(_ ids: Set<UUID>) async throws {
        var added: Set<MacRunDeletion> = []
        for id in ids {
            for workspace in await load(id)?.macRunWorkspaces ?? [] {
                added.insert(MacRunDeletion(workspace: workspace, conversation: id))
            }
        }
        guard !added.isEmpty else { return }
        let existing = await macRunDeletions.load()
        try await macRunDeletions.save(Array(Set(existing).union(added)))
    }

    public func pendingMacRunDeletions(workspace: String) async -> [UUID] {
        await macRunDeletions.load().filter { $0.workspace == workspace }.map(\.conversation)
    }

    public func acknowledgeMacRunDeletion(workspace: String, conversation: UUID) async throws {
        await beginMutation()
        defer { endMutation() }
        let pending = await macRunDeletions.load()
        try await macRunDeletions.save(pending.filter { $0 != MacRunDeletion(workspace: workspace, conversation: conversation) })
    }

    private func hardDeleteLocked(_ ids: Set<UUID>, entries: [ConversationIndexEntry]) async throws {
        guard !ids.isEmpty else { return }
        try await queueMacRunDeletions(ids)
        try await writeDraftChanges(ids.map { .init(conversationID: $0, draft: nil) })
        try await writeIndex(entries.filter { !ids.contains($0.id) })
        deletedDraftScopes.formUnion(ids)
        for id in ids {
            // Load the record first to find the attachment files before removing its JSON.
            if let conversation = await load(id) {
                removeAttachmentsLocked(conversation.messages.flatMap { $0.attachments ?? [] })
            }
            try? FileManager.default.removeItem(at: fileURL(for: id))
        }
    }

    /// Hard-delete every tombstone whose deletion is older than `age` (the retention window) — the
    /// privacy promise that a soft-deleted chat doesn't linger on disk indefinitely. Returns the swept
    /// ids. `now` is injectable for tests. Live (non-tombstoned) threads are never touched.
    @discardableResult
    public func sweepExpiredTombstones(olderThan age: TimeInterval, now: Date = Date()) async -> [UUID] {
        guard !eraseInProgress else { return [] }
        await beginMutation()
        defer { endMutation() }
        let entries = await index.load()
        let swept = entries.compactMap { entry in
            entry.deletedAt.map { now.timeIntervalSince($0) >= age } == true ? entry.id : nil
        }
        guard (try? await hardDeleteLocked(Set(swept), entries: entries)) != nil else { return [] }
        return swept
    }

    /// Remove every conversation + index + attachment image (Settings → Delete all data).
    public func deleteAll() async throws {
        guard !eraseInProgress else { throw ConversationEraseInProgressError() }
        eraseInProgress = true
        await beginMutation()
        defer {
            composerCache = nil
            eraseInProgress = false
            endMutation()
        }
        try await queueMacRunDeletions(Set(await index.load().map(\.id)))
        let fm = FileManager.default
        var failures: [String] = []

        // Enumerate only names owned by ConversationStore. `memory.json` and `skills.json` deliberately
        // share this directory and must be left for their own stores to erase transactionally.
        do {
            let children = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for url in children where Self.isOwnedConversationArtifact(url) {
                do {
                    try fm.removeItem(at: url)
                } catch {
                    failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // First launch: there is no directory yet, which is already an empty state.
        } catch {
            failures.append("Conversation directory: \(error.localizedDescription)")
        }

        guard failures.isEmpty else { throw ConversationDataDeletionError(failures: failures) }
        deletedDraftScopes.removeAll()
        try await writeIndex([])
    }

    private nonisolated static func isOwnedConversationArtifact(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        if ["attachments", "index.json.corrupt", "index.json.tmp", "composer-drafts.json",
            "composer-drafts.json.corrupt", "composer-drafts.json.tmp"].contains(name) {
            return true
        }
        for suffix in [".json", ".json.corrupt", ".json.tmp"] where name.hasSuffix(suffix) {
            let stem = String(name.dropLast(suffix.count))
            guard stem.hasPrefix("conversation-") else { continue }
            return UUID(uuidString: String(stem.dropFirst("conversation-".count))) != nil
        }
        return false
    }

    // MARK: - Search

    /// Full-text search over titles + message bodies, newest first (DESIGN §4). Empty query → live
    /// index. Titles match from the index alone; body matches load the thread's messages.
    public func search(_ query: String) async -> [ConversationIndexEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return await liveIndex() }
        var hits: [ConversationIndexEntry] = []
        for entry in await liveIndex() {
            if entry.title.lowercased().contains(needle) { hits.append(entry); continue }
            if let conversation = await load(entry.id),
               conversation.messages.contains(where: {
                   $0.answer.lowercased().contains(needle)
                       || ($0.reasoning?.lowercased().contains(needle) ?? false)
               }) {
                hits.append(entry)
            }
        }
        return hits
    }

    /// Total on-disk bytes used by conversation records + their attachment images (Settings → storage).
    public func storageBytes() async -> Int64 {
        var total: Int64 = 0
        let fm = FileManager.default
        for dir in [directory, attachmentsDirectory] {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { continue }
            for url in items {
                total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
        }
        return total
    }
}

#if os(macOS)
extension ConversationStore {
    private func checkedHistoryIndex() throws -> [ConversationIndexEntry] {
        struct Index: Decodable { let version: Int; let records: [ConversationIndexEntry] }
        let url = directory.appending(component: "index.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let file = try JSONDecoder().decode(Index.self, from: Data(contentsOf: url))
        guard file.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
        return file.records
    }

    func importHistory(_ preview: HistoryImport) async throws -> [Conversation] {
        try ensureMutationAllowed()
        await beginMutation()
        defer { endMutation() }
        try ensureMutationAllowed()
        let entries = try checkedHistoryIndex()
        var known = Set<UUID>()
        for entry in entries {
            guard let chat = await load(entry.id) else { throw CocoaError(.fileReadCorruptFile) }
            if let origin = chat.historyOrigin { known.insert(origin.originalID) }
        }
        let additions = preview.chats.filter { $0.historyOrigin.map { !known.contains($0.originalID) } ?? false }
        guard !additions.isEmpty else { return [] }
        let fm = FileManager.default
        var created: [URL] = []
        do {
            for chat in additions {
                let url = fileURL(for: chat.id)
                guard !fm.fileExists(atPath: url.path) else { throw CocoaError(.fileWriteFileExists) }
                for ref in chat.messages.flatMap({ $0.attachments ?? [] }) {
                    guard let bytes = preview.pictures[ref.id] else { throw CocoaError(.fileReadCorruptFile) }
                    try fm.createDirectory(at: attachmentsDirectory, withIntermediateDirectories: true)
                    let path = attachmentURL(for: ref.id)
                    try bytes.write(to: path, options: .withoutOverwriting)
                    created.append(path)
                }
                try await recordStore(for: chat.id).save([chat])
                created.append(url)
            }
            try ensureMutationAllowed()
            try await writeIndex(entries + additions.map(\.indexEntry))
            return additions
        } catch {
            for url in created { try? fm.removeItem(at: url) }
            throw error
        }
    }

    func undoHistory(_ batch: UUID, ids: Set<UUID>) async throws {
        try ensureMutationAllowed()
        await beginMutation()
        defer { endMutation() }
        try ensureMutationAllowed()
        let entries = try checkedHistoryIndex()
        let live = Set(entries.filter { !$0.isDeleted }.map(\.id))
        guard !ids.isEmpty, ids.isSubset(of: live) else { throw CocoaError(.fileNoSuchFile) }
        for id in ids {
            guard let chat = await load(id), let origin = chat.historyOrigin, origin.batch == batch,
                  try chat.historyDigest() == origin.digest else { throw CocoaError(.fileWriteNoPermission) }
        }
        try await hardDeleteLocked(ids, entries: entries)
    }
}
#endif
