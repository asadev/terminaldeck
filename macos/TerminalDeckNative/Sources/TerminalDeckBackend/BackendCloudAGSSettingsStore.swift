import CryptoKit
import Foundation
import TerminalDeckNativeCore

public struct BackendCloudFilesWaiting: CloudSecretsSourceWaiting {
    public init() {}
    public var waitingWords: String { "Waiting for your other Macs to understand these files." }
}

/// fix9 join C66: this part of the app is not ready on this Mac yet (a new Mac still starting, a damaged file kept
/// aside). Only this kind waits and is read again at the next sync; the saved-password hand-over goes on.
public struct BackendCloudOwnerNotReady: CloudSecretsSourceWaiting {
    public init() {}
    public var waitingWords: String { "Waiting for this part of the app to be ready on this Mac." }
}

/// The existing sealed graph carries 16 KB pieces. The canonical settings owner
/// re-encrypts the assembled document with this Mac's vault, never the source vault.
public actor BackendCloudAGSSettingsStore: CloudSecretsLogicalStore, CloudSecretsKeyedStore {
    public nonisolated let sourceId = "agent-settings"
    public nonisolated let inventoryRow = "I10"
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
        /// The newest arrival handled here. Older arrivals are superseded and are not kept.
        var floor: Version?
    }
    private let owner: @Sendable () async throws -> BackendAGSStore
    private let stateRoot: URL
    private let gate: @Sendable () async -> Bool
    private let requireWriter: @Sendable () throws -> Void
    private var keys: CloudSecretsStoreKeys?
    private var held = Held()
    private var failed = false
    private var generation = UUID()
    public init(stateRoot: URL, owner: @escaping @Sendable () async throws -> BackendAGSStore,
        gate: @escaping @Sendable () async -> Bool = { true }, requireWriter: @escaping @Sendable () throws -> Void = {}) {
        self.stateRoot = stateRoot; self.owner = owner; self.gate = gate; self.requireWriter = requireWriter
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
        guard await gate() else { throw BackendCloudFilesWaiting() }
        _ = try ready(); let mine = generation
        let settings: BackendAGSStore, untouched: Bool, bytes: Data
        do {
            settings = try await owner()
            untouched = try await settings.cloudSettingsNeverSaved()
            _ = try ready(mine)
            // A newly signed-in Mac has no settings of its own to replace the account.
            if untouched { return [] }
            bytes = try await settings.cloudSettingsBytes()
        } catch CloudFailure.unavailable { throw BackendCloudOwnerNotReady() }
        _ = try ready(mine)
        let hash = CloudSyncBytes.hash(bytes), count = max(1, (bytes.count + 16_383) / 16_384)
        // The base is the owner's current settings, not a different Mac's vault blob. Once this
        // Mac publishes a new version, that version is what it and the Cloud share, so the
        // other Mac's later change applies on top of it instead of being refused for good.
        if held.base == nil { held.base = hash }
        if held.own?.hash != hash {
            let at: Int64
            if let own = held.own { at = max(CloudSyncBytes.now(), own.at + 1) }
            else { at = try await Self.firstVersionDate(settings); _ = try ready(mine) }
            held.own = Version(hash: hash, id: UUID().uuidString.lowercased(), at: at)
            held.base = hash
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
    /// fix11 D10: a Mac's first version is dated by when its settings were last changed on it, not when it was first
    /// read (that made the Mac read last the newest). Unknown = 0, so any Mac whose edit time is known outranks it.
    private static func firstVersionDate(_ settings: BackendAGSStore) async throws -> Int64 {
        let edited = try await settings.cloudSettingsEditedAt() ?? 0
        return min(max(0, edited), CloudSyncBytes.now())
    }
    private func superseded(_ version: Version) -> Bool { held.floor.map { Self.order(version, $0) } ?? false }
    /// Keeps the newest handled version (replays are answered from it) and newer unfinished ones.
    private func prune(_ handled: Version) {
        if held.floor.map({ Self.order($0, handled) }) ?? true { held.floor = handled }
        for (id, parts) in held.parts where id != held.floor?.id {
            if let version = parts.values.first?.version, superseded(version) { held.parts[id] = nil }
        }
        held.outcomes = held.outcomes.filter { held.parts[$0.key] != nil }
    }
    private func part(_ record: CloudSecretRecord) throws -> Part {
        let part = try BackendCloudSecretsRecords.decode(Part.self, record, source: sourceId, domain: domain)
        guard part.version.hash == part.hash, UUID(uuidString: part.version.id) != nil, part.version.at >= 0,
            part.bytes > 0, part.bytes <= 2 * 1024 * 1024, part.count == (part.bytes + 16_383) / 16_384,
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
            let parts = held.parts[part.version.id] ?? [:]
            let bytes = parts.count == part.count ? (0..<part.count).reduce(into: Data()) { $0.append(parts[$1]?.body ?? Data()) } : Data()
            let here = try await owner().cloudSettingsContain(bytes)
            _ = try ready(mine)
            return here ? .alreadyPresent : .keptBoth
        }
        if let old = held.parts[part.version.id]?[part.index], old != part { throw CloudFailure.idReused }
        // A replay of an arrival a newer one already replaced: the newer one decides.
        if held.parts[part.version.id] == nil, superseded(part.version) { return .alreadyPresent }
        held.parts[part.version.id, default: [:]][part.index] = part
        try save()
        guard let parts = held.parts[part.version.id], parts.count == part.count else { return .applied }
        var bytes = Data()
        for index in 0..<part.count {
            guard let next = parts[index], next.version == part.version, next.hash == part.hash, next.bytes == part.bytes, next.count == part.count else { throw CloudFailure.invalidRequest }
            bytes.append(next.body)
        }
        guard bytes.count == part.bytes, CloudSyncBytes.hash(bytes) == part.hash else { throw CloudFailure.checksumMismatch }
        if held.own == nil {
            // fix11 D10: this Mac has its own settings but never published them. Its first version (dated by its last
            // own edit, as capture would) is compared with the arrival, so the newer change wins on both Macs and an
            // arrival is no longer refused only because this Mac never published.
            let settings = try await owner()
            let untouched = try await settings.cloudSettingsNeverSaved()
            _ = try ready(mine)
            if !untouched {
                let current = try await settings.cloudSettingsBytes()
                let at = try await Self.firstVersionDate(settings)
                _ = try ready(mine)
                if held.own == nil {
                    let hash = CloudSyncBytes.hash(current)
                    held.own = Version(hash: hash, id: UUID().uuidString.lowercased(), at: at); held.base = hash
                }
            }
        }
        let older = held.own.map { ($0.at, $0.id) > (part.version.at, part.version.id) } ?? false
        let outcome: CloudApplyStatus
        if older { outcome = .keptBoth }
        else { outcome = try await owner().cloudSettingsApply(bytes, expecting: held.base) }
        _ = try ready(mine)
        if outcome != .keptBoth {
            // Local-only profiles kept beside the arrival are published by the next capture.
            held.base = CloudSyncBytes.hash(try await owner().cloudSettingsBytes()); held.own = part.version
            _ = try ready(mine)
        }
        held.outcomes[part.version.id] = outcome
        prune(part.version)
        try save()
        return outcome
    }
    public func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool {
        let part = try part(record)
        _ = try ready(); let mine = generation
        guard let parts = held.parts[part.version.id], parts[part.index] == part else { return held.parts[part.version.id] == nil && superseded(part.version) }
        guard parts.count == part.count, outcome != .keptBoth,
            held.outcomes[part.version.id] != .keptBoth else { return true }
        var bytes = Data()
        for index in 0..<part.count { guard let next = parts[index] else { return false }; bytes.append(next.body) }
        let here = try await owner().cloudSettingsContain(bytes)
        _ = try ready(mine)
        return here
    }
    public func itemCount(_ records: [CloudSecretRecord]) -> Int { records.isEmpty ? 0 : 1 }
}
