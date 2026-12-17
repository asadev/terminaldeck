import Foundation
import CryptoKit
import TerminalDeckNativeCore

public protocol BackendArrivalRawChatKeeping: BackendArrivalW8DeleteWriter, BackendArrivalW8DeleteRouting {
  func retainOriginal(_ entry: ArrivalEntry,
    original: ArrivalPinnedRangeStage.Original) async throws
  func manualAccess() async throws -> BackendArrivalComposition.ManualAccess
}

/// Separate from the tool-facing writer/routing protocols. The owning attachment must drain this
/// capability on detach; it must never stop the shared content adapter, publisher or native store.
public protocol BackendArrivalRawChatKeeperLifecycle: Sendable {
  func changes() async throws -> BackendArrivalW4AI.Observation
  func stop() async
}

public enum BackendArrivalRawChatFailure: Error, Equatable, Sendable {
  case unavailableCustody, unavailablePublisher, unavailableJournal, invalidJournal
  case wrongAccount, wrongOriginal, changed, manualOnly, unverifiedRemoval, invalidReceipt
  case incompleteInventory, expired, missingOriginal, pendingRecovery
}

/// Dependencies of the existing delete owner, not another chat store. Native suppliers must enter
/// their ACTUAL edit/resume/link transaction, recheck the lease, expected originals, choices and
/// marks there, retain losers, then fsync and independently read back. A Work id is a durable
/// idempotency key, never a chat/version identity. Replaying it must return the same authored data.
/// There is deliberately no default implementation of any effect or observation.
public struct BackendArrivalRawChatCustody: Sendable {
  public struct Authority: Sendable {
    let lease: BackendArrivalW8Delete.Lease
    let attachment: CloudArrivalWriteLifetime
    let current: @Sendable () throws -> Bool
    public func withMutation<T>(_ entries: [ArrivalEntry], _ operation: () throws -> T) throws -> T {
      try lease.withMutation {
        try attachment.withMutation {
          try lease.require(entries)
          guard try current() else { throw CancellationError() }
          return try operation()
        }
      }
    }
    public func check() throws { try withMutation([]) {} }
  }
  public struct Authored: Codable, Equatable, Sendable {
    public let entry: ArrivalEntry
    public let original: ArrivalPinnedRangeStage.Original
    public init(entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) {
      self.entry = entry
      self.original = original
    }
  }
  public struct Work: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable { case remove, restore, useVersion }
    public let id: String
    public let action: Action
    public let originals: [Authored]
    public let current: [ArrivalEntry]
    public let intent: CloudDeleteIntent?
    public let generation: ArrivalCounter?
    public let committedAt: Int64?
    public let group: String?
    /// Fresh authenticated head entries (live or tombstones) a restoration must descend from.
    public let heads: [ArrivalEntry]
    public init(id: String, action: Action, originals: [Authored], current: [ArrivalEntry],
      intent: CloudDeleteIntent? = nil, generation: ArrivalCounter? = nil,
      committedAt: Int64? = nil, group: String? = nil, heads: [ArrivalEntry] = []) {
      self.id = id
      self.action = action
      self.originals = originals
      self.current = current
      self.intent = intent
      self.generation = generation
      self.committedAt = committedAt
      self.group = group
      self.heads = heads
    }
  }
  public struct Result: Codable, Equatable, Sendable {
    public let workId: String
    public let authored: [Authored]
    /// Opaque durable receipt from the real writer, persisted with its effect, not a caller echo.
    public let writerReceipt: String
    public init(workId: String, authored: [Authored], writerReceipt: String) {
      self.workId = workId
      self.authored = authored
      self.writerReceipt = writerReceipt
    }
  }
  public let subject: String
  public let deviceId: String
  public let lifetime: CloudArrivalWriteLifetime
  /// Synchronous account/attachment/choice check, invoked again inside this owner's final write.
  public let current: @Sendable () throws -> Bool
  public let perform: @Sendable (Work, Authority) async throws -> Result
  /// Releases ONLY these owner references after durable retirement. Shared current/Bin/pending
  /// holders must survive; the supplier must use actual custody reference accounting.
  public let release: @Sendable ([Authored], Authority) async throws -> Void
  public let observe: @Sendable () async throws -> BackendArrivalW4AI.Observation
  public init(subject: String, deviceId: String, lifetime: CloudArrivalWriteLifetime,
    current: @escaping @Sendable () throws -> Bool,
    perform: @escaping @Sendable (Work, Authority) async throws -> Result,
    release: @escaping @Sendable ([Authored], Authority) async throws -> Void,
    observe: @escaping @Sendable () async throws -> BackendArrivalW4AI.Observation) throws {
    try CloudArrivalWire.uuid(subject)
    try CloudArrivalWire.uuid(deviceId)
    self.subject = subject
    self.deviceId = deviceId
    self.lifetime = lifetime
    self.current = current
    self.perform = perform
    self.release = release
    self.observe = observe
  }
}

// Metadata extends bin.json, the existing delete owner's sole journal. Raw bodies remain in the
// account content/archive custody; this file never writes plaintext keeper copies or raw packages.
struct BackendArrivalRawChatState: Codable, Equatable, Sendable {
  struct Version: Codable, Equatable, Sendable {
    let value: BackendArrivalRawChatCustody.Authored
    var replacedAt: Int64?
  }
  struct Removal: Codable, Equatable, Sendable {
    let entry: ArrivalEntry
    let intent: CloudDeleteIntent
    let generation: ArrivalCounter
    let committedAt: Int64
    let originals: [String]
    let macName: String
  }
  struct Publication: Codable, Equatable, Sendable {
    let pending: BackendArrivalW8Delete.PendingPublication
    let expected: [ArrivalEntry]
    let actor: CloudDeleteActor
    var receipt: ArrivalIndexPublished?
    var applied: Bool
  }
  struct Recovery: Codable, Equatable, Sendable {
    let work: BackendArrivalRawChatCustody.Work
    var result: BackendArrivalRawChatCustody.Result?
  }
  var subject: String?
  var versions: [String: Version] = [:]
  var heads: [String: String] = [:]
  var catalog: [String: ArrivalEntry] = [:]
  var marks: [String: CloudDeleteMark] = [:]
  var removals: [String: Removal] = [:]
  var publications: [String: Publication] = [:]
  var recoveries: [String: Recovery] = [:]
  /// Retirement is persisted before shared-reference release, including across a process crash.
  var retiring: [String: BackendArrivalRawChatCustody.Authored] = [:]
}

struct BackendArrivalRawChatSaved: Codable, Equatable, Sendable {
  let format: Int
  let groups: [CloudBinGroup]
  let raw: BackendArrivalRawChatState
}

struct BackendArrivalRawChatContent: Sendable {
  let read: @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data
  let retain: @Sendable (ArrivalEntry, @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original
  let authored: @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void
  init(_ content: BackendArrivalOriginalContent) {
    read = { try await content.read($0, offset: $1, maximumBytes: $2) }
    retain = { try await content.retain(entry: $0, read: $1) }
    authored = { try await content.registerAuthored(entry: $0, original: $1) }
  }
  // Internal injection is for scratch tests. Production always uses the G05 adapter above.
  init(read: @escaping @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data,
    retain: @escaping @Sendable (ArrivalEntry, @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original,
    authored: @escaping @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void) {
    self.read = read
    self.retain = retain
    self.authored = authored
  }
}

struct BackendArrivalRawChatPublications: Sendable {
  let accepted: @Sendable (String) async throws -> ArrivalIndexPublished?
  let acknowledge: @Sendable (String, String) async throws -> Void
  init(_ publisher: BackendArrivalCatalogPublisher) {
    accepted = { try await publisher.acceptedPublication(requestId: $0) }
    acknowledge = { try await publisher.acknowledgePublication(requestId: $0, ownerId: $1) }
  }
  init(accepted: @escaping @Sendable (String) async throws -> ArrivalIndexPublished?,
    acknowledge: @escaping @Sendable (String, String) async throws -> Void) {
    self.accepted = accepted
    self.acknowledge = acknowledge
  }
}

final class BackendArrivalRawChatBinding: Sendable {
  let id: UUID
  let lifetime: CloudArrivalWriteLifetime
  let active = CloudArrivalWriteLifetime()
  let content: BackendArrivalRawChatContent
  let custody: BackendArrivalRawChatCustody
  let publications: BackendArrivalRawChatPublications
  init(id: UUID, lifetime: CloudArrivalWriteLifetime, content: BackendArrivalRawChatContent,
    custody: BackendArrivalRawChatCustody, publications: BackendArrivalRawChatPublications) {
    self.id = id
    self.lifetime = lifetime
    self.content = content
    self.custody = custody
    self.publications = publications
  }
  var lease: BackendArrivalW8Delete.Lease { .init(account: lifetime, attachment: lifetime) }
  func authority(_ lease: BackendArrivalW8Delete.Lease) -> BackendArrivalRawChatCustody.Authority {
    .init(lease: lease, attachment: active, current: custody.current)
  }
}

struct BackendArrivalRawChatAdapter: BackendArrivalRawChatKeeping, BackendArrivalRawChatKeeperLifecycle {
  let owner: BackendCloudChatsDeleteOwner
  let binding: BackendArrivalRawChatBinding
  func retainOriginal(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) async throws {
    try await owner.rawRun(binding) { try await owner.rawRetain(entry, original: original, binding: binding) }
  }
  func manualAccess() async throws -> BackendArrivalComposition.ManualAccess {
    try await owner.rawCheck(binding)
    return .init(owners: {
      try await owner.rawCheck(binding)
      return [BackendCloudChatsDeleteOwner.kind: self]
    })
  }
  func arrivalW8Item(_ entry: ArrivalEntry) async throws -> CloudDeleteItem? {
    try await owner.rawCheck(binding)
    return try BackendCloudChatsDeleteOwner.rawItem(entry)
  }
  func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) async throws -> CloudDeleteMark? {
    try await owner.rawMark(entry, lease: lease, binding: binding)
  }
  func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    switch action {
    case .restore, .bringBack, .useVersion, .purge:
      // The join includes raw custody and removal receipts, not the extra manual raw-file actions.
      throw ArrivalFailure.unavailable
    default:
      return try await owner.rawRun(binding) { try await owner.rawPerform(action, lease: lease, binding: binding) }
    }
  }
  // Explicit deletes go through W8's scoped actor/publication path. Calling the legacy Bin RPC
  // with a raw record id would delete a different representation and lose its original bytes.
  func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by: CloudDeleteActor) async throws -> CloudBinGroup {
    throw BackendArrivalW8Delete.Failure.invalidAuthority
  }
  func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) async throws -> [CloudDeleteItem] {
    guard case .items(let result) = try await arrivalW8Perform(.bringBack(items, to), lease: binding.lease) else {
      throw BackendArrivalW8Delete.Failure.unexpectedAnswer
    }
    return result
  }
  func notHere() async throws -> [CloudNotHereItem] {
    guard case .marks(let result) = try await arrivalW8Perform(.notHere, lease: binding.lease) else {
      throw BackendArrivalW8Delete.Failure.unexpectedAnswer
    }
    return result
  }
  func binGroups() async throws -> [CloudBinGroup] {
    guard case .groups(let result) = try await arrivalW8Perform(.binGroups, lease: binding.lease) else {
      throw BackendArrivalW8Delete.Failure.unexpectedAnswer
    }
    return result
  }
  func putBackGroup(_ group: String) async throws -> [CloudDeleteItem] {
    // W8 must fetch authenticated retained history and a fresh head, then call .restore.
    throw BackendArrivalW8Delete.Failure.invalidHistory
  }
  func deleteForGood(_ items: [CloudDeleteItem]) async throws {
    _ = try await arrivalW8Perform(.purge(items), lease: binding.lease)
  }
  func canDeleteEverywhere() async -> Bool {
    do { try await owner.rawCheck(binding); return true } catch { return false }
  }
  func changes() async throws -> BackendArrivalW4AI.Observation { try await owner.rawChanges(binding) }
  func stop() async { await owner.rawStop(binding) }
}

extension BackendCloudChatsDeleteOwner {
  /// The retained native graph supplies these dependencies once. G21 alone cannot infer a device
  /// author, native file writer or publisher from a filename/lifetime. Resolver installation is inert.
  public func arrivalBindRawCustody(_ custody: BackendArrivalRawChatCustody,
    publisher: BackendArrivalCatalogPublisher, lifetime: CloudArrivalWriteLifetime) throws {
    try rawBindCustody(custody, publications: .init(publisher), lifetime: lifetime)
  }

  func rawBindCustody(_ custody: BackendArrivalRawChatCustody,
    publications: BackendArrivalRawChatPublications, lifetime: CloudArrivalWriteLifetime) throws {
    try lifetime.check()
    guard custody.lifetime === lifetime, try custody.current() else { throw BackendArrivalRawChatFailure.wrongAccount }
    guard rawBinding == nil, rawCustody == nil else { throw BackendArrivalRawChatFailure.changed }
    rawCustody = custody
    rawPublications = publications
  }

  public func arrivalRawKeeper(content: BackendArrivalOriginalContent,
    lifetime: CloudArrivalWriteLifetime) async throws -> any BackendArrivalRawChatKeeping {
    try await rawAttach(content: .init(content), lifetime: lifetime)
  }

  func rawAttach(content: BackendArrivalRawChatContent,
    lifetime: CloudArrivalWriteLifetime) async throws -> BackendArrivalRawChatAdapter {
    try lifetime.check()
    guard let custody = rawCustody else { throw BackendArrivalRawChatFailure.unavailableCustody }
    guard let publications = rawPublications else { throw BackendArrivalRawChatFailure.unavailablePublisher }
    guard custody.lifetime === lifetime else { throw BackendArrivalRawChatFailure.wrongAccount }
    guard rawBinding == nil else { throw BackendArrivalRawChatFailure.changed }
    guard file != nil, !rawJournalInvalid else { throw BackendArrivalRawChatFailure.unavailableJournal }
    let binding = BackendArrivalRawChatBinding(id: UUID(), lifetime: lifetime, content: content,
      custody: custody, publications: publications)
    rawBinding = binding
    do {
      try rawCheck(binding)
      guard rawState.subject == nil || rawState.subject == custody.subject else { throw BackendArrivalRawChatFailure.wrongAccount }
      try rawValidateState()
      try rawCommit(binding, lease: binding.lease, requiring: []) { $0.subject = custody.subject }
      try await rawRecover(binding)
      let observation = try await custody.observe()
      do { try rawCheck(binding) } catch { await observation.cancel(); throw error }
      rawObservation = observation
      rawObservationTask = Task { [weak self] in
        for await event in observation.events {
          guard !Task.isCancelled, let self else { return }
          await self.rawObserved(event, binding: binding)
        }
      }
      return .init(owner: self, binding: binding)
    } catch {
      await rawStop(binding)
      throw error
    }
  }

  func rawCheck(_ binding: BackendArrivalRawChatBinding) throws {
    try binding.lease.check()
    try binding.active.check()
    guard rawBinding?.id == binding.id, !rawJournalInvalid,
      rawState.subject == nil || rawState.subject == binding.custody.subject,
      try binding.custody.current() else { throw BackendArrivalRawChatFailure.wrongAccount }
  }

  /// Work is cancellable and joined by this attachment's stop, including suspended content/native
  /// calls. No blocking lock crosses an await. The real native actor, not this task list, leases IO.
  func rawRun<T: Sendable>(_ binding: BackendArrivalRawChatBinding,
    operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try rawCheck(binding)
    let id = UUID()
    let task = Task { try await operation() }
    let drained = Task { _ = await task.result }
    rawOperations[id] = (binding.id, { task.cancel() }, drained)
    defer { rawOperations[id] = nil }
    return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
  }

  func rawStop(_ binding: BackendArrivalRawChatBinding) async {
    binding.active.invalidate()
    guard rawBinding?.id == binding.id else { return }
    let observation = rawObservation
    let reader = rawObservationTask
    let operations = rawOperations.values.filter { $0.0 == binding.id }
    rawBinding = nil
    rawCustody = nil
    rawPublications = nil
    rawObservation = nil
    rawObservationTask = nil
    for observer in rawObservers.values where observer.0 == binding.id { observer.1.finish() }
    rawObservers = rawObservers.filter { $0.value.0 != binding.id }
    reader?.cancel()
    for operation in operations { operation.1() }
    await observation?.cancel()
    await reader?.value
    for operation in operations { await operation.2.value }
  }

  func rawChanges(_ binding: BackendArrivalRawChatBinding) throws -> BackendArrivalW4AI.Observation {
    try rawCheck(binding)
    let id = UUID()
    let pair = AsyncStream<BackendArrivalW4AI.Event>.makeStream()
    rawObservers[id] = (binding.id, pair.continuation)
    let bindingId = binding.id
    pair.continuation.onTermination = { [weak self] _ in
      guard let owner = self else { return }
      Task { await owner.rawCancelObserver(id, binding: bindingId) }
    }
    return .init(events: pair.stream, cancel: { [weak self] in await self?.rawCancelObserver(id, binding: bindingId) })
  }
  func rawCancelObserver(_ id: UUID, binding: UUID) {
    guard let observer = rawObservers[id], observer.0 == binding else { return }
    rawObservers[id] = nil
    observer.1.finish()
  }
  func rawObserved(_ event: BackendArrivalW4AI.Event, binding: BackendArrivalRawChatBinding) {
    guard rawBinding?.id == binding.id, binding.active.isActive, binding.lifetime.isActive else { return }
    for observer in rawObservers.values where observer.0 == binding.id { observer.1.yield(event) }
  }
  func rawChanged(_ entries: [ArrivalEntry], binding: BackendArrivalRawChatBinding) {
    for kind in Set(entries.map(\.kind)).sorted() { rawObserved(.sourceChanged(kind), binding: binding) }
  }

  func rawSaveState(_ state: BackendArrivalRawChatState) throws {
    guard let file, !rawJournalInvalid else { throw BackendArrivalRawChatFailure.unavailableJournal }
    let persistence = try BackendTaskPersistence(directory: file.deletingLastPathComponent(), ownership: .exclusive)
    let saved = BackendArrivalRawChatSaved(format: 1, groups: groups, raw: state)
    let bytes = try JSONEncoder().encode(saved)
    try persistence.writeBytes(file.lastPathComponent, data: bytes)
    guard let read = try persistence.readOwnedBytes(file.lastPathComponent, maximumBytes: Int.max),
      try JSONDecoder().decode(BackendArrivalRawChatSaved.self, from: read) == saved else {
      rawJournalInvalid = true
      throw BackendArrivalRawChatFailure.invalidJournal
    }
  }
  func rawCommit(_ binding: BackendArrivalRawChatBinding, lease: BackendArrivalW8Delete.Lease,
    requiring entries: [ArrivalEntry], change: (inout BackendArrivalRawChatState) throws -> Void) throws {
    guard lease.account === binding.lifetime else { throw BackendArrivalRawChatFailure.wrongAccount }
    // W8 owns its own attachment fence. This adapter's independent detach fence is also held
    // through the synchronous journal mutation. Do not call rawCheck (which relocks) in here.
    try lease.withMutation {
      try binding.active.withMutation {
        guard rawBinding?.id == binding.id, !rawJournalInvalid, try binding.custody.current(),
          rawState.subject == binding.custody.subject || rawState.subject == nil else {
          throw BackendArrivalRawChatFailure.wrongAccount
        }
        try lease.require(entries)
        var next = rawState
        try change(&next)
        try rawSaveState(next)
        rawState = next
      }
    }
  }

  static func rawIdentity(_ entry: ArrivalEntry) -> String { BackendArrivalW8Delete.identity(entry) }
  static func rawKey(_ entry: ArrivalEntry) -> String { rawIdentity(entry) + "\n" + entry.versionId }
  static func rawItem(_ entry: ArrivalEntry) throws -> CloudDeleteItem? {
    guard (entry.kind == "chats" && entry.payloadType == "provider-chat-2") ||
      (["app-chats", "memory"].contains(entry.kind) && entry.payloadType == "app-chat-2") else { return nil }
    try entry.validate()
    let name: String
    if entry.removed != nil {
      _ = try BackendArrivalW8Delete.intent(entry)
      name = "Chat"
    } else if entry.payloadType == "provider-chat-2" {
      name = try BackendArrivalChats.decode(entry).name
    } else {
      let record = try BackendArrivalAppChats.decode(entry)
      name = record.identity.row?.name ?? (record.relative as NSString).lastPathComponent
    }
    return .init(id: rawItemPrefix + rawIdentity(entry), kind: Self.kind,
      name: BackendCloudContentsWords.plain(name) ?? "Chat", place: entry.recordId)
  }
  static func rawRequire(_ entry: ArrivalEntry) throws {
    guard entry.removed == nil, try rawItem(entry) != nil else { throw BackendArrivalRawChatFailure.wrongOriginal }
  }

  func rawVerify(_ value: BackendArrivalRawChatCustody.Authored,
    binding: BackendArrivalRawChatBinding) async throws {
    try Self.rawRequire(value.entry)
    let original = value.original
    guard original.rawBytes == value.entry.rawBytes.value, original.rawSha256 == value.entry.rawSha256,
      original.storageClass == value.entry.storageClass, original.keyEpoch == value.entry.keyEpoch else {
      throw BackendArrivalRawChatFailure.wrongOriginal
    }
    var hash = SHA256()
    var offset: Int64 = 0
    while offset < original.rawBytes {
      try rawCheck(binding)
      let count = Int(min(Int64(BackendArrivalChatPaths.bufferBytes), original.rawBytes - offset))
      let bytes = try await binding.content.read(original, offset, count)
      guard bytes.count == count else { throw BackendArrivalRawChatFailure.wrongOriginal }
      hash.update(data: bytes)
      offset += Int64(bytes.count)
    }
    guard try await binding.content.read(original, offset, 1).isEmpty,
      hash.finalize().map({ String(format: "%02x", $0) }).joined() == value.entry.rawSha256 else {
      throw BackendArrivalRawChatFailure.wrongOriginal
    }
    // Rebinding in G05 validates source/original identity as well as independently measured bytes.
    let rebound = try await binding.content.retain(value.entry, { offset, count in
      try await binding.content.read(original, offset, count)
    })
    guard rebound == original else { throw BackendArrivalRawChatFailure.wrongOriginal }
    try rawCheck(binding)
  }

  func rawRetain(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original,
    binding: BackendArrivalRawChatBinding) async throws {
    let value = BackendArrivalRawChatCustody.Authored(entry: entry, original: original)
    try await rawVerify(value, binding: binding)
    try rawCommit(binding, lease: binding.lease, requiring: [entry]) { next in
      let key = Self.rawKey(entry)
      if let old = next.versions[key] {
        guard old.value == value else { throw BackendArrivalRawChatFailure.wrongOriginal }
      } else { next.versions[key] = .init(value: value) }
      // Retaining material does not make a historical/losing original current. Only a verified
      // catalog entry (remembered by .catalog) or a native writer receipt can do that. No age
      // cutoff is applied to active raw conversations.
      if next.catalog[Self.rawIdentity(entry)] == entry { try Self.rawAdopt(key, into: &next) }
    }
    rawChanged([entry], binding: binding)
  }

  func rawValidateState() throws {
    for (key, version) in rawState.versions {
      try Self.rawRequire(version.value.entry)
      guard key == Self.rawKey(version.value.entry), version.value.original.rawBytes == version.value.entry.rawBytes.value,
        version.value.original.rawSha256 == version.value.entry.rawSha256,
        version.value.original.storageClass == version.value.entry.storageClass,
        version.value.original.keyEpoch == version.value.entry.keyEpoch else { throw BackendArrivalRawChatFailure.invalidJournal }
    }
    for (identity, key) in rawState.heads {
      guard let version = rawState.versions[key], identity == Self.rawIdentity(version.value.entry) else {
        throw BackendArrivalRawChatFailure.invalidJournal
      }
    }
    for (key, publication) in rawState.publications {
      guard key == publication.pending.intent.group else { throw BackendArrivalRawChatFailure.invalidJournal }
      try publication.pending.validate()
      if let receipt = publication.receipt { _ = try BackendArrivalB9KeeperTransactions.acceptedAt(publication.pending, receipt: receipt) }
    }
    for removal in rawState.removals.values {
      guard try BackendArrivalW8Delete.intent(removal.entry) == removal.intent,
        removal.generation.value > 0, removal.originals.allSatisfy({ rawState.versions[$0] != nil }) else {
        throw BackendArrivalRawChatFailure.invalidJournal
      }
      _ = try BackendArrivalW8Delete.retentionEnd(removal.committedAt)
    }
  }

  func rawMark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease,
    binding: BackendArrivalRawChatBinding) throws -> CloudDeleteMark? {
    guard try Self.rawItem(entry) != nil else { return nil }
    guard lease.account === binding.lifetime else { throw BackendArrivalRawChatFailure.wrongAccount }
    try rawCheck(binding)
    return try lease.withMutation {
      try binding.active.withMutation {
        try lease.require([entry])
        guard try binding.custody.current(), rawBinding?.id == binding.id else { throw CancellationError() }
        return rawState.marks[Self.rawIdentity(entry)]
      }
    }
  }
}

// MARK: - S12/S14 transactions under the existing delete owner

extension BackendCloudChatsDeleteOwner {
  typealias RawAuthored = BackendArrivalRawChatCustody.Authored
  typealias RawWork = BackendArrivalRawChatCustody.Work
  typealias RawResult = BackendArrivalRawChatCustody.Result
  typealias RawFailure = BackendArrivalRawChatFailure

  /// The owner id this keeper acknowledges on the common publication journal (G09).
  static let rawOwnerId = "chat-raw-keeper"
  static let rawItemPrefix = "arrival-raw-chat:"
  /// Same words the other arrival keepers use when the remote Mac's name is not known here.
  static let rawAnotherDevice = "another device"

  static func rawIdentity(ofItem id: String) -> String? {
    guard id.hasPrefix(rawItemPrefix), id.count > rawItemPrefix.count else { return nil }
    return String(id.dropFirst(rawItemPrefix.count))
  }
  static func rawIdentity(ofItem item: CloudDeleteItem) -> String? {
    guard item.kind == kind else { return nil }
    return rawIdentity(ofItem: item.id)
  }
  static func rawRetainedUntil(_ at: Int64) throws -> Int64 { try BackendArrivalW8Delete.retentionEnd(at) }

  /// The current (head) value, or the most recent retained original of a removal.
  static func rawBase(_ identity: String, in state: BackendArrivalRawChatState) -> RawAuthored? {
    if let key = state.heads[identity], let value = state.versions[key]?.value { return value }
    if let key = state.removals[identity]?.originals.last, let value = state.versions[key]?.value { return value }
    return nil
  }

  /// Ancestry decides first. Unknown parents are simply not ancestors (never a guessed parent);
  /// only true siblings fall back to the deterministic author tuple.
  static func rawPreferred(_ incoming: ArrivalEntry, over current: ArrivalEntry, known: [ArrivalEntry]) throws -> Bool {
    if incoming.versionId == current.versionId {
      guard incoming == current else { throw RawFailure.wrongOriginal }
      return false
    }
    var versions: [String: ArrivalEntry] = [:]
    for entry in known + [incoming, current] {
      if let old = versions[entry.versionId], old != entry { throw RawFailure.wrongOriginal }
      versions[entry.versionId] = entry
    }
    func descends(_ entry: ArrivalEntry, from id: String) -> Bool {
      var queue = entry.parents, seen = Set<String>()
      while let parent = queue.popLast() {
        if parent == id { return true }
        guard seen.insert(parent).inserted, let known = versions[parent] else { continue }
        queue += known.parents
      }
      return false
    }
    if descends(incoming, from: current.versionId) { return true }
    if descends(current, from: incoming.versionId) { return false }
    return (incoming.modifiedAt, incoming.originDeviceId, incoming.versionId)
      > (current.modifiedAt, current.originDeviceId, current.versionId)
  }

  /// Makes a retained, verified version current when it wins; a losing original stays retained
  /// as a replaced version (encrypted/raw loser retention). Times come from authored entries.
  static func rawAdopt(_ key: String, into state: inout BackendArrivalRawChatState) throws {
    guard let incoming = state.versions[key]?.value.entry else { throw RawFailure.missingOriginal }
    let identity = rawIdentity(incoming)
    if let removal = state.removals[identity] {
      // A stale pre-removal original never resurrects a removed chat; a descendant does.
      guard incoming.parents.contains(removal.entry.versionId) else {
        if state.versions[key]?.replacedAt == nil { state.versions[key]?.replacedAt = removal.entry.modifiedAt }
        return
      }
      state.removals[identity] = nil
    }
    guard let currentKey = state.heads[identity], currentKey != key,
      let current = state.versions[currentKey]?.value.entry else {
      state.heads[identity] = key
      state.versions[key]?.replacedAt = nil
      return
    }
    let known = state.versions.values.map(\.value.entry).filter { rawIdentity($0) == identity }
    if try rawPreferred(incoming, over: current, known: known) {
      state.heads[identity] = key
      state.versions[key]?.replacedAt = nil
      state.versions[currentKey]?.replacedAt = incoming.modifiedAt
    } else if state.versions[key]?.replacedAt == nil {
      state.versions[key]?.replacedAt = current.modifiedAt
    }
  }

  /// Keys still held by a current head, a Bin removal, a pending publication or a recovery.
  static func rawReferenced(_ state: BackendArrivalRawChatState) -> Set<String> {
    var keys = Set(state.heads.values)
    for removal in state.removals.values { keys.formUnion(removal.originals) }
    for publication in state.publications.values { keys.formUnion(publication.expected.map(rawKey)) }
    for recovery in state.recoveries.values {
      keys.formUnion(recovery.work.originals.map { rawKey($0.entry) })
      keys.formUnion(recovery.work.current.map(rawKey))
    }
    return keys
  }

  func rawPerform(_ action: BackendArrivalW8Delete.OwnerAction, lease: BackendArrivalW8Delete.Lease,
    binding: BackendArrivalRawChatBinding) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    try rawCheck(binding)
    guard lease.account === binding.lifetime else { throw RawFailure.wrongAccount }
    switch action {
    case .pending:
      return .pending(rawState.publications.keys.sorted().compactMap { group -> BackendArrivalW8Delete.PendingPublication? in
        guard let row = rawState.publications[group], !row.applied else { return nil }
        return .init(entries: row.pending.entries, intent: row.pending.intent, publicationReceipt: row.receipt)
      })
    case .notHere:
      return .marks(try rawState.marks.keys.sorted().compactMap { identity -> CloudNotHereItem? in
        guard let mark = rawState.marks[identity], let base = Self.rawBase(identity, in: rawState),
          let item = try Self.rawItem(base.entry) else { return nil }
        return .init(item: item, mark: mark.mark, at: mark.at)
      })
    case .binGroups:
      return .groups(try rawBinGroups(binding))
    case .delete(let items, let expected, let scope, let actor):
      return try rawDelete(items, expected, scope: scope, actor: actor, lease: lease, binding: binding)
    case .remove:
      // S14: a removal without the verified service generation/committedAt is refused; no clock fallback.
      throw BackendArrivalW8Delete.Failure.invalidHistory
    case .removeVerified(let entry, let intent, let generation, let committedAt):
      return try await rawRemoveVerified(entry, intent: intent, generation: generation, committedAt: committedAt,
        lease: lease, binding: binding)
    case .catalog(let entries):
      return try rawCatalog(entries, lease: lease, binding: binding)
    case .bringBack(let items, _):
      return try rawBringBack(items, lease: lease, binding: binding)
    case .putBack(let group):
      guard !rawState.publications.values.contains(where: { $0.pending.intent.group == group && !$0.applied }) else {
        throw RawFailure.pendingRecovery
      }
      // A raw removal is put back only from authenticated retained history (.restore). A group this
      // keeper does not hold is not its part of the press.
      guard rawState.removals.values.contains(where: { $0.intent.group == group }) else { return .items([]) }
      throw BackendArrivalW8Delete.Failure.invalidHistory
    case .restore(let entries, let latest, let group):
      return .entries(try await rawRestore(entries, latest: latest, group: group, lease: lease, binding: binding))
    case .purge(let items):
      try await rawPurge(items, lease: lease, binding: binding)
      return .done
    case .useVersion(let id, let version):
      try await rawUseVersion(id, version: version, lease: lease, binding: binding)
      return .done
    case .recordPublication(let pending, let receipt):
      try await rawRecordPublication(pending, receipt: receipt, lease: lease, binding: binding)
      return .done
    case .published(let pending, let receipt):
      try await rawPublished(pending, receipt: receipt, lease: lease, binding: binding)
      return .done
    }
  }

  func rawBinGroups(_ binding: BackendArrivalRawChatBinding) throws -> [CloudBinGroup] {
    let now = clock()
    var rows: [String: (CloudDeleteIntent, String, [CloudDeleteItem])] = [:]
    for identity in rawState.removals.keys.sorted() {
      guard let removal = rawState.removals[identity], try Self.rawRetainedUntil(removal.committedAt) > now,
        let base = Self.rawBase(identity, in: rawState), let item = try Self.rawItem(base.entry) else { continue }
      var row = rows[removal.intent.group] ?? (removal.intent, removal.macName, [])
      row.2.append(item)
      rows[removal.intent.group] = row
    }
    // Explicit presses not yet accepted by the service are already in the Bin on this Mac.
    for group in rawState.publications.keys.sorted() {
      guard let publication = rawState.publications[group], !publication.applied else { continue }
      let actor = publication.actor
      var row = rows[group] ?? (actor.intent(place: "arrival", scope: .everywhere), actor.macName, [])
      for entry in publication.expected { if let item = try Self.rawItem(entry) { row.2.append(item) } }
      rows[group] = row
    }
    return rows.keys.sorted().compactMap { group -> CloudBinGroup? in
      guard let row = rows[group], !row.2.isEmpty else { return nil }
      var seen = Set<String>()
      return CloudBinGroup(id: group, by: row.0.by, macName: row.1, session: row.0.session, agent: row.0.agent,
        at: row.0.at, items: row.2.filter { seen.insert(BackendCloudDeletePage.key($0)).inserted })
    }
  }

  /// An explicit press: intent and retained originals are durable before anything is removed.
  /// The local copy is removed only after the service accepts the publication (.published).
  func rawDelete(_ items: [CloudDeleteItem], _ expected: [ArrivalEntry], scope: CloudDeleteScope,
    actor: CloudDeleteActor, lease: BackendArrivalW8Delete.Lease,
    binding: BackendArrivalRawChatBinding) throws -> BackendArrivalW8Delete.OwnerAnswer {
    guard !expected.isEmpty, Set(items.map(BackendCloudDeletePage.key)).count == items.count else { throw RawFailure.changed }
    var wanted = Set<String>()
    for entry in expected {
      guard entry.removed == nil, let item = try Self.rawItem(entry) else { throw RawFailure.wrongOriginal }
      wanted.insert(BackendCloudDeletePage.key(item))
    }
    guard wanted == Set(items.map(BackendCloudDeletePage.key)) else { throw RawFailure.changed }
    if actor.by == .ai, actor.session?.isEmpty != false { throw BackendArrivalW8Delete.Failure.invalidAuthority }
    guard actor.mac.lowercased() == binding.custody.deviceId.lowercased() else { throw BackendArrivalW8Delete.Failure.invalidAuthority }
    let pending = try BackendArrivalB9KeeperTransactions.pending(entries: expected,
      intent: actor.intent(place: "arrival", scope: scope))
    let group = CloudBinGroup(id: actor.group, by: actor.by, macName: actor.macName, session: actor.session,
      agent: actor.agent, at: actor.at, items: items)
    try rawCommit(binding, lease: lease, requiring: expected) { next in
      if let existing = next.publications[actor.group] {
        // A replay of the same press is idempotent; anything else under this group is a conflict.
        guard existing.pending == pending, existing.expected == expected, existing.actor == actor else { throw RawFailure.changed }
        return
      }
      for entry in expected {
        let identity = Self.rawIdentity(entry)
        guard let key = next.heads[identity], key == Self.rawKey(entry), next.versions[key]?.value.entry == entry,
          next.removals[identity] == nil else { throw RawFailure.changed }
        if scope == .cloud {
          // Cloud only: the local raw copy stays and is never sent again by itself.
          next.marks[identity] = .init(place: entry.recordId, mark: .onlyOnThisMac, at: actor.at)
        }
      }
      next.publications[actor.group] = .init(pending: pending, expected: expected, actor: actor, receipt: nil, applied: false)
    }
    rawChanged(expected, binding: binding)
    return .group(group)
  }

  /// G09: the receipt must be the one the common journal durably accepted for this request.
  func rawRecordPublication(_ pending: BackendArrivalW8Delete.PendingPublication, receipt: ArrivalIndexPublished,
    lease: BackendArrivalW8Delete.Lease, binding: BackendArrivalRawChatBinding) async throws {
    _ = try BackendArrivalB9KeeperTransactions.acceptedAt(pending, receipt: receipt)
    guard let accepted = try await binding.publications.accepted(receipt.requestId), accepted == receipt else {
      throw RawFailure.invalidReceipt
    }
    try rawCommit(binding, lease: lease, requiring: []) { next in
      guard var row = next.publications[pending.intent.group], row.pending == pending else { throw RawFailure.changed }
      if let old = row.receipt {
        guard old == receipt else { throw RawFailure.invalidReceipt }
        return
      }
      guard !row.applied else { throw RawFailure.changed }
      row.receipt = receipt
      next.publications[pending.intent.group] = row
    }
  }

  /// S14/G09: retain the exact service generation and committedAt with the removal before the
  /// native removal, then acknowledge this owner id, then retire the publication row.
  func rawPublished(_ pending: BackendArrivalW8Delete.PendingPublication, receipt: ArrivalIndexPublished,
    lease: BackendArrivalW8Delete.Lease, binding: BackendArrivalRawChatBinding) async throws {
    try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: receipt)
    let at = try BackendArrivalB9KeeperTransactions.acceptedAt(pending, receipt: receipt)
    let group = pending.intent.group
    guard let row = rawState.publications[group], row.pending == pending else {
      // Replayed after it was fully applied and acknowledged: same group, same accepted generation.
      if rawState.removals.values.contains(where: { $0.intent.group == group && $0.generation == receipt.generation
        && $0.committedAt == at }) { return }
      throw RawFailure.changed
    }
    guard row.receipt == nil || row.receipt == receipt else { throw RawFailure.invalidReceipt }
    var work: RawWork?
    if !row.applied {
      let tombstones = Dictionary(pending.entries.map { (Self.rawIdentity($0), $0) }, uniquingKeysWith: { first, _ in first })
      try rawCommit(binding, lease: lease, requiring: []) { next in
        guard var current = next.publications[group], current.pending == pending, !current.applied else { throw RawFailure.changed }
        var removing: [ArrivalEntry] = [], originals: [RawAuthored] = []
        for expected in row.expected {
          let identity = Self.rawIdentity(expected), key = Self.rawKey(expected)
          guard let tombstone = tombstones[identity], let kept = next.versions[key]?.value else { throw RawFailure.missingOriginal }
          let intent = try BackendArrivalW8Delete.intent(tombstone)
          next.removals[identity] = .init(entry: tombstone, intent: intent, generation: receipt.generation,
            committedAt: at, originals: [key], macName: row.actor.macName)
          // A newer local edit made after the press is intervening work and stays.
          if intent.scope == .everywhere, next.heads[identity] == key { removing.append(expected); originals.append(kept) }
        }
        if !removing.isEmpty {
          let action = try BackendArrivalB9KeeperTransactions.actionIdentity(pending)
          let made = RawWork(id: "remove\n" + action,
            action: .remove, originals: originals, current: removing, intent: row.actor.intent(place: "arrival", scope: .everywhere),
            generation: receipt.generation, committedAt: at, group: group)
          next.recoveries[made.id] = .init(work: made, result: nil)
          work = made
        }
        current.receipt = receipt
        current.applied = true
        next.publications[group] = current
      }
    }
    if let work { _ = try await rawFinish(work, lease: lease, binding: binding) }
    try await rawAcknowledge(group, lease: lease, binding: binding)
    rawChanged(row.expected, binding: binding)
  }

  func rawAcknowledge(_ group: String, lease: BackendArrivalW8Delete.Lease,
    binding: BackendArrivalRawChatBinding) async throws {
    guard let row = rawState.publications[group], row.applied, let receipt = row.receipt else { return }
    // Pending entries and the accepted receipt are already fsynced in this owner's journal.
    try await binding.publications.acknowledge(receipt.requestId, Self.rawOwnerId)
    try rawCommit(binding, lease: lease, requiring: []) { next in
      guard next.publications[group]?.receipt == receipt else { return }
      next.publications[group] = nil
    }
  }

  /// A verified receive-side removal (S14). It never re-authors the remote person's action.
  func rawRemoveVerified(_ entry: ArrivalEntry, intent: CloudDeleteIntent, generation: ArrivalCounter, committedAt: Int64,
    lease: BackendArrivalW8Delete.Lease, binding: BackendArrivalRawChatBinding) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    guard committedAt > 0, generation.value > 0, entry.removed != nil, try Self.rawItem(entry) != nil,
      try BackendArrivalW8Delete.intent(entry) == intent else { throw BackendArrivalW8Delete.Failure.invalidHistory }
    _ = try Self.rawRetainedUntil(committedAt)
    let identity = Self.rawIdentity(entry)
    let workId = "receive\n" + Self.rawKey(entry)
    if let previous = rawState.removals[identity], previous.entry == entry,
      previous.generation == generation, previous.committedAt == committedAt {
      if let pending = rawState.recoveries[workId] { _ = try await rawFinish(pending.work, lease: lease, binding: binding) }
      return .receipt(BackendArrivalB9KeeperTransactions.receipt(entry))
    }
    var work: RawWork?
    try rawCommit(binding, lease: lease, requiring: [entry]) { next in
      if let previous = next.removals[identity], previous.intent.group != intent.group || previous.entry != entry {
        guard generation > previous.generation else { throw RawFailure.changed }
      }
      let headKey = next.heads[identity]
      let head = headKey.flatMap { next.versions[$0]?.value }
      // The Bin copy is the head this removal names; a newer local edit is not this removal's original.
      let removesHead = head.map { entry.parents.contains($0.entry.versionId) } ?? false
      next.removals[identity] = .init(entry: entry, intent: intent, generation: generation, committedAt: committedAt,
        originals: removesHead ? headKey.map { [$0] } ?? [] : [], macName: Self.rawAnotherDevice)
      guard let head, removesHead else { return }
      switch intent.scope {
      case .cloud:
        next.marks[identity] = .init(place: entry.recordId, mark: .onlyOnThisMac, at: intent.at)
      case .everywhere:
        let made = RawWork(id: workId, action: .remove, originals: [head], current: [head.entry], intent: intent,
          generation: generation, committedAt: committedAt, group: intent.group)
        next.recoveries[made.id] = .init(work: made, result: nil)
        work = made
      }
    }
    if let work { _ = try await rawFinish(work, lease: lease, binding: binding) }
    rawChanged([entry], binding: binding)
    return .receipt(BackendArrivalB9KeeperTransactions.receipt(entry))
  }

  /// Verified catalog entries are remembered; one whose original is already retained becomes current
  /// if it wins by ancestry. Others become current when retainOriginal binds their bytes.
  func rawCatalog(_ entries: [ArrivalEntry], lease: BackendArrivalW8Delete.Lease,
    binding: BackendArrivalRawChatBinding) throws -> BackendArrivalW8Delete.OwnerAnswer {
    for entry in entries {
      guard entry.removed == nil, try Self.rawItem(entry) != nil else { throw RawFailure.wrongOriginal }
    }
    try rawCommit(binding, lease: lease, requiring: entries) { next in
      for entry in entries {
        let identity = Self.rawIdentity(entry), key = Self.rawKey(entry)
        var wins = true
        if let known = next.catalog[identity], known != entry {
          wins = try Self.rawPreferred(entry, over: known, known: next.versions.values.map(\.value.entry))
        }
        if wins { next.catalog[identity] = entry }
        // A losing verified original whose bytes are retained is kept as a replaced version.
        if next.versions[key] != nil { try Self.rawAdopt(key, into: &next) }
      }
    }
    rawChanged(entries, binding: binding)
    return .done
  }

  /// Bring back clears only the local mark; the existing source/placement route does the rest.
  func rawBringBack(_ items: [CloudDeleteItem], lease: BackendArrivalW8Delete.Lease,
    binding: BackendArrivalRawChatBinding) throws -> BackendArrivalW8Delete.OwnerAnswer {
    let identities = try items.map { item -> String in
      guard let identity = Self.rawIdentity(ofItem: item) else { throw RawFailure.changed }
      return identity
    }
    let current = identities.compactMap { Self.rawBase($0, in: rawState)?.entry }
    var cleared: [CloudDeleteItem] = []
    try rawCommit(binding, lease: lease, requiring: current) { next in
      cleared = []
      for (item, identity) in zip(items, identities) {
        guard next.marks[identity] != nil else { throw RawFailure.changed }
        next.marks[identity] = nil
        cleared.append(item)
      }
    }
    rawChanged(current, binding: binding)
    return .items(cleared)
  }

  /// Put back from authenticated retained history, unioned with the fresh head. The native writer
  /// authors restoration revisions; never-local entries are fetched by it through G05.
  func rawRestore(_ entries: [ArrivalEntry], latest: [ArrivalEntry], group: String,
    lease: BackendArrivalW8Delete.Lease, binding: BackendArrivalRawChatBinding) async throws -> [ArrivalEntry] {
    guard !entries.isEmpty, Set(entries.map(Self.rawIdentity)).count == entries.count else { throw RawFailure.changed }
    let now = clock()
    let latestByIdentity = Dictionary(grouping: latest, by: Self.rawIdentity)
    var originals: [RawAuthored] = [], heads: [ArrivalEntry] = []
    for entry in entries {
      guard entry.removed == nil, try Self.rawItem(entry) != nil else { throw RawFailure.wrongOriginal }
      let identity = Self.rawIdentity(entry), current = latestByIdentity[identity] ?? []
      // A newer live item or another removal is intervening work; W8 already filtered it.
      guard current.allSatisfy({ $0.removed?.group == group }) else { throw RawFailure.changed }
      if let removal = rawState.removals[identity] {
        guard removal.intent.group == group else { throw RawFailure.changed }
        guard try Self.rawRetainedUntil(removal.committedAt) > now else { throw RawFailure.expired }
      }
      if let kept = rawState.versions[Self.rawKey(entry)]?.value { originals.append(kept) }
      heads += current
    }
    let id = "restore\n" + group + "\n" + CloudSyncBytes.hash(Data((entries.map(Self.rawKey).sorted()
      + heads.map(Self.rawKey).sorted()).joined(separator: "\n").utf8))
    let work = RawWork(id: id, action: .restore, originals: originals, current: entries, group: group, heads: heads)
    try rawCommit(binding, lease: lease, requiring: entries) { next in
      if next.recoveries[work.id] == nil { next.recoveries[work.id] = .init(work: work, result: nil) }
    }
    let result = try await rawFinish(work, lease: lease, binding: binding)
    rawChanged(entries, binding: binding)
    return result.authored.map(\.entry)
  }

  /// "Remove now", the person's alone. Retirement is journaled before shared references are released.
  func rawPurge(_ items: [CloudDeleteItem], lease: BackendArrivalW8Delete.Lease,
    binding: BackendArrivalRawChatBinding) async throws {
    let identities = try items.map { item -> String in
      guard let identity = Self.rawIdentity(ofItem: item) else { throw RawFailure.changed }
      return identity
    }
    try rawCommit(binding, lease: lease, requiring: []) { next in
      for identity in identities {
        guard next.removals[identity] != nil else { throw RawFailure.changed }
        guard !next.publications.values.contains(where: { row in row.expected.contains { Self.rawIdentity($0) == identity } }) else {
          throw RawFailure.pendingRecovery
        }
        next.removals[identity] = nil
        // A purged chat's old catalog entry must never re-adopt it from a replayed capture.
        if next.heads[identity] == nil { next.catalog[identity] = nil }
      }
      let referenced = Self.rawReferenced(next)
      // Only identities with no local current copy lose their history; a Cloud-only removal keeps
      // this Mac's own copy and its versions.
      for (key, version) in next.versions {
        let identity = Self.rawIdentity(version.value.entry)
        guard identities.contains(identity), next.heads[identity] == nil, !referenced.contains(key) else { continue }
        next.retiring[key] = version.value
        next.versions[key] = nil
      }
    }
    try await rawReleaseRetiring(lease: lease, binding: binding)
  }

  func rawUseVersion(_ id: String, version: String, lease: BackendArrivalW8Delete.Lease,
    binding: BackendArrivalRawChatBinding) async throws {
    guard let identity = Self.rawIdentity(ofItem: id), let headKey = rawState.heads[identity],
      let head = rawState.versions[headKey]?.value else { throw RawFailure.changed }
    let key = identity + "\n" + version
    guard key != headKey, let chosen = rawState.versions[key], let replacedAt = chosen.replacedAt,
      rawState.marks[identity] == nil, rawState.removals[identity] == nil else { throw RawFailure.changed }
    guard try Self.rawRetainedUntil(replacedAt) > clock() else { throw RawFailure.expired }
    let work = RawWork(id: "use\n" + headKey + "\n" + key, action: .useVersion, originals: [chosen.value], current: [head.entry])
    try rawCommit(binding, lease: lease, requiring: [head.entry]) { next in
      guard next.heads[identity] == headKey, next.marks[identity] == nil else { throw RawFailure.changed }
      if next.recoveries[work.id] == nil { next.recoveries[work.id] = .init(work: work, result: nil) }
    }
    _ = try await rawFinish(work, lease: lease, binding: binding)
    rawChanged([head.entry], binding: binding)
  }

  /// Runs one journaled native effect. The writer's work id is its idempotency key; replay returns
  /// the same authored data. Authored originals are re-measured and registered before commit.
  func rawFinish(_ work: RawWork, lease: BackendArrivalW8Delete.Lease,
    binding: BackendArrivalRawChatBinding) async throws -> RawResult {
    guard let journaled = rawState.recoveries[work.id], journaled.work == work else { throw RawFailure.changed }
    let result = try await binding.custody.perform(work, binding.authority(lease))
    guard result.workId == work.id, !result.writerReceipt.isEmpty else { throw RawFailure.changed }
    try Self.rawValidate(work, result)
    for value in result.authored {
      try await rawVerify(value, binding: binding)
      try await binding.content.authored(value.entry, value.original)
    }
    try rawCommit(binding, lease: lease, requiring: work.current + result.authored.map(\.entry)) { next in
      guard let pending = next.recoveries[work.id], pending.work == work else { throw RawFailure.changed }
      try Self.rawApply(work, result, to: &next)
      next.recoveries[work.id] = nil
    }
    return result
  }

  static func rawValidate(_ work: RawWork, _ result: RawResult) throws {
    switch work.action {
    case .remove:
      guard result.authored.isEmpty else { throw RawFailure.changed }
    case .restore:
      guard work.group != nil, Set(result.authored.map { rawIdentity($0.entry) }) == Set(work.current.map(rawIdentity)),
        result.authored.count == work.current.count else { throw RawFailure.changed }
      let tombstones = Dictionary(grouping: work.heads, by: rawIdentity)
      for value in result.authored {
        try rawRequire(value.entry)
        // The restoration descends from every fresh head tombstone of its identity (union, not replace).
        guard (tombstones[rawIdentity(value.entry)] ?? []).allSatisfy({ value.entry.parents.contains($0.versionId) }),
          let restored = work.current.first(where: { rawIdentity($0) == rawIdentity(value.entry) }),
          value.entry.rawSha256 == restored.rawSha256, value.entry.rawBytes == restored.rawBytes,
          value.entry.versionId != restored.versionId else { throw RawFailure.wrongOriginal }
      }
    case .useVersion:
      guard let chosen = work.originals.first, let head = work.current.first, work.originals.count == 1,
        work.current.count == 1, result.authored.count == 1, let made = result.authored.first else { throw RawFailure.changed }
      try rawRequire(made.entry)
      guard rawIdentity(made.entry) == rawIdentity(head), made.entry.parents.contains(head.versionId),
        made.entry.versionId != chosen.entry.versionId, made.entry.versionId != head.versionId,
        made.entry.rawSha256 == chosen.entry.rawSha256, made.entry.rawBytes == chosen.entry.rawBytes else {
        throw RawFailure.wrongOriginal
      }
    }
  }

  static func rawApply(_ work: RawWork, _ result: RawResult, to state: inout BackendArrivalRawChatState) throws {
    switch work.action {
    case .remove:
      for entry in work.current where state.heads[rawIdentity(entry)] == rawKey(entry) {
        // The original stays retained by its removal until the Bin period ends or Remove now; its
        // retention clock is the service's acceptance time, never this Mac's.
        guard let committedAt = work.committedAt else { throw RawFailure.unverifiedRemoval }
        state.heads[rawIdentity(entry)] = nil
        state.marks[rawIdentity(entry)] = nil
        state.versions[rawKey(entry)]?.replacedAt = committedAt
      }
    case .restore:
      for value in result.authored {
        let identity = rawIdentity(value.entry), key = rawKey(value.entry)
        if let old = state.versions[key] { guard old.value == value else { throw RawFailure.wrongOriginal } }
        if let removal = state.removals[identity] {
          for kept in removal.originals { state.versions[kept]?.replacedAt = value.entry.modifiedAt }
        }
        if let previous = state.heads[identity], previous != key { state.versions[previous]?.replacedAt = value.entry.modifiedAt }
        state.versions[key] = .init(value: value)
        state.heads[identity] = key
        state.removals[identity] = nil
        state.marks[identity] = nil
        state.catalog[identity] = value.entry
      }
    case .useVersion:
      guard let head = work.current.first, let made = result.authored.first else { throw RawFailure.changed }
      let identity = rawIdentity(head), key = rawKey(made.entry)
      guard state.heads[identity] == rawKey(head), state.marks[identity] == nil else { throw RawFailure.changed }
      if let old = state.versions[key] { guard old.value == made else { throw RawFailure.wrongOriginal } }
      state.versions[key] = .init(value: made)
      state.versions[rawKey(head)]?.replacedAt = made.entry.modifiedAt
      state.heads[identity] = key
      state.catalog[identity] = made.entry
    }
  }

  func rawReleaseRetiring(lease: BackendArrivalW8Delete.Lease, binding: BackendArrivalRawChatBinding) async throws {
    let values = rawState.retiring.keys.sorted().compactMap { rawState.retiring[$0] }
    guard !values.isEmpty else { return }
    try await binding.custody.release(values, binding.authority(lease))
    try rawCommit(binding, lease: lease, requiring: []) { next in
      for value in values { next.retiring[Self.rawKey(value.entry)] = nil }
    }
  }

  /// Bin removals end 30 days after service acceptance; replaced versions 30 days after the authored
  /// replacement. Current heads never age out. Expired material is retired, then released.
  func rawExpire(lease: BackendArrivalW8Delete.Lease, binding: BackendArrivalRawChatBinding) async throws {
    let now = clock()
    try rawCommit(binding, lease: lease, requiring: []) { next in
      for (identity, removal) in next.removals {
        guard try Self.rawRetainedUntil(removal.committedAt) <= now else { continue }
        next.removals[identity] = nil
        if next.heads[identity] == nil { next.catalog[identity] = nil }
      }
      let referenced = Self.rawReferenced(next)
      for (key, version) in next.versions where !referenced.contains(key) {
        guard let replaced = version.replacedAt, try Self.rawRetainedUntil(max(replaced, 1)) <= now else { continue }
        next.retiring[key] = version.value
        next.versions[key] = nil
      }
    }
    try await rawReleaseRetiring(lease: lease, binding: binding)
  }

  /// Fresh-process recovery: release journaled retirements, replay journaled native effects by their
  /// idempotency ids, acknowledge applied publications, then expire only what is past retention.
  func rawRecover(_ binding: BackendArrivalRawChatBinding) async throws {
    let lease = binding.lease
    try await rawReleaseRetiring(lease: lease, binding: binding)
    for id in rawState.recoveries.keys.sorted() {
      guard let recovery = rawState.recoveries[id] else { continue }
      _ = try await rawFinish(recovery.work, lease: lease, binding: binding)
    }
    for group in rawState.publications.keys.sorted() where rawState.publications[group]?.applied == true {
      try await rawAcknowledge(group, lease: lease, binding: binding)
    }
    try await rawExpire(lease: lease, binding: binding)
  }

  /// Person-only rows: current chats, their replaced versions and Bin copies. allowBin=false is
  /// refused before any binding, journal, content or history access.
  func rawRows(_ binding: BackendArrivalRawChatBinding, allowBin: Bool) throws -> [BackendCloudContents.Item] {
    guard allowBin else { throw BackendArrivalW8Delete.Failure.manualOnly }
    try rawCheck(binding)
    let now = clock()
    var rows: [BackendCloudContents.Item] = []
    for identity in Set(rawState.heads.keys).union(rawState.removals.keys).sorted() {
      guard let base = Self.rawBase(identity, in: rawState), let deleteItem = try Self.rawItem(base.entry) else { continue }
      let removal = rawState.removals[identity]
      if let removal, try Self.rawRetainedUntil(removal.committedAt) <= now { continue }
      let device = base.entry.originDeviceId.lowercased() == binding.custody.deviceId.lowercased()
        ? BackendCloudContentsWords.thisMac : Self.rawAnotherDevice
      var item = BackendCloudContents.Item(id: deleteItem.id, kind: .sessions, name: deleteItem.name, place: nil,
        changedBy: device, changedAt: base.entry.modifiedAt, presence: [], onDevices: [], history: [],
        bytes: base.original.rawBytes, entries: nil, note: nil, isText: false)
      item.deleteItems = [deleteItem]
      item.canOpen = true
      item.canRemove = removal == nil
      item.canPutBack = removal != nil
      if let removal { item.state = .inBin(removedAt: removal.committedAt) }
      let current = rawState.heads[identity]
      item.versions = try rawState.versions.compactMap { key, version -> BackendCloudContents.Version? in
        guard key != current, removal?.originals.contains(key) != true, Self.rawIdentity(version.value.entry) == identity,
          let replaced = version.replacedAt else { return nil }
        let until = try Self.rawRetainedUntil(max(replaced, 1))
        guard until > now else { return nil }
        let entry = version.value.entry
        var row = BackendCloudContents.Version(id: entry.versionId, at: entry.modifiedAt,
          device: entry.originDeviceId.lowercased() == binding.custody.deviceId.lowercased()
            ? BackendCloudContentsWords.thisMac : Self.rawAnotherDevice,
          bytes: version.value.original.rawBytes, keptUntil: until)
        row.canUse = removal == nil && rawState.marks[identity] == nil
        return row
      }.sorted { $0.at != $1.at ? $0.at > $1.at : $0.id < $1.id }
      rows.append(item)
    }
    return rows
  }

  /// Person-only open of a current, replaced or Bin original, read by bounded ranges and re-hashed.
  func rawOpen(_ id: String, version: String?, binding: BackendArrivalRawChatBinding, allowBin: Bool) async throws -> Data? {
    guard allowBin else { throw BackendArrivalW8Delete.Failure.manualOnly }
    try rawCheck(binding)
    guard let identity = Self.rawIdentity(ofItem: id) else { return nil }
    let key = version.map { identity + "\n" + $0 } ?? rawState.heads[identity] ?? rawState.removals[identity]?.originals.last
    guard let key, let value = rawState.versions[key]?.value else { return nil }
    var data = Data(), hash = SHA256()
    while Int64(data.count) < value.original.rawBytes {
      try rawCheck(binding)
      let count = Int(min(Int64(BackendArrivalChatPaths.bufferBytes), value.original.rawBytes - Int64(data.count)))
      let bytes = try await binding.content.read(value.original, Int64(data.count), count)
      guard bytes.count == count else { throw RawFailure.wrongOriginal }
      hash.update(data: bytes)
      data.append(bytes)
    }
    guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == value.entry.rawSha256 else {
      throw RawFailure.wrongOriginal
    }
    try rawCheck(binding)
    return data
  }
}
