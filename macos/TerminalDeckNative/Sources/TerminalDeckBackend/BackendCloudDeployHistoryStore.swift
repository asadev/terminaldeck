import CryptoKit
import Foundation
import TerminalDeckNativeCore

/// History may contain log excerpts. Carry it only through the existing sealed
/// path, in the same bounded pieces used by the other saved-file owners.
public actor BackendCloudDeployHistoryStore: CloudSecretsLogicalStore, CloudSecretsKeyedStore {
    public nonisolated let sourceId = "deployment-history"
    public nonisolated let inventoryRow = "I21"
    public nonisolated let domain = CloudSecretsDomain.app
    private struct Part: Codable, Equatable {
        var hash: String
        var bytes: Int
        var index: Int
        var count: Int
        var body: Data
    }
    private struct Held: Codable {
        var parts: [String: [Int: Part]] = [:]
    }
    private let stateRoot: URL
    private let read: @Sendable () async throws -> Data
    private let apply: @Sendable (Data) async throws -> CloudApplyStatus
    private let gate: @Sendable () async -> Bool
    private let requireWriter: @Sendable () throws -> Void
    private var keys: CloudSecretsStoreKeys?
    private var held = Held()
    private var failed = false
    private var generation = UUID()

    public init(stateRoot: URL, read: @escaping @Sendable () async throws -> Data,
        apply: @escaping @Sendable (Data) async throws -> CloudApplyStatus,
        gate: @escaping @Sendable () async -> Bool = { true },
        requireWriter: @escaping @Sendable () throws -> Void = {}) {
        self.stateRoot = stateRoot; self.read = read; self.apply = apply
        self.gate = gate; self.requireWriter = requireWriter
    }
    private func file(_ keys: CloudSecretsStoreKeys) -> URL {
        stateRoot.appendingPathComponent(keys.shared(Data(sourceId.utf8)) + ".bin")
    }
    public func use(keys: CloudSecretsStoreKeys?) {
        if !failed, BackendCloudSecretsLean.sameStoreKeys(self.keys, keys, source: sourceId) { return }
        self.keys = keys; held = Held(); failed = false; generation = UUID()
        guard let keys else { return }
        do {
            if let bytes = try BackendAccountFiles.boundedRead(file(keys), maximum: 64 * 1024 * 1024) {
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
        let raw: Data
        do { raw = try await read() } catch CloudFailure.unavailable { throw BackendCloudOwnerNotReady() }
        let bytes = try DeployCloudHistory.encode(DeployCloudHistory.decode(raw))
        _ = try ready(mine)
        let history = try DeployCloudHistory.decode(bytes)
        guard !history.runs.isEmpty || !history.imports.isEmpty else { return [] }
        guard bytes.count <= Int.max - 16_383 else { throw CloudFailure.invalidRequest }
        let hash = CloudSyncBytes.hash(bytes), count = (bytes.count + 16_383) / 16_384
        return try (0..<count).map { index in
            let part = Part(hash: hash, bytes: bytes.count, index: index, count: count,
                body: Data(bytes.dropFirst(index * 16_384).prefix(16_384)))
            return try BackendCloudSecretsRecords.record(sourceId, "history/part/" + String(index), domain, part)
        }
    }
    private func part(_ record: CloudSecretRecord) throws -> Part {
        let part = try BackendCloudSecretsRecords.decode(Part.self, record, source: sourceId, domain: domain)
        guard part.bytes > 0, part.bytes <= Int.max - 16_383, part.count == (part.bytes + 16_383) / 16_384,
            part.index >= 0, part.index < part.count, part.body.count == min(16_384, part.bytes - part.index * 16_384),
            part.hash.count == 64, part.hash.allSatisfy({ $0.isHexDigit }),
            record.recordId == "history/part/" + String(part.index) else { throw CloudFailure.invalidRequest }
        return part
    }
    public func validate(_ record: CloudSecretRecord) throws { _ = try part(record) }
    public func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
        let part = try part(record)
        _ = try ready(); let mine = generation
        if let old = held.parts[part.hash]?[part.index], old != part { throw CloudFailure.idReused }
        // Bound unfinished snapshots without throwing away a completed write.
        if held.parts[part.hash] == nil, held.parts.count >= 2 { held.parts.removeAll() }
        held.parts[part.hash, default: [:]][part.index] = part
        try save()
        guard let parts = held.parts[part.hash], parts.count == part.count else { return .applied }
        var bytes = Data()
        for index in 0..<part.count {
            guard let next = parts[index], next.hash == part.hash, next.bytes == part.bytes, next.count == part.count else { throw CloudFailure.invalidRequest }
            bytes.append(next.body)
        }
        guard bytes.count == part.bytes, CloudSyncBytes.hash(bytes) == part.hash else { throw CloudFailure.checksumMismatch }
        _ = try DeployCloudHistory.decode(bytes)
        _ = try ready(mine)
        let outcome = try await apply(bytes)
        _ = try ready(mine)
        return outcome
    }
    public func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool {
        let part = try part(record)
        _ = try ready(); let mine = generation
        guard held.parts[part.hash]?[part.index] == part else { return false }
        guard let parts = held.parts[part.hash], parts.count == part.count else { return true }
        var bytes = Data()
        for index in 0..<part.count { guard let next = parts[index] else { return false }; bytes.append(next.body) }
        let incoming = try DeployCloudHistory.decode(bytes)
        let currentBytes = try await read()
        let current = try DeployCloudHistory.decode(currentBytes)
        _ = try ready(mine)
        return DeployCloudHistory.contains(incoming, in: current)
    }
    public func itemCount(_ records: [CloudSecretRecord]) -> Int { records.isEmpty ? 0 : 1 }
}
