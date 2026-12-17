import Foundation
import TerminalDeckNativeCore

/// Locked browser-logins only. Account lifecycle, source revisions, retained generations and the
/// shared sender/receiver remain with L2g. Construction opens no file, key, browser or connection.
public actor BackendArrivalBrowserPasswords: ArrivalSourcePort {
  public nonisolated static let kind = "browser-logins"
  public nonisolated static let priority = ArrivalPriority.firstUse
  public nonisolated static let payloadType = "td-arrival-browser-login-1"

  public enum Failure: Error, Equatable, Sendable {
    case incompleteInventory, invalidRecord, localCopySuppressed, conflict, verificationFailed, busy
  }
  public struct Inventory: Sendable {
    public let entries: [ArrivalEntry]
    public let complete: Bool
    public init(entries: [ArrivalEntry], complete: Bool) {
      self.entries = entries
      self.complete = complete
    }
  }
  public struct Ports: Sendable {
    /// Use the single profile router, wrapped by its existing sealed Bin/version owner.
    public let store: any CloudSecretsLogicalStore
    /// Exhaustive current + required imported/retained revisions, from the account's record owner.
    /// Keep ids, parents, authors and timestamps. Never synthesize a revision from a pending-own export.
    /// Active catalog only: the manual Bin is not an agent-readable source.
    public let inventory: @Sendable () async throws -> Inventory
    /// The account's current authentication/secrets/entitlement gate. No root is invented here.
    /// Composition also serializes its keeper writes against sign-out and epoch changes.
    public let authorize: @Sendable () async throws -> Void
    /// Actual per-device marks and kind preferences, including marks already held by the sealed keeper.
    public let disposition: @Sendable (String) async throws -> ArrivalLocalDisposition
    /// Compare exact bytes/revision to the latest authenticated catalog. Suppressed local values
    /// may not upload; an unchanged known Cloud entry must remain available without recreating it.
    public let isPublished: @Sendable (ArrivalEntry) async throws -> Bool
    /// Durable encrypted conflict retention, before acknowledging a kept local password.
    public let retainConflict: @Sendable (ArrivalEntry) async throws -> Void
    /// The existing secret keeper applies the exact sealed scope/actor/session/group. The receiver
    /// calls this separately from placement so a removal cannot be treated as a normal saved login.
    /// Bin reconstruction/Put back belongs only to the manual owner, never the tools using this source.
    public let removal: @Sendable (ArrivalEntry) async throws -> Void
    public let rememberOriginal: @Sendable (ArrivalEntry) async throws -> Void
    public let verifyOriginal: @Sendable (ArrivalEntry) async throws -> Bool
    public let entryDisposition: (@Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition)?
    public init(store: any CloudSecretsLogicalStore,
      inventory: @escaping @Sendable () async throws -> Inventory,
      authorize: @escaping @Sendable () async throws -> Void,
      disposition: @escaping @Sendable (String) async throws -> ArrivalLocalDisposition,
      isPublished: @escaping @Sendable (ArrivalEntry) async throws -> Bool,
      retainConflict: @escaping @Sendable (ArrivalEntry) async throws -> Void,
      removal: @escaping @Sendable (ArrivalEntry) async throws -> Void,
      rememberOriginal: @escaping @Sendable (ArrivalEntry) async throws -> Void = { _ in },
      verifyOriginal: @escaping @Sendable (ArrivalEntry) async throws -> Bool = { _ in true },
      entryDisposition: (@Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition)? = nil) {
      self.store = store
      self.inventory = inventory
      self.authorize = authorize
      self.disposition = disposition
      self.isPublished = isPublished
      self.retainConflict = retainConflict
      self.removal = removal
      self.rememberOriginal = rememberOriginal
      self.verifyOriginal = verifyOriginal
      self.entryDisposition = entryDisposition
    }
  }
  /// Adapter diagnostics only, not a second progress answer. L6a keeps the authoritative service
  /// counters. No profile, site, username, password, payload, exception text or record id.
  public struct Status: Codable, Equatable, Sendable {
    public let checked: Int
    public let placed: Int
    public let conflicts: Int
  }
  private let ports: Ports
  private var checked = 0
  private var placed = 0
  private var conflicts = 0
  private var busy = false
  public init(ports: Ports) { self.ports = ports }
  public func status() -> Status { .init(checked: checked, placed: placed, conflicts: conflicts) }

  public static func record(_ entry: ArrivalEntry) throws -> CloudSecretRecord {
    try entry.validate()
    guard entry.kind == kind, entry.storageClass == .secrets, entry.projectId == nil,
      entry.rootId == nil, entry.path == nil, entry.payloadType == payloadType,
      entry.slices.isEmpty, entry.normalizedSha256 == nil, !entry.parents.contains(entry.versionId) else { throw Failure.invalidRecord }
    let record = CloudSecretRecord(sourceId: BackendCloudBrowserPasswordsDomain.source,
      recordId: entry.recordId, domain: CloudSecretsDomain.browserPassword.rawValue, payload: entry.payload)
    let login = try BackendCloudSecretsRecords.decode(BackendCloudBrowserPassword.self, record,
      source: BackendCloudBrowserPasswordsDomain.source, domain: .browserPassword)
    try login.validate()
    let bytes = try CloudArrivalWire.encode(entry.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes)
    guard login.identity == entry.recordId, entry.rawBytes.value == Int64(bytes.count),
      CloudSyncBytes.hash(bytes) == entry.rawSha256 else { throw Failure.invalidRecord }
    return record
  }

  /// The caller supplies the real persisted revision metadata. The logical payload is re-encoded;
  /// a browser-logins.bin blob and its device Safe Storage ciphertext can never occupy this field.
  public static func entry(_ record: CloudSecretRecord, versionId: String, parents: [String],
    originDeviceId: String, modifiedAt: Int64, keyEpoch: Int, removed: ArrivalRemoval? = nil) throws -> ArrivalEntry {
    let value = try BackendCloudSecretsRecords.decode(BackendCloudBrowserPassword.self, record,
      source: BackendCloudBrowserPasswordsDomain.source, domain: .browserPassword)
    try value.validate()
    guard value.identity == record.recordId else { throw Failure.invalidRecord }
    let bytes = try CloudArrivalWire.encode(record.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes)
    let result = ArrivalEntry(kind: kind, recordId: record.recordId, projectId: nil, rootId: nil,
      versionId: versionId, parents: parents, originDeviceId: originDeviceId, modifiedAt: modifiedAt,
      storageClass: .secrets, keyEpoch: keyEpoch, platforms: [.macos, .windows, .ios, .android, .web],
      payloadType: payloadType, payload: record.payload, rawBytes: try .init(Int64(bytes.count)),
      rawSha256: CloudSyncBytes.hash(bytes), slices: [], removed: removed)
    _ = try Self.record(result)
    return result
  }

  private func disposition(_ entry: ArrivalEntry) async throws -> ArrivalLocalDisposition {
    if let exact = ports.entryDisposition { return try await exact(entry) }
    return try await ports.disposition(entry.recordId)
  }
  private func requireStore() throws {
    guard ports.store.sourceId == BackendCloudBrowserPasswordsDomain.source,
      ports.store.domain == .browserPassword else { throw Failure.invalidRecord }
  }
  public func capture() async throws -> Inventory {
    try requireStore()
    try await ports.authorize()
    let inventory = try await ports.inventory()
    guard inventory.complete else { throw Failure.incompleteInventory }
    var versions: Set<String> = []
    for entry in inventory.entries {
      let record = try Self.record(entry)
      // Historical removals can name a profile already retired here. Its signed identity remains
      // checked, but the existing removal owner decides how to retain/apply it without creating it.
      if entry.removed == nil {
        let disposition = try await disposition(entry)
        if disposition == .required { try await ports.store.validate(record) }
        else if !(try await ports.isPublished(entry)) { throw Failure.localCopySuppressed }
      }
      guard versions.insert(entry.recordId + ":" + entry.versionId).inserted else { throw Failure.invalidRecord }
    }
    // A caller's complete flag cannot hide a currently readable profile or saved login.
    // Known Cloud-only/absent records remain in the catalog supplied by the record owner.
    let current = try await ports.store.capture()
    for record in current {
      if let exact = ports.entryDisposition {
        guard let known = inventory.entries.first(where: { $0.removed == nil && $0.recordId == record.recordId && $0.payload == record.payload }) else {
          throw Failure.incompleteInventory
        }
        if try await exact(known) != .required { continue }
      } else {
        if try await ports.disposition(record.recordId) != .required { continue }
        guard inventory.entries.contains(where: { $0.removed == nil && $0.recordId == record.recordId && $0.payload == record.payload }) else {
          throw Failure.incompleteInventory
        }
      }
    }
    try await ports.authorize()
    checked = inventory.entries.count
    return inventory
  }
  public func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
    guard projectId == nil, kind == Self.kind else { throw Failure.invalidRecord }
    let inventory = try await capture()
    return ArrivalSourceSnapshot(scanComplete: true, entries: AsyncThrowingStream { continuation in
      for entry in inventory.entries { continuation.yield(entry) }
      continuation.finish()
    })
  }
  public func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data {
    try await ports.authorize()
    _ = try Self.record(entry)
    guard maximumBytes > 0 else { throw Failure.invalidRecord }
    let bytes = try CloudArrivalWire.encode(entry.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes)
    guard offset.value <= Int64(bytes.count) else { throw Failure.invalidRecord }
    let start = Int(offset.value)
    return bytes.subdata(in: start..<(start + min(maximumBytes, bytes.count - start)))
  }
  public func place(_ entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
    try requireStore()
    guard !busy else { throw Failure.busy }
    busy = true
    defer { busy = false }
    try await ports.authorize()
    let record = try Self.record(entry)
    guard entry.removed == nil else { throw Failure.invalidRecord }
    guard try await disposition(entry) == .required else { throw Failure.localCopySuppressed }
    try await ports.store.validate(record)
    try await ports.authorize()
    let outcome = try await BackendArrivalW5Browser.$importedEntry.withValue(entry) {
      if let owner = ports.store as? any CloudSecretsDeletingStore {
        return try await owner.mergeVersioned(record, version: entry.versionId, removalGroup: nil)
      }
      return try await ports.store.merge(record)
    }
    guard outcome != .blocked else { throw Failure.verificationFailed }
    if outcome == .keptBoth {
      try await ports.retainConflict(entry)
      conflicts += 1
      throw Failure.conflict
    }
    try await ports.rememberOriginal(entry)
    guard try await verify(entry, outcome: outcome) else { throw Failure.verificationFailed }
    placed += 1
    return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
  }
  public func verify(_ entry: ArrivalEntry, outcome: CloudApplyStatus) async throws -> Bool {
    try requireStore()
    try await ports.authorize()
    let record = try Self.record(entry)
    guard entry.removed == nil, outcome == .applied || outcome == .alreadyPresent,
      try await disposition(entry) == .required else { return false }
    // A keeper can verify a durable absence mark. That is not proof that this login is physically here.
    // Check actual logical read-back as well before returning a full-root placement receipt.
    guard try await ports.store.verify(record, outcome: outcome) else { return false }
    let local = try await ports.store.capture()
    let present = local.contains(record)
    guard present, try await ports.verifyOriginal(entry) else { return false }
    try await ports.authorize()
    return true
  }
  public func applyRemoval(_ entry: ArrivalEntry) async throws {
    try requireStore()
    try await ports.authorize()
    _ = try Self.record(entry)
    guard let removal = entry.removed, removal.scope != nil, removal.mac != nil,
      removal.group != nil, removal.place != nil,
      removal.by != "ai" || removal.session != nil else { throw Failure.invalidRecord }
    try await ports.removal(entry)
    try await ports.authorize()
  }
}


extension BackendArrivalBrowserPasswords {
  /// L2e's cookie/site-state handoff uses browser import/export APIs through this locked seam.
  /// The bulk owner seals these entries and their slices with the existing secrets root, never brain.
  /// Large browser state remains streamed by that owner; no WebKit directory is copied here.
  public struct LockedStatePorts: Sendable {
    public let authorize: @Sendable () async throws -> Void
    public let requireProfile: @Sendable (String) async throws -> Void
    public let capture: @Sendable (String) async throws -> [ArrivalEntry]
    public let place: @Sendable (ArrivalEntry) async throws -> ArrivalPlacementReceipt
    public let verify: @Sendable (ArrivalEntry) async throws -> Bool
    public init(authorize: @escaping @Sendable () async throws -> Void,
      requireProfile: @escaping @Sendable (String) async throws -> Void,
      capture: @escaping @Sendable (String) async throws -> [ArrivalEntry],
      place: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalPlacementReceipt,
      verify: @escaping @Sendable (ArrivalEntry) async throws -> Bool) {
      self.authorize = authorize
      self.requireProfile = requireProfile
      self.capture = capture
      self.place = place
      self.verify = verify
    }
  }
  public struct LockedState: Sendable {
    private let ports: LockedStatePorts
    public init(ports: LockedStatePorts) { self.ports = ports }
    private func profile(_ entry: ArrivalEntry) throws -> String {
      try entry.validate()
      guard entry.kind == "browser", entry.storageClass == .secrets,
        let profile = entry.payload.raw["profileId"].string, BackendBrowserProfiles.validID(profile),
        let type = entry.payload.raw["recordType"].string, ["cookie", "siteData"].contains(type),
        let identity = entry.payload.raw["identity"].string, !identity.isEmpty,
        entry.payload.raw["fields"].fields != nil else { throw Failure.invalidRecord }
      return profile
    }
    public func capture(profileId: String) async throws -> [ArrivalEntry] {
      guard BackendBrowserProfiles.validID(profileId) else { throw Failure.invalidRecord }
      try await ports.authorize()
      try await ports.requireProfile(profileId)
      let entries = try await ports.capture(profileId)
      for entry in entries {
        guard try profile(entry) == profileId else { throw Failure.invalidRecord }
      }
      try await ports.requireProfile(profileId)
      try await ports.authorize()
      return entries
    }
    public func place(_ entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
      let profileId = try profile(entry)
      guard entry.removed == nil else { throw Failure.invalidRecord }
      try await ports.authorize()
      try await ports.requireProfile(profileId)
      let receipt = try await ports.place(entry)
      guard receipt.recordId == entry.recordId, receipt.versionId == entry.versionId,
        receipt.rawSha256 == entry.rawSha256, receipt.normalizedSha256 == entry.normalizedSha256,
        try await verify(entry) else { throw Failure.verificationFailed }
      return receipt
    }
    public func verify(_ entry: ArrivalEntry) async throws -> Bool {
      let profileId = try profile(entry)
      guard entry.removed == nil else { return false }
      try await ports.authorize()
      try await ports.requireProfile(profileId)
      let verified = try await ports.verify(entry)
      try await ports.requireProfile(profileId)
      try await ports.authorize()
      return verified
    }
  }
}
