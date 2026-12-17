import Foundation
import Darwin
import TerminalDeckNativeCore
import TerminalDeckBackend

@MainActor enum NativeChatOutbox {
    struct Entry: Codable, Sendable {
        var id: String
        var draft: HootComposerDraft
        var context: Data?
        var held: Bool
        var problem: String?
        var deliveryPending: Bool? = nil
        var editedPendingDelivery: Bool? = nil
    }
    struct Saved: Codable, Sendable {
        var name: String
        var entries: [Entry]
        var draft: HootComposerDraft?
        var tabKey: String?
    }
    struct Portable: Codable, Sendable {
        var id: String
        var saved: Saved
    }
    static var defaults: UserDefaults = .standard
    /// Supplied by the app's real data-root owner, never inferred from a Cloud record.
    static var directory: URL?
    private static let prefix = "native.chat.outbox."
    private static let index = prefix + "sessions"
    private struct KeptAttachment { let stamp: String; let file: URL; let keptStamp: String }
    /// Touched only on `writes`: the durable draft files, attachment hashes and copies never run on the main thread
    /// (P2-S8: attaching a large file froze the window while it was hashed and copied).
    nonisolated(unsafe) private static var keptAttachments: [String: KeptAttachment] = [:]
    private static let writes = DispatchQueue(label: "terminaldeck.chat-outbox.writes", qos: .userInitiated)
    /// A value saved in this run whose durable file is still being written: what `load` answers until it lands.
    private static var pending: [String: (generation: Int, saved: Saved)] = [:]
    private static var generation = 0
    /// Every queued draft write has landed (switching the data folder, and tests reading the files directly).
    static func waitForWrites() {
        writes.sync {}
        pending = [:]
    }
    private nonisolated static func stamp(_ file: URL) -> String? {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return CloudConversationFileAccess.stamp(info)
    }
    private nonisolated static func folder(_ id: String, in root: URL) -> URL {
        root.appendingPathComponent(CloudSyncBytes.hash(Data(id.utf8)), isDirectory: true)
    }
    private static func diskEntries() -> [Portable] {
        guard let directory, let children = try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return [] }
        return children.compactMap { child in
            guard (try? child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
                let bytes = try? BackendTaskPersistence(directory: child).readOwnedBytes("draft.json", maximumBytes: 32 * 1024 * 1024),
                let entry = try? JSONDecoder().decode(Portable.self, from: bytes),
                folder(entry.id, in: directory).lastPathComponent == child.lastPathComponent else { return nil }
            return entry
        }
    }
    static var sessions: [String] {
        var seen = Set<String>()
        let ids = (defaults.stringArray(forKey: index) ?? []) + diskEntries().map(\.id).sorted()
        return ids.filter { seen.insert($0).inserted && load($0) != nil }
    }
    static func load(_ id: String) -> Saved? {
        if let value = pending[id]?.saved { return value.entries.isEmpty && value.draft?.canSend != true ? nil : value }
        if let directory, let bytes = try? BackendTaskPersistence(directory: folder(id, in: directory))
            .readOwnedBytes("draft.json", maximumBytes: 32 * 1024 * 1024),
            let value = try? JSONDecoder().decode(Portable.self, from: bytes), value.id == id {
            return value.saved.entries.isEmpty && value.saved.draft?.canSend != true ? nil : value.saved
        }
        guard let data = defaults.data(forKey: prefix + id) else { return nil }
        return try? JSONDecoder().decode(Saved.self, from: data)
    }
    /// Migration reads the native owner's own index. Drafts and their original attachment
    /// bytes now have a durable file source for the existing Cloud file adapter.
    static func use(dataRoot: URL) throws {
        waitForWrites()
        let root = dataRoot.appendingPathComponent("chat-drafts", isDirectory: true)
        directory = root
        for id in defaults.stringArray(forKey: index) ?? [] {
            guard !FileManager.default.fileExists(atPath: folder(id, in: root).appendingPathComponent("draft.json").path),
                let bytes = defaults.data(forKey: prefix + id), let saved = try? JSONDecoder().decode(Saved.self, from: bytes) else { continue }
            try writes.sync { try writePortable(id, saved: saved, directory: root) }
        }
    }
    /// `failed`: told on the main thread when the durable file could not be written (the chat shows its line).
    static func remove(_ id: String, failed: (@MainActor (Error) -> Void)? = nil) {
        // An empty native draft is a value, not an account-wide deletion inferred from a missing file.
        writeSoon(id, saved: .init(name: "", entries: [], draft: nil, tabKey: nil), failed: failed)
        defaults.removeObject(forKey: prefix + id)
        // The index only names candidates; `sessions` adds the drafts on disk and keeps only those that load.
        defaults.set((defaults.stringArray(forKey: index) ?? []).filter { $0 != id }, forKey: index)
    }
    static func save(_ id: String, name: String, entries: [Entry], draft: HootComposerDraft? = nil, tabKey: String? = nil,
                     failed: (@MainActor (Error) -> Void)? = nil) throws {
        let previous = draft == nil || tabKey == nil ? load(id) : nil
        let keptDraft = draft ?? previous?.draft
        if entries.isEmpty && keptDraft?.canSend != true {
            // `sessions` holds an id only when it loads, so this reads one draft, not every draft folder.
            if load(id) != nil { remove(id, failed: failed) }
        } else {
            let saved = Saved(name: name, entries: entries, draft: keptDraft, tabKey: tabKey ?? previous?.tabKey)
            let encoded = try JSONEncoder().encode(saved)
            writeSoon(id, saved: saved, failed: failed)
            defaults.set(encoded, forKey: prefix + id)
            let ids = defaults.stringArray(forKey: index) ?? []
            if !ids.contains(id) { defaults.set(ids + [id], forKey: index) }
        }
    }
    /// The durable file is written off the main thread, in order; until it lands `load` answers from memory.
    private static func writeSoon(_ id: String, saved: Saved, failed: (@MainActor (Error) -> Void)?) {
        guard let directory else { return }
        generation += 1
        let mine = generation
        pending[id] = (mine, saved)
        writes.async {
            let problem: (any Error)? = { do { try writePortable(id, saved: saved, directory: directory); return nil } catch { return error } }()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if pending[id]?.generation == mine { pending[id] = nil }
                    guard let problem else { return }
                    if let failed { failed(problem) } else { _ = CloudSyncDiagnostics.shared.report("Cloud native chat draft", problem) }
                }
            }
        }
    }
    private nonisolated static func writePortable(_ id: String, saved: Saved, directory: URL) throws {
        let root = folder(id, in: directory)
        var kept = saved
        func copyDraft(_ draft: HootComposerDraft) throws -> HootComposerDraft {
            var result = draft
            result.attachments = try draft.attachments.map { attachment in
                let source = attachment.url.resolvingSymlinksInPath()
                let key = root.path + "\n" + source.path
                let current = stamp(source)
                if let kept = keptAttachments[key], (current == nil || current == kept.stamp), stamp(kept.file) == kept.keptStamp {
                    return HootComposerAttachment(url: kept.file, source: attachment.source)
                }
                let hash = try BackendNodelessPackagingFiles.digest(source)
                let destination = root.appendingPathComponent("media/" + hash).appendingPathComponent(source.lastPathComponent)
                if source != destination, !FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700])
                    // The file adapter must never see a half-copied attachment on a slow disk.
                    let temporary = destination.deletingLastPathComponent().appendingPathComponent(".td-cloud-" + UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: temporary) }
                    try FileManager.default.copyItem(at: source, to: temporary)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
                    let output = try FileHandle(forWritingTo: temporary)
                    try output.synchronize(); try output.close()
                    guard try BackendNodelessPackagingFiles.digest(temporary) == hash else { throw CloudFailure.checksumMismatch }
                    if Darwin.link(temporary.path, destination.path) != 0, errno != EEXIST { throw CloudFailure.unavailable }
                    BackendChatMedia.syncFolder(destination.deletingLastPathComponent())
                }
                guard try BackendNodelessPackagingFiles.digest(destination) == hash,
                    let originalStamp = current, let keptStamp = stamp(destination) else { throw CloudFailure.checksumMismatch }
                if keptAttachments.count > 1024 { keptAttachments = [:] }
                keptAttachments[key] = .init(stamp: originalStamp, file: destination, keptStamp: keptStamp)
                return HootComposerAttachment(url: destination, source: attachment.source)
            }
            return result
        }
        if let draft = kept.draft { kept.draft = try copyDraft(draft) }
        for i in kept.entries.indices { kept.entries[i].draft = try copyDraft(kept.entries[i].draft) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(Portable(id: id, saved: kept))
        let store = try BackendTaskPersistence(directory: root, ownership: .exclusive)
        if try store.readOwnedBytes("draft.json", maximumBytes: 32 * 1024 * 1024) != bytes {
            try store.writeBytes("draft.json", data: bytes)
        }
    }
}
