import Foundation
import TerminalDeckNativeCore

/// Values only. Durable state belongs to the existing kind keeper and its writer transaction.
public enum BackendArrivalB9KeeperTransactions {
  public static func pending(entries: [ArrivalEntry],
    intent: CloudDeleteIntent) throws -> BackendArrivalW8Delete.PendingPublication {
    guard !entries.isEmpty else { throw BackendArrivalW8Delete.Failure.invalidAuthority }
    let result: BackendArrivalW8Delete.PendingPublication
    if entries.allSatisfy({ $0.removed == nil }) {
      let actor = CloudDeleteActor(by: intent.by, mac: intent.mac, macName: "",
        session: intent.session, agent: intent.agent, at: intent.at, group: intent.group)
      let authored = try BackendArrivalW8Delete.publication(entries, scope: intent.scope, actor: actor)
      // Tasks/seats refuse Cloud-only at this transaction boundary; callers choose Everywhere first.
      guard authored.intent.scope == intent.scope.rawValue else { throw BackendArrivalW8Delete.Failure.invalidAuthority }
      result = .init(entries: authored.entries, intent: authored.intent)
    } else {
      guard entries.allSatisfy({ $0.removed != nil }) else { throw BackendArrivalW8Delete.Failure.invalidAuthority }
      let removals = try Dictionary(grouping: entries, by: { Partition(kind: $0.kind, project: $0.projectId) })
        .map { key, rows in ArrivalDeleteIntent.Removal(kind: key.kind, projectId: key.project, items: try .init(Int64(rows.count))) }
        .sorted { ($0.kind, $0.projectId ?? "") < ($1.kind, $1.projectId ?? "") }
      result = .init(entries: entries, intent: try BackendArrivalRecords.catalogDeleteIntent(intent, removals: removals))
    }
    try result.validate()
    return result
  }

  /// The coordinator authenticates the returned generation before delivering .published. A receipt
  /// alone contains no action id: matching the durable pending body remains the owner's obligation.
  public static func acceptedAt(_ pending: BackendArrivalW8Delete.PendingPublication,
    receipt: ArrivalIndexPublished) throws -> Int64 {
    try pending.validate()
    try receipt.inventory.validate()
    try CloudArrivalWire.uuid(receipt.requestId)
    guard BackendCloudVersionKeeper.isSha(receipt.descriptorHash) else { throw BackendArrivalW8Delete.Failure.unexpectedAnswer }
    guard receipt.v == 2, receipt.inventory.complete, receipt.sequence.value > 0,
      receipt.generation.value > 0, receipt.parentGeneration.value == receipt.generation.value - 1 else {
      throw BackendArrivalW8Delete.Failure.unexpectedAnswer
    }
    _ = try BackendArrivalW8Delete.retentionEnd(receipt.committedAt)
    return receipt.committedAt
  }

  static func actionIdentity(_ pending: BackendArrivalW8Delete.PendingPublication) throws -> String {
    try pending.validate()
    return CloudSyncBytes.hash(try CloudArrivalWire.encode(BackendArrivalW8Delete.PendingPublication(entries: pending.entries, intent: pending.intent)))
  }

  private struct Partition: Hashable { let kind: String; let project: String? }

  /// Optional dynamic scope travels through awaited legacy owner calls. It is acquired only at
  /// their final synchronous write, never across an await, and never recursively locks account.
  @TaskLocal static var acceptedIndex: ArrivalVerifiedIndex?
  static func requireAcceptedIndex(_ pending: BackendArrivalW8Delete.PendingPublication,
    receipt: ArrivalIndexPublished) throws {
    guard let index = acceptedIndex, let publication = index.publication,
      index.scanComplete, publication.requestId == receipt.requestId, publication.generation == receipt.generation,
      publication.descriptorHash == receipt.descriptorHash, publication.inventory == receipt.inventory,
      publication.committedAt == receipt.committedAt, let intent = publication.deleteIntent,
      intent.group == pending.intent.group, intent.scope == pending.intent.scope, intent.by == pending.intent.by,
      intent.mac == pending.intent.mac, intent.at == pending.intent.at,
      intent.session == pending.intent.session, intent.agent == pending.intent.agent, intent.mac == publication.createdBy,
      pending.intent.removals.allSatisfy({ removal in intent.removals.contains { $0.kind == removal.kind && $0.projectId == removal.projectId && $0.items >= removal.items } }),
      pending.entries.allSatisfy({ index.entries.contains($0) }) else {
      throw BackendArrivalW8Delete.Failure.invalidHistory
    }
    _ = try acceptedAt(pending, receipt: receipt)
  }

  @TaskLocal static var lease: BackendArrivalW8Delete.Lease?
  @TaskLocal static var expectedInstructions: [String: String] = [:]
  @TaskLocal static var markPlaces: Set<String> = []
  @TaskLocal static var marks: [String: CloudDeleteMark] = [:]
  @TaskLocal static var restoringGroup: String?
  @TaskLocal static var expected: [ArrivalEntry] = []
  static func withMutation<T>(_ operation: () throws -> T) throws -> T {
    if let lease { return try lease.withMutation(operation) }
    return try BackendArrivalW3Keys.withCurrentOwnerMutation(operation)
  }

  static func operation(_ entry: ArrivalEntry) throws -> CloudOperation {
    try entry.validate()
    guard entry.removed == nil, entry.payloadType == "td-arrival-owned-record-1", entry.storageClass == .brain else {
      throw BackendArrivalW8Delete.Failure.changed
    }
    let operation = try CloudWire.decode(CloudOperation.self,
      from: CloudWire.canonical(CloudValue(entry.payload.raw["legacyOperation"])))
    guard operation.revision == entry.versionId, operation.entityId == entry.recordId,
      operation.parents == entry.parents, operation.originDevice == entry.originDeviceId,
      operation.createdAt == entry.modifiedAt,
      CloudSyncBytes.hash(try CloudWire.canonical(operation.payload)) == operation.payloadHash else {
      throw BackendArrivalW8Delete.Failure.changed
    }
    return operation
  }

  static func preferred(_ incoming: ArrivalEntry, over current: ArrivalEntry, known: [ArrivalEntry]) throws -> Bool {
    guard BackendArrivalW8Delete.identity(incoming) == BackendArrivalW8Delete.identity(current) else { throw CloudFailure.versionChanged }
    if incoming.versionId == current.versionId {
      guard incoming == current else { throw CloudFailure.versionChanged }
      return false
    }
    var versions: [String: ArrivalEntry] = [:]
    for entry in known + [incoming, current] {
      if let old = versions[entry.versionId], old != entry { throw CloudFailure.versionChanged }
      versions[entry.versionId] = entry
    }
    func ancestor(_ id: String, of entry: ArrivalEntry) throws -> Bool {
      var queue = entry.parents, seen = Set<String>()
      while let parent = queue.popLast() {
        if parent == id { return true }
        guard seen.insert(parent).inserted else { continue }
        guard let known = versions[parent] else { throw CloudFailure.unavailable }
        queue += known.parents
      }
      return false
    }
    if try ancestor(current.versionId, of: incoming) { return true }
    if try ancestor(incoming.versionId, of: current) { return false }
    return (incoming.modifiedAt, incoming.originDeviceId, incoming.versionId) > (current.modifiedAt, current.originDeviceId, current.versionId)
  }

  public static func ownerItemId(_ presented: String) -> String {
    for (shown, owned) in [("memory|", "memory:"), ("agents|", "agent:"), ("tasks|", "task:"), ("projects|", "project:")] {
      if presented.hasPrefix(shown) { return owned + String(presented.dropFirst(shown.count)) }
    }
    return presented
  }

  static func timestamp(_ value: Double?) throws -> Int64 {
    guard let value else { return 0 }
    guard value.isFinite, let milliseconds = Int64(exactly: value.rounded(.towardZero)), milliseconds >= 0 else {
      throw CloudFailure.invalidRequest
    }
    return milliseconds
  }

  static func manualItem(_ item: CloudDeleteItem, kind: BackendCloudContents.Kind, bytes: Int64?, at: Int64,
    versions: [BackendCloudVersionKeeper.Kept] = [], binned: Bool = false) -> BackendCloudContents.Item {
    let presented: String
    switch kind {
    case .memory: presented = "memory|" + (item.place ?? String(item.id.dropFirst("memory:".count)))
    case .agents:
      let id = BackendCloudLeanAgents.agentKind.id(of: item.id) ?? BackendCloudLeanAgents.instructionKind.id(of: item.id) ?? item.id
      presented = "agents|" + id
    case .tasks: presented = "tasks|" + (BackendCloudKindsTasks.kind.id(of: item.id) ?? item.id)
    case .projects: presented = "projects|" + (BackendCloudLeanProjects.kind.id(of: item.id) ?? item.id)
    default: presented = item.id
    }
    var row = BackendCloudContents.Item(id: presented, kind: kind,
      name: BackendCloudContentsWords.plain(item.name) ?? kind.title, place: item.place,
      changedBy: "", changedAt: at, presence: [], onDevices: [], history: [], bytes: bytes,
      entries: nil, note: nil, isText: true)
    row.deleteItems = [item]
    row.canRemove = !binned
    row.canOpen = true
    row.canPutBack = binned
    row.versions = versions.map { .init(id: $0.sha256, at: $0.at, device: BackendCloudContentsWords.plain($0.device) ?? "another device", bytes: $0.bytes, keptUntil: $0.keptUntil) }
    if binned { row.state = .inBin(removedAt: at) }
    return row
  }

  static func receipt(_ entry: ArrivalEntry) -> ArrivalPlacementReceipt {
    .init(recordId: entry.recordId, versionId: entry.versionId,
      rawSha256: entry.rawSha256, normalizedSha256: entry.normalizedSha256)
  }
}
