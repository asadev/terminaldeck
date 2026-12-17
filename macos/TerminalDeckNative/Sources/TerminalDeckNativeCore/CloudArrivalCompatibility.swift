import Foundation

/// All persistence belongs to the account-bound composition owner. These ports must commit atomically and
/// durably before returning; construction neither opens an account nor starts the legacy engine.
public struct CloudArrivalCompatibility: Sendable {
  public struct LegacyIdentity: Codable, Equatable, Sendable {
    public let sourceId: String
    public let recordId: String
    public let versionId: String
    public init(sourceId: String, recordId: String, versionId: String) {
      self.sourceId = sourceId
      self.recordId = recordId
      self.versionId = versionId
    }
  }

  public struct Opaque: Codable, Equatable, Sendable {
    public let sourceId: String
    public let sourceRoot: String
    public let format: String
    /// The original sealed bytes, including fields this client cannot decode.
    public let sealed: Data
    public init(sourceId: String, sourceRoot: String, format: String, sealed: Data) {
      self.sourceId = sourceId
      self.sourceRoot = sourceRoot
      self.format = format
      self.sealed = sealed
    }
  }

  public struct Port: Sendable {
    /// Insert identity + entry in one transaction. Replay returns false; different bytes for an existing
    /// identity must throw. A failed transaction must leave neither a receipt nor a partial entry.
    public let commitLegacy: @Sendable (LegacyIdentity, ArrivalEntry) async throws -> Bool
    public let retainOpaque: @Sendable (Opaque) async throws -> Void
    /// Existing delete owners persist these per-device marks; a newer arrival cannot clear them.
    public let localAbsence: @Sendable (String, String) async throws -> Void
    public let placementAllowed: @Sendable (String, String) async throws -> Bool
    /// Existing CloudDeleteIntent values and sealed removal markers, encoded without dropping fields.
    /// The publisher signs their scope/actor/group; plaintext places never go in a control request.
    public let pendingDeletes: @Sendable () async throws -> [CloudValue]
    public init(commitLegacy: @escaping @Sendable (LegacyIdentity, ArrivalEntry) async throws -> Bool,
                retainOpaque: @escaping @Sendable (Opaque) async throws -> Void,
                localAbsence: @escaping @Sendable (String, String) async throws -> Void,
                placementAllowed: @escaping @Sendable (String, String) async throws -> Bool,
                pendingDeletes: @escaping @Sendable () async throws -> [CloudValue]) {
      self.commitLegacy = commitLegacy
      self.retainOpaque = retainOpaque
      self.localAbsence = localAbsence
      self.placementAllowed = placementAllowed
      self.pendingDeletes = pendingDeletes
    }
  }

  public let port: Port
  public init(port: Port) { self.port = port }

  /// Import the source's revision and parents unchanged. No receipt is issued for local-only legacy archive
  /// markers: the file owner translates those into a device absence, never a travelling deletion.
  @discardableResult public func ingestLegacy(_ operation: CloudOperation, entry: ArrivalEntry) async throws -> Bool {
    guard operation.kind != .archive, entry.removed == nil,
          operation.entityId == entry.recordId, operation.revision == entry.versionId,
          operation.parents == entry.parents, operation.originDevice == entry.originDeviceId,
          operation.createdAt == entry.modifiedAt else { throw CloudFailure.invalidRequest }
    return try await port.commitLegacy(.init(sourceId: operation.source.sourceId,
      recordId: operation.source.recordId, versionId: operation.revision), entry)
  }

  public func retainUnknown(_ opaque: Opaque) async throws {
    guard !opaque.sourceId.isEmpty, !opaque.format.isEmpty else { throw CloudFailure.invalidRequest }
    try CloudArrivalWire.hash(opaque.sourceRoot)
    try await port.retainOpaque(opaque)
  }

  public func markNotOnDevice(recordId: String, deviceId: String) async throws {
    try await port.localAbsence(recordId, deviceId)
  }

  public func mayPlace(recordId: String, deviceId: String) async throws -> Bool {
    try await port.placementAllowed(recordId, deviceId)
  }

  public func pendingDeleteIntents() async throws -> [CloudValue] { try await port.pendingDeletes() }

  public struct Resolution: Sendable {
    public let current: ArrivalEntry
    /// Includes superseded ancestors. The existing version owner retains them for 30 days from replacement.
    public let retained: [ArrivalEntry]
  }

  /// Union before resolving. A replay cannot invent a new timestamp or alternate content under the same id.
  public static func resolve(_ input: [ArrivalEntry]) throws -> Resolution {
    guard let first = input.first else { throw CloudFailure.invalidRequest }
    var versions: [String: ArrivalEntry] = [:]
    for entry in input {
      guard entry.kind == first.kind, entry.recordId == first.recordId,
            entry.projectId == first.projectId, entry.rootId == first.rootId,
            !entry.parents.contains(entry.versionId) else { throw CloudFailure.invalidRequest }
      if let old = versions[entry.versionId], old != entry { throw CloudFailure.idReused }
      versions[entry.versionId] = entry
    }
    // All known ancestors lose to descendants regardless of the wall clock. Missing older history is
    // allowed: the immediate parent still removes a known head from the candidate set.
    var ancestors = Set<String>()
    for entry in versions.values {
      var pending = entry.parents
      var visited = Set<String>()
      while let id = pending.popLast() {
        guard id != entry.versionId else { throw CloudFailure.invalidRequest }
        if visited.insert(id).inserted {
          ancestors.insert(id)
          pending += versions[id]?.parents ?? []
        }
      }
    }
    let heads = versions.values.filter { !ancestors.contains($0.versionId) }
    guard let current = heads.max(by: {
      ($0.modifiedAt, $0.originDeviceId, $0.versionId) < ($1.modifiedAt, $1.originDeviceId, $1.versionId)
    }) else { throw CloudFailure.invalidRequest }
    return .init(current: current, retained: versions.values.filter { $0.versionId != current.versionId }
      .sorted { $0.versionId < $1.versionId })
  }

  /// A scan is evidence of presence only. Missing records and unknown kinds remain in the catalog even
  /// after a complete scan. Only the separate explicit delete-intent owner may reduce that catalog.
  public static func retainingCatalog(known: [ArrivalEntry], observed: [ArrivalEntry]) throws -> [ArrivalEntry] {
    var result: [String: ArrivalEntry] = [:]
    for entry in known + observed {
      let key = try CloudSyncBytes.hash(CloudWire.canonical([entry.kind, entry.projectId ?? "", entry.rootId ?? "", entry.recordId, entry.versionId]))
      if let old = result[key], old != entry { throw CloudFailure.idReused }
      result[key] = entry
    }
    return result.keys.sorted().compactMap { result[$0] }
  }

  public struct Inventory: Codable, Equatable, Sendable {
    public let count: ArrivalCounter
    public let bytes: ArrivalCounter
    public let root: String
    public init(count: ArrivalCounter, bytes: ArrivalCounter, root: String) {
      self.count = count
      self.bytes = bytes
      self.root = root
    }
  }

  private struct Line: Encodable {
    let kind: String
    let projectId: String?
    let recordId: String
    let versionId: String
    let rawBytes: ArrivalCounter
    let rawSha256: String
    let normalizedSha256: String?
    enum CodingKeys: String, CodingKey { case kind, projectId, recordId, versionId, rawBytes, rawSha256, normalizedSha256 }
    func encode(to encoder: Encoder) throws {
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(kind, forKey: .kind)
      try c.encode(projectId, forKey: .projectId)
      try c.encode(recordId, forKey: .recordId)
      try c.encode(versionId, forKey: .versionId)
      try c.encode(rawBytes, forKey: .rawBytes)
      try c.encode(rawSha256, forKey: .rawSha256)
      try c.encodeIfPresent(normalizedSha256, forKey: .normalizedSha256)
    }
  }

  public static func inventory(_ entries: [ArrivalEntry]) throws -> Inventory {
    let summary = try ArrivalWholeSetProof.records(entries)
    return try .init(count: ArrivalCounter(summary.count), bytes: ArrivalCounter(summary.bytes), root: summary.root)
  }

  public struct Leaf: Codable, Equatable, Sendable {
    public let id: String
    public let count: ArrivalCounter
    public let bytes: ArrivalCounter
    public let root: String
    public init(id: String, inventory: Inventory) {
      self.id = id
      count = inventory.count
      bytes = inventory.bytes
      root = inventory.root
    }
  }

  public static func parentRoot(_ leaves: [Leaf]) throws -> String {
    try ArrivalWholeSetProof.branches(leaves.map {
      .init(id: $0.id, summary: .init(count: $0.count.value, bytes: $0.bytes.value, root: $0.root))
    }).root
  }
}
