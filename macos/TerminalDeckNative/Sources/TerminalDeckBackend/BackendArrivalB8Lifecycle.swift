import Foundation
import Darwin
import TerminalDeckNativeCore

public enum BackendArrivalB8Failure: Error, Equatable, Sendable {
  case accountClaimUnavailable, ownerUnavailable, incompleteInventory, changed, busy, unconfirmedStart
}

/// D1 is an injected account service capability, never a receiver lease or a local lock.
public struct BackendArrivalB8ClaimBoundary: BackendArrivalBackgroundClaimsV2 {
  private let owner: (any BackendArrivalBackgroundLeasePort)?
  public init(owner: (any BackendArrivalBackgroundLeasePort)?) { self.owner = owner }
  public func claim(itemId: String, deviceId: String, requestId: String,
    definitionHash: String) async throws -> BackendArrivalBackgroundClaim {
    guard let owner else { throw BackendArrivalB8Failure.accountClaimUnavailable }
    return try await owner.claim(itemId: itemId, deviceId: deviceId, requestId: requestId, definitionHash: definitionHash)
  }
  public func isCurrent(_ lease: BackendArrivalBackgroundLease) async throws -> Bool {
    guard let owner else { throw BackendArrivalB8Failure.accountClaimUnavailable }
    return try await owner.isCurrent(lease)
  }
  public func release(_ lease: BackendArrivalBackgroundLease) async throws {
    guard let owner else { throw BackendArrivalB8Failure.accountClaimUnavailable }
    try await owner.release(lease)
  }
  private func v2() throws -> any BackendArrivalBackgroundClaimsV2 {
    guard let owner = owner as? any BackendArrivalBackgroundClaimsV2 else {
      throw BackendArrivalB8Failure.accountClaimUnavailable
    }
    return owner
  }
  public func claim(itemId: String, deviceId: String, requestId: String,
    definitionHash: String, generation: String) async throws -> BackendArrivalBackgroundClaimV2 {
    try await v2().claim(itemId: itemId, deviceId: deviceId, requestId: requestId,
      definitionHash: definitionHash, generation: generation)
  }
  public func renew(_ lease: BackendArrivalBackgroundLeaseV2, requestId: String,
    generation: String) async throws -> BackendArrivalBackgroundObservationV2 {
    try await v2().renew(lease, requestId: requestId, generation: generation)
  }
  public func isCurrent(_ lease: BackendArrivalBackgroundLeaseV2,
    requestId: String) async throws -> BackendArrivalBackgroundObservationV2 {
    try await v2().isCurrent(lease, requestId: requestId)
  }
  public func release(_ lease: BackendArrivalBackgroundLeaseV2, requestId: String,
    generation: String) async throws -> BackendArrivalBackgroundReleaseV2 {
    try await v2().release(lease, requestId: requestId, generation: generation)
  }

}

/// Value metadata embedded in each actual owner's persistence, with no IO, database or observer of its own.
/// A first admission is durable once; scans replay the original entry, including imports and receipts.
struct BackendArrivalB8Records: Codable, Equatable, Sendable {
  struct VerifiedRemoval: Codable, Equatable, Sendable {
    let entry: ArrivalEntry
    let generation: ArrivalCounter
    let committedAt: Int64
  }
  var verifiedRemovals: [String: VerifiedRemoval] = [:]
  var migrated = false
  var active: [String: ArrivalEntry] = [:]
  var versions: [String: [ArrivalEntry]] = [:]
  var retainedAt: [String: Int64] = [:]
  var marks: [String: CloudDeleteMark] = [:]
  var bins: [String: Bin] = [:]
  var pending: [BackendArrivalW8Delete.PendingPublication] = []
  var accepted: [String: ArrivalIndexPublished] = [:]

  // The catalog is original custody, not evidence that its body has been placed locally.
  var catalogOriginals: [String: [ArrivalEntry]] = [:]
  var publications: [String: BackendArrivalW8Delete.PendingPublication] = [:]

  init() {}
  private enum CodingKeys: String, CodingKey {
    case verifiedRemovals, migrated, active, versions, retainedAt, marks, bins, pending, accepted
    case catalogOriginals, publications
  }
  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    verifiedRemovals = try c.decodeIfPresent([String: VerifiedRemoval].self, forKey: .verifiedRemovals) ?? [:]
    migrated = try c.decode(Bool.self, forKey: .migrated)
    active = try c.decode([String: ArrivalEntry].self, forKey: .active)
    versions = try c.decode([String: [ArrivalEntry]].self, forKey: .versions)
    retainedAt = try c.decode([String: Int64].self, forKey: .retainedAt)
    marks = try c.decode([String: CloudDeleteMark].self, forKey: .marks)
    bins = try c.decode([String: Bin].self, forKey: .bins)
    pending = try c.decode([BackendArrivalW8Delete.PendingPublication].self, forKey: .pending)
    accepted = try c.decode([String: ArrivalIndexPublished].self, forKey: .accepted)
    catalogOriginals = try c.decodeIfPresent([String: [ArrivalEntry]].self, forKey: .catalogOriginals) ?? [:]
    publications = try c.decodeIfPresent([String: BackendArrivalW8Delete.PendingPublication].self, forKey: .publications) ?? [:]
  }

  struct Bin: Codable, Equatable, Sendable {
    let entry: ArrivalEntry
    let removal: ArrivalEntry
    let intent: CloudDeleteIntent
    let group: CloudBinGroup
    var acceptedAt: Int64?
  }

  static func key(_ entry: ArrivalEntry) -> String { entry.kind + ":" + entry.recordId }
  static func payload<T: Encodable>(_ value: T) throws -> CloudValue {
    try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(value))
  }
  static func definition(kind: String, id: String, project: String?, value: CloudValue,
    device: String, epoch: Int, parent: ArrivalEntry?, at: Int64, seedParents: [String] = []) throws -> ArrivalEntry {
    let bytes = try CloudWire.canonical(value)
    return try ArrivalEntry(kind: kind, recordId: id, projectId: project, rootId: nil,
      versionId: UUID().uuidString.lowercased(), parents: Array(Set((parent.map { [$0.versionId] } ?? []) + seedParents)).sorted(),
      originDeviceId: device, modifiedAt: at, storageClass: .brain, keyEpoch: epoch,
      platforms: [.macos], payloadType: "td-arrival-definition-2", payload: value,
      rawBytes: ArrivalCounter(Int64(bytes.count)), rawSha256: BackendCloudBrainMemoryHash.bytes(bytes), slices: [])
  }
  mutating func admit(kind: String, id: String, project: String? = nil, value: CloudValue,
    device: String, epoch: Int, at: Int64, original: ArrivalEntry? = nil, seedParents: [String] = []) throws -> ArrivalEntry {
    let key = kind + ":" + id
    if let existing = active[key], existing.payload == value, existing.removed == nil { return existing }
    if bins[key] == nil, let original {
      guard original.kind == kind, original.recordId == id, original.payload == value else { throw BackendArrivalB8Failure.changed }
      let current = active[key]
      if current == nil || current.map({ !isAncestor(original.versionId, of: $0)
        && (isAncestor($0.versionId, of: original) || original.modifiedAt > $0.modifiedAt
          || (original.modifiedAt == $0.modifiedAt && (original.originDeviceId, original.versionId) > ($0.originDeviceId, $0.versionId))) }) == true {
        guard try adopt(original) else { throw BackendArrivalB8Failure.changed }
        return original
      }
    }
    let next = try Self.definition(kind: kind, id: id, project: project, value: value,
      device: device, epoch: epoch, parent: active[key] ?? bins[key]?.removal, at: at, seedParents: seedParents)
    try adopt(next)
    return next
  }
  @discardableResult
  mutating func adopt(_ entry: ArrivalEntry) throws -> Bool {
    try entry.validate()
    if entry.kind == "app-history" {
      // The W5 history owner seals history as `secrets`; its own validator enforces that class, the empty
      // slices and the exact content hash (ArrivalBrowserHistoryRecords.validateContent).
      _ = try BackendArrivalHistory.record(entry)
      guard entry.slices.isEmpty else { throw ArrivalFailure.invalidWire }
    } else {
      guard BackendArrivalW6Background.kinds.contains(entry.kind), entry.payloadType == "td-arrival-definition-2",
        entry.path == nil, entry.rootId == nil, entry.normalizedSha256 == nil else { throw ArrivalFailure.invalidWire }
      guard entry.storageClass == .brain, entry.slices.isEmpty else { throw ArrivalFailure.invalidWire }
    }
    let bytes = try entry.kind == BackendArrivalHistory.kind ? CloudArrivalWire.encode(entry.payload) : CloudWire.canonical(entry.payload)
    guard entry.removed == nil, entry.rawBytes.value == Int64(bytes.count),
      entry.rawSha256 == BackendCloudBrainMemoryHash.bytes(bytes) else { throw ArrivalFailure.invalidWire
    }
    let key = Self.key(entry)
    for previous in allOriginals where Self.key(previous) == key && previous.versionId == entry.versionId {
      guard previous == entry else { throw BackendArrivalB8Failure.changed }
    }
    if let previous = active[key] {
      if previous.versionId == entry.versionId {
        guard previous == entry else { throw BackendArrivalB8Failure.changed }
        return true
      }
      let incomingWins: Bool
      if isAncestor(previous.versionId, of: entry) { incomingWins = true }
      else if isAncestor(entry.versionId, of: previous) { incomingWins = false }
      else if entry.modifiedAt != previous.modifiedAt { incomingWins = entry.modifiedAt > previous.modifiedAt }
      else { incomingWins = (entry.originDeviceId, entry.versionId) > (previous.originDeviceId, previous.versionId) }
      if !incomingWins {
        if !versions[key, default: []].contains(entry) {
          versions[key, default: []].append(entry)
          retainedAt[entry.versionId] = CloudSyncBytes.now()
        }
        return false
      }
      if !versions[key, default: []].contains(previous) {
        versions[key, default: []].append(previous)
        retainedAt[previous.versionId] = CloudSyncBytes.now()
      }
    }
    active[key] = entry
    return true
  }
  private func isAncestor(_ id: String, of entry: ArrivalEntry) -> Bool {
    let all = (allOriginals + bins.values.map(\.removal) + [entry]).filter { Self.key($0) == Self.key(entry) }
    var waiting = entry.parents, seen = Set<String>()
    while let next = waiting.popLast() {
      if next == id { return true }
      guard seen.insert(next).inserted, let parent = all.first(where: { $0.versionId == next }) else { continue }
      waiting += parent.parents
    }
    return false
  }
  func revision(_ record: BackendArrivalDefinitionSource.Record) throws -> BackendArrivalDefinitionSource.Revision {
    guard let entry = active[record.kind + ":" + record.recordId], entry.removed == nil,
      entry.rawSha256 == record.rawSha256, entry.payload == record.payload else { throw BackendArrivalB8Failure.changed }
    return .init(versionId: entry.versionId, parents: entry.parents, originDeviceId: entry.originDeviceId,
      modifiedAt: entry.modifiedAt, keyEpoch: entry.keyEpoch)
  }
  func disposition(_ entry: ArrivalEntry) -> ArrivalLocalDisposition {
    switch marks[Self.key(entry)]?.mark {
    case .notOnThisMac: return .notOnThisDevice
    case .onlyOnThisMac: return .onlyOnThisDevice
    case nil: return .required
    }
  }
  func original(_ id: String, version: String?) -> ArrivalEntry? {
    let matches = active.values.filter { Self.key($0) == id || $0.recordId == id }
    let keys = Set(matches.map(Self.key) + versions.keys.filter { key in
      key == id || versions[key]?.contains(where: { $0.recordId == id }) == true
    })
    guard keys.count == 1, let key = keys.first else { return nil }
    guard let version else { return active[key] }
    if let current = active[key], current.versionId == version { return current }
    return versions[key]?.first {
      $0.versionId == version && (retainedAt[$0.versionId].map {
        let (until, overflow) = $0.addingReportingOverflow(CloudBinGroup.retentionMilliseconds)
        return !overflow && CloudSyncBytes.now() < until
      } ?? false)
    }
  }
  static func item(_ entry: ArrivalEntry) -> CloudDeleteItem {
    let value = entry.payload.raw
    return .init(id: entry.kind == "projects" ? "project:" + entry.recordId : key(entry), kind: entry.kind == "app-history" ? (value["category"].string ?? "app-history") : (entry.kind == "background" && entry.recordId.hasPrefix("routine-") ? "routine" : entry.kind == "projects" ? "project" : entry.kind), name: BackendCloudContentsWords.plain(value["name"].string) ?? (value["category"].string == "routineReport" ? "Routine report" : value["category"].string == "dashboard" ? "Dashboard" : entry.kind), place: nil)
  }
  func contents(deviceNames: [String: String] = [:], projectNames: [String: String] = [:]) -> [BackendCloudContents.Item] {
    active.values.filter { $0.removed == nil }.sorted { Self.key($0) < Self.key($1) }.map { entry in
      var item = BackendCloudContents.Item(id: Self.key(entry), kind: entry.kind == "projects" ? .projects : .other,
        name: Self.item(entry).name, place: entry.projectId.flatMap { projectNames[$0] },
        changedBy: BackendCloudContentsWords.plain(deviceNames[entry.originDeviceId]) ?? "another device",
        changedAt: entry.modifiedAt, presence: [], onDevices: [], history: [], bytes: entry.rawBytes.value,
        entries: nil, note: nil, isText: true)
      item.canOpen = true
      item.canRemove = entry.kind != "devices"
      item.deleteItems = entry.kind == "devices" ? [] : [Self.item(entry)]
      item.localMark = marks[Self.key(entry)]?.mark
      item.versions = []
      return item
    }
  }

  /// Called only inside the real owner's synchronous transaction. The returned active set is applied
  /// to that same owner's rows before its ONE atomic persistence operation.
  mutating func perform(_ action: BackendArrivalW8Delete.OwnerAction, device: String, epoch: Int) throws -> BackendArrivalW8Delete.OwnerAnswer {
    if let lease = BackendArrivalB9KeeperTransactions.lease {
      let entries: [ArrivalEntry]
      switch action {
      case .catalog(let value), .delete(_, let value, _, _), .restore(let value, _, _): entries = value
      case .remove(let value, _), .removeVerified(let value, _, _, _): entries = [value]
      case .recordPublication(let value, _), .published(let value, _): entries = value.entries
      case .bringBack(let items, _), .purge(let items):
        entries = try items.map { item in
          guard let entry = active[item.id] ?? bins[item.id]?.entry else { throw BackendArrivalB8Failure.changed }
          return entry
        }
      case .useVersion(let id, let version):
        guard let entry = original(id, version: version) else { throw BackendArrivalB8Failure.changed }
        entries = [entry]
      case .putBack(let group): entries = bins.values.filter { $0.group.id == group }.map(\.entry)
      case .notHere, .binGroups, .pending: entries = []
      }
      try lease.require(entries)
    }
    var next = self
    let answer = try next.apply(action, device: device, epoch: epoch)
    self = next
    return answer
  }
  private mutating func apply(_ action: BackendArrivalW8Delete.OwnerAction,
    device: String, epoch: Int) throws -> BackendArrivalW8Delete.OwnerAnswer {
    switch action {
    case .catalog(let entries):
      guard Set(entries.map { Self.key($0) + ":" + $0.versionId }).count == entries.count else {
        throw BackendArrivalB8Failure.changed
      }
      for entry in entries {
        try rememberOriginal(entry)
        let key = Self.key(entry)
        if let current = active[key], current.payload == entry.payload, marks[key] == nil, bins[key] == nil {
          _ = try adopt(entry)
        }
      }
      return .done
    case .pending: return .pending(pending)
    case .notHere:
      return .marks(marks.compactMap { key, mark in
        guard let entry = active[key] ?? bins[key]?.entry else { return nil }
        return .init(item: Self.item(entry), mark: mark.mark, at: mark.at)
      })
    case .binGroups:
      return .groups(Dictionary(grouping: bins.values.filter { bin in
        if let current = active[Self.key(bin.entry)], isAncestor(bin.removal.versionId, of: current) { return false }
        return bin.acceptedAt.map { CloudSyncBytes.now() - $0 < CloudBinGroup.retentionMilliseconds } ?? true
      }, by: { $0.group.id }).values.compactMap { rows in
        guard let first = rows.first else { return nil }
        return CloudBinGroup(id: first.group.id, by: first.group.by, macName: first.group.macName,
          session: first.group.session, agent: first.group.agent, at: first.group.at, items: rows.map { Self.item($0.entry) })
      })
    case .delete(let items, let expected, let scope, let actor):
      guard !expected.isEmpty, Set(items.map(\.id)).count == items.count,
        Set(expected.map(Self.key)).count == expected.count,
        Set(items.map(\.id)) == Set(expected.map { Self.item($0).id }), actor.mac == device else {
        throw BackendArrivalB8Failure.changed
      }
      let prepared = try BackendArrivalW8Delete.publication(expected, scope: scope, actor: actor)
      guard prepared.intent.scope == scope.rawValue else { throw BackendArrivalW8Delete.Failure.invalidAuthority }
      let publication = BackendArrivalW8Delete.PendingPublication(entries: prepared.entries, intent: prepared.intent)
      if let existing = pending.first(where: { $0.intent.group == actor.group }) {
        guard existing == publication, let group = bins.values.first(where: { $0.intent.group == actor.group })?.group else {
          throw BackendArrivalB8Failure.changed
        }
        return .group(group)
      }
      guard !publications.values.contains(where: { $0.intent.group == actor.group }) else { throw BackendArrivalB8Failure.changed }
      for entry in expected {
        let key = Self.key(entry)
        guard active[key] == entry else { throw BackendArrivalB8Failure.changed }
        if let previous = bins[key] {
          guard previous.acceptedAt != nil, !pending.contains(where: { $0.entries.contains { Self.key($0) == key } }) else {
            throw BackendArrivalB8Failure.changed
          }
          retainPreviousBin(previous)
        }
      }
      let group = CloudBinGroup(id: actor.group, by: actor.by, macName: actor.macName,
        session: actor.session, agent: actor.agent, at: actor.at, items: items)
      for entry in expected {
        try rememberOriginal(entry)
        guard let tombstone = prepared.entries.first(where: { Self.key($0) == Self.key(entry) }) else {
          throw BackendArrivalB8Failure.changed
        }
        let key = Self.key(entry), intent = try BackendArrivalW8Delete.intent(tombstone)
        bins[key] = Bin(entry: entry, removal: tombstone, intent: intent, group: group, acceptedAt: nil)
        if scope == .cloud { marks[key] = .init(place: key, mark: .onlyOnThisMac, at: actor.at) }
        else { active[key] = nil }
      }
      pending.append(publication)
      return .group(group)
    case .remove:
      // Legacy context has no authenticated retention time. Refuse instead of starting a local clock.
      throw BackendArrivalW8Delete.Failure.invalidHistory
    case .removeVerified(let entry, let intent, let generation, let committedAt):
      try entry.validate()
      guard generation.value > 0, committedAt > 0, entry.removed != nil,
        try BackendArrivalW8Delete.intent(entry) == intent else { throw BackendArrivalW8Delete.Failure.invalidHistory }
      _ = try BackendArrivalW8Delete.retentionEnd(committedAt)
      let key = Self.key(entry)
      if let previous = verifiedRemovals[key] {
        if previous.entry == entry, previous.generation == generation, previous.committedAt == committedAt {
          return .receipt(BackendArrivalB9KeeperTransactions.receipt(entry))
        }
        guard previous.entry != entry, generation > previous.generation else { throw BackendArrivalB8Failure.changed }
      }
      let candidates = allOriginals.filter { Self.key($0) == key && entry.parents.contains($0.versionId) && $0.removed == nil }
      let originals = Dictionary(grouping: candidates, by: \.versionId)
      guard originals.count == 1, let original = originals.values.first?.first,
        originals.values.allSatisfy({ $0.allSatisfy { $0 == original } }) else { throw BackendArrivalB8Failure.changed }
      if let current = active[key], current != original { throw BackendArrivalB8Failure.changed }
      if let held = bins[key], held.entry != original || held.removal != entry {
        guard held.acceptedAt != nil, !pending.contains(where: { $0.entries.contains { Self.key($0) == key } }) else {
          throw BackendArrivalB8Failure.changed
        }
        retainPreviousBin(held)
      }
      try rememberOriginal(original)
      let group = CloudBinGroup(id: intent.group, by: intent.by, macName: "another device",
        session: intent.session, agent: intent.agent, at: intent.at, items: [Self.item(original)])
      bins[key] = Bin(entry: original, removal: entry, intent: intent, group: group, acceptedAt: committedAt)
      verifiedRemovals[key] = .init(entry: entry, generation: generation, committedAt: committedAt)
      if intent.scope == .cloud {
        if active[key] != nil { marks[key] = .init(place: key, mark: .onlyOnThisMac, at: intent.at) }
      } else { active[key] = nil }
      return .receipt(BackendArrivalB9KeeperTransactions.receipt(entry))
    case .recordPublication(let publication, let receipt):
      try recordPublication(publication, receipt: receipt)
      return .done
    case .published(let publication, let receipt):
      let id = try BackendArrivalB9KeeperTransactions.actionIdentity(publication)
      guard let stored = publications[id], stored == publication, stored.publicationReceipt == receipt,
        accepted[id] == receipt else { throw BackendArrivalB8Failure.changed }
      try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(publication, receipt: receipt)
      let at = try BackendArrivalB9KeeperTransactions.acceptedAt(publication, receipt: receipt)
      for entry in publication.entries {
        let key = Self.key(entry)
        guard let bin = bins[key], bin.removal == entry else { throw BackendArrivalB8Failure.changed }
        bins[key]?.acceptedAt = at
      }
      pending.removeAll { $0 == publication }
      return .done
    case .bringBack(let items, let destination):
      for item in items {
        guard let entry = active[item.id], marks[item.id] != nil else { throw BackendArrivalB8Failure.changed }
        if destination == .cloud {
          guard !pending.contains(where: { $0.entries.contains { Self.key($0) == item.id } }) else {
            throw BackendArrivalB8Failure.changed
          }
          let parent = bins[item.id]?.removal ?? active[item.id]
          let restored = try restoredVersion(entry, parent: parent, device: device, epoch: epoch)
          try adopt(restored)
        } else { active[item.id] = entry }
        marks[item.id] = nil
      }
      return .items(items)
    case .putBack(let group):
      guard !pending.contains(where: { $0.intent.group == group }) else { throw BackendArrivalB8Failure.ownerUnavailable }
      let kept = bins.filter { $0.value.group.id == group }
      guard !kept.isEmpty else { throw BackendArrivalW8Delete.Failure.expired }
      for (key, bin) in kept {
        guard let at = bin.acceptedAt else { throw BackendArrivalB8Failure.changed }
        guard try BackendArrivalW8Delete.retentionEnd(at) > CloudSyncBytes.now() else {
          throw BackendArrivalW8Delete.Failure.expired
        }
        if active[key] == nil || active[key] == bin.entry {
          _ = try adopt(restoredVersion(bin.entry, parent: bin.removal, device: device, epoch: epoch))
        }
        marks[key] = nil
      }
      return .items(kept.values.map { Self.item($0.entry) })
    case .restore(let entries, let latest, let group):
      guard !entries.isEmpty, Set(entries.map(Self.key)).count == entries.count,
        !pending.contains(where: { $0.intent.group == group }) else { throw BackendArrivalB8Failure.changed }
      var authored: [ArrivalEntry] = []
      for entry in entries {
        let key = Self.key(entry)
        guard let kept = bins[key], kept.intent.group == group, kept.entry == entry,
          let acceptedAt = kept.acceptedAt else { throw BackendArrivalB8Failure.changed }
        guard try BackendArrivalW8Delete.retentionEnd(acceptedAt) > CloudSyncBytes.now() else {
          throw BackendArrivalW8Delete.Failure.expired
        }
        let heads = latest.filter { Self.key($0) == key }
        guard heads.contains(kept.removal), !heads.contains(where: { $0.removed == nil || $0.removed?.group != group }),
          active[key] == nil || active[key] == kept.entry else { throw BackendArrivalB8Failure.changed }
        let next = try restoredVersion(kept.entry, parent: kept.removal, device: device, epoch: epoch)
        try adopt(next)
        marks[key] = nil
        authored.append(next)
      }
      return .entries(authored)
    case .purge:
      // The concrete writer must use BackendArrivalB8Keep.purge with its final projection commit.
      // This value alone cannot retire keeper proofs or make a cross-file erasure durable.
      throw BackendArrivalB8Failure.ownerUnavailable
    case .useVersion(let id, let version):
      _ = try selectVersion(id, version: version, device: device, epoch: epoch)
      return .done
    }
  }
  var allOriginals: [ArrivalEntry] {
    Array(active.values) + versions.values.flatMap { $0 } + bins.values.map(\.entry)
      + catalogOriginals.values.flatMap { $0 }
  }
  private mutating func retainPreviousBin(_ bin: Bin) {
    let key = Self.key(bin.entry)
    if !versions[key, default: []].contains(bin.entry) { versions[key, default: []].append(bin.entry) }
    // Supersession cannot restart a deletion's thirty days with a local clock.
    if let at = bin.acceptedAt { retainedAt[bin.entry.versionId] = max(retainedAt[bin.entry.versionId] ?? at, at) }
  }
  private mutating func rememberOriginal(_ entry: ArrivalEntry) throws {
    var checked = Self()
    _ = try checked.adopt(entry)
    guard entry.removed == nil else { throw BackendArrivalB8Failure.changed }
    let key = Self.key(entry)
    for previous in allOriginals where Self.key(previous) == key && previous.versionId == entry.versionId {
      guard previous == entry else { throw BackendArrivalB8Failure.changed }
    }
    if !catalogOriginals[key, default: []].contains(entry) { catalogOriginals[key, default: []].append(entry) }
  }
  private mutating func recordPublication(_ publication: BackendArrivalW8Delete.PendingPublication,
    receipt: ArrivalIndexPublished) throws {
    _ = try BackendArrivalB9KeeperTransactions.acceptedAt(publication, receipt: receipt)
    let id = try BackendArrivalB9KeeperTransactions.actionIdentity(publication)
    if let stored = publications[id] {
      guard stored == publication, stored.publicationReceipt == receipt, accepted[id] == receipt else {
        throw BackendArrivalB8Failure.changed
      }
      return
    }
    guard let offset = pending.firstIndex(of: publication) else { throw BackendArrivalB8Failure.changed }
    if let previous = pending[offset].publicationReceipt, previous != receipt { throw BackendArrivalB8Failure.changed }
    for entry in publication.entries {
      guard let bin = bins[Self.key(entry)], bin.removal == entry,
        entry.parents.contains(bin.entry.versionId) else { throw BackendArrivalB8Failure.changed }
      try rememberOriginal(bin.entry)
    }
    let retained = BackendArrivalW8Delete.PendingPublication(entries: publication.entries,
      intent: publication.intent, publicationReceipt: receipt)
    pending[offset] = retained
    publications[id] = retained
    accepted[id] = receipt
  }
  private func restoredVersion(_ entry: ArrivalEntry, parent: ArrivalEntry?, device: String, epoch: Int) throws -> ArrivalEntry {
    if entry.kind == "app-history" {
      return try BackendArrivalHistory.entry(BackendArrivalHistory.record(entry), revision: .init(
        id: UUID().uuidString.lowercased(), parents: Array(Set([entry.versionId] + (parent.map { [$0.versionId] } ?? []))).sorted(), deviceId: device,
        modifiedAt: CloudSyncBytes.now(), keyEpoch: epoch))
    }
    return try Self.definition(kind: entry.kind, id: entry.recordId, project: entry.projectId,
      value: entry.payload, device: device, epoch: epoch, parent: parent, at: CloudSyncBytes.now(), seedParents: [entry.versionId])
  }

}

extension BackendArrivalB8Records {
  /// Selection is exact and value-only; erasure is committed with the ordinary keeper below.
  func purging(_ items: [CloudDeleteItem]) throws -> Self {
    guard !items.isEmpty, Set(items.map(\.id)).count == items.count else { throw BackendArrivalB8Failure.changed }
    var selected: [String: Bin] = [:]
    for item in items {
      guard let bin = bins[item.id], Self.item(bin.entry) == item, let at = bin.acceptedAt,
        at > 0, !pending.contains(where: { $0.entries.contains { Self.key($0) == item.id } }) else {
        throw BackendArrivalB8Failure.changed
      }
      selected[item.id] = bin
    }
    return try retiring(selected)
  }

  func retiring(_ selected: [String: Bin]) throws -> Self {
    var next = self
    for (key, selectedBin) in selected {
      if let bin = next.bins[key] {
        guard bin == selectedBin else { throw BackendArrivalB8Failure.changed }
        next.bins[key] = nil
      }
      guard !next.pending.contains(where: { $0.entries.contains { Self.key($0) == key } }) else {
        throw BackendArrivalB8Failure.changed
      }
      if let proof = next.verifiedRemovals[key], proof.entry == selectedBin.removal { next.verifiedRemovals[key] = nil }
      let held = Array(next.active.values) + next.versions.values.flatMap { $0 } + next.bins.values.map(\.entry)
      if !held.contains(selectedBin.entry) {
        next.catalogOriginals[key]?.removeAll { $0 == selectedBin.entry }
        if next.catalogOriginals[key]?.isEmpty == true { next.catalogOriginals[key] = nil }
      }
    }
    for (id, publication) in publications where publication.entries.allSatisfy({ selected[Self.key($0)]?.removal == $0 }) {
      guard !next.pending.contains(publication) else { throw BackendArrivalB8Failure.changed }
      next.publications[id] = nil
      next.accepted[id] = nil
    }
    let liveGroups = Set(next.bins.values.map { $0.intent.group } + next.pending.map { $0.intent.group }
      + next.publications.values.map { $0.intent.group })
    for bin in selected.values where !liveGroups.contains(bin.intent.group) { next.accepted[bin.intent.group] = nil }
    let retainedIDs = Set(next.allOriginals.map(\.versionId))
    next.retainedAt = next.retainedAt.filter { retainedIDs.contains($0.key) }
    return next
  }
}

/// Account-owned multicast over existing owner change points. No filesystem/network watcher.
final class BackendArrivalB8Notices: @unchecked Sendable {
  private let lock = NSLock()
  private var listeners: [UUID: AsyncStream<String>.Continuation] = [:]
  func stream() -> AsyncStream<String> {
    let id = UUID()
    let (stream, continuation) = AsyncStream<String>.makeStream()
    lock.withLock { listeners[id] = continuation }
    continuation.onTermination = { [weak self] _ in self?.remove(id) }
    return stream
  }
  private func remove(_ id: UUID) { _ = lock.withLock { listeners.removeValue(forKey: id) } }
  func yield(_ kind: String) {
    let targets = lock.withLock { Array(listeners.values) }
    for listener in targets { listener.yield(kind) }
  }
  var count: Int { lock.withLock { listeners.count } }
}

extension BackendArrivalB8Records {
  mutating func admitHistory(_ record: BackendArrivalHistory.Record, device: String, epoch: Int,
    at: Int64, original: ArrivalEntry? = nil) throws -> ArrivalEntry {
    let payload = try Self.payload(record), key = "app-history:" + record.recordId
    if let current = active[key] {
      if current.payload == payload { return current }
      let original = try BackendArrivalHistory.record(current)
      if original.category == record.category, original.id == record.id, original.projectId == record.projectId,
        original.files == record.files, ArrivalBrowserHistoryRecords.inert(original.value.raw) == record.value.raw { return current }
    }
    if active[key] == nil, let original {
      guard try BackendArrivalHistory.record(original) == record else { throw BackendArrivalB8Failure.changed }
      try adopt(original)
      return original
    }
    let revision = BackendArrivalBrowser.Revision(id: UUID().uuidString.lowercased(),
      parents: active[key].map { [$0.versionId] } ?? [], deviceId: device, modifiedAt: at, keyEpoch: epoch)
    let entry = try BackendArrivalHistory.entry(record, revision: revision)
    try adopt(entry)
    return entry
  }
  mutating func selectVersion(_ id: String, version: String, device: String, epoch: Int) throws -> ArrivalEntry {
    throw BackendArrivalB8Failure.ownerUnavailable
  }

}

/// Runtime authority is retained by the actual owner and invalidated at its attachment boundary.
public struct BackendArrivalB8OwnerScope: Sendable {
  public let subject: String
  public let device: String
  public let epoch: Int
  public let directory: URL
  public let fence: BackendArrivalW6Background.Fence
  public let required: @Sendable (String) throws -> Bool
  public init(subject: String, device: String, epoch: Int, directory: URL, fence: BackendArrivalW6Background.Fence,
    required: @escaping @Sendable (String) throws -> Bool) {
    self.subject = subject
    self.device = device
    self.epoch = epoch
    self.directory = directory
    self.fence = fence
    self.required = required
  }
  public func withMutation<T>(_ lease: BackendArrivalW8Delete.Lease,
    kind: String, _ operation: () throws -> T) throws -> T {
    try lease.withMutation {
      try fence.withAttachmentMutation(account: lease.account) {
        guard try required(kind) else { throw BackendArrivalB8Failure.changed }
        if let index = BackendArrivalB9KeeperTransactions.acceptedIndex, !index.isForAccount(subject) {
          throw BackendArrivalW8Delete.Failure.invalidHistory
        }
        return try BackendArrivalB9KeeperTransactions.$lease.withValue(lease, operation: operation)
      }
    }
  }
}

/// Legacy person surfaces and W8 use the same actual writer. These defaults own no state.
protocol BackendArrivalB8DeleteOwner: BackendArrivalW8DeleteWriter, BackendArrivalW8DeleteRouting {
  func arrivalB8Current(_ items: [CloudDeleteItem]) async throws -> [ArrivalEntry]
  func arrivalB8Legacy(_ action: BackendArrivalW8Delete.OwnerAction) async throws -> BackendArrivalW8Delete.OwnerAnswer
}
extension BackendArrivalB8DeleteOwner {
  public func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by actor: CloudDeleteActor) async throws -> CloudBinGroup {
    let entries = try await arrivalB8Current(items)
    guard case .group(let group) = try await arrivalB8Legacy(.delete(items, entries, scope, actor)) else {
      throw BackendArrivalW8Delete.Failure.unexpectedAnswer
    }
    return group
  }
  public func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) async throws -> [CloudDeleteItem] {
    guard case .items(let result) = try await arrivalB8Legacy(.bringBack(items, to)) else { throw BackendArrivalW8Delete.Failure.unexpectedAnswer }
    return result
  }
  public func notHere() async throws -> [CloudNotHereItem] {
    guard case .marks(let result) = try await arrivalB8Legacy(.notHere) else { throw BackendArrivalW8Delete.Failure.unexpectedAnswer }
    return result
  }
  public func binGroups() async throws -> [CloudBinGroup] {
    guard case .groups(let result) = try await arrivalB8Legacy(.binGroups) else { throw BackendArrivalW8Delete.Failure.unexpectedAnswer }
    return result
  }
  public func putBackGroup(_ group: String) async throws -> [CloudDeleteItem] {
    guard case .items(let result) = try await arrivalB8Legacy(.putBack(group)) else { throw BackendArrivalW8Delete.Failure.unexpectedAnswer }
    return result
  }
  /// The publication owner hands over its registered recipient ID. The actual kind writer fsyncs
  /// first; this consumer never clears a send intent or acknowledges a different pending body.
  func arrivalB8Acknowledge(_ publication: BackendArrivalW8Delete.PendingPublication,
    requestId: String, ownerId: String, verified: ArrivalVerifiedIndex,
    publisher: BackendArrivalCatalogPublisher, lease: BackendArrivalW8Delete.Lease) async throws {
    guard !ownerId.isEmpty, let receipt = try await publisher.acceptedPublication(requestId: requestId),
      receipt.requestId == requestId else { throw BackendArrivalB8Failure.changed }
    try await BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(verified) {
      try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(publication, receipt: receipt)
      try lease.check()
      guard case .done = try await arrivalW8Perform(.recordPublication(publication, receipt), lease: lease),
        case .pending(let held) = try await arrivalW8Perform(.pending, lease: lease),
        held.contains(where: { $0 == publication && $0.publicationReceipt == receipt }) else {
        throw BackendArrivalB8Failure.changed
      }
      try lease.check()
      try await publisher.acknowledgePublication(requestId: requestId, ownerId: ownerId)
    }
  }
  public func deleteForGood(_ items: [CloudDeleteItem]) async throws {
    guard case .done = try await arrivalB8Legacy(.purge(items)) else { throw BackendArrivalW8Delete.Failure.unexpectedAnswer }
  }
}

/// Captured by the real routine process primitive before it crosses to a dispatch queue.
/// It owns no process and cannot stop one. An attempted spawn keeps its account claim until reaping.
public final class BackendArrivalB8RoutinePermit: Sendable {
  private let commit: @Sendable (() throws -> Void) throws -> Void
  private let exited: @Sendable () -> Void
  public init(commit: @escaping @Sendable (() throws -> Void) throws -> Void,
    exited: @escaping @Sendable () -> Void) {
    self.commit = commit
    self.exited = exited
  }
  public func withSpawn(_ operation: () throws -> Void) throws { try commit(operation) }
  public func confirmedExit() { exited() }
  public func confirmedExit(processGroup: Int32) {
    guard Darwin.kill(-processGroup, 0) == -1, errno == ESRCH else { return }
    exited()
  }
}
public enum BackendArrivalB8RoutineMutation {
  @TaskLocal public static var permit: BackendArrivalB8RoutinePermit?
}

/// Encoding only; history remains in each authoritative owner's existing rows.
enum BackendArrivalB8HistoryMetadata {
  static func decode(_ url: URL) throws -> NativeRPCValue {
    let bytes = try Data(contentsOf: url)
    return try NativeRPCValue.parseJSON(bytes, maximumBytes: max(bytes.count, 1))
  }
  static func currentOnly(_ value: NativeRPCValue) -> NativeRPCValue {
    value.removing("_arrivalB8").removing("_arrivalImported").removing("_arrivalDeleted")
  }
  static func timestamp(_ raw: NativeRPCValue) throws -> Int64 {
    if raw.isNullish { return 0 }
    guard let value = raw.number, value.isFinite, value >= 0, value.rounded() == value,
      value <= 9_007_199_254_740_991 else { throw BackendArrivalB8Failure.incompleteInventory }
    return Int64(value)
  }
  static func setting(_ records: BackendArrivalB8Records, subject: String, on raw: NativeRPCValue) throws -> NativeRPCValue {
    var accounts: [String: BackendArrivalB8Records] = [:]
    if !raw.isNullish { accounts = try JSONDecoder().decode([String: BackendArrivalB8Records].self, from: raw.encodedJSON()) }
    accounts[subject] = records
    return try NativeRPCValue.parseJSON(CloudWire.canonical(accounts))
  }
}

/// A crash journal for the actual directory writer, not a history/revision store. Inventories refuse
/// its unfinished cut. Recovery applies only exact before/after images under that owner's authority.
enum BackendArrivalB8AtomicFiles {
  static let journalName = ".arrival-b8-write.json"
  struct Write: Codable, Sendable {
    let name: String
    let before: Data?
    let after: Data
  }
  private struct Journal: Codable {
    let subject: String
    let writes: [Write]
    let heads: [String: BackendArrivalB8Records]
  }
  static func requireSettled(_ directory: URL) throws {
    if FileManager.default.fileExists(atPath: directory.appendingPathComponent(journalName).path) {
      throw BackendArrivalB8Failure.busy
    }
  }
  private static func target(_ name: String, directory: URL) throws -> URL {
    guard PortablePath.validSegment(name), name != journalName else { throw ArrivalFailure.invalidWire }
    let target = directory.appendingPathComponent(name)
    if FileManager.default.fileExists(atPath: target.path) {
      let info = try target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      guard info.isRegularFile == true, info.isSymbolicLink != true else { throw ArrivalPathFailure.unsafeParent }
    }
    return target
  }
  static func commit(_ writes: [Write], directory: URL, subject: String,
    heads: [String: BackendArrivalB8Records] = [:],
    applyHeads: ([String: BackendArrivalB8Records]) throws -> Void = { heads in
      guard heads.isEmpty else { throw BackendArrivalB8Failure.ownerUnavailable }
    }) throws {
    guard !writes.isEmpty, Set(writes.map(\.name)).count == writes.count else { throw ArrivalFailure.invalidWire }
    try requireSettled(directory)
    for write in writes {
      let url = try target(write.name, directory: directory)
      let current = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
      guard current == write.before else { throw BackendArrivalB8Failure.changed }
    }
    let journal = directory.appendingPathComponent(journalName)
    try BackendAccountFiles.writeAtomic(CloudWire.canonical(Journal(subject: subject, writes: writes, heads: heads)), to: journal)
    try BackendCloudBrainMemoryHash.synchronize(journal)
    try recover(directory: directory, subject: subject, applyHeads: applyHeads)
  }
  static func recover(directory: URL, subject: String,
    applyHeads: ([String: BackendArrivalB8Records]) throws -> Void = { heads in
      guard heads.isEmpty else { throw BackendArrivalB8Failure.ownerUnavailable }
    }) throws {
    let url = directory.appendingPathComponent(journalName)
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    guard info.isRegularFile == true, info.isSymbolicLink != true else { throw ArrivalPathFailure.unsafeParent }
    let intent = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: url))
    guard intent.subject == subject, !intent.writes.isEmpty,
      Set(intent.writes.map(\.name)).count == intent.writes.count else { throw BackendArrivalB8Failure.changed }
    for write in intent.writes {
      let file = try target(write.name, directory: directory)
      let held = FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
      guard held == write.before || held == write.after else { throw BackendArrivalB8Failure.changed }
    }
    try applyHeads(intent.heads)
    for write in intent.writes {
      let file = try target(write.name, directory: directory)
      try BackendAccountFiles.writeAtomic(write.after, to: file)
      try BackendCloudBrainMemoryHash.synchronize(file)
      guard try Data(contentsOf: file) == write.after else { throw CloudFailure.checksumMismatch }
    }
    try FileManager.default.removeItem(at: url)
    try BackendCloudBrainMemoryHash.synchronizeDirectory(directory)
  }
}

extension BackendArrivalB8Records {
  mutating func merge(_ other: Self) throws {
    var next = self
    try next.mergeUnchecked(other)
    self = next
  }
  private mutating func mergeUnchecked(_ other: Self) throws {
    for (key, value) in other.active {
      if let previous = active[key], previous != value { throw BackendArrivalB8Failure.changed }
      active[key] = value
    }
    for (key, values) in other.versions {
      for value in values where !versions[key, default: []].contains(value) { versions[key, default: []].append(value) }
    }
    verifiedRemovals.merge(other.verifiedRemovals) { first, _ in first }
    migrated = migrated || other.migrated
    retainedAt.merge(other.retainedAt) { first, _ in first }
    marks.merge(other.marks) { first, _ in first }
    bins.merge(other.bins) { first, _ in first }
    for publication in other.pending where !pending.contains(publication) { pending.append(publication) }
    for (id, receipt) in other.accepted {
      if let previous = accepted[id], previous != receipt { throw BackendArrivalB8Failure.changed }
      accepted[id] = receipt
    }
    for entries in other.catalogOriginals.values { for entry in entries { try rememberOriginal(entry) } }
    for (id, publication) in other.publications {
      if let previous = publications[id], previous != publication || previous.publicationReceipt != publication.publicationReceipt {
        throw BackendArrivalB8Failure.changed
      }
      publications[id] = publication
    }
    for publication in other.pending {
      guard let index = pending.firstIndex(of: publication) else { continue }
      if let receipt = publication.publicationReceipt {
        if let previous = pending[index].publicationReceipt, previous != receipt { throw BackendArrivalB8Failure.changed }
        pending[index] = publication
      }
    }
  }
  func scoped(to keys: Set<String>) -> Self {
    var result = Self()
    result.verifiedRemovals = verifiedRemovals.filter { keys.contains($0.key) }
    result.migrated = migrated
    result.active = active.filter { keys.contains($0.key) }
    result.versions = versions.filter { keys.contains($0.key) }
    let ids = Set(result.active.values.map(\.versionId) + result.versions.values.flatMap { $0 }.map(\.versionId))
    result.retainedAt = retainedAt.filter { ids.contains($0.key) }
    result.marks = marks.filter { keys.contains($0.key) }
    result.bins = bins.filter { keys.contains($0.key) }
    result.pending = pending.filter { $0.entries.contains { keys.contains(Self.key($0)) } }
    result.catalogOriginals = catalogOriginals.filter { keys.contains($0.key) }
    result.publications = publications.filter { $0.value.entries.contains { keys.contains(Self.key($0)) } }
    let groups = Set(result.bins.values.map { $0.intent.group } + result.pending.map { $0.intent.group })
    result.accepted = accepted.filter { groups.contains($0.key) || result.publications[$0.key] != nil }
    return result
  }
  var keys: Set<String> { Set(active.keys).union(versions.keys).union(bins.keys).union(marks.keys).union(verifiedRemovals.keys)
    .union(catalogOriginals.keys) }
}

struct BackendArrivalB8HistoryScope: Sendable {
  let subject: String
  let device: String
  let epoch: Int
  let authority: BackendArrivalW5Browser.Authority
}

/// Uses the ordinary account keeper already shared by file-kind owners. No extra revision database.
enum BackendArrivalB8Keep {
  static func original(_ keeper: BackendCloudVersionKeeper?, kind: String, id: String,
    payload: CloudValue) throws -> ArrivalEntry? {
    guard let keeper else { throw BackendArrivalB8Failure.ownerUnavailable }
    let sha = BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(payload))
    let original = try publishedOriginal(keeper, kind: kind, id: id, sha: sha)
      ?? keeper.arrivalOriginalVersion(itemKey: "arrival-b8:" + kind + ":" + id, sha256: sha)?.published
    if let original {
      guard original.kind == kind, original.recordId == id, original.payload == payload else { throw BackendArrivalB8Failure.changed }
    }
    return original
  }
  static func retain(_ records: BackendArrivalB8Records, keeper: BackendCloudVersionKeeper?) throws {
    guard let keeper else { throw BackendArrivalB8Failure.ownerUnavailable }
    let db = try keeper.database()
    try db.transaction {
      let entries = records.allOriginals
      for entry in entries {
        var validation = BackendArrivalB8Records()
        _ = try validation.adopt(entry)
        let key = "arrival-b8:" + BackendArrivalB8Records.key(entry)
        let kind = "arrival-b8-" + entry.kind
        let bytes = try entry.kind == BackendArrivalHistory.kind ? CloudArrivalWire.encode(entry.payload) : CloudWire.canonical(entry.payload)
        try keeper.store(kind: kind, sha256: entry.rawSha256, content: bytes)
        if try keeper.arrivalOriginalVersion(itemKey: key, sha256: entry.rawSha256) == nil {
          try keeper.arrivalRememberOriginal(.init(id: entry.versionId, parents: entry.parents, deviceId: entry.originDeviceId,
            modifiedAt: entry.modifiedAt, published: nil), itemKey: key, sha256: entry.rawSha256)
        }
        if let at = records.retainedAt[entry.versionId], try keeper.version(itemKey: key, sha256: entry.rawSha256) == nil {
          try keeper.keep(kind: kind, itemKey: key, name: BackendArrivalB8Records.item(entry).name, place: entry.projectId,
            at: entry.modifiedAt, device: entry.originDeviceId, content: bytes, now: at)
        }
        if let bin = records.bins[BackendArrivalB8Records.key(entry)], bin.entry == entry, let at = bin.acceptedAt {
          try keeper.binPut(kind: kind, itemKey: key, name: BackendArrivalB8Records.item(entry).name, place: entry.projectId,
            path: BackendArrivalB8Records.key(entry), removedAt: bin.intent.at, device: bin.intent.mac,
            content: bytes, shown: true, now: at)
        }
      }
      // Pending removal pins have no deadline. A catalog/receipt retained only in the owner's
      // file must not let the ordinary keeper collect its body during an ambiguous publication.
      for publication in records.pending + Array(records.publications.values) {
        let action = try BackendArrivalB9KeeperTransactions.actionIdentity(publication)
        for removal in publication.entries {
          guard let bin = records.bins[BackendArrivalB8Records.key(removal)], bin.removal == removal else { continue }
          try keeper.arrivalRetain(action: action, itemKey: "arrival-b8:" + BackendArrivalB8Records.key(bin.entry),
            kind: "arrival-b8-" + bin.entry.kind, content: CloudWire.canonical(bin.entry.payload))
        }
        if let receipt = publication.publicationReceipt,
          publication.entries.allSatisfy({ records.bins[BackendArrivalB8Records.key($0)]?.acceptedAt == receipt.committedAt }) {
          let held = try db.rows("SELECT receipt FROM arrival_retained WHERE action=?", [.text(action)])
          if held.contains(where: { $0.data(0) == nil }) {
            var versions: [DeckMemoryRow] = []
            for removal in publication.entries {
              if let bin = records.bins[BackendArrivalB8Records.key(removal)] {
                versions += try db.rows("SELECT item_key,sha256,kept_until FROM versions WHERE item_key=? AND sha256=?",
                  [.text("arrival-b8:" + BackendArrivalB8Records.key(bin.entry)), .text(bin.entry.rawSha256)])
              }
            }
            try keeper.arrivalAccept(publication, receipt: receipt)
            // Bin acceptance cannot shorten a separately retained replaced version.
            for version in versions {
              try db.run("UPDATE versions SET kept_until=MAX(kept_until,?) WHERE item_key=? AND sha256=?",
                [.int(version.int(2)), .text(version.text(0)), .text(version.text(1))])
            }
          }
        }
      }
      for (key, proof) in records.verifiedRemovals {
        guard let bin = records.bins[key], bin.removal == proof.entry else { continue }
        let action = "arrival-b8-verified:" + key + ":" + proof.entry.versionId
        try keeper.arrivalRetain(action: action, itemKey: "arrival-b8:" + key, kind: "arrival-b8-" + bin.entry.kind,
          content: CloudWire.canonical(bin.entry.payload))
        let until = try BackendArrivalW8Delete.retentionEnd(proof.committedAt)
        try db.run("UPDATE arrival_retained SET kept_until=? WHERE action=?", [.int(until), .text(action)])
      }
    }
  }
}

extension BackendArrivalB8Keep {
  static let ownerHeadResource = "arrival-b8-owner-head"

  static func head(_ keeper: BackendCloudVersionKeeper?, kind: String, id: String, subject: String) throws -> BackendArrivalB8Records? {
    guard let keeper else { return nil }
    let key = "arrival-b8-head:" + kind + ":" + id
    guard let row = try keeper.database().first("SELECT revision FROM revisions WHERE item_key=? AND store_id=? AND resource_key=?",
      [.text(key), .text(subject), .text(ownerHeadResource)]) else { return nil }
    guard let bytes = Data(base64Encoded: row.text(0)) else { throw BackendArrivalB8Failure.incompleteInventory }
    return try JSONDecoder().decode(BackendArrivalB8Records.self, from: bytes)
  }
  static func saveHead(_ records: BackendArrivalB8Records, keeper: BackendCloudVersionKeeper?, kind: String, id: String,
    subject: String) throws {
    guard let keeper else { throw BackendArrivalB8Failure.ownerUnavailable }
    let key = "arrival-b8-head:" + kind + ":" + id, bytes = try CloudWire.canonical(records)
    let db = try keeper.database()
    try db.transaction {
      try db.run("DELETE FROM revisions WHERE item_key=? AND store_id=? AND resource_key=?",
        [.text(key), .text(subject), .text(ownerHeadResource)])
      try keeper.setRevision(itemKey: key, sha256: BackendCloudBrainMemoryHash.bytes(Data(subject.utf8)),
        storeId: subject, resourceKey: ownerHeadResource, revision: bytes.base64EncodedString())
    }
  }
}

extension BackendArrivalB8Keep {
  static func heads(_ keeper: BackendCloudVersionKeeper?, kind: String, subject: String) throws -> [String: BackendArrivalB8Records] {
    guard let keeper else { return [:] }
    let prefix = "arrival-b8-head:" + kind + ":"
    var result: [String: BackendArrivalB8Records] = [:]
    for row in try keeper.database().rows("SELECT item_key,revision FROM revisions WHERE store_id=? AND resource_key=? AND substr(item_key,1,?)=?",
      [.text(subject), .text(ownerHeadResource), .int(Int64(prefix.count)), .text(prefix)]) {
      guard let bytes = Data(base64Encoded: row.text(1)) else { throw BackendArrivalB8Failure.incompleteInventory }
      result[String(row.text(0).dropFirst(prefix.count))] = try JSONDecoder().decode(BackendArrivalB8Records.self, from: bytes)
    }
    return result
  }
}

extension BackendArrivalB8Keep {
  private struct PublishedOriginal: Codable {
    let entry: ArrivalEntry
    let publication: ArrivalIndexAnswer
  }
  static func purge(_ items: [CloudDeleteItem], expected: BackendArrivalB8Records,
    keeper: BackendCloudVersionKeeper?, subject: String, lease: BackendArrivalW8Delete.Lease,
    commit: (BackendArrivalB8Records) throws -> Void) throws -> BackendArrivalB8Records {
    throw BackendArrivalW8Delete.Failure.unavailable
  }

  static func rememberVerified(_ index: ArrivalVerifiedIndex, keeper: BackendCloudVersionKeeper?,
    subject: String, accepts: (ArrivalEntry) throws -> Bool) throws {
    guard let keeper, let answer = index.publication, index.isForAccount(subject), index.scanComplete,
      answer.generation == index.generation, answer.inventory == index.inventory, answer.members == index.members,
      answer.committedAt.map({ $0 > 0 }) == true else { throw BackendArrivalW8Delete.Failure.invalidHistory }
    let db = try keeper.database()
    try db.transaction {
      for entry in index.entries where entry.removed == nil {
        guard try accepts(entry) else { continue }
        var validation = BackendArrivalB8Records()
        _ = try validation.adopt(entry)
        let bytes = try entry.kind == BackendArrivalHistory.kind ? CloudArrivalWire.encode(entry.payload) : CloudWire.canonical(entry.payload)
        guard entry.storageClass == .brain || entry.kind == BackendArrivalHistory.kind,
          BackendCloudBrainMemoryHash.bytes(bytes) == entry.rawSha256 else { throw ArrivalFailure.invalidWire }
        let proofKey = "arrival-b8-published:" + key(entry)
        var proofs: [PublishedOriginal] = []
        if let stored = try keeper.revision(itemKey: proofKey, sha256: entry.rawSha256) {
          guard stored.storeId == subject, stored.resourceKey == "arrival-b8-verified-publication",
            let bytes = Data(base64Encoded: stored.revision) else { throw BackendArrivalB8Failure.changed }
          proofs = try JSONDecoder().decode([PublishedOriginal].self, from: bytes)
        }
        if let previous = proofs.first(where: { $0.entry.versionId == entry.versionId }) {
          guard previous.entry == entry else { throw BackendArrivalB8Failure.changed }
        } else {
          proofs.append(PublishedOriginal(entry: entry, publication: answer))
          try keeper.setRevision(itemKey: proofKey, sha256: entry.rawSha256, storeId: subject,
            resourceKey: "arrival-b8-verified-publication", revision: try CloudWire.canonical(proofs).base64EncodedString())
        }
        if try keeper.arrivalOriginalVersion(itemKey: "arrival-b8:" + key(entry), sha256: entry.rawSha256) == nil {
          try keeper.arrivalRememberOriginal(.init(id: entry.versionId, parents: entry.parents, deviceId: entry.originDeviceId,
            modifiedAt: entry.modifiedAt, published: entry), itemKey: "arrival-b8:" + key(entry), sha256: entry.rawSha256)
        }
      }
    }
  }
  private static func key(_ entry: ArrivalEntry) -> String { BackendArrivalB8Records.key(entry) }
  static func publishedOriginal(_ keeper: BackendCloudVersionKeeper, kind: String, id: String, sha: String) throws -> ArrivalEntry? {
    guard let row = try keeper.revision(itemKey: "arrival-b8-published:" + kind + ":" + id, sha256: sha),
      row.resourceKey == "arrival-b8-verified-publication", let bytes = Data(base64Encoded: row.revision) else { return nil }
    let proofs = try JSONDecoder().decode([PublishedOriginal].self, from: bytes)
    var candidates = BackendArrivalB8Records()
    for proof in proofs {
      guard proof.entry.kind == kind, proof.entry.recordId == id, proof.entry.rawSha256 == sha,
        proof.publication.committedAt.map({ $0 > 0 }) == true else { throw BackendArrivalB8Failure.changed }
      try candidates.adopt(proof.entry)
    }
    return candidates.active[kind + ":" + id]
  }
}
