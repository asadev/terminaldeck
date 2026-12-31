import CryptoKit
import Foundation
import TerminalDeckNativeCore

/// The existing sealed graph carries 16 KB pieces. Retained pieces use this Mac's
/// account key; only the canonical owner places the assembled document.
public actor BackendCloudPortableSettingsStore: CloudSecretsLogicalStore, CloudSecretsKeyedStore {
    public nonisolated let sourceId: String
    public nonisolated let inventoryRow: String
    public nonisolated let domain = CloudSecretsDomain.app
    struct Version: Codable, Equatable {
        let hash: String
        let id: String
        let at: Int64
    }
    struct Part: Codable, Equatable {
        let version: Version
        let hash: String
        let bytes: Int
        let index: Int
        let count: Int
        let body: Data
    }
    struct Held: Codable {
        var parts: [String: [Int: Part]] = [:]
        var base: String?
        var own: Version?
        var outcomes: [String: CloudApplyStatus] = [:]
        /// The newest arrival placed here. Older arrivals are superseded and are not kept.
        var floor: Version?
    }
    private let read: @Sendable () async throws -> Data
    private let apply: @Sendable (Data) async throws -> CloudApplyStatus
    private let verifyValue: @Sendable (Data) async throws -> Bool
    private let stateRoot: URL
    private let gate: @Sendable () async -> Bool
    private let requireWriter: @Sendable () throws -> Void
    private let absences: BackendCloudPortableAbsences?
    private var keys: CloudSecretsStoreKeys?
    private var held = Held()
    private var failed = false
    private var generation = UUID()
    public init(sourceId: String, inventoryRow: String = "I10", stateRoot: URL, read: @escaping @Sendable () async throws -> Data,
        apply: @escaping @Sendable (Data) async throws -> CloudApplyStatus,
        verify: @escaping @Sendable (Data) async throws -> Bool,
        gate: @escaping @Sendable () async -> Bool = { true }, requireWriter: @escaping @Sendable () throws -> Void = {},
        absences: BackendCloudPortableAbsences? = nil) {
        self.sourceId = sourceId; self.inventoryRow = inventoryRow; self.stateRoot = stateRoot; self.read = read; self.apply = apply
        self.gate = gate; self.requireWriter = requireWriter; self.verifyValue = verify; self.absences = absences
    }
    private func file(_ keys: CloudSecretsStoreKeys) -> URL {
        stateRoot.appendingPathComponent(keys.shared(Data(sourceId.utf8)) + ".bin")
    }
    public func use(keys: CloudSecretsStoreKeys?) {
        if !failed, BackendCloudSecretsLean.sameStoreKeys(self.keys, keys, source: sourceId) { return }
        self.keys = keys; held = Held(); failed = false; generation = UUID()
        guard let keys else { return }
        do {
            if let bytes = try BackendAccountFiles.boundedRead(file(keys), maximum: Int.max) {
                held = try JSONDecoder().decode(Held.self, from: AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: keys.local))
            }
        } catch { failed = true }
    }
    private func ready(_ expected: UUID? = nil) throws -> CloudSecretsStoreKeys {
        guard let keys, !failed, expected == nil || expected == generation else { throw CloudFailure.secretsLocked }
        try requireWriter(); return keys
    }
    private func save() throws {
        let keys = try ready()
        guard let bytes = try AES.GCM.seal(JSONEncoder().encode(held), using: keys.local).combined else { throw CloudFailure.secretsLocked }
        try BackendArrivalW3Keys.withCurrentOwnerMutation {
            try requireWriter(); try BackendAccountFiles.writeAtomic(bytes, to: file(keys))
        }
    }
    public func capture() async throws -> [CloudSecretRecord] {
        _ = try ready(); let mine = generation
        let open = await gate()
        _ = try ready(mine)
        guard open else { throw BackendCloudFilesWaiting() }
        // A retained arrival is retried without needing the originating Mac online. Only the
        // newest complete one matters: each version is the whole document. A retry that still
        // cannot place never stops this Mac's own changes from being captured.
        if prune() { try save() }
        if let version = newestPending() {
            do { _ = try await attempt(version, generation: mine) }
            catch { _ = try ready(mine) }
            _ = try ready(mine)
        }
        let bytes: Data
        do { bytes = try await read() } catch CloudFailure.unavailable { throw BackendCloudOwnerNotReady() }
        _ = try ready(mine)
        let document = try NativeRPCValue.parseJSON(bytes, maximumBytes: max(bytes.count, 1))
        if document.fields?.isEmpty == true || document.elements?.isEmpty == true { return [] }
        let hash = CloudSyncBytes.hash(bytes), count = max(1, (bytes.count + 16_383) / 16_384)
        // The base is the owner's current settings, not a different Mac's vault blob.
        if held.base == nil { held.base = hash }
        if held.own?.hash != hash {
            held.own = Version(hash: hash, id: UUID().uuidString.lowercased(), at: max(CloudSyncBytes.now(), (held.own?.at ?? 0) + 1))
            try save()
        }
        guard let version = held.own else { throw CloudFailure.unavailable }
        return try (0..<count).map { index in
            let part = Part(version: version, hash: hash, bytes: bytes.count, index: index, count: count,
                body: Data(bytes.dropFirst(index * 16_384).prefix(16_384)))
            return try BackendCloudSecretsRecords.record(sourceId, "settings/part/" + String(index), domain, part)
        }
    }
    private static func order(_ a: Version, _ b: Version) -> Bool { (a.at, a.id) < (b.at, b.id) }
    private func complete(_ id: String) -> Version? {
        guard let parts = held.parts[id], let first = parts.values.first, parts.count == first.count else { return nil }
        return first.version
    }
    private func newestPending() -> Version? {
        held.parts.keys.compactMap { held.outcomes[$0] == nil ? complete($0) : nil }
            .filter { version in held.floor.map { !Self.order(version, $0) } ?? true }.max(by: Self.order)
    }
    /// A version older than the newest one placed, or than a newer complete one waiting, is superseded.
    private func superseded(_ version: Version) -> Bool {
        if let floor = held.floor, Self.order(version, floor) { return true }
        if let pending = newestPending(), Self.order(version, pending) { return true }
        return false
    }
    /// Keeps the newest placed version (replays are answered from it), the newest complete
    /// waiting one, and incomplete ones newer than both; everything older is dropped.
    private func prune() -> Bool {
        let placed = held.parts.keys.compactMap { held.outcomes[$0] != nil ? held.parts[$0]?.values.first?.version : nil }.max(by: Self.order)
        if let placed, held.floor.map({ Self.order($0, placed) }) ?? true { held.floor = placed }
        let pending = newestPending()
        var dropped = false
        for (id, parts) in held.parts {
            guard let version = parts.values.first?.version, version.id != held.floor?.id, version.id != pending?.id else { continue }
            if superseded(version) || held.outcomes[id] != nil { held.parts[id] = nil; dropped = true }
        }
        let outcomes = held.outcomes.filter { held.parts[$0.key] != nil }
        if outcomes.count != held.outcomes.count { held.outcomes = outcomes; dropped = true }
        return dropped
    }
    private func part(_ record: CloudSecretRecord) throws -> Part {
        let part = try BackendCloudSecretsRecords.decode(Part.self, record, source: sourceId, domain: domain)
        guard part.version.hash == part.hash, UUID(uuidString: part.version.id) != nil, part.version.at >= 0,
            part.bytes > 0, part.bytes <= Int.max - 16_383, part.count == (part.bytes + 16_383) / 16_384,
            part.index >= 0, part.index < part.count, part.body.count == min(16_384, part.bytes - part.index * 16_384),
            part.hash.count == 64, part.hash.allSatisfy({ $0.isHexDigit }),
            record.recordId == "settings/part/" + String(part.index) else { throw CloudFailure.invalidRequest }
        return part
    }
    public func validate(_ record: CloudSecretRecord) throws { _ = try part(record) }
    public func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
        let part = try part(record)
        _ = try ready(); let mine = generation
        if held.outcomes[part.version.id] != nil {
            let current = try await read()
            _ = try ready(mine)
            return CloudSyncBytes.hash(current) == part.hash ? .alreadyPresent : .keptBoth
        }
        if let old = held.parts[part.version.id]?[part.index], old != part { throw CloudFailure.idReused }
        // A replay of an arrival a newer one already replaced: the newer one decides.
        if held.parts[part.version.id] == nil, superseded(part.version) { return .alreadyPresent }
        held.parts[part.version.id, default: [:]][part.index] = part
        _ = prune()
        try save()
        guard held.parts[part.version.id]?.count == part.count else { return .applied }
        return try await attempt(part.version, generation: mine)
    }
    private func assembled(_ version: Version) throws -> Data {
        guard let parts = held.parts[version.id], let first = parts.values.first, parts.count == first.count else { throw CloudFailure.unavailable }
        var bytes = Data()
        for index in 0..<first.count {
            guard let next = parts[index], next.version == version, next.hash == first.hash,
                next.bytes == first.bytes, next.count == first.count else { throw CloudFailure.invalidRequest }
            bytes.append(next.body)
        }
        guard bytes.count == first.bytes, CloudSyncBytes.hash(bytes) == first.hash else { throw CloudFailure.checksumMismatch }
        return bytes
    }
    private func attempt(_ version: Version, generation mine: UUID) async throws -> CloudApplyStatus {
        _ = try ready(mine)
        let bytes = try assembled(version)
        let outcome: CloudApplyStatus
        do { outcome = try await apply(bytes) }
        catch {
            _ = try ready(mine)
            // Only an unavailable owner/dependency waits. Bad data and denied writes still fail.
            if error is CloudRecordRefusal { return .keptBoth }
            if let failure = error as? CloudFailure, failure == .unavailable { return .keptBoth }
            throw error
        }
        _ = try ready(mine)
        if outcome != .keptBoth { held.base = version.hash; held.own = version }
        held.outcomes[version.id] = outcome
        _ = prune()
        try save()
        return outcome
    }
    public func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool {
        let part = try part(record)
        _ = try ready(); let mine = generation
        guard held.parts[part.version.id]?[part.index] == part else { return held.parts[part.version.id] == nil && superseded(part.version) }
        guard held.parts[part.version.id]?.count == part.count else { return true }
        // Custody of all authenticated pieces is durable while the owner is not ready.
        if held.outcomes[part.version.id] == nil { _ = try assembled(part.version); return true }
        guard outcome != .keptBoth, held.outcomes[part.version.id] != .keptBoth else { return true }
        var bytes = Data()
        for index in 0..<part.count {
            guard let next = held.parts[part.version.id]?[index] else { return false }
            bytes.append(next.body)
        }
        let valid = try await verifyValue(bytes)
        _ = try ready(mine)
        return valid
    }
    public func itemCount(_ records: [CloudSecretRecord]) -> Int { records.isEmpty ? 0 : 1 }

    /// fix11 C29: the Cloud's copy of each item: the newest other Mac's document held here (placed, or waiting).
    private func cloudCopy() throws -> [String: NativeRPCValue] {
        guard keys != nil, !failed, let version = newestPending() ?? held.floor else { return [:] }
        let bytes = try assembled(version)
        let document = try NativeRPCValue.parseJSON(bytes, maximumBytes: max(bytes.count, 1))
        var copy: [String: NativeRPCValue] = [:]
        for field in document.fields ?? [] where field.value["removed"].bool != true && field.value["value"].fields != nil { copy[field.key] = field.value }
        return copy
    }
}

/// fix11 C29: "Not on this Mac · Bring back" for the portable kinds (delete rule 1). They have no Bin and no delete
/// buttons here: a removal inside the app already travels with its time (BackendCloudPortableRemovals).
extension BackendCloudPortableSettingsStore: CloudDeleteOwning {
    public func notHere() async throws -> [CloudNotHereItem] {
        guard let absences else { return [] }
        // A page read never fails because of these rows: nothing readable lists nothing.
        guard let gone = try? await absences.list(), !gone.isEmpty, let copy = try? cloudCopy() else { return [] }
        var items: [CloudNotHereItem] = []
        for (id, since) in gone.sorted(by: { $0.key < $1.key }) {
            guard let entry = copy[id], let name = await absences.name(id, entry) else { continue }
            items.append(.init(item: .init(id: id, kind: sourceId, name: name), mark: .notOnThisMac, at: Int64(since)))
        }
        return items
    }
    public func bringBack(_ items: [CloudDeleteItem], to destination: CloudBringBackDestination) async throws -> [CloudDeleteItem] {
        guard destination == .thisMac, let absences else { return [] }
        let copy = try cloudCopy()
        var done: [CloudDeleteItem] = [], problem: (any Error)?
        for item in items where item.kind == sourceId {
            guard let entry = copy[item.id] else { continue }
            do { try await absences.bringBack(item.id, entry); done.append(item) } catch { problem = problem ?? error }
        }
        if done.isEmpty, let problem { throw problem }
        return done
    }
    public func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by: CloudDeleteActor) async throws -> CloudBinGroup {
        throw CloudFailure.unavailable
    }
    public func binGroups() async throws -> [CloudBinGroup] { [] }
    public func putBackGroup(_ group: String) async throws -> [CloudDeleteItem] { [] }
    public func deleteForGood(_ items: [CloudDeleteItem]) async throws {}
    public func canDeleteEverywhere() async -> Bool { false }
}
