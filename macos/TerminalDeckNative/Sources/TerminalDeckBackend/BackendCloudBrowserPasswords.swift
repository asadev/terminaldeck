import Foundation
import TerminalDeckNativeCore

public struct BackendCloudBrowserPassword: Codable, Equatable, Sendable {
    public let profileId: String
    public let origin: String
    public let username: String
    public let password: String
    public let updatedAt: Double
    public init(profileId: String, origin: String, username: String, password: String, updatedAt: Double) {
        self.profileId = profileId; self.origin = origin; self.username = username; self.password = password; self.updatedAt = updatedAt
    }
    public var identity: String {
        CloudSecretsCrypto.hash(Data([profileId, origin, username].map { "\($0.utf8.count):\($0)" }.joined().utf8))
    }
    public func validate() throws {
        guard BackendBrowserProfiles.validID(profileId), BackendBrowserPasswords.origin(origin) == origin,
              !password.isEmpty, updatedAt.isFinite, updatedAt >= 0, updatedAt <= 9_007_199_254_740_991, password.utf8.count <= 1_048_576,
              username.utf8.count <= 65_536, !password.contains("\0"), !username.contains("\0") else { throw CloudFailure.invalidRequest }
    }
}
public actor BackendCloudBrowserPasswordStore: CloudSecretsLogicalStore {
    public nonisolated let sourceId: String
    public nonisolated let inventoryRow = "I22"
    public nonisolated let domain = CloudSecretsDomain.browserPassword
    public nonisolated let profileId: String
    private let store: BackendBrowserPasswords
    public init(sourceId: String, profileId: String, store: BackendBrowserPasswords) {
        self.sourceId = sourceId; self.profileId = profileId; self.store = store
    }
    private func requireReadable() async throws {
        // The browser owner keeps unreadable bytes but its export alone can look empty.
        // Never turn a failed Safe Storage open into a complete zero inventory.
        try await store.open(upgradeLegacy: false)
        let state = try await store.storeState()
        guard state["fault"].string == BackendBrowserPasswords.Fault.none.rawValue,
              state["available"].bool == true else { throw CloudFailure.secretsLocked }
    }
    public func capture() async throws -> [CloudSecretRecord] {
        try await requireReadable()
        return try await store.cloudExport(profileID: profileId).map {
            try $0.validate()
            guard $0.profileId == profileId else { throw CloudFailure.invalidRequest }
            return try BackendCloudSecretsRecords.record(sourceId, $0.identity, domain, $0)
        }
    }
    private func value(_ record: CloudSecretRecord) throws -> BackendCloudBrowserPassword {
        let value = try BackendCloudSecretsRecords.decode(BackendCloudBrowserPassword.self, record, source: sourceId, domain: domain)
        try value.validate()
        guard value.profileId == profileId, value.identity == record.recordId else { throw CloudFailure.invalidRequest }
        return value
    }
    public func validate(_ record: CloudSecretRecord) async throws { _ = try value(record) }
    public func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
        let incoming = try value(record)
        try await requireReadable()
        let outcome = try await store.cloudMerge(incoming)
        if outcome == .alreadyPresent {
            let local = try await store.cloudExport(profileID: profileId).first { $0.identity == record.recordId }
            // The browser owner considers equal passwords present even when timestamps differ.
            // Keep both logical revisions rather than certify a root whose bytes do not match.
            if local != incoming { return .keptBoth }
        }
        return outcome
    }
    public func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool {
        let incoming = try value(record)
        try await requireReadable()
        let existing = try await store.cloudExport(profileID: profileId).first { $0.identity == record.recordId }
        return outcome == .keptBoth ? existing != nil : existing == incoming
    }
}


/// One logical source/domain for every profile. Profile enumeration is injected and exhaustive;
/// an unavailable browser owner throws rather than offering an empty successful inventory.
public actor BackendCloudBrowserPasswordsDomain: CloudSecretsLogicalStore, CloudImportRetryReadiness {
  public nonisolated static let source = "browser-passwords"
  public nonisolated let sourceId = BackendCloudBrowserPasswordsDomain.source
  public nonisolated let inventoryRow = "I22"
  public nonisolated let domain = CloudSecretsDomain.browserPassword

  public struct Inventory: Sendable {
    public let stores: [BackendCloudBrowserPasswordStore]
    public let complete: Bool
    public init(stores: [BackendCloudBrowserPasswordStore], complete: Bool) {
      self.stores = stores; self.complete = complete
    }
  }
  private let inventory: @Sendable () async throws -> Inventory
  public init(inventory: @escaping @Sendable () async throws -> Inventory) { self.inventory = inventory }
  public init(stores: [BackendCloudBrowserPasswordStore]) {
    inventory = { Inventory(stores: stores, complete: true) }
  }
  /// Uses the real browser owners, never live WebKit files or source-device ciphertext.
  public init(profiles: BackendBrowserProfiles, passwords: BackendBrowserPasswords) {
    inventory = {
      let state = try await profiles.state()
      // A retiring profile is not an exhaustive zero. Its removal belongs to its delete owner.
      guard state.retiringIDs.isEmpty else { throw CloudFailure.unavailable }
      return Inventory(stores: state.profiles.map {
        BackendCloudBrowserPasswordStore(sourceId: Self.source, profileId: $0.id, store: passwords)
      }, complete: true)
    }
  }
  private func routes() async throws -> [String: BackendCloudBrowserPasswordStore] {
    let offered = try await inventory()
    guard offered.complete else { throw CloudFailure.unavailable }
    var result: [String: BackendCloudBrowserPasswordStore] = [:]
    for store in offered.stores {
      guard store.sourceId == sourceId, BackendBrowserProfiles.validID(store.profileId),
            result.updateValue(store, forKey: store.profileId) == nil else { throw CloudFailure.invalidRequest }
    }
    return result
  }
  public func importRetryReadiness() async throws -> String? {
    // Profile identities only: neither open the password stores nor read a password to notice a new route.
    let profiles = try await routes().keys.sorted()
    return CloudSecretsCrypto.hash(try CloudSecretsCanonical.encode(profiles))
  }
  private func logicalValue(_ record: CloudSecretRecord) throws -> BackendCloudBrowserPassword {
    let value = try BackendCloudSecretsRecords.decode(BackendCloudBrowserPassword.self, record, source: sourceId, domain: domain)
    try value.validate()
    guard value.identity == record.recordId else { throw CloudFailure.invalidRequest }
    return value
  }
  private func route(_ record: CloudSecretRecord) async throws -> BackendCloudBrowserPasswordStore {
    let value = try logicalValue(record)
    // Profiles arrive through their existing owner. A valid login received first must wait
    // for that owner, rather than be classified as a malformed record and closed forever.
    guard let store = try await routes()[value.profileId] else { throw CloudFailure.unavailable }
    try await store.validate(record)
    return store
  }
  public func capture() async throws -> [CloudSecretRecord] {
    let stores = try await routes()
    var records: [CloudSecretRecord] = []
    var seen: Set<String> = []
    for id in stores.keys.sorted() {
      guard let store = stores[id] else { throw CloudFailure.invalidRequest }
      for record in try await store.capture() {
        try await store.validate(record)
        guard seen.insert(record.recordId).inserted else { throw CloudFailure.idReused }
        records.append(record)
      }
    }
    return records.sorted { $0.recordId < $1.recordId }
  }
  // Removal custody validates the logical original even when its profile is not here yet.
  // Only placement needs the live profile; the existing keeper still owns the delete rule.
  public func validate(_ record: CloudSecretRecord) async throws { _ = try logicalValue(record) }
  public func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
    try await route(record).merge(record)
  }
  public func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool {
    try await route(record).verify(record, outcome: outcome)
  }

  /// Reuse the existing sealed versions and grouped, person-only Bin. The browser owner must
  /// compare and remove in its own transaction; a read followed by forget could erase a new save.
  /// No default remove callback guesses that such a transaction exists.
  public nonisolated func deleteRuleStore(stateRoot: URL, gate: @escaping @Sendable () async -> Bool,
    removeCompared: @escaping @Sendable (BackendCloudBrowserPassword) async throws -> Bool,
    macName: @escaping @Sendable (String) async -> String? = { _ in nil },
    serviceClock: @escaping @Sendable () async -> Int64? = { nil },
    now: @escaping @Sendable () -> Int64) -> BackendProjectSecretFilesSavedDeleteOwner {
    BackendProjectSecretFilesSavedDeleteOwner(store: self, stateRoot: stateRoot, gate: gate,
      name: { record in
        // Used only by the person's sealed file manager, never arrival status or logs.
        (try? BackendCloudSecretsRecords.decode(BackendCloudBrowserPassword.self, record,
          source: Self.source, domain: .browserPassword))?.origin ?? "Saved login"
      }, remove: { record in
        try await self.validate(record)
        let value = try BackendCloudSecretsRecords.decode(BackendCloudBrowserPassword.self, record,
          source: Self.source, domain: .browserPassword)
        return try await removeCompared(value)
      }, macName: macName, serviceClock: serviceClock, now: now)
  }
}
