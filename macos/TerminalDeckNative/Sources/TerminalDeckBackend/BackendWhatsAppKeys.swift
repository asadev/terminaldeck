import Foundation
import CryptoKit
import Security
import TerminalDeckNativeCore

/// WhatsApp agents' keys (DESIGN-WHATSAPP.md section 5): each key is one of the keys that travel with saved passwords,
/// store "whatsapp" (domain `whatsapp`), one record per WhatsApp agent. On this computer a key lives only in its own
/// Keychain item; it is never written to a plain file, a log line, an error, a test output or a picture.

/// Where this computer keeps the keys. `ready` false = not open yet (the store then says "locked", never "none").
public protocol WhatsAppKeyKeeping: Sendable {
    /// Synchronous final-commit capability. Concrete keepers share this lease with
    /// every ordinary write; a legacy conformer cannot claim this capability.
    func arrivalWithKeyMutation<T>(_ operation: () throws -> T) throws -> T
    func ready() async -> Bool
    func ids() async throws -> [String]
    func key(_ id: String) async throws -> String?
    func setKey(_ key: String, for id: String) async throws
    /// Sets only when the item is absent (an arrival never overwrites his own).
    func insertIfAbsent(_ key: String, for id: String) async throws -> Bool
    /// Removes only while the key is still `expecting` (the delete rule's compare-and-remove); true when gone.
    func remove(_ id: String, expecting: String?) async throws -> Bool
}

public extension WhatsAppKeyKeeping {
    /// Preserve source compatibility for older injected keepers, without pretending
    /// that they acquired the concrete writer's commit lease.
    func arrivalWithKeyMutation<T>(_ operation: () throws -> T) throws -> T {
        throw BackendArrivalW3Keys.Failure.ownerUnavailable
    }
}

/// The keeper's synchronous commit lease is also used by the generic G24 door.
/// The actor owns values; this lease extends its exclusion to that synchronous door,
/// without ever holding a lock across an await or creating another keys owner.
private final class WhatsAppKeyMutationLease: @unchecked Sendable {
    private let lock = NSRecursiveLock()

    func withMutation<T>(_ operation: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try checked(operation)
    }

    private func checked<T>(_ operation: () throws -> T) throws -> T {
        let deletion = BackendArrivalW3Keys.keeperLease
        if let account = CloudArrivalWriteLifetime.current {
            if let keys = BackendArrivalW3Keys.mutationAuthority, keys.account !== account {
                throw BackendArrivalW3Keys.Failure.changed
            }
            if let chats = BackendArrivalW4AI.mutationAuthority, chats.lifetime !== account {
                throw BackendArrivalW3Keys.Failure.changed
            }
            if let deletion, deletion.account !== account { throw BackendArrivalW3Keys.Failure.changed }
        }
        if let keys = BackendArrivalW3Keys.mutationAuthority,
           let chats = BackendArrivalW4AI.mutationAuthority, keys.account !== chats.lifetime {
            throw BackendArrivalW3Keys.Failure.changed
        }
        guard let chats = BackendArrivalW4AI.mutationAuthority else {
            return try BackendArrivalW3Keys.withCurrentOwnerMutation(operation)
        }
        if let deletion, deletion.account !== chats.lifetime { throw BackendArrivalW3Keys.Failure.changed }
        if BackendArrivalW3Keys.mutationAuthority != nil {
            // W4's combined path acquires the same account and both attachments.
            return try chats.withMutation(operation)
        }
        // With no paired W3 scope, W4's ordinary helper would skip S15's delete
        // lease/additional owner checks. Enter S15 once, then only W4's attachment
        // under that identical already-held account; no recursive account lock.
        return try CloudArrivalWriteLifetime.$current.withValue(chats.lifetime) {
            try BackendArrivalW3Keys.withCurrentOwnerMutation {
                try chats.withAttachmentMutation(under: chats.lifetime, operation)
            }
        }
    }
}

private enum WhatsAppKeyComparison {
    struct Expected: Sendable {
        let id: String
        let key: String
    }
    enum Failure: Error { case changed }
    @TaskLocal static var expected: Expected?
}

/// The Keychain keeper: one generic-password item per WhatsApp agent, service "<app> WhatsApp", account = the agent's id.
/// Never asks the person (no Keychain prompt); readable after the first unlock, this device only (Cloud carries it on).
public actor BackendWhatsAppKeychain: WhatsAppKeyKeeping {
    public let service: String
    private let mutation = WhatsAppKeyMutationLease()
    private let access: Access

    /// Only the native calls are injectable. Production always uses Security; test
    /// ports exercise this same actor/lease/comparison path without opening a Keychain.
    struct Access: Sendable {
        let ids: @Sendable (String) throws -> [String]
        let key: @Sendable (String, String) throws -> String?
        let update: @Sendable (String, String, Data) -> OSStatus
        let add: @Sendable (String, String, Data) -> OSStatus
        let remove: @Sendable (String, String) -> OSStatus

        private static func base(_ service: String, _ id: String? = nil) -> [String: Any] {
            var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
            if let id { query[kSecAttrAccount as String] = id }
            return query
        }
        static let live = Access(ids: { service in
            var query = base(service)
            query[kSecReturnAttributes as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitAll
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
            var found: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &found)
            if status == errSecItemNotFound { return [] }
            guard status == errSecSuccess, let rows = found as? [[String: Any]] else { throw CloudFailure.secretsLocked }
            return rows.compactMap { $0[kSecAttrAccount as String] as? String }.filter(WhatsAppAgentIDs.valid).sorted()
        }, key: { service, id in
            var query = base(service, id)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
            var found: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &found)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let bytes = found as? Data else { throw CloudFailure.secretsLocked }
            return String(decoding: bytes, as: UTF8.self)
        }, update: { service, id, bytes in
            SecItemUpdate(base(service, id) as CFDictionary, [kSecValueData as String: bytes] as CFDictionary)
        }, add: { service, id, bytes in
            var query = base(service, id)
            query[kSecValueData as String] = bytes
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(query as CFDictionary, nil)
        }, remove: { service, id in
            SecItemDelete(base(service, id) as CFDictionary)
        })
    }

    public init(appName: String) { service = appName + " WhatsApp"; access = .live }
    init(appName: String, access: Access) { service = appName + " WhatsApp"; self.access = access }
    public func ready() -> Bool { true }
    public nonisolated func arrivalWithKeyMutation<T>(_ operation: () throws -> T) throws -> T {
        try mutation.withMutation(operation)
    }
    public func ids() throws -> [String] { try access.ids(service) }
    public func key(_ id: String) throws -> String? { try access.key(service, id) }
    private func validate(_ key: String, _ id: String) throws {
        guard WhatsAppAgentIDs.valid(id), WhatsAppAgentIDs.plausibleKey(key) else { throw WhatsAppProblem.keyRefused }
    }
    private func writeFailure() -> WhatsAppProblem {
        WhatsAppProblem("macOS did not let Terminal Deck keep this key in the Keychain.")
    }
    public func setKey(_ key: String, for id: String) throws {
        try validate(key, id)
        try arrivalWithKeyMutation {
            if let expected = WhatsAppKeyComparison.expected {
                guard expected.id == id, try self.key(id) == expected.key else { throw WhatsAppKeyComparison.Failure.changed }
            }
            let update = access.update(service, id, Data(key.utf8))
            if update != errSecSuccess {
                guard update == errSecItemNotFound, access.add(service, id, Data(key.utf8)) == errSecSuccess else { throw writeFailure() }
            }
            guard try self.key(id) == key else { throw writeFailure() }
        }
    }
    public func insertIfAbsent(_ key: String, for id: String) throws -> Bool {
        try validate(key, id)
        return try arrivalWithKeyMutation {
            // Add itself is insert-only, including a competing Keychain writer
            // between our observation and Security's final synchronous commit.
            if try self.key(id) != nil { return false }
            let status = access.add(service, id, Data(key.utf8))
            if status == errSecDuplicateItem { return false }
            guard status == errSecSuccess, try self.key(id) == key else { throw writeFailure() }
            return true
        }
    }
    public func remove(_ id: String, expecting: String?) throws -> Bool {
        try arrivalWithKeyMutation {
            guard let current = try key(id) else { return true }
            if let expecting, current != expecting { return false }
            let status = access.remove(service, id)
            guard status == errSecSuccess || status == errSecItemNotFound else { return false }
            return try key(id) == nil
        }
    }
}

/// A keeper in memory: tests and fixtures only, with the same final fencing as Security.
public actor WhatsAppKeysInMemory: WhatsAppKeyKeeping {
    private var keys: [String: String]
    private var isReady: Bool
    private let mutation = WhatsAppKeyMutationLease()
    public init(_ keys: [String: String] = [:], ready: Bool = true) { self.keys = keys; isReady = ready }
    public func setReady(_ value: Bool) { isReady = value }
    public func ready() -> Bool { isReady }
    public nonisolated func arrivalWithKeyMutation<T>(_ operation: () throws -> T) throws -> T {
        try mutation.withMutation(operation)
    }
    public func ids() throws -> [String] { guard isReady else { throw CloudFailure.secretsLocked }; return keys.keys.sorted() }
    public func key(_ id: String) throws -> String? { guard isReady else { throw CloudFailure.secretsLocked }; return keys[id] }
    public func setKey(_ key: String, for id: String) throws {
        try arrivalWithKeyMutation {
            guard isReady else { throw CloudFailure.secretsLocked }
            if let expected = WhatsAppKeyComparison.expected {
                guard expected.id == id, keys[id] == expected.key else { throw WhatsAppKeyComparison.Failure.changed }
            }
            keys[id] = key
        }
    }
    public func insertIfAbsent(_ key: String, for id: String) throws -> Bool {
        try arrivalWithKeyMutation {
            guard isReady else { throw CloudFailure.secretsLocked }
            guard keys[id] == nil else { return false }
            keys[id] = key; return true
        }
    }
    public func remove(_ id: String, expecting: String?) throws -> Bool {
        try arrivalWithKeyMutation {
            guard isReady else { throw CloudFailure.secretsLocked }
            guard let current = keys[id] else { return true }
            if let expecting, current != expecting { return false }
            keys[id] = nil; return true
        }
    }
}

public enum WhatsAppAgentIDs {
    /// The key's fingerprint in the synced record: the first 16 hex characters of its SHA-256. Not the key.
    public static func fingerprint(_ key: String) -> String {
        String(SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16))
    }
    /// "wa-" and 32 lowercase hex characters: made by the app, never from the key.
    public static func make() -> String { "wa-" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "") }
    public static func valid(_ id: String) -> Bool {
        id.hasPrefix("wa-") && id.count <= 64 && id.count > 3 && id.dropFirst(3).allSatisfy { $0.isLetter && $0.isASCII || $0.isNumber || $0 == "-" }
    }
    /// One line of printable characters, at most 4096: anything else is not a key WhatsApp gave.
    public static func plausibleKey(_ key: String) -> Bool {
        !key.isEmpty && key.count <= 4096 && key.unicodeScalars.allSatisfy { $0.value > 32 && $0.value < 127 }
    }
}

/// What travels for one WhatsApp agent: its key and his name for it (so the arriving row is named before the synced
/// settings arrive). Never the creator, the offset or a message.
public struct WhatsAppKeyValue: Codable, Equatable, Sendable {
    public let key: String
    public let name: String
    public init(key: String, name: String) { self.key = key; self.name = name }
}

/// The saved-passwords store "whatsapp", in the keys-travel stores' style with the 15 Nov fixes from the start:
/// - not ready = "locked" (an empty list would read as every key gone);
/// - capture resends the last exchanged record while the value is unchanged (no echo brings an old key back);
/// - an arrival is taken when absent; the same key is one item; a different key replaces his only while his is
///   unchanged since the last exchange (he pressed Replace key on another computer), else his stays (kept both);
/// - a removal (Remove in the app, an AI's removal) goes through the delete owner: Bin 30 days, Put back, everywhere;
///   compare-and-remove, so a key replaced meanwhile is never removed by an old removal;
/// - the record holds no computer's name, so "removed everywhere" matches exactly (keys-travel lesson);
/// - no value ever appears in a name, an error or the shelf list (the shelf shows it as a secret field).
public actor BackendWhatsAppKeysStore: CloudSecretsLogicalStore {
    public static let source = "whatsapp"
    public nonisolated let sourceId: String
    public nonisolated let inventoryRow = "I15"
    public nonisolated let domain = CloudSecretsDomain.whatsapp
    private let keeper: any WhatsAppKeyKeeping
    private let names: @Sendable (String) async -> String?
    private let exchanged = BackendCloudKeysExchanged()
    /// `names`: his name for an agent id (from the synced settings), nil = the default name.
    public init(sourceId: String = BackendWhatsAppKeysStore.source, keeper: any WhatsAppKeyKeeping,
                names: @escaping @Sendable (String) async -> String? = { _ in nil }) {
        self.sourceId = sourceId; self.keeper = keeper; self.names = names
    }
    public func capture() async throws -> [CloudSecretRecord] {
        guard await keeper.ready() else { throw CloudFailure.secretsLocked }
        var output: [CloudSecretRecord] = []
        for id in try await keeper.ids() where WhatsAppAgentIDs.valid(id) {
            guard let key = try await keeper.key(id) else { throw CloudFailure.unavailable }
            if let last = await exchanged.last(id), let before = try? value(last), before.key == key { output.append(last); continue }
            let name = await names(id) ?? WhatsAppAgentsLimits.defaultName(taken: [])
            output.append(try BackendCloudSecretsRecords.record(sourceId, id, domain, WhatsAppKeyValue(key: key, name: name)))
        }
        return output
    }
    func value(_ record: CloudSecretRecord) throws -> WhatsAppKeyValue {
        let value = try BackendCloudSecretsRecords.decode(WhatsAppKeyValue.self, record, source: sourceId, domain: domain)
        guard WhatsAppAgentIDs.valid(record.recordId), WhatsAppAgentIDs.plausibleKey(value.key),
              !value.name.isEmpty, value.name.count <= WhatsAppAgentsLimits.maximumNameLength, !value.name.contains(where: \.isNewline) else {
            throw CloudFailure.invalidRequest
        }
        return value
    }
    public func validate(_ record: CloudSecretRecord) async throws { _ = try value(record) }
    public func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
        let incoming = try value(record)
        guard await keeper.ready() else { throw CloudFailure.secretsLocked }
        do {
            guard let mine = try await keeper.key(record.recordId) else {
                return try await keeper.insertIfAbsent(incoming.key, for: record.recordId) ? .applied : .keptBoth
            }
            if mine == incoming.key { return .alreadyPresent }
            // Replace key pressed on another computer: his is still the value last exchanged here, so the newer one
            // replaces it in place. Both changed: his stays.
            if let last = await exchanged.unchanged(record.recordId), let before = try? value(last), before.key == mine {
                do {
                    try await WhatsAppKeyComparison.$expected.withValue(.init(id: record.recordId, key: mine)) {
                        try await keeper.setKey(incoming.key, for: record.recordId)
                    }
                    return .applied
                } catch WhatsAppKeyComparison.Failure.changed { return .keptBoth }
            }
            return .keptBoth
        } catch CloudFailure.secretsLocked { throw CloudFailure.secretsLocked }
        catch { throw CloudFailure.unavailable }
    }
    public func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool {
        let incoming = try value(record)
        let mine: String?
        do { mine = try await keeper.key(record.recordId) } catch { throw CloudFailure.unavailable }
        return outcome == .keptBoth ? mine != nil : mine == incoming.key
    }
    func removeCompared(_ record: CloudSecretRecord) async throws -> Bool {
        let incoming = try value(record)
        do { return try await keeper.remove(record.recordId, expecting: incoming.key) }
        catch CloudFailure.secretsLocked { throw CloudFailure.secretsLocked }
        catch { throw CloudFailure.unavailable }
    }
    public nonisolated func deleteRuleStore(stateRoot: URL, gate: @escaping @Sendable () async -> Bool,
                                           macName: @escaping @Sendable (String) async -> String? = { _ in nil },
                                           serviceClock: @escaping @Sendable () async -> Int64? = { nil },
                                           now: @escaping @Sendable () -> Int64) -> BackendProjectSecretFilesSavedDeleteOwner {
        let owner = BackendProjectSecretFilesSavedDeleteOwner(store: self, stateRoot: stateRoot, gate: gate, name: { record in
            "WhatsApp · " + ((try? BackendCloudSecretsRecords.decode(WhatsAppKeyValue.self, record, source: record.sourceId, domain: .whatsapp))?.name ?? "WhatsApp agent")
        }, remove: { record in try await self.removeCompared(record) }, macName: macName, serviceClock: serviceClock, now: now,
        sameValue: { one, other in
            guard one.recordId == other.recordId,
                  let a = try? BackendCloudSecretsRecords.decode(WhatsAppKeyValue.self, one, source: one.sourceId, domain: .whatsapp),
                  let b = try? BackendCloudSecretsRecords.decode(WhatsAppKeyValue.self, other, source: other.sourceId, domain: .whatsapp) else { return false }
            return a.key == b.key
        })
        exchanged.set(owner)
        return owner
    }
}
