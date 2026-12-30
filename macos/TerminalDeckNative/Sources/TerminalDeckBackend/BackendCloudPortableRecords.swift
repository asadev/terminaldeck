import Foundation
import TerminalDeckNativeCore

/// A removal made inside Terminal Deck (the person's remove button or an AI's tool) travels to
/// every Mac (delete rule 2-3). A file edited by hand never posts here, so that stays a
/// this-Mac-only absence (rule 1). These kinds have no Bin rows; the removal itself travels.
public enum BackendCloudPortableRemovals {
    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var pending: [String: [String: Double]] = [:]
    }
    private static let box = Box()
    public static func removed(_ source: String, key: String, at: Double = Double(CloudSyncBytes.now())) {
        requeue(source, key: key, at: at)
        BackendCloudPortableChanges.changed(source)
    }
    /// Kept for a later look without waking the source again.
    static func requeue(_ source: String, key: String, at: Double) {
        box.lock.lock(); box.pending[source, default: [:]][key] = max(at, box.pending[source]?[key] ?? 0); box.lock.unlock()
    }
    static func take(_ source: String) -> [String: Double] {
        box.lock.lock(); defer { box.lock.unlock() }
        return box.pending.removeValue(forKey: source) ?? [:]
    }
}

/// Each document is sealed and chunked by the existing saved-settings carrier.
/// Items merge separately; missing files stay missing on this Mac after restart.
/// fix11 C29: what the sealed carrier needs from its records owner for "Not on this Mac · Bring back" (delete
/// rule 1): the items removed by hand here, the plain name of one, and placing the Cloud's copy again.
public struct BackendCloudPortableAbsences: Sendable {
    let list: @Sendable () async throws -> [String: Double]
    let name: @Sendable (String, NativeRPCValue) async -> String?
    let bringBack: @Sendable (String, NativeRPCValue) async throws -> Void
}

public actor BackendCloudPortableRecords {
    public typealias Read = @Sendable () async throws -> [String: NativeRPCValue]
    public typealias Write = @Sendable (String, NativeRPCValue, NativeRPCValue?, Double) async throws -> Void
    public typealias Remove = @Sendable (String, NativeRPCValue?) async throws -> Void
    public nonisolated let source: String
    private let read: Read
    private let write: Write
    private let remove: Remove?
    private let removalKey: @Sendable (String) async throws -> String?
    private let shown: @Sendable () async -> Void
    /// fix11 C29: the plain name an item removed by hand is listed under; nil = never listed (its absence is not a
    /// by-hand removal, or it cannot come back on this Mac now). No name at all = this kind lists nothing.
    private nonisolated let name: (@Sendable (String, NativeRPCValue) async -> String?)?
    private var known: Set<String> = []
    private var absent: Set<String> = []
    /// fix11 C29: when this Mac first saw each by-hand absence.
    private var since: [String: Double] = [:]
    /// Items removed inside the app, here or on another Mac, with the time of the removal.
    private var removed: [String: Double] = [:]
    private var marks: URL?
    private struct Marks: Codable, Equatable { var known: Set<String>; var absent: Set<String>; var removed: [String: Double]?; var since: [String: Double]? }
    public init(source: String, read: @escaping Read, write: @escaping Write, remove: Remove? = nil,
        removalKey: @escaping @Sendable (String) async throws -> String? = { $0 },
        shown: @escaping @Sendable () async -> Void = {},
        name: (@Sendable (String, NativeRPCValue) async -> String?)? = nil) {
        self.source = source; self.read = read; self.write = write; self.remove = remove; self.removalKey = removalKey; self.shown = shown
        self.name = name
    }
    public nonisolated func sealedStore(stateRoot: URL, inventoryRow: String = "I10", gate: @escaping @Sendable () async -> Bool = { true },
        requireWriter: @escaping @Sendable () throws -> Void = {}) -> BackendCloudPortableSettingsStore {
        .init(sourceId: source, inventoryRow: inventoryRow, stateRoot: stateRoot,
            read: { try await self.prepare(stateRoot); return try await self.snapshot() },
            apply: { bytes in try await self.prepare(stateRoot); return try await self.apply(bytes) },
            verify: { bytes in try await self.prepare(stateRoot); return try await self.verify(bytes) },
            gate: gate, requireWriter: requireWriter,
            absences: name == nil ? nil : .init(
                list: { try await self.prepare(stateRoot); return try await self.byHandAbsences() },
                name: { id, entry in await self.listedName(id, entry) },
                bringBack: { id, entry in try await self.prepare(stateRoot); try await self.bringBack(id, entry) }))
    }
    func prepare(_ stateRoot: URL) throws {
        let file = stateRoot.appendingPathComponent("device-absences.json")
        if let marks { guard marks == file else { throw CloudFailure.invalidRequest }; return }
        if FileManager.default.fileExists(atPath: file.path) {
            let bytes = try Data(contentsOf: file)
            let old = try JSONDecoder().decode(Marks.self, from: bytes); known = old.known; absent = old.absent; removed = old.removed ?? [:]
            since = old.since ?? [:]
        }
        marks = file
    }
    private func saveMarks() throws {
        if let marks {
            try BackendAccountFiles.writeAtomic(JSONEncoder().encode(Marks(known: known, absent: absent, removed: removed.isEmpty ? nil : removed,
                since: since.isEmpty ? nil : since)), to: marks)
        }
    }
    private static func at(_ entry: NativeRPCValue?) -> Double { entry?["at"].number ?? 0 }
    private func current() async throws -> [String: NativeRPCValue] {
        let values = try await read()
        let ids = Set(values.keys)
        var nextRemoved = removed
        for (key, at) in BackendCloudPortableRemovals.take(source) {
            // Another owner's removal, or one read before the owner finished it: kept for the next look.
            guard let id = try await removalKey(key) else { BackendCloudPortableRemovals.requeue(source, key: key, at: at); continue }
            if let value = values[id] {
                if Self.at(value) <= at { BackendCloudPortableRemovals.requeue(source, key: key, at: at) }
                continue
            }
            nextRemoved[id] = max(at, nextRemoved[id] ?? 0)
        }
        // An item placed again after its removal is a newer version, not a removed one.
        nextRemoved = nextRemoved.filter { id, at in values[id].map { Self.at($0) <= at } ?? true }
        let nextAbsent = absent.union(known.subtracting(ids)).subtracting(ids).subtracting(nextRemoved.keys)
        // fix11 C29: the date the Bring back row shows is when this Mac first saw the item gone.
        // Only kinds that list these rows keep the dates.
        var nextSince: [String: Double] = name == nil ? [:] : since.filter { nextAbsent.contains($0.key) }
        let seen = Double(CloudSyncBytes.now())
        if name != nil { for id in nextAbsent where nextSince[id] == nil { nextSince[id] = seen } }
        if known != known.union(ids) || absent != nextAbsent || removed != nextRemoved || since != nextSince {
            known.formUnion(ids); absent = nextAbsent; removed = nextRemoved; since = nextSince
            try saveMarks()
        }
        return values
    }
    /// fix11 C29: the items removed by hand on this Mac (delete rule 1), with when this Mac saw each gone.
    func byHandAbsences() async throws -> [String: Double] {
        _ = try await current()
        return Dictionary(uniqueKeysWithValues: absent.map { ($0, since[$0] ?? 0) })
    }
    func listedName(_ id: String, _ entry: NativeRPCValue) async -> String? {
        guard let name else { return nil }
        return await name(id, entry)
    }
    /// fix11 C29: "Bring back": the Cloud's copy is placed here again and the item travels as before.
    func bringBack(_ id: String, _ entry: NativeRPCValue) async throws {
        let local = try await current()
        guard absent.contains(id) else { return }
        if local[id] == nil { try await write(id, entry["value"], nil, Self.at(entry)) }
        absent.remove(id); since[id] = nil
        try saveMarks()
        _ = try await current(); await shown()
        BackendCloudPortableChanges.changed(source)
    }
    public func snapshot() async throws -> Data {
        var values = try await current()
        for (id, at) in removed where values[id] == nil && remove != nil {
            values[id] = .object([.init("at", .number(at)), .init("removed", .bool(true)), .init("value", .object([]))])
        }
        let document = NativeRPCValue.object(values.map { .init($0.key, $0.value) })
        // Owners may reconstruct the same object in a different field order after
        // import. Canonical bytes keep that from becoming another local version.
        return try Self.sortedObjects(document).encodedJSON()
    }
    private static func sortedObjects(_ value: NativeRPCValue) -> NativeRPCValue {
        switch value {
        case .object(let fields):
            return .object(fields.sorted { $0.key < $1.key }.map { .init($0.key, sortedObjects($0.value)) })
        case .array(let values):
            return .array(values.map(sortedObjects))
        default:
            return value
        }
    }
    private func decoded(_ bytes: Data) throws -> [String: NativeRPCValue] {
        let document = try NativeRPCValue.parseJSON(bytes, maximumBytes: max(bytes.count, 1))
        guard let fields = document.fields, Set(fields.map(\.key)).count == fields.count else { throw CloudFailure.invalidRequest }
        for field in fields {
            guard let at = field.value["at"].number, at.isFinite, at >= 0,
                field.value["value"].fields != nil,
                field.value["removed"].isNullish || field.value["removed"].bool != nil else { throw CloudFailure.invalidRequest }
        }
        return Dictionary(uniqueKeysWithValues: fields.map { ($0.key, $0.value) })
    }
    private static func waits(_ error: Error) -> Bool {
        error is CloudRecordRefusal || (error as? CloudFailure) == .unavailable
    }
    /// Each item is placed on its own: one that waits (its project folder or agent is not on
    /// this Mac yet) never holds back the others. Newer here or removed by hand here is not a conflict.
    public func apply(_ bytes: Data) async throws -> CloudApplyStatus {
        let incoming = try decoded(bytes)
        var local = try await current()
        var conflict = false, changed = false, waiting = false, marked = false
        for (id, wanted) in incoming.sorted(by: { $0.key < $1.key }) {
            let at = Self.at(wanted), existing = local[id]
            if wanted["removed"].bool == true {
                guard let remove else { continue }
                if let existing {
                    if Self.at(existing) > at { continue }
                    do { try await remove(id, existing["value"]) } catch let error where Self.waits(error) { waiting = true; continue }
                    local[id] = nil; changed = true
                }
                if (removed[id] ?? -1) < at { removed[id] = at; absent.remove(id); marked = true }
                continue
            }
            if absent.contains(id) { continue }
            if let gone = removed[id], gone >= at, existing == nil { continue }
            if existing?["value"] == wanted["value"] { continue }
            if let existing {
                if Self.at(existing) > at { continue }
                if Self.at(existing) == at { conflict = true; continue }
            }
            do { try await write(id, wanted["value"], existing?["value"], at) } catch let error where Self.waits(error) { waiting = true; continue }
            changed = true
        }
        if marked { try saveMarks() }
        if changed { _ = try await current(); await shown() }
        if waiting { throw CloudRecordRefusal(reason: "Some items wait for their project folder or agent on this Mac.") }
        return conflict ? .keptBoth : changed ? .applied : .alreadyPresent
    }
    public func verify(_ bytes: Data) async throws -> Bool {
        let wanted = try decoded(bytes), actual = try await current()
        return wanted.allSatisfy { id, entry in
            if entry["removed"].bool == true { return remove == nil || actual[id] == nil || Self.at(actual[id]) > Self.at(entry) }
            return absent.contains(id) || (removed[id] ?? -1) >= Self.at(entry) || actual[id]?["value"] == entry["value"]
                || (actual[id]?["at"].number ?? -1) >= (entry["at"].number ?? 0)
        }
    }
    static func entry(_ value: NativeRPCValue, at: Double) -> NativeRPCValue {
        .object([.init("at", .number(at)), .init("value", value)])
    }
    public static func customAgents(_ owner: BackendCustomAgentsStore,
        requiringWriter: @escaping @Sendable () throws -> Void = {},
        shown: @escaping @Sendable () async -> Void = {}) -> BackendCloudPortableRecords {
        .init(source: "custom-cli-agents", read: {
            await owner.cloudPortableRecords().mapValues { entry($0, at: $0["addedAt"].number ?? 0) }
        }, write: { id, value, expecting, _ in try await owner.cloudPortableWrite(id, value: value, expecting: expecting, requiringWriter: requiringWriter) },
        remove: { id, expecting in try await owner.cloudPortableRemove(id, expecting: expecting, requiringWriter: requiringWriter) },
        removalKey: { key in BackendCustomAgentsStore.removalID(key, file: owner.file) }, shown: shown,
        name: { _, entry in
            // fix11 C29: listed by the name he gave it.
            entry["value"]["label"].string.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        })
    }
    public static func dashboards(_ owner: BackendDashboardStore,
        projects: @escaping @Sendable () async throws -> [BackendCloudBrainProjectRoot],
        requiringWriter: @escaping @Sendable () throws -> Void = {},
        shown: @escaping @Sendable () async -> Void = {}) -> BackendCloudPortableRecords {
        .init(source: "dashboard-layouts", read: { try await owner.cloudPortableEntries(projects: projects()) }, write: { id, value, expecting, at in
            guard let project = try await projects().first(where: { $0.projectId + "/" + $0.rootId == id }) else {
                throw CloudRecordRefusal(reason: "This dashboard waits for its project folder on this Mac.")
            }
            try await owner.cloudPortableWrite(projectPath: project.path.path, value: value, expecting: expecting, at: at, requiringWriter: requiringWriter)
        }, remove: { id, expecting in
            guard let project = try await projects().first(where: { $0.projectId + "/" + $0.rootId == id }) else {
                throw CloudRecordRefusal(reason: "This dashboard waits for its project folder on this Mac.")
            }
            try await owner.cloudPortableRemove(projectPath: project.path.path, expecting: expecting, requiringWriter: requiringWriter)
        }, removalKey: { path in
            let wanted = URL(fileURLWithPath: path).standardizedFileURL.path
            return try await projects().first(where: { $0.path.standardizedFileURL.path == wanted }).map { $0.projectId + "/" + $0.rootId }
        }, shown: shown, name: { id, _ in
            // fix11 C29: only while its project folder is on this Mac (otherwise it cannot come back here), by that
            // folder's name.
            guard let project = try? await projects().first(where: { $0.projectId + "/" + $0.rootId == id }) else { return nil }
            return "Dashboard of " + project.path.lastPathComponent
        })
    }
    public static func routineReports(_ owner: BackendRoutines21Reports,
        projects: @escaping @Sendable () async throws -> [BackendCloudBrainProjectRoot] = { [] },
        requiringWriter: @escaping @Sendable () throws -> Void = {},
        shown: @escaping @Sendable () async -> Void = {}) -> BackendCloudPortableRecords {
        .init(source: "routine-report-history", read: { try await owner.cloudPortableEntries(projects: projects()) },
            write: { id, value, expecting, at in try await owner.cloudPortableWrite(id, value: value, expecting: expecting, projects: projects(), at: at, requiringWriter: requiringWriter) }, shown: shown)
    }
    static func portableHome(_ value: NativeRPCValue, fields: [String], importing: Bool) -> NativeRPCValue {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return fields.reduce(value) { current, key in
            guard let path = current[key].string else { return current }
            if importing, path == "~" || path.hasPrefix("~/") { return current.setting(key, .string(home + String(path.dropFirst()))) }
            if !importing, path == home || path.hasPrefix(home + "/") { return current.setting(key, .string("~" + String(path.dropFirst(home.count)))) }
            return current
        }
    }
}
