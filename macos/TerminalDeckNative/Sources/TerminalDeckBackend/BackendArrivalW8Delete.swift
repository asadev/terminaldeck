import Foundation
import TerminalDeckNativeCore

/// Optional capability of an actual kind owner. A read-side account check is not a writer lease.
/// Owners implement this at their existing keeper/edit transaction, without opening another store.
public protocol BackendArrivalW8DeleteWriter: CloudDeleteOwning {
  func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer
}

/// New kinds can resolve their sealed identity without consulting a manual file-manager/Bin port.
public protocol BackendArrivalW8DeleteRouting: CloudDeleteOwning {
  func arrivalW8Item(_ entry: ArrivalEntry) async throws -> CloudDeleteItem?
  func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) async throws -> CloudDeleteMark?
}

/// Account-local integration only: durable marks and keepers stay with the released kind owners.
/// This actor neither watches files nor infers intent from a scan, a switch, or an absent row.
public actor BackendArrivalW8Delete {
  public enum Failure: Error, Equatable, Sendable {
    case manualOnly, missingOwner, missingWriterLease, ambiguousOwner, invalidAuthority
    case incompleteCatalog, invalidHistory, expired, changed, unexpectedAnswer, unavailable
  }

  public struct Lease: Sendable {
    public let account: CloudArrivalWriteLifetime
    private let attachment: CloudArrivalWriteLifetime
    private let allowed: @Sendable (ArrivalEntry) throws -> Bool
    public init(account: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime) {
      self.account = account; self.attachment = attachment; self.allowed = { _ in true }
    }
    public init(account: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime,
      allowed: @escaping @Sendable (ArrivalEntry) throws -> Bool) {
      self.account = account; self.attachment = attachment; self.allowed = allowed
    }
    /// Call inside the owner's synchronous final mutation, not as an asynchronous preflight.
    public func require(_ entries: [ArrivalEntry]) throws {
      for entry in entries where try !allowed(entry) { throw Failure.changed }
    }
    public func check() throws { try withMutation {} }
    /// The owner re-reads its mark/choice and compares the target inside this same operation.
    public func withMutation<T>(_ operation: () throws -> T) throws -> T {
      try account.withMutation {
        if account === attachment { return try operation() }
        return try attachment.withMutation(operation)
      }
    }
  }

  public enum OwnerAction: Sendable {
    case delete([CloudDeleteItem], [ArrivalEntry], CloudDeleteScope, CloudDeleteActor)
    case remove(ArrivalEntry, CloudDeleteIntent)
    case removeVerified(ArrivalEntry, CloudDeleteIntent, ArrivalCounter, Int64)
    case catalog([ArrivalEntry])
    case bringBack([CloudDeleteItem], CloudBringBackDestination)
    case putBack(String)
    case restore([ArrivalEntry], [ArrivalEntry], String)
    case purge([CloudDeleteItem])
    case useVersion(String, String)
    case notHere, binGroups, pending
    case recordPublication(PendingPublication, ArrivalIndexPublished)
    case published(PendingPublication, ArrivalIndexPublished)
  }
  public enum OwnerAnswer: Sendable {
    case group(CloudBinGroup), groups([CloudBinGroup]), marks([CloudNotHereItem]), pending([PendingPublication])
    case items([CloudDeleteItem]), entries([ArrivalEntry]), receipt(ArrivalPlacementReceipt), done
  }

  /// A durable action read from the actual keeper's pending journal, never from an inventory diff.
  public struct PendingPublication: Codable, Equatable, Sendable {
    public let entries: [ArrivalEntry]
    public let intent: ArrivalDeleteIntent
    public let publicationReceipt: ArrivalIndexPublished?
    public init(entries: [ArrivalEntry], intent: ArrivalDeleteIntent, publicationReceipt: ArrivalIndexPublished? = nil) {
      self.entries = entries; self.intent = intent; self.publicationReceipt = publicationReceipt
    }
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.entries == rhs.entries && lhs.intent == rhs.intent }
    public func validate() throws {
      try intent.validate()
      guard !entries.isEmpty, Set(entries.map(BackendArrivalW8Delete.versionIdentity)).count == entries.count else { throw Failure.invalidAuthority }
      var counts: [String: Int64] = [:]
      for entry in entries {
        try entry.validate()
        let sealed = try BackendArrivalW8Delete.intent(entry)
        guard sealed.group == intent.group, sealed.scope.rawValue == intent.scope, sealed.by.rawValue == intent.by,
          sealed.mac == intent.mac, sealed.at == intent.at, sealed.session == intent.session, sealed.agent == intent.agent else {
          throw Failure.invalidAuthority
        }
        counts[BackendArrivalW8Delete.partition(entry.kind, entry.projectId), default: 0] += 1
      }
      let expected = Dictionary(uniqueKeysWithValues: intent.removals.map {
        (BackendArrivalW8Delete.partition($0.kind, $0.projectId), $0.items.value)
      })
      guard counts == expected else { throw Failure.invalidAuthority }
    }
  }

  public struct Target: Sendable {
    public let item: CloudDeleteItem
    public let route: String
    public init(item: CloudDeleteItem, route: String? = nil) {
      self.item = item; self.route = route ?? BackendCloudDeletePage.route(item)
    }
  }

  /// Only an authenticated service answer plus receiver-verified sealed membership makes one.
  public struct Generation: Sendable {
    public let number: ArrivalCounter
    public let projectId: String?
    public let committedAt: Int64
    public let intent: ArrivalDeleteIntent?
    public let entries: [ArrivalEntry]
    public private(set) var publication: ArrivalIndexAnswer?
    public private(set) var verified: ArrivalVerifiedIndex?
    public init(answer: ArrivalIndexAnswer, verified: ArrivalVerifiedIndex) throws {
      guard verified.publication == answer, verified.scanComplete, answer.generation == verified.generation,
        answer.inventory == verified.inventory, answer.members == verified.members,
        let committedAt = answer.committedAt, committedAt > 0 else { throw Failure.invalidHistory }
      self.init(number: verified.generation, projectId: verified.projectId, committedAt: committedAt,
        intent: answer.deleteIntent, entries: verified.entries)
      publication = answer
      self.verified = verified
    }
    // Internal for synthetic authenticated-history stand-ins; production uses the initializer above.
    init(number: ArrivalCounter, projectId: String?, committedAt: Int64,
      intent: ArrivalDeleteIntent?, entries: [ArrivalEntry]) {
      self.number = number; self.projectId = projectId; self.committedAt = committedAt
      self.intent = intent; self.entries = entries
      self.publication = nil
      self.verified = nil
    }
  }

  public struct RetainedGroup: Sendable {
    public let group: CloudBinGroup
    public let entries: [ArrivalEntry]
    public let keptUntil: Int64
    public let projectId: String?
  }

  /// Internal common-owner capability. It is never exposed as an MCP/Bin operation.
  public struct PublicationReceipts: Sendable {
    public let accepted: @Sendable (String) async throws -> ArrivalIndexPublished?
    public let find: @Sendable (String, String) async throws -> ArrivalIndexPublished?
    public let acknowledge: @Sendable (String, String) async throws -> Void
    public init(publisher: BackendArrivalCatalogPublisher) {
      accepted = { try await publisher.acceptedPublication(requestId: $0) }
      find = { try await publisher.acceptedPublication(ownerId: $0, actionId: $1) }
      acknowledge = { try await publisher.acknowledgePublication(requestId: $0, ownerId: $1) }
    }
  }

  public struct Ports: Sendable {
    public var publicationReceipts: PublicationReceipts?
    public let check: @Sendable () async throws -> Void
    public let syncEnabled: @Sendable (String) async throws -> Bool
    public let mark: @Sendable (ArrivalEntry, Lease) async throws -> CloudDeleteMark?
    public let target: @Sendable (ArrivalEntry) async throws -> Target?
    public let owners: @Sendable () async throws -> [String: any CloudDeleteOwning]
    public let manuals: @Sendable () async throws -> [BackendArrivalComposition.ManualAccess]
    public let history: @Sendable (String?, ArrivalCounter?) async throws -> Generation
    public let publish: @Sendable ([ArrivalEntry], ArrivalDeleteIntent?) async throws -> ArrivalIndexPublished
    public let sourceChanged: @Sendable (String) async -> Void
    public let macName: @Sendable (String) async -> String
    public let now: @Sendable () -> Int64
    public let mutationAllowed: @Sendable (ArrivalEntry) throws -> Bool
    public init(check: @escaping @Sendable () async throws -> Void,
      syncEnabled: @escaping @Sendable (String) async throws -> Bool,
      mark: @escaping @Sendable (ArrivalEntry, Lease) async throws -> CloudDeleteMark?,
      target: @escaping @Sendable (ArrivalEntry) async throws -> Target?,
      owners: @escaping @Sendable () async throws -> [String: any CloudDeleteOwning],
      manuals: @escaping @Sendable () async throws -> [BackendArrivalComposition.ManualAccess],
      history: @escaping @Sendable (String?, ArrivalCounter?) async throws -> Generation,
      publish: @escaping @Sendable ([ArrivalEntry], ArrivalDeleteIntent?) async throws -> ArrivalIndexPublished,
      sourceChanged: @escaping @Sendable (String) async -> Void,
      macName: @escaping @Sendable (String) async -> String,
      now: @escaping @Sendable () -> Int64 = { CloudSyncBytes.now() },
      mutationAllowed: @escaping @Sendable (ArrivalEntry) throws -> Bool = { _ in true }) {
      self.publicationReceipts = nil
      self.check = check; self.syncEnabled = syncEnabled; self.mark = mark; self.target = target
      self.owners = owners; self.manuals = manuals; self.history = history; self.publish = publish
      self.sourceChanged = sourceChanged
      self.macName = macName; self.now = now; self.mutationAllowed = mutationAllowed
    }
  }

  public let deviceId: String
  private let ports: Ports
  private let active = CloudArrivalWriteLifetime()
  private let account: CloudArrivalWriteLifetime
  private var subject: String?
  private var receivePublications: [String: ArrivalIndexAnswer] = [:]
  private var removalContexts: [String: (ArrivalCounter, Int64)] = [:]
  private var removalFailures: [String: any Error] = [:]
  private var stopped = false
  private var mutating = false
  private var catalogs: [String: [ArrivalEntry]] = [:]
  private var routingOwners: [String: any CloudDeleteOwning] = [:]

  public init(deviceId: String, lifetime: CloudArrivalWriteLifetime, ports: Ports) {
    self.deviceId = deviceId.lowercased(); self.account = lifetime; self.ports = ports
  }
  public init(subject: String, deviceId: String, lifetime: CloudArrivalWriteLifetime, ports: Ports) {
    self.subject = subject; self.deviceId = deviceId.lowercased(); self.account = lifetime; self.ports = ports
  }
  public nonisolated var lease: Lease { .init(account: account, attachment: active, allowed: ports.mutationAllowed) }
  private func check() async throws {
    try lease.check()
    try await ports.check()
    try lease.check()
    guard !stopped else { throw CancellationError() }
  }
  public func stop() {
    active.invalidate()
    stopped = true
    catalogs.removeAll()
    routingOwners.removeAll()
    receivePublications.removeAll()
    removalContexts.removeAll()
    removalFailures.removeAll()
  }
  public func start() async throws {
    try await check()
    _ = try await contributedOwners()
  }

  public func catalog(_ index: ArrivalVerifiedIndex) async throws {
    _ = try await contributedOwners()
    try await accept(entries: index.entries, projectId: index.projectId, complete: index.scanComplete)
  }
  /// This overload accepts only the receiver-created capability for this exact account/cut.
  public func catalog(_ index: ArrivalVerifiedIndex, publication: ArrivalIndexAnswer) async throws {
    try await check()
    guard let subject, index.isForAccount(subject), index.publication == publication,
      index.scanComplete, index.inventory.complete, index.generation == publication.generation,
      index.inventory == publication.inventory, index.members == publication.members,
      let committedAt = publication.committedAt else { throw Failure.invalidHistory }
    _ = try Self.retentionEnd(committedAt)
    if let intent = publication.deleteIntent {
      try intent.validate()
      let removals = index.entries.filter { $0.removed?.group == intent.group }
      let pending = PendingPublication(entries: removals, intent: intent)
      try pending.validate()
      guard intent.mac == publication.createdBy else { throw Failure.invalidAuthority }
    }
    var contexts: [String: (ArrivalCounter, Int64)] = [:]
    var failures: [String: any Error] = [:]
    // Historical verification must finish BEFORE receiver.receive owns its running flag. The
    // removal callback consumes only these capabilities and never re-enters that receiver.
    for entry in index.entries where entry.removed != nil {
      let key = Self.versionIdentity(entry)
      do {
        let intent = try Self.intent(entry)
        if publication.deleteIntent?.group == intent.group {
          contexts[key] = (publication.generation, committedAt)
        } else {
          contexts[key] = try await removalPublication(entry, intent: intent, projectId: index.projectId)
        }
      } catch { failures[key] = error }
    }
    try await check()
    let scope = Self.scopeKey(index.projectId)
    if let newer = receivePublications[scope], newer.generation > publication.generation { throw Failure.changed }
    let owners = try await contributedOwners()
    // Actual owners adopt only originals that still match their current material, under their lease.
    for route in owners.keys.sorted() {
      guard let owner = owners[route] as? any BackendArrivalW8DeleteWriter,
        let routing = owners[route] as? any BackendArrivalW8DeleteRouting else { continue }
      var selected: [ArrivalEntry] = []
      for entry in index.entries where entry.removed == nil {
        if try await routing.arrivalW8Item(entry) != nil,
          try await disposition(entry) == .required { selected.append(entry) }
      }
      if !selected.isEmpty {
        guard case .done = try await owner.arrivalW8Perform(.catalog(selected), lease: lease) else { throw Failure.unexpectedAnswer }
      }
    }
    try await check()
    try await accept(entries: index.entries, projectId: index.projectId, complete: index.scanComplete)
    if let newer = receivePublications[scope], newer.generation > publication.generation { throw Failure.changed }
    receivePublications[scope] = publication
    for (key, context) in contexts { removalContexts[key] = context; removalFailures[key] = nil }
    for (key, failure) in failures { removalFailures[key] = failure; removalContexts[key] = nil }
  }

  private func removalPublication(_ entry: ArrivalEntry, intent: CloudDeleteIntent,
    projectId: String?) async throws -> (ArrivalCounter, Int64) {
    // The current catalog may retain an older tombstone. Its original signed generation, not the
    // latest catalog time or a publisher timestamp, supplies service acceptance for that group.
    var generation = try await ports.history(projectId, nil)
    while true {
      try await check()
      guard let subject, let verified = generation.verified, verified.isForAccount(subject),
        generation.projectId == projectId else { throw Failure.invalidHistory }
      if let published = generation.publication, let captured = published.deleteIntent,
        captured.group == intent.group {
        guard generation.entries.contains(entry), captured.scope == intent.scope.rawValue,
          captured.by == intent.by.rawValue, captured.mac == intent.mac, captured.at == intent.at,
          captured.session == intent.session, captured.agent == intent.agent,
          captured.removals.contains(where: { $0.kind == entry.kind && $0.projectId == entry.projectId }) else {
          throw Failure.invalidAuthority
        }
        return (generation.number, generation.committedAt)
      }
      guard generation.number.value > 1 else { throw Failure.unavailable }
      generation = try await ports.history(projectId, try .init(generation.number.value - 1))
    }
  }

  private func acknowledge(_ pending: PendingPublication, receipt: ArrivalIndexPublished) async throws -> ArrivalVerifiedIndex {
    _ = try BackendArrivalB9KeeperTransactions.acceptedAt(pending, receipt: receipt)
    let generation = try await ports.history(nil, receipt.generation)
    try await check()
    guard let publication = generation.publication, let intent = publication.deleteIntent,
      generation.number == receipt.generation, receipt.parentGeneration.value == generation.number.value - 1,
      publication.createdBy == pending.intent.mac, publication.requestId == receipt.requestId, publication.inventory == receipt.inventory,
      publication.descriptorHash == receipt.descriptorHash, publication.committedAt == receipt.committedAt,
      intent.group == pending.intent.group, intent.by == pending.intent.by, intent.mac == pending.intent.mac,
      intent.at == pending.intent.at, intent.scope == pending.intent.scope,
      intent.session == pending.intent.session, intent.agent == pending.intent.agent,
      pending.intent.removals.allSatisfy({ removal in intent.removals.contains { $0.kind == removal.kind &&
        $0.projectId == removal.projectId && $0.items >= removal.items } }),
      pending.entries.allSatisfy({ generation.entries.contains($0) }), let verified = generation.verified,
      let subject, verified.isForAccount(subject) else { throw Failure.invalidHistory }
    return verified
  }

  public static func publicationRecipient(route: String, pending: PendingPublication) throws -> BackendArrivalCatalogPublisher.Recipient {
    guard !route.isEmpty, !route.contains("\0") else { throw Failure.invalidAuthority }
    return .init(ownerId: "w8:" + route, actionId: try BackendArrivalB9KeeperTransactions.actionIdentity(pending))
  }

  private func finishPublication(_ pending: PendingPublication, receipt: ArrivalIndexPublished,
    route: String, owner: any BackendArrivalW8DeleteWriter) async throws {
    try await check()
    guard let receipts = ports.publicationReceipts else { throw Failure.unavailable }
    if let persisted = pending.publicationReceipt, persisted != receipt { throw Failure.invalidHistory }
    let recipient = try Self.publicationRecipient(route: route, pending: pending)
    let common = try await receipts.accepted(receipt.requestId)
    guard common == receipt || (common == nil && pending.publicationReceipt == receipt) else { throw Failure.invalidHistory }
    let verified = try await acknowledge(pending, receipt: receipt)
    try await check()
    if pending.publicationReceipt == nil {
      guard case .done = try await owner.arrivalW8Perform(.recordPublication(pending, receipt), lease: lease) else {
        throw Failure.unexpectedAnswer
      }
    }
    // Read the actual owner again. A successful callback without its exact durable pending body
    // and original receipt is insufficient permission to release the common acknowledgement.
    guard case .pending(let actions) = try await owner.arrivalW8Perform(.pending, lease: lease),
      actions.contains(where: { $0 == pending && $0.publicationReceipt == receipt }) else { throw Failure.changed }
    try await check()
    if common != nil {
      try await BackendArrivalCatalogPublisher.$acknowledgementAuthority.withValue(lease) {
        try await receipts.acknowledge(receipt.requestId, recipient.ownerId)
      }
    }
    try await check()
    let answer = try await BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(verified) {
      try await owner.arrivalW8Perform(.published(pending, receipt), lease: self.lease)
    }
    guard case .done = answer else { throw Failure.unexpectedAnswer }
    try await check()
  }

  func accept(entries: [ArrivalEntry], projectId: String?, complete: Bool) async throws {
    try await check()
    guard complete else { throw Failure.incompleteCatalog }
    for entry in entries { try entry.validate() }
    guard Set(entries.map(Self.versionIdentity)).count == entries.count else { throw Failure.invalidHistory }
    // A failed/incomplete cut leaves the previously verified catalog intact.
    catalogs[Self.scopeKey(projectId)] = entries
  }

  public func disposition(_ entry: ArrivalEntry) async throws -> ArrivalLocalDisposition {
    try await check()
    let policyKind = entry.kind == BackendArrivalHistory.kind && entry.removed == nil
      ? try BackendArrivalHistory.record(entry).category.progressKind : entry.kind
    let enabled = entry.kind == "memory" && entry.payload.raw["row"].string == CloudSyncChoices.accountMarksRow
      ? true : try await ports.syncEnabled(policyKind)
    try await check()
    guard enabled else { return BackendArrivalRecords.localDisposition(nil, syncEnabled: false) }
    var mark = try await ports.mark(entry, lease)
    if mark == nil, let target = try await target(entry),
      let owner = routingOwners[target.route] as? any BackendArrivalW8DeleteRouting {
      mark = try await owner.arrivalW8Mark(entry, lease: lease)
    }
    try await check()
    return BackendArrivalRecords.localDisposition(mark, syncEnabled: true)
  }

  /// A receive callback is called only for a verified sealed removal. It does not call deleteItems,
  /// which would reauthor a remote person's action as a new local one.
  public func remove(_ entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
    try await check()
    try entry.validate()
    let intent = try Self.intent(entry)
    guard let target = try await target(entry) else { throw Failure.missingOwner }
    let owner = try await writer(route: target.route)
    try await check()
    guard let publication = receivePublications[Self.scopeKey(entry.projectId)] ?? receivePublications[Self.scopeKey(nil)],
      publication.generation.value > 0 else { throw Failure.unavailable }
    let key = Self.versionIdentity(entry)
    if let failure = removalFailures[key] { throw failure }
    guard let (generation, committedAt) = removalContexts[key] else { throw Failure.unavailable }
    let answer = try await owner.arrivalW8Perform(.removeVerified(entry, intent, generation, committedAt), lease: lease)
    try await check()
    guard case .receipt(let receipt) = answer, receipt.recordId == entry.recordId,
      receipt.versionId == entry.versionId, receipt.rawSha256 == entry.rawSha256,
      receipt.normalizedSha256 == entry.normalizedSha256 else { throw Failure.unexpectedAnswer }
    return receipt
  }

  /// This list is built from current verified entries only; it never calls ManualAccess.
  public func deleteTargets() async throws -> [BackendCloudDeleteDoor.Target] {
    try await check()
    var seen = Set<String>(), result: [BackendCloudDeleteDoor.Target] = []
    for entry in catalogs.values.flatMap({ $0 }) where entry.removed == nil {
      if let target = try await target(entry), routingOwners[target.route] != nil, seen.insert(BackendCloudDeletePage.key(target.item)).inserted {
        result.append(.init(item: target.item, projectId: entry.projectId))
      }
    }
    try await check()
    return result
  }

  private func contributedOwners() async throws -> [String: any CloudDeleteOwning] {
    try await check()
    var result: [String: any CloudDeleteOwning] = [:]
    for manual in try await ports.manuals() {
      for (route, owner) in try await manual.owners() {
        guard result[route] == nil else { throw Failure.ambiguousOwner }
        result[route] = owner
      }
    }
    try await check()
    routingOwners = result
    return result
  }

  private func target(_ entry: ArrivalEntry) async throws -> Target? {
    var matches: [Target] = []
    for (route, candidate) in routingOwners {
      if let owner = candidate as? any BackendArrivalW8DeleteRouting,
        let item = try await owner.arrivalW8Item(entry) { matches.append(.init(item: item, route: route)) }
    }
    try await check()
    guard matches.count <= 1 else { throw Failure.ambiguousOwner }
    if let match = matches.first { return match }
    return try await ports.target(entry)
  }

  public func routedOwners() async throws -> [String: any CloudDeleteOwning] {
    let owners = try await contributedOwners()
    var result: [String: any CloudDeleteOwning] = [:]
    for (route, owner) in owners { result[route] = RouteOwner(route: route, underlying: owner, coordinator: self) }
    return result
  }

  /// A false flag is checked before obtaining a manual owner, including for a purported live id.
  /// Kind-specific tools have separate current-content ports and never use this aggregate.
  public func contents(allowBin: Bool) async throws -> [BackendCloudContents.Item] {
    guard allowBin else { throw Failure.manualOnly }
    try await check()
    var result: [BackendCloudContents.Item] = [], ids = Set<String>()
    for manual in try await ports.manuals() {
      for item in try await manual.contents() {
        guard ids.insert(item.id).inserted else { throw Failure.ambiguousOwner }
        result.append(item)
      }
    }
    try await check()
    return result
  }
  private func manual(for id: String, allowBin: Bool) async throws -> BackendArrivalComposition.ManualAccess? {
    guard allowBin else { throw Failure.manualOnly }
    try await check()
    var matches: [BackendArrivalComposition.ManualAccess] = []
    for manual in try await ports.manuals() {
      if try await manual.contents().contains(where: { $0.id == id }) { matches.append(manual) }
    }
    try await check()
    guard matches.count <= 1 else { throw Failure.ambiguousOwner }
    return matches.first
  }
  public func open(_ id: String, version: String?, allowBin: Bool) async throws -> Data? {
    guard let manual = try await manual(for: id, allowBin: allowBin) else { return nil }
    let data = try await manual.open(id, version)
    try await check()
    return data
  }
  public func useVersion(_ item: BackendCloudContents.Item, version: BackendCloudContents.Version,
    allowBin: Bool) async throws -> Bool {
    guard allowBin else { throw Failure.manualOnly }
    guard version.canUse, item.versions.contains(where: { $0.id == version.id && $0 == version }) else { throw Failure.changed }
    guard try await manual(for: item.id, allowBin: true) != nil else { return false }
    guard let route = item.deleteItems.first.map(BackendCloudDeletePage.route),
      item.deleteItems.allSatisfy({ BackendCloudDeletePage.route($0) == route }) else { throw Failure.missingOwner }
    guard case .done = try await ownerAction(.useVersion(BackendArrivalB9KeeperTransactions.ownerItemId(item.id), version.id), route: route) else {
      throw Failure.unexpectedAnswer
    }
    try await check()
    return true
  }

  private func writer(route: String) async throws -> any BackendArrivalW8DeleteWriter {
    var owners = try await ports.owners()
    for (key, value) in try await contributedOwners() {
      if let previous = owners[key] {
        guard (previous as AnyObject) === (value as AnyObject) else { throw Failure.ambiguousOwner }
      }
      owners[key] = value
    }
    guard let owner = owners[route] else { throw Failure.missingOwner }
    guard let writer = owner as? any BackendArrivalW8DeleteWriter else { throw Failure.missingWriterLease }
    try await check()
    return writer
  }

  /// Only an explicit app/tool action can reach this function. All selected records must resolve
  /// to this owner before it changes anything. The owner durably captures intent and keeper bytes.
  public func delete(route: String, items: [CloudDeleteItem], scope: CloudDeleteScope,
    actor: CloudDeleteActor) async throws -> CloudBinGroup {
    try await check()
    guard !mutating else { throw ArrivalReceiveFailure.ownerBusy }
    mutating = true
    defer { mutating = false }
    let selected = try await selectedEntries(items, route: route)
    let effective: CloudDeleteScope = selected.contains { Self.everywhereOnly.contains($0.kind) } ? .everywhere : scope
    guard actor.mac.lowercased() == deviceId else { throw Failure.invalidAuthority }
    let prepared = try Self.publication(selected, scope: effective, actor: actor)
    guard ports.publicationReceipts != nil else { throw Failure.unavailable }
    let owner = try await writer(route: route)
    try await check()
    guard case .group(let group) = try await owner.arrivalW8Perform(.delete(items, selected, effective, actor), lease: lease),
      group.id == actor.group, group.by == actor.by, group.at == actor.at,
      group.session == actor.session, group.agent == actor.agent, group.macName == actor.macName,
      Set(group.items.map(BackendCloudDeletePage.key)) == Set(items.map(BackendCloudDeletePage.key)) else {
      throw Failure.unexpectedAnswer
    }
    try await check()
    // The common publisher owns signed union/CAS, batching, journal, sender and unlock. If it is
    // not bound this throws; the kind owner's durable explicit intent remains available for retry.
    let pending = PendingPublication(entries: prepared.entries, intent: prepared.intent)
    let recipient = try Self.publicationRecipient(route: route, pending: pending)
    let published = try await BackendArrivalCatalogPublisher.$intendedRecipients.withValue([recipient]) {
      try await ports.publish(prepared.entries, prepared.intent)
    }
    try Self.validatePublicationReceipt(published)
    try await finishPublication(pending, receipt: published, route: route, owner: owner)
    return group
  }

  /// The existing lifecycle/source event calls this; it adds no watcher, timer or sender.
  /// Acceptance clears only the exact durable action, under the same kind owner's writer lease.
  public func flushPending() async throws {
    try await check()
    guard !mutating else { throw ArrivalReceiveFailure.ownerBusy }
    mutating = true
    defer { mutating = false }
    var owners = try await ports.owners()
    for (route, owner) in try await contributedOwners() {
      if let previous = owners[route] {
        guard (previous as AnyObject) === (owner as AnyObject) else { throw Failure.ambiguousOwner }
      }
      owners[route] = owner
    }
    var pending: [(route: String, owner: any BackendArrivalW8DeleteWriter, value: PendingPublication)] = []
    for route in owners.keys.sorted() {
      guard let owner = owners[route] as? any BackendArrivalW8DeleteWriter else { continue }
      guard case .pending(let actions) = try await owner.arrivalW8Perform(.pending, lease: lease) else { throw Failure.unexpectedAnswer }
      try await check()
      for action in actions {
        try action.validate()
        guard action.intent.mac == deviceId else { throw Failure.invalidAuthority }
        pending.append((route, owner, action))
      }
    }
    if pending.isEmpty { return }
    guard let receipts = ports.publicationReceipts else { throw Failure.unavailable }
    var unpublished: [(route: String, owner: any BackendArrivalW8DeleteWriter, value: PendingPublication)] = []
    for row in pending {
      let recipient = try Self.publicationRecipient(route: row.route, pending: row.value)
      let receipt: ArrivalIndexPublished?
      if let persisted = row.value.publicationReceipt { receipt = persisted }
      else { receipt = try await receipts.find(recipient.ownerId, recipient.actionId) }
      if let receipt {
        try await finishPublication(row.value, receipt: receipt, route: row.route, owner: row.owner)
      } else { unpublished.append(row) }
    }
    let groups = Dictionary(grouping: unpublished, by: { $0.value.intent.group })
    for key in groups.keys.sorted() {
      guard let group = groups[key], let first = group.first?.value.intent else { throw Failure.invalidAuthority }
      var entries: [ArrivalEntry] = [], counts: [String: (String, String?, Int64)] = [:]
      for row in group {
        let intent = row.value.intent
        guard intent.scope == first.scope, intent.by == first.by, intent.mac == first.mac,
          intent.at == first.at, intent.session == first.session, intent.agent == first.agent else { throw Failure.invalidAuthority }
        entries += row.value.entries
        for removal in intent.removals {
          let partition = Self.partition(removal.kind, removal.projectId)
          let count = counts[partition]?.2 ?? 0
          let (total, overflow) = count.addingReportingOverflow(removal.items.value)
          guard !overflow else { throw Failure.invalidAuthority }
          counts[partition] = (removal.kind, removal.projectId, total)
        }
      }
      let removals = try counts.keys.sorted().map { key -> ArrivalDeleteIntent.Removal in
        guard let row = counts[key] else { throw Failure.invalidAuthority }
        return .init(kind: row.0, projectId: row.1, items: try .init(row.2))
      }
      let intent = ArrivalDeleteIntent(scope: first.scope, by: first.by, mac: first.mac, session: first.session,
        agent: first.agent, at: first.at, group: first.group, removals: removals)
      try PendingPublication(entries: entries, intent: intent).validate()
      try await check()
      let recipients = try group.map { try Self.publicationRecipient(route: $0.route, pending: $0.value) }
      let published = try await BackendArrivalCatalogPublisher.$intendedRecipients.withValue(recipients) {
        try await ports.publish(entries, intent)
      }
      try Self.validatePublicationReceipt(published)
      try await check()
      for row in group {
        try await finishPublication(row.value, receipt: published, route: row.route, owner: row.owner)
      }
    }
  }

  private static func validatePublicationReceipt(_ receipt: ArrivalIndexPublished) throws {
    guard receipt.committedAt > 0, receipt.generation.value > 0, receipt.generation.value - 1 == receipt.parentGeneration.value,
      receipt.inventory.complete else { throw Failure.unexpectedAnswer }
    _ = try retentionEnd(receipt.committedAt)
  }

  private func selectedEntries(_ items: [CloudDeleteItem], route: String) async throws -> [ArrivalEntry] {
    guard !items.isEmpty, Set(items.map(BackendCloudDeletePage.key)).count == items.count,
      items.allSatisfy({ BackendCloudDeletePage.route($0) == route }) else { throw Failure.invalidAuthority }
    let wanted = Set(items.map(BackendCloudDeletePage.key))
    var found = Set<String>(), rows: [ArrivalEntry] = []
    for entry in catalogs.values.flatMap({ $0 }) where entry.removed == nil {
      if let target = try await target(entry), target.route == route,
        wanted.contains(BackendCloudDeletePage.key(target.item)) {
        found.insert(BackendCloudDeletePage.key(target.item)); rows.append(entry)
      }
    }
    guard wanted == found else { throw Failure.changed }
    try await check()
    return rows
  }

  public static let everywhereOnly: Set<String> = ["tasks", "seats", "agents"]
  public static func publication(_ selected: [ArrivalEntry], scope: CloudDeleteScope,
    actor: CloudDeleteActor) throws -> (entries: [ArrivalEntry], intent: ArrivalDeleteIntent) {
    guard !selected.isEmpty, Set(selected.map(versionIdentity)).count == selected.count else { throw Failure.invalidAuthority }
    let effective: CloudDeleteScope = selected.contains { everywhereOnly.contains($0.kind) } ? .everywhere : scope
    var counts: [String: (kind: String, project: String?, count: Int64)] = [:]
    for entry in selected {
      try entry.validate()
      guard entry.removed == nil else { throw Failure.invalidAuthority }
      let key = partition(entry.kind, entry.projectId)
      let old = counts[key]?.count ?? 0
      guard old < Int64.max else { throw ArrivalFailure.invalidLayout }
      counts[key] = (entry.kind, entry.projectId, old + 1)
    }
    let removals = try counts.keys.sorted().compactMap { key -> ArrivalDeleteIntent.Removal? in
      guard let row = counts[key] else { return nil }
      return .init(kind: row.kind, projectId: row.project, items: try .init(row.count))
    }
    let captured = actor.intent(place: "", scope: effective)
    let intent = try BackendArrivalRecords.catalogDeleteIntent(captured, removals: removals)
    let entries = try selected.map { entry in
      let place = try deletionPlace(entry)
      let removal = try BackendArrivalRecords.sealedRemoval(actor.intent(place: place, scope: effective), kind: entry.kind)
      return copy(entry, version: stableVersion(actor.group + "\n" + identity(entry) + "\n" + entry.versionId),
        parents: [entry.versionId], device: actor.mac.lowercased(), at: actor.at,
        payload: CloudValue(.object([])), bytes: .zero, hash: CloudSyncBytes.hash(Data()), slices: [], removal: removal)
    }
    for entry in entries { try entry.validate() }
    return (entries, intent)
  }

  public static func intent(_ entry: ArrivalEntry) throws -> CloudDeleteIntent {
    guard let removal = entry.removed, let scope = removal.scope.flatMap(CloudDeleteScope.init(rawValue:)),
      let by = CloudDeleteBy(rawValue: removal.by), let mac = removal.mac, let group = removal.group,
      group == removal.intentId, let place = removal.place?.raw.string, !place.isEmpty else { throw Failure.invalidAuthority }
    let intent = CloudDeleteIntent(place: place, scope: scope, by: by, mac: mac,
      session: removal.session, agent: removal.agent, at: removal.at, group: group)
    guard try BackendArrivalRecords.sealedRemoval(intent, kind: entry.kind) == removal,
      entry.originDeviceId == mac else { throw Failure.invalidAuthority }
    return intent
  }

  public func retainedGroups(projectId: String?, allowBin: Bool) async throws -> [RetainedGroup] {
    guard allowBin else { throw Failure.manualOnly }
    try await check()
    var current = try await ports.history(projectId, nil), result: [RetainedGroup] = []
    guard current.projectId == projectId else { throw Failure.invalidHistory }
    guard Set(current.entries.map(Self.versionIdentity)).count == current.entries.count else { throw Failure.invalidHistory }
    let latest = Dictionary(grouping: current.entries, by: Self.identity)
    while current.number.value > 1 {
      try await check()
      let until = try Self.retentionEnd(current.committedAt)
      // Service acceptance, never actor action time, controls the retained-generation boundary.
      if until <= ports.now() { break }
      let previousNumber = try ArrivalCounter(current.number.value - 1)
      let previous = try await ports.history(projectId, previousNumber)
      guard previous.number == previousNumber, previous.projectId == projectId,
        previous.committedAt <= current.committedAt else { throw Failure.invalidHistory }
      if let intent = current.intent {
        let entries = try Self.removedEntries(deletion: current, parent: previous).filter { entry in
          guard let versions = latest[Self.identity(entry)] else { return true }
          return !versions.contains(where: { $0.removed == nil })
            && versions.contains(where: { $0.removed?.group == intent.group })
        }
        if entries.isEmpty { current = previous; continue }
        var items: [CloudDeleteItem] = []
        for entry in entries {
          guard let target = try await target(entry) else { throw Failure.missingOwner }
          items.append(target.item)
        }
        let group = CloudBinGroup(id: intent.group, by: intent.by == "ai" ? .ai : .person,
          macName: await ports.macName(intent.mac), session: intent.session, agent: intent.agent,
          at: intent.at, items: Self.uniqueItems(items))
        result.append(.init(group: group, entries: entries, keptUntil: until, projectId: projectId))
      }
      current = previous
    }
    try await check()
    return result
  }

  public static func retentionEnd(_ committedAt: Int64) throws -> Int64 {
    guard committedAt > 0 else { throw Failure.invalidHistory }
    let (until, overflow) = committedAt.addingReportingOverflow(2_592_000_000)
    guard !overflow else { throw Failure.invalidHistory }
    return until
  }

  static func removedEntries(deletion: Generation, parent: Generation) throws -> [ArrivalEntry] {
    guard let intent = deletion.intent, deletion.number.value > 1,
      parent.number.value == deletion.number.value - 1, parent.projectId == deletion.projectId else { throw Failure.invalidHistory }
    try intent.validate()
    let live = Set(deletion.entries.filter { $0.removed == nil }.map(identity))
    let removed = parent.entries.filter { $0.removed == nil && !live.contains(identity($0)) }
    var counts: [String: Int64] = [:]
    for entry in removed { counts[partition(entry.kind, entry.projectId), default: 0] += 1 }
    let expected = Dictionary(uniqueKeysWithValues: intent.removals.map { (partition($0.kind, $0.projectId), $0.items.value) })
    guard !removed.isEmpty, counts == expected else { throw Failure.invalidHistory }
    for entry in deletion.entries where entry.removed?.group == intent.group {
      let sealed = try Self.intent(entry)
      guard sealed.scope.rawValue == intent.scope, sealed.by.rawValue == intent.by, sealed.mac == intent.mac,
        sealed.at == intent.at, sealed.session == intent.session, sealed.agent == intent.agent,
        removed.contains(where: { identity($0) == identity(entry) }) else { throw Failure.invalidHistory }
    }
    return removed
  }

  /// Put back is additive against a fresh authenticated head. Existing unrelated and newer live
  /// identities win; the common publisher retries union/CAS rather than replacing a stale catalog.
  public func putBack(_ group: String, projectId: String?, allowBin: Bool) async throws -> [CloudDeleteItem] {
    guard allowBin else { throw Failure.manualOnly }
    try await check()
    guard !mutating else { throw ArrivalReceiveFailure.ownerBusy }
    mutating = true
    defer { mutating = false }
    let matches = try await retainedGroups(projectId: projectId, allowBin: true).filter { $0.group.id == group }
    guard !matches.isEmpty else { throw Failure.expired }
    let latest = try await ports.history(projectId, nil)
    guard matches.allSatisfy({ $0.keptUntil > ports.now() }) else { throw Failure.expired }
    let currentByItem = Dictionary(grouping: latest.entries, by: Self.identity)
    let candidates = matches.flatMap(\.entries).filter { entry in
      (currentByItem[Self.identity(entry)] ?? []).allSatisfy { $0.removed?.group == group }
    }
    guard !candidates.isEmpty else { throw Failure.changed }
    var byRoute: [String: [ArrivalEntry]] = [:], restoredItems: [CloudDeleteItem] = []
    for entry in candidates {
      guard let target = try await target(entry) else { throw Failure.missingOwner }
      byRoute[target.route, default: []].append(entry)
      restoredItems.append(target.item)
    }
    // The real keeper supplies restoration revisions. Fabricating a version id here would break
    // the old signed payload manifest's version binding and bypass the owner's merge semantics.
    var restored: [ArrivalEntry] = []
    for route in byRoute.keys.sorted() {
      guard let entries = byRoute[route] else { throw Failure.missingOwner }
      guard case .entries(let authored) = try await ownerAction(.restore(entries, latest.entries, group), route: route),
        Set(authored.map(Self.identity)) == Set(entries.map(Self.identity)), authored.allSatisfy({ $0.removed == nil }) else {
        throw Failure.unexpectedAnswer
      }
      restored += authored
    }
    let merged = try Self.restoring(restored, into: latest.entries, group: group)
    try await check()
    guard matches.allSatisfy({ $0.keptUntil > ports.now() }) else { throw Failure.expired }
    let published = try await ports.publish(merged, nil)
    try Self.validatePublicationReceipt(published)
    try await check()
    return Self.uniqueItems(restoredItems)
  }
  static func restoring(_ restored: [ArrivalEntry], into latest: [ArrivalEntry], group: String) throws -> [ArrivalEntry] {
    guard Set(latest.map(versionIdentity)).count == latest.count,
      Set(restored.map(versionIdentity)).count == restored.count else { throw Failure.invalidHistory }
    let currentByItem = Dictionary(grouping: latest, by: identity)
    var result = Dictionary(uniqueKeysWithValues: latest.map { (versionIdentity($0), $0) })
    for entry in restored {
      try entry.validate()
      guard entry.removed == nil else { throw Failure.invalidHistory }
      let key = identity(entry)
      if let current = currentByItem[key] {
        // A newer live item or another removal is intervening work. The keeper must not overwrite it.
        if current.contains(where: { $0.removed == nil || $0.removed?.group != group }) { continue }
      }
      let version = versionIdentity(entry)
      if let existing = result[version], existing != entry { throw Failure.invalidHistory }
      // A restoration adds a version. The old tombstones still belong to this signed catalog.
      result[version] = entry
    }
    return result.keys.sorted().compactMap { result[$0] }
  }

  private func putBackRouted(_ group: String, route: String) async throws -> [CloudDeleteItem] {
    try await check()
    var retained: [RetainedGroup] = []
    for key in catalogs.keys.sorted() {
      let project = key == Self.scopeKey(nil) ? nil : String(key.dropFirst(1))
      retained += try await retainedGroups(projectId: project, allowBin: true).filter { $0.group.id == group }
    }
    if retained.isEmpty {
      // A legacy local group stays in its existing keeper; it creates no Arrival delete intent.
      guard case .items(let local) = try await ownerAction(.putBack(group), route: route) else { throw Failure.unexpectedAnswer }
      return local
    }
    var restored: [CloudDeleteItem] = []
    for project in Set(retained.map { Self.scopeKey($0.projectId) }).sorted() {
      let projectId = project == Self.scopeKey(nil) ? nil : String(project.dropFirst(1))
      let items = try await putBack(group, projectId: projectId, allowBin: true)
      restored += items.filter { BackendCloudDeletePage.route($0) == route }
    }
    return Self.uniqueItems(restored)
  }

  private func ownerAction(_ action: OwnerAction, route: String) async throws -> OwnerAnswer {
    try await check()
    let owner = try await writer(route: route)
    let result = try await owner.arrivalW8Perform(action, lease: lease)
    try await check()
    switch action {
    case .bringBack, .putBack, .restore, .useVersion:
      var kinds = Set<String>()
      for entry in catalogs.values.flatMap({ $0 }) {
        if let target = try await target(entry), target.route == route { kinds.insert(entry.kind) }
      }
      for kind in kinds.sorted() { await ports.sourceChanged(kind); try await check() }
    case .delete, .remove, .removeVerified, .catalog, .purge, .notHere, .binGroups, .pending, .recordPublication, .published: break
    }
    return result
  }
  private func groups(route: String) async throws -> [CloudBinGroup] {
    try await check()
    guard case .groups(var groups) = try await ownerAction(.binGroups, route: route) else { throw Failure.unexpectedAnswer }
    for project in catalogs.keys.sorted() {
      let projectId = project == Self.scopeKey(nil) ? nil : String(project.dropFirst(1))
      for retained in try await retainedGroups(projectId: projectId, allowBin: true) {
        var items: [CloudDeleteItem] = []
        for entry in retained.entries {
          if let target = try await target(entry), target.route == route { items.append(target.item) }
        }
        if !items.isEmpty {
          let g = retained.group
          groups.append(.init(id: g.id, by: g.by, macName: g.macName, session: g.session, agent: g.agent, at: g.at,
            items: Self.uniqueItems(items)))
        }
      }
    }
    try await check()
    return BackendCloudDeletePage.merge(groups)
  }

  public struct UnavailableOwner: CloudDeleteOwning {
    public init() {}
    public func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by: CloudDeleteActor) throws -> CloudBinGroup { throw Failure.unavailable }
    public func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) throws -> [CloudDeleteItem] { throw Failure.unavailable }
    public func notHere() throws -> [CloudNotHereItem] { throw Failure.unavailable }
    public func binGroups() throws -> [CloudBinGroup] { throw Failure.unavailable }
    public func putBackGroup(_ group: String) throws -> [CloudDeleteItem] { throw Failure.unavailable }
    public func deleteForGood(_ items: [CloudDeleteItem]) throws { throw Failure.unavailable }
    public func canDeleteEverywhere() -> Bool { false }
  }

  private struct RouteOwner: CloudDeleteOwning {
    let route: String
    let underlying: any CloudDeleteOwning
    let coordinator: BackendArrivalW8Delete
    func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by actor: CloudDeleteActor) async throws -> CloudBinGroup {
      try await coordinator.delete(route: route, items: items, scope: scope, actor: actor)
    }
    func notHere() async throws -> [CloudNotHereItem] {
      guard case .marks(let rows) = try await coordinator.ownerAction(.notHere, route: route) else { throw Failure.unexpectedAnswer }
      return rows
    }
    func bringBack(_ items: [CloudDeleteItem], to destination: CloudBringBackDestination) async throws -> [CloudDeleteItem] {
      guard case .items(let result) = try await coordinator.ownerAction(.bringBack(items, destination), route: route) else {
        throw Failure.unexpectedAnswer
      }
      return result
    }
    func binGroups() async throws -> [CloudBinGroup] { try await coordinator.groups(route: route) }
    func putBackGroup(_ group: String) async throws -> [CloudDeleteItem] {
      try await coordinator.putBackRouted(group, route: route)
    }
    func deleteForGood(_ items: [CloudDeleteItem]) async throws {
      guard case .done = try await coordinator.ownerAction(.purge(items), route: route) else { throw Failure.unexpectedAnswer }
    }
    func canDeleteEverywhere() async -> Bool {
      do { try await coordinator.check() } catch { return false }
      guard underlying is any BackendArrivalW8DeleteWriter else { return false }
      let allowed = await underlying.canDeleteEverywhere()
      do { try await coordinator.check() } catch { return false }
      return allowed
    }
  }

  public static func recordTarget(_ entry: ArrivalEntry) throws -> Target? {
    guard entry.payloadType == "td-arrival-owned-record-1" else { return nil }
    let raw = entry.payload.raw
    let name = BackendCloudContentsWords.plain(raw["value"]["fields"]["name"].string
      ?? raw["fields"]["title"].string ?? raw["value"]["name"].string)
    switch entry.kind {
    case "memory":
      if entry.removed == nil, entry.payload.raw["legacyOperation"]["source"]["recordId"].string?.hasPrefix("file/") != true { return nil }
      let place = try deletionPlace(entry)
      guard !place.isEmpty else { return nil }
      return .init(item: .init(id: "memory:" + place, kind: "memory", name: name ?? "Memory", place: place))
    case "seats", "agents":
      let record = entry.recordId
      let id: String
      if record.hasPrefix("instruction:"), record.hasSuffix(".md") { id = "agent:" + String(record.dropFirst(12).dropLast(3)) }
      else if record.hasPrefix("agent:") { id = record }
      else { return nil }
      return .init(item: .init(id: id, kind: "agent", name: name ?? "Agent"))
    case "tasks": return .init(item: .init(id: entry.recordId, kind: "task", name: name ?? "Task"))
    case "settings": return nil
    default: return nil
    }
  }
  public static func deletionPlace(_ entry: ArrivalEntry) throws -> String {
    if let place = entry.removed?.place?.raw.string { return place }
    if entry.kind == "memory", entry.payloadType == "td-arrival-owned-record-1" {
      let id = entry.payload.raw["legacyOperation"]["source"]["recordId"].string
      guard let id, id.hasPrefix("file/"), id.count > 5 else { throw Failure.missingOwner }
      return String(id.dropFirst(5))
    }
    return entry.recordId
  }
  private static func partition(_ kind: String, _ project: String?) -> String {
    // Length-prefixed identities distinguish nil, an empty value and delimiter-bearing ids.
    String(kind.utf8.count) + ":" + kind + (project.map { "+" + String($0.utf8.count) + ":" + $0 } ?? "-")
  }
  static func identity(_ entry: ArrivalEntry) -> String {
    identity(kind: entry.kind, projectId: entry.projectId, recordId: entry.recordId)
  }
  static func identity(kind: String, projectId: String?, recordId: String) -> String {
    partition(kind, projectId) + ":" + String(recordId.utf8.count) + ":" + recordId
  }
  private static func versionIdentity(_ entry: ArrivalEntry) -> String { identity(entry) + "\n" + entry.versionId }
  private static func scopeKey(_ project: String?) -> String { project.map { "+" + $0 } ?? "-" }
  private static func stableVersion(_ value: String) -> String {
    var hex = Array(CloudSyncBytes.hash(Data(value.utf8)).prefix(32))
    hex[12] = "4"
    hex[16] = Array("89ab")[Int(String(hex[16]), radix: 16)! & 3]
    return String(hex[0..<8]) + "-" + String(hex[8..<12]) + "-" + String(hex[12..<16]) + "-"
      + String(hex[16..<20]) + "-" + String(hex[20..<32])
  }
  private static func uniqueItems(_ items: [CloudDeleteItem]) -> [CloudDeleteItem] {
    var seen = Set<String>()
    return items.filter { seen.insert(BackendCloudDeletePage.key($0)).inserted }
  }
  private static func copy(_ entry: ArrivalEntry, version: String, parents: [String], device: String, at: Int64,
    payload: CloudValue, bytes: ArrivalCounter, hash: String, slices: [ArrivalSlice], removal: ArrivalRemoval?) -> ArrivalEntry {
    .init(kind: entry.kind, recordId: entry.recordId, projectId: entry.projectId, rootId: entry.rootId,
      versionId: version, parents: parents, originDeviceId: device, modifiedAt: at, storageClass: entry.storageClass,
      keyEpoch: entry.keyEpoch, platforms: entry.platforms, path: entry.path, payloadType: entry.payloadType,
      payload: payload, rawBytes: bytes, rawSha256: hash, normalizedSha256: removal == nil ? entry.normalizedSha256 : nil,
      slices: slices, removed: removal)
  }
}

extension DeckMemoryStore {
  /// Read the released mark under this actual store actor; no notHere cleanup or Bin enumeration.
  public func arrivalW8Mark(path: String, lease: BackendArrivalW8Delete.Lease) throws -> CloudDeleteMark? {
    try lease.withMutation {
      guard !closed, cloudMemoryEnabled, cloudStateRoot != nil, try cloudAttached() else { throw CloudFailure.unavailable }
      return try CloudDeleteState(memory: db).mark(at: path)
    }
  }
}
extension BackendTaskConfiguration {
  public nonisolated func arrivalW8Mark(entity: String, lease: BackendArrivalW8Delete.Lease) throws -> CloudDeleteMark? {
    try lease.withMutation { try recordDeletes.mark(entity) }
  }
}
extension BackendTaskStore {
  public nonisolated func arrivalW8Mark(entity: String, lease: BackendArrivalW8Delete.Lease) throws -> CloudDeleteMark? {
    try lease.withMutation { try recordDeletes.mark(entity) }
  }
}

extension BackendArrivalW8Delete.Ports {
  public func withPublicationAcknowledgements(_ publisher: BackendArrivalCatalogPublisher) -> BackendArrivalW8Delete.Ports {
    var result = self
    result.publicationReceipts = .init(publisher: publisher)
    return result
  }
}
