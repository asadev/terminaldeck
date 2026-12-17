import Foundation
import TerminalDeckNativeCore

/// W8 supplies authenticated retained originals and the freshly read catalog. The common catalog
/// publisher seals/signs the returned inline bodies and retries its union against a changed head.
/// This path never calls legacy Put back, enumerates a local Bin or reconstructs historical fields
/// from today's roster. It returns no placement receipt; causal-node admission belongs to the record receiver.
public enum BackendArrivalSeatRestoration {
  public static func restore(_ entry: ArrivalEntry, owner: BackendCloudLeanAgents,
    lease: BackendArrivalW8Delete.Lease) async throws -> ArrivalEntry {
    try lease.check()
    guard let context, let scope, scope.owner === owner,
      scope.lease.account === lease.account, context.entries.contains(entry) else {
      // An Entry by itself proves neither retained-group membership nor the current deletion head.
      throw BackendArrivalW8Delete.Failure.invalidHistory
    }
    // Use the original lease, including its attachment and caller grant. A nested caller cannot
    // substitute a fresh attachment or a broader allowed closure through the public helper.
    return try await owner.arrivalRestoreSeat(entry, context: context, lease: scope.lease)
  }

  struct Context: Sendable {
    let entries: [ArrivalEntry]
    let latest: [ArrivalEntry]
    let group: String

    init(entries: [ArrivalEntry], latest: [ArrivalEntry], group: String) throws {
      try CloudArrivalWire.uuid(group)
      guard !entries.isEmpty,
        Set(entries.map(BackendArrivalW8Delete.identity)).count == entries.count else {
        throw BackendArrivalW8Delete.Failure.invalidHistory
      }
      var seen: [String: ArrivalEntry] = [:]
      for entry in latest {
        try entry.validate()
        let key = BackendArrivalW8Delete.identity(entry) + "\n" + entry.versionId
        guard seen[key] == nil else { throw BackendArrivalW8Delete.Failure.invalidHistory }
        seen[key] = entry
      }
      for entry in entries {
        try entry.validate()
        guard entry.kind == "seats", entry.removed == nil,
          BackendCloudLeanAgents.agentKind.id(of: entry.recordId) != nil
            || BackendCloudLeanAgents.instructionKind.id(of: entry.recordId) != nil else {
          throw BackendArrivalW8Delete.Failure.invalidHistory
        }
        let current = latest.filter { BackendArrivalW8Delete.identity($0) == BackendArrivalW8Delete.identity(entry) }
        for marker in current {
          guard marker.removed != nil else { throw BackendArrivalW8Delete.Failure.changed }
          let intent = try BackendArrivalW8Delete.intent(marker)
          guard intent.scope == .everywhere, intent.group == group else {
            throw BackendArrivalW8Delete.Failure.changed
          }
        }
      }
      self.entries = entries
      self.latest = latest
      self.group = group
    }
  }

  struct Scope: Sendable {
    let owner: BackendCloudLeanAgents
    let lease: BackendArrivalW8Delete.Lease
  }
  @TaskLocal static var context: Context?
  @TaskLocal static var scope: Scope?

  /// Only account binding is locked here. This is not a writer reservation: every keeper write
  /// below still enters the real record ledger and acquires both W8 lifetimes there.
  final class Binding: @unchecked Sendable {
    private final class Bound {
      let store: CloudBrainAgentsStore
      let account: CloudBrainAgentsAccount
      let origins: CloudBrainRecordOrigins
      weak var adapter: CloudBrainRecordAdapter?
      init(store: CloudBrainAgentsStore, account: CloudBrainAgentsAccount,
        origins: CloudBrainRecordOrigins, adapter: CloudBrainRecordAdapter) {
        self.store = store
        self.account = account
        self.origins = origins
        self.adapter = adapter
      }
    }
    private let lock = NSLock()
    private var bound: Bound?

    func bind(store: CloudBrainAgentsStore, account: CloudBrainAgentsAccount,
      origins: CloudBrainRecordOrigins, make: () throws -> CloudBrainRecordAdapter) throws -> CloudBrainRecordAdapter {
      try lock.withLock {
        bound = nil
        let adapter = try make()
        bound = Bound(store: store, account: account, origins: origins, adapter: adapter)
        return adapter
      }
    }

    func withSource<T>(entry: ArrivalEntry,
      operation: (BackendArrivalRecords.Source, CloudBrainAgentsAccount, CloudBrainAgentsStore) throws -> T) throws -> T {
      try lock.withLock {
        guard let bound, let adapter = bound.adapter,
          !bound.origins.belongsElsewhere(domain: BackendCloudLeanAgents.domain,
            entity: entry.recordId, account: bound.account.subjectHash) else {
          throw BackendArrivalW8Delete.Failure.unavailable
        }
        let source = try BackendArrivalRecords.seats(adapter: adapter, keyEpoch: entry.keyEpoch)
        return try operation(source, bound.account, bound.store)
      }
    }
  }

  /// Reopen exact immutable bytes from the actual keeper before using them. Published inline
  /// payloads are the complete body; old bundle slices are never reused for a new version id.
  static func recover(_ entry: ArrivalEntry, source: BackendArrivalRecords.Source,
    keeper: BackendCloudVersionKeeper) throws -> ArrivalEntry {
    let operation = try BackendArrivalB9KeeperTransactions.operation(entry)
    guard entry.kind == "seats", operation.v == 1, operation.kind == .put,
      operation.domain == BackendCloudLeanAgents.domain, operation.opId == operation.revision,
      operation.source.sourceId == BackendCloudLeanAgents.sourceID,
      operation.source.recordId == entry.recordId else { throw BackendArrivalW8Delete.Failure.invalidHistory }
    let expected = try source.entry(operation)
    guard try BackendArrivalBatcher.logicalHash(expected) == BackendArrivalBatcher.logicalHash(entry) else {
      throw CloudFailure.checksumMismatch
    }
    let bytes = try CloudArrivalWire.encode(entry.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes)
    guard Int64(bytes.count) == entry.rawBytes.value, CloudSyncBytes.hash(bytes) == entry.rawSha256 else {
      throw CloudFailure.checksumMismatch
    }
    try keeper.store(kind: "agent", sha256: entry.rawSha256, content: bytes)
    try keeper.arrivalRememberOriginal(.init(id: entry.versionId, parents: entry.parents,
      deviceId: entry.originDeviceId, modifiedAt: entry.modifiedAt, published: entry),
      itemKey: entry.recordId, sha256: entry.rawSha256)
    guard let back = keeper.content(kind: "agent", sha256: entry.rawSha256),
      let original = try keeper.arrivalOriginalVersion(itemKey: entry.recordId, sha256: entry.rawSha256),
      original.published == entry, original.id == entry.versionId, original.parents == entry.parents,
      original.deviceId == entry.originDeviceId, original.modifiedAt == entry.modifiedAt else {
      throw CloudFailure.checksumMismatch
    }
    let payload = try CloudArrivalWire.decode(CloudValue.self, from: back,
      maximumBytes: CloudArrivalWire.maximumManifestBytes)
    guard payload == entry.payload else { throw CloudFailure.checksumMismatch }
    guard let recovered = original.published else { throw CloudFailure.checksumMismatch }
    return recovered
  }

  static func author(_ original: ArrivalEntry, source: BackendArrivalRecords.Source,
    latest: [ArrivalEntry], group: String, deviceId: String, at: Int64) throws -> ArrivalEntry {
    _ = try Context(entries: [original], latest: latest, group: group)
    try CloudArrivalWire.uuid(deviceId)
    let operation = try BackendArrivalB9KeeperTransactions.operation(original)
    var version = try CloudBrainMergeVersion(payload: operation.payload.raw)
    guard version.fields[CloudBrainMerge.existsField]?.bool != false else {
      throw BackendArrivalW8Delete.Failure.invalidHistory
    }
    let current = latest.filter { BackendArrivalW8Delete.identity($0) == BackendArrivalW8Delete.identity(original) }
    let parentTime = current.map(\.modifiedAt).reduce(original.modifiedAt, max)
    guard parentTime < Int64.max else { throw BackendArrivalW8Delete.Failure.invalidHistory }
    let time = max(at, parentTime + 1)
    guard time >= 0, Int64(exactly: Double(time)) == time else { throw CloudFailure.invalidRequest }
    let revision = UUID().uuidString.lowercased()
    // Only existence is a new choice. Fields, conflicts, collection identities and their original
    // stamps remain authentic, so a concurrent/newer seat edit cannot become an old local row.
    version.baseline = false
    version.fields[CloudBrainMerge.existsField] = .bool(true)
    version.stamps[CloudBrainMerge.existsField] = .init(time: time, op: revision)
    for field in CloudBrainMergeTables.recordDeleteFields {
      version.fields[field] = nil
      version.stamps[field] = nil
    }
    let payload = CloudValue(version.payload())
    let restored = CloudOperation(v: operation.v, opId: revision, originDevice: deviceId,
      domain: operation.domain, entityId: operation.entityId, revision: revision,
      parents: Set([original.versionId] + current.map(\.versionId)).sorted(), kind: .put,
      projectId: operation.projectId, rootId: operation.rootId, source: operation.source, createdAt: time, payload: payload,
      payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(payload)))
    let entry = try source.entry(restored)
    try entry.validate()
    return entry
  }

  /// The actual effect owner supplies its final registry/history transaction. Instructions alone
  /// have no lead/history effects. A missing provider is an error, never a skipped effect.
  static func remove(_ entry: ArrivalEntry, actor: CloudDeleteActor,
    lease: BackendArrivalW8Delete.Lease, commit: @Sendable () async throws -> Void) async throws {
    try lease.check()
    guard ["seats", "agents"].contains(entry.kind) else { throw BackendArrivalW8Delete.Failure.invalidAuthority }
    if BackendCloudLeanAgents.agentKind.id(of: entry.recordId) != nil {
      try await BackendArrivalSeatEffects.remove(entry, actor: actor, lease: lease, commit: commit)
    } else if BackendCloudLeanAgents.instructionKind.id(of: entry.recordId) != nil {
      try await commit()
    } else { throw BackendArrivalW8Delete.Failure.invalidAuthority }
  }
}
