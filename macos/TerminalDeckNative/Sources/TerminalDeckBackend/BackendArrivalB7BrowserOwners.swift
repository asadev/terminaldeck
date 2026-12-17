import Foundation
import TerminalDeckNativeCore

/// A capability over the existing archive. This value owns neither rows nor revision state.
public struct BackendArrivalB7HistoryOwner: Sendable {
  public let categories: Set<BackendArrivalHistory.Category>
  public let inventory: @Sendable () async throws -> BackendArrivalHistory.Inventory
  public let filesVerified: @Sendable (BackendArrivalHistory.Record) async throws -> Bool
  public let mergeRetaining: @Sendable (BackendArrivalHistory.Restoration) async throws -> ArrivalPlacementReceipt
  public let verify: @Sendable (BackendArrivalHistory.Restoration) async throws -> Bool
  public let removal: @Sendable (ArrivalEntry) async throws -> Void
  public let changes: @Sendable () async throws -> AsyncThrowingStream<String, Error>
  private let scoped: (@Sendable (BackendArrivalB10Scope) throws -> BackendArrivalB7HistoryOwner)?

  public init(categories: Set<BackendArrivalHistory.Category>,
    inventory: @escaping @Sendable () async throws -> BackendArrivalHistory.Inventory,
    filesVerified: @escaping @Sendable (BackendArrivalHistory.Record) async throws -> Bool,
    mergeRetaining: @escaping @Sendable (BackendArrivalHistory.Restoration) async throws -> ArrivalPlacementReceipt,
    verify: @escaping @Sendable (BackendArrivalHistory.Restoration) async throws -> Bool,
    removal: @escaping @Sendable (ArrivalEntry) async throws -> Void,
    changes: @escaping @Sendable () async throws -> AsyncThrowingStream<String, Error>) {
    self.scoped = nil
    self.categories = categories
    self.inventory = inventory
    self.filesVerified = filesVerified
    self.mergeRetaining = mergeRetaining
    self.verify = verify
    self.removal = removal
    self.changes = changes
  }

  /// The supplier selects the ORIGINAL owner's partitions before inventory/files/counts.
  /// It must not enumerate an account and filter the resulting rows. It opens no observer
  /// or stage here; those lifetimes still belong to the returned owner's attachment.
  public init(categories: Set<BackendArrivalHistory.Category>,
    inventory: @escaping @Sendable () async throws -> BackendArrivalHistory.Inventory,
    filesVerified: @escaping @Sendable (BackendArrivalHistory.Record) async throws -> Bool,
    mergeRetaining: @escaping @Sendable (BackendArrivalHistory.Restoration) async throws -> ArrivalPlacementReceipt,
    verify: @escaping @Sendable (BackendArrivalHistory.Restoration) async throws -> Bool,
    removal: @escaping @Sendable (ArrivalEntry) async throws -> Void,
    changes: @escaping @Sendable () async throws -> AsyncThrowingStream<String, Error>,
    scoped: @escaping @Sendable (BackendArrivalB10Scope) throws -> BackendArrivalB7HistoryOwner) {
    self.categories = categories
    self.inventory = inventory
    self.filesVerified = filesVerified
    self.mergeRetaining = mergeRetaining
    self.verify = verify
    self.removal = removal
    self.changes = changes
    self.scoped = scoped
  }

  public func withArrivalScope(_ scoped: @escaping @Sendable (BackendArrivalB10Scope) throws -> Self) -> Self {
    .init(categories: categories, inventory: inventory, filesVerified: filesVerified,
      mergeRetaining: mergeRetaining, verify: verify, removal: removal, changes: changes, scoped: scoped)
  }

  public func arrivalScoped(_ scope: BackendArrivalB10Scope) throws -> BackendArrivalB7HistoryOwner {
    guard !scope.subject.isEmpty, !scope.revision.isEmpty else { throw BackendArrivalB7Failure.staleRevision }
    guard let scoped else {
      guard !scope.isRestricted else {
        throw BackendArrivalB7Failure.unavailable("history.ownerPartitionQuery")
      }
      return self
    }
    let selected = try scoped(scope)
    guard selected.categories == categories else { throw BackendArrivalB7Failure.missingCategory }
    return selected
  }

}

public enum BackendArrivalB7Failure: Error, Equatable, Sendable {
  case unavailable(String), damagedOwner, staleRevision, invalidContent, retired, duplicateCategory, missingCategory
}

/// The six slices are routed by category, never by which closure happened to return a row.
/// Failure to enumerate one owner refuses the full cut and preserves the known Cloud catalog.
public struct BackendArrivalB7HistorySlices: Sendable {
  private let owners: [BackendArrivalB7HistoryOwner]
  private let routes: [BackendArrivalHistory.Category: Int]

  public init(task: BackendArrivalB7HistoryOwner, background: BackendArrivalB7HistoryOwner,
    sessions: BackendArrivalB7HistoryOwner, scrape: BackendArrivalB7HistoryOwner) throws {
    guard task.categories == [.taskRun], background.categories == [.deployRun, .dashboard, .routineReport],
      sessions.categories == [.sessionStart], scrape.categories == [.scrape] else {
      throw BackendArrivalB7Failure.missingCategory
    }
    try self.init(owners: [task, background, sessions, scrape])
  }

  public init(owners: [BackendArrivalB7HistoryOwner]) throws {
    var routes: [BackendArrivalHistory.Category: Int] = [:]
    for (index, owner) in owners.enumerated() {
      guard !owner.categories.isEmpty else { throw BackendArrivalB7Failure.missingCategory }
      for category in owner.categories {
        guard routes.updateValue(index, forKey: category) == nil else { throw BackendArrivalB7Failure.duplicateCategory }
      }
    }
    guard BackendArrivalHistory.requiredCategories.isSubset(of: Set(routes.keys)) else {
      throw BackendArrivalB7Failure.missingCategory
    }
    self.owners = owners
    self.routes = routes
  }

  /// Resolve ALL category capabilities before reading the first owner's rows/counts.
  /// Failure in one partition never leaks another owner's account-wide inventory.
  public func arrivalScoped(_ scope: BackendArrivalB10Scope) throws -> Self {
    try .init(owners: owners.map { try $0.arrivalScoped(scope) })
  }

  public func inventory() async throws -> BackendArrivalHistory.Inventory {
    var entries: [ArrivalEntry] = []
    var coverage: [BackendArrivalHistory.Coverage] = []
    var versions: Set<String> = []
    for owner in owners {
      let cut = try await owner.inventory()
      var counts: [BackendArrivalHistory.Category: Int] = [:]
      for entry in cut.entries {
        let row = try BackendArrivalHistory.record(entry)
        guard owner.categories.contains(row.category), versions.insert(entry.recordId + ":" + entry.versionId).inserted else {
          throw ArrivalBrowserHistoryFailure.invalidRecord
        }
        counts[row.category, default: 0] += 1
      }
      var covered: Set<BackendArrivalHistory.Category> = []
      for item in cut.coverage {
        guard owner.categories.contains(item.category), covered.insert(item.category).inserted,
          item.complete, item.items >= 0, item.items == counts[item.category, default: 0] else {
          throw ArrivalBrowserHistoryFailure.incompleteInventory
        }
      }
      guard covered == owner.categories else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
      entries += cut.entries
      coverage += cut.coverage
    }
    return .init(entries: entries, coverage: coverage)
  }

  public func filesVerified(_ row: BackendArrivalHistory.Record) async throws -> Bool {
    try await owner(row.category).filesVerified(row)
  }
  public func mergeRetaining(_ value: BackendArrivalHistory.Restoration) async throws -> ArrivalPlacementReceipt {
    guard !value.running, !value.enqueue else { throw ArrivalBrowserHistoryFailure.invalidRecord }
    let source = try owner(value.record.category)
    guard try await source.filesVerified(value.record) else { throw ArrivalBrowserHistoryFailure.verificationFailed }
    let receipt = try await source.mergeRetaining(value)
    try ArrivalBrowserHistoryRecords.receipt(receipt, entry: value.entry)
    guard try await source.verify(value), try await source.filesVerified(value.record) else {
      throw ArrivalBrowserHistoryFailure.verificationFailed
    }
    return receipt
  }
  public func verify(_ value: BackendArrivalHistory.Restoration) async throws -> Bool {
    let source = try owner(value.record.category)
    guard try await source.filesVerified(value.record) else { return false }
    return try await source.verify(value)
  }
  public func removal(_ entry: ArrivalEntry) async throws {
    let row = try BackendArrivalHistory.record(entry)
    try ArrivalBrowserHistoryRecords.removal(entry)
    try await owner(row.category).removal(entry)
  }
  public func changeSources() -> [@Sendable () async throws -> AsyncThrowingStream<String, Error>] {
    owners.map(\.changes)
  }
  private func owner(_ category: BackendArrivalHistory.Category) throws -> BackendArrivalB7HistoryOwner {
    guard let index = routes[category] else { throw BackendArrivalB7Failure.missingCategory }
    return owners[index]
  }
}

/// Encoded INSIDE the original owner's durable envelope. No alternate database or watcher.
/// It remembers exact signed originals, including imported parents/authors/stamps/receipts.
/// Retention and removal stay with the owner's keeper; this is not a Bin inventory.
public struct BackendArrivalB7Originals: Codable, Sendable {
  private struct Publication: Codable, Sendable {
    let subject: String
    let projectID: String?
    let answer: ArrivalIndexAnswer
  }
  private struct Accepted: Codable, Sendable {
    let entry: ArrivalEntry
    let publication: Int
  }
  private var entries: [ArrivalEntry] = []
  private var publications: [Publication]?
  private var accepted: [Accepted]?
  private var boundSubject: String?
  private var current: [String: String]?
  public init() {}
  public var all: [ArrivalEntry] {
    entries.map { entry in
      accepted?.last(where: { $0.entry.recordId == entry.recordId && $0.entry.versionId == entry.versionId })?.entry ?? entry
    }
  }
  public mutating func bind(subject: String) throws {
    guard !subject.isEmpty else { throw BackendArrivalB7Failure.damagedOwner }
    if let boundSubject, boundSubject != subject { throw BackendArrivalB7Failure.unavailable("browser.originalOwnerAccountMapping") }
    boundSubject = subject
  }

  public init(value: NativeRPCValue) throws {
    if value.isNullish {
      self = Self()
      return
    }
    self = try JSONDecoder().decode(Self.self, from: value.encodedJSON())
    var seen: Set<String> = []
    for entry in entries {
      try entry.validate()
      guard entry.removed == nil, seen.insert(entry.recordId + ":" + entry.versionId).inserted else {
        throw BackendArrivalB7Failure.damagedOwner
      }
    }
    for (record, version) in current ?? [:] {
      guard entries.contains(where: { $0.recordId == record && $0.versionId == version }) else { throw BackendArrivalB7Failure.damagedOwner }
    }
    for receipt in accepted ?? [] {
      guard let headers = publications, headers.indices.contains(receipt.publication),
        headers[receipt.publication].subject == boundSubject,
        entries.contains(where: { Self.sameOriginal($0, receipt.entry) }) else { throw BackendArrivalB7Failure.damagedOwner }
    }
  }
  public func value() throws -> NativeRPCValue { try NativeRPCValue.parseJSON(JSONEncoder().encode(self)) }
  public func original(recordId: String, payload: CloudValue) -> ArrivalEntry? {
    guard let version = current?[recordId] else { return nil }
    return all.first { $0.recordId == recordId && $0.versionId == version && $0.payload == payload && $0.removed == nil }
  }
  public func currentVersion(recordId: String) -> String? { current?[recordId] }
  public mutating func adoptCurrent(_ entry: ArrivalEntry) throws {
    guard entries.contains(where: { Self.sameOriginal($0, entry) }) else { throw BackendArrivalB7Failure.staleRevision }
    if current == nil { current = [:] }
    current?[entry.recordId] = entry.versionId
  }
  public mutating func remember(_ entry: ArrivalEntry) throws {
    try entry.validate()
    guard entry.removed == nil else { throw BackendArrivalB7Failure.invalidContent }
    if let original = entries.first(where: { $0.recordId == entry.recordId && $0.versionId == entry.versionId }) {
      guard Self.sameOriginal(original, entry) else { throw BackendArrivalB7Failure.staleRevision }
      return
    }
    entries.append(entry)
  }
  /// Only the receiver's unforgeable verified-index capability admits a service receipt. Ordinary
  /// capture/replay cannot manufacture committedAt, a signature or an accepted content locator.
  public mutating func accept(_ index: ArrivalVerifiedIndex, subject: String) throws -> Bool {
    guard index.isForAccount(subject), index.scanComplete, let answer = index.publication,
      answer.generation == index.generation, answer.inventory == index.inventory,
      let at = answer.committedAt, at >= 0 else { throw ArrivalReceiveFailure.invalidIndex }
    try bind(subject: subject)
    let candidates = index.entries.filter { candidate in entries.contains { Self.sameOriginal($0, candidate) } }
    guard !candidates.isEmpty else { return false }
    var headers = publications ?? []
    let headerIndex: Int
    if let existing = headers.firstIndex(where: { $0.subject == subject && $0.projectID == index.projectId
      && $0.answer.generation == answer.generation }) {
      guard headers[existing].answer.descriptorHash == answer.descriptorHash,
        headers[existing].answer.inventory == answer.inventory,
        headers[existing].answer.committedAt == answer.committedAt else { throw ArrivalReceiveFailure.invalidIndex }
      headerIndex = existing
    } else {
      headerIndex = headers.count
      headers.append(.init(subject: subject, projectID: index.projectId, answer: answer))
    }
    var receipts = accepted ?? []
    var changed = false
    for entry in candidates {
      if let old = receipts.last(where: { $0.entry.recordId == entry.recordId && $0.entry.versionId == entry.versionId }),
        old.entry == entry, old.publication == headerIndex { continue }
      receipts.append(.init(entry: entry, publication: headerIndex))
      changed = true
    }
    if changed {
      publications = headers
      accepted = receipts
    }
    return changed
  }
  private static func sameOriginal(_ a: ArrivalEntry, _ b: ArrivalEntry) -> Bool {
    a.v == b.v && a.kind == b.kind && a.recordId == b.recordId && a.projectId == b.projectId && a.rootId == b.rootId
      && a.versionId == b.versionId && a.parents == b.parents && a.originDeviceId == b.originDeviceId
      && a.modifiedAt == b.modifiedAt && a.storageClass == b.storageClass && a.keyEpoch == b.keyEpoch
      && a.platforms == b.platforms && a.path == b.path && a.payloadType == b.payloadType && a.payload == b.payload
      && a.rawBytes == b.rawBytes && a.rawSha256 == b.rawSha256 && a.normalizedSha256 == b.normalizedSha256
      && a.removed == b.removed
  }


}

/// A revocable profile reservation, not a replacement account or inter-device lease.
public final class BackendArrivalB7ProfileAdmission: Sendable {
  public let id = UUID()
  public let profileID: String
  public let lifetime = CloudArrivalWriteLifetime()
  init(profileID: String) { self.profileID = profileID }
  public func withMutation<T>(_ operation: () throws -> T) throws -> T {
    try BackendArrivalW5Browser.withCurrentOwnerMutation { try lifetime.withMutation(operation) }
  }
}


extension BackendArrivalB7Originals {
  /// First admission mints a UUID once in the actual owner. The source's timestamp is retained;
  /// neither a pathname nor a clock becomes a version identity. Replays adopt the imported entry.
  public static func sourceStamp(_ value: Double) throws -> Int64 {
    guard value.isFinite, value >= 0, value <= 9_007_199_254_740_991 else {
      throw BackendArrivalB7Failure.damagedOwner
    }
    return Int64(value)
  }
  public mutating func admit(_ record: BackendArrivalBrowser.Record, deviceID: String,
    keyEpoch: Int, modifiedAt: Int64) throws -> ArrivalEntry {
    let fields = try ArrivalBrowserHistoryRecords.value(record)
    if let original = original(recordId: record.recordId, payload: fields) { return original }
    let parents = current?[record.recordId] == nil ? [] : all.filter { $0.recordId == record.recordId }.map(\.versionId)
    let entry = try BackendArrivalBrowser.entry(record, revision: .init(id: UUID().uuidString.lowercased(),
      parents: parents, deviceId: deviceID, modifiedAt: modifiedAt, keyEpoch: keyEpoch))
    try remember(entry)
    try adoptCurrent(entry)
    return entry
  }
}
