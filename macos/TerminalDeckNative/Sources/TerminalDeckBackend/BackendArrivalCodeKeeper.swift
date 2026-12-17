import CryptoKit
import Foundation
import TerminalDeckNativeCore

public protocol BackendArrivalCodeKeeping: BackendArrivalW8DeleteWriter, BackendArrivalW8DeleteRouting {
  func retainOriginal(_ entry: ArrivalEntry,
    material: ArrivalPinnedRangeStage.Original) async throws
  func manualAccess() async throws -> BackendArrivalComposition.ManualAccess
}

/// An adapter retained by CodeBackupActions, using that graph's ledger, version keeper and true
/// repository writer. Construction is internal: a native resolver cannot invent another graph.
public actor BackendArrivalCodeKeeper: BackendArrivalCodeKeeping {
  public enum Failure: Error, Equatable, Sendable {
    case unavailable, changed, missingOriginal, incompleteMembers, invalidOriginal, invalidReceipt
  }

  public struct MemberOriginal: Codable, Equatable, Sendable {
    public let entryId: String
    public let versionId: String
    public let original: ArrivalPinnedRangeStage.Original
    public let path: PortablePath?
    public let parents: [String]
    public let deviceId: String
    public let modifiedNanoseconds: Int64
    public init(entryId: String, versionId: String, original: ArrivalPinnedRangeStage.Original,
      path: PortablePath?, parents: [String], deviceId: String, modifiedNanoseconds: Int64) {
      self.entryId = entryId
      self.versionId = versionId
      self.original = original
      self.path = path
      self.parents = parents
      self.deviceId = deviceId
      self.modifiedNanoseconds = modifiedNanoseconds
    }
  }

  /// These ports are supplied by the SAME account content/stage owners. The injected form is
  /// also useful for scratch adapters; none of its test suppliers becomes a production fallback.
  struct Content: Sendable {
    let bind: @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void
    let read: @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data
    let members: @Sendable (ArrivalEntry) async throws -> [MemberOriginal]
    let register: @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void
    let begin: @Sendable (ArrivalPinnedRangeStage.Original) async throws -> String
    let accept: @Sendable (String, Int64, Data) async throws -> Void
    let finish: @Sendable (String) async throws -> ArrivalPinnedRangeStage.Original
    let readStage: @Sendable (String, Int64, Int) async throws -> Data
    let retainStage: @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original, String) async throws -> Void
    let abandon: @Sendable (String) async throws -> Void

    init(content: BackendArrivalOriginalContent, stage: ArrivalPinnedRangeStage,
      members: @escaping @Sendable (ArrivalEntry) async throws -> [MemberOriginal]) {
      bind = { entry, original in
        let pinned = try await content.retain(entry: entry) { offset, maximum in
          try await content.read(original, offset: offset, maximumBytes: maximum)
        }
        guard pinned == original else { throw Failure.invalidOriginal }
      }
      read = { try await content.read($0, offset: $1, maximumBytes: $2) }
      self.members = members
      register = { try await content.registerAuthored(entry: $0, original: $1) }
      begin = { try await stage.begin($0) }
      accept = { try await stage.accept(stageId: $0, offset: $1, bytes: $2) }
      finish = { try await stage.finish(stageId: $0) }
      readStage = { try await stage.read(stageId: $0, offset: $1, maximumBytes: $2) }
      retainStage = { entry, original, id in
        let retained = try await content.retain(entry: entry) { offset, maximum in
          try await stage.read(stageId: id, offset: offset, maximumBytes: maximum)
        }
        guard retained == original else { throw Failure.invalidOriginal }
      }
      abandon = { try await stage.abandon(stageId: $0) }
    }

    init(bind: @escaping @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void,
      read: @escaping @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data,
      members: @escaping @Sendable (ArrivalEntry) async throws -> [MemberOriginal],
      register: @escaping @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void,
      begin: @escaping @Sendable (ArrivalPinnedRangeStage.Original) async throws -> String,
      accept: @escaping @Sendable (String, Int64, Data) async throws -> Void,
      finish: @escaping @Sendable (String) async throws -> ArrivalPinnedRangeStage.Original,
      readStage: @escaping @Sendable (String, Int64, Int) async throws -> Data,
      retainStage: @escaping @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original, String) async throws -> Void,
      abandon: @escaping @Sendable (String) async throws -> Void) {
      self.bind = bind
      self.read = read
      self.members = members
      self.register = register
      self.begin = begin
      self.accept = accept
      self.finish = finish
      self.readStage = readStage
      self.retainStage = retainStage
      self.abandon = abandon
    }
  }

  struct Authored: Sendable {
    let entry: ArrivalEntry
    let material: ArrivalPinnedRangeStage.Original
    let members: [MemberOriginal]
  }

  /// A reservation from the actual multi-root/session writer, held over staged async work.
  /// withCommit acquires that writer's final exclusion; it must not itself acquire the W8 lease.
  struct Reservation: Sendable {
    let withCommit: @Sendable (() throws -> Void) throws -> Void
    let check: @Sendable ([ArrivalEntry]) throws -> Void
    let remove: @Sendable (ArrivalEntry, ArrivalEntry) throws -> Void
    let verifyRemoved: @Sendable (ArrivalEntry, ArrivalEntry) throws -> Void
    let prepare: @Sendable ([ArrivalEntry], [ArrivalEntry], String) async throws -> [Authored]
    let restage: @Sendable ([Authored], String) async throws -> Void
    let apply: @Sendable ([ArrivalEntry]) throws -> Void
    let verifyApplied: @Sendable ([ArrivalEntry]) throws -> Void
    let release: @Sendable () async -> Void
  }

  struct WriterLoan: Sendable {
    let account: CloudArrivalWriteLifetime
    let reservation: Reservation
  }
  @TaskLocal static var writerLoan: WriterLoan?

  /// The real Code writer binds its already-acquired reservation around capture/restore.
  /// Invoking withCommit/check still proves acquisition; TaskLocal presence grants nothing.
  static func withWriterReservation<T: Sendable>(_ reservation: Reservation, account: CloudArrivalWriteLifetime,
    operation: @escaping @Sendable () async throws -> T) async rethrows -> T {
    try await $writerLoan.withValue(.init(account: account, reservation: reservation), operation: operation)
  }

  struct Ports: Sendable {
    let current: @Sendable () async throws -> Bool
    let checkCommit: @Sendable () throws -> Void
    let caller: @Sendable () throws -> BackendArrivalB10Scope
    let checkCaller: @Sendable (BackendArrivalB10Scope) throws -> Void
    let choice: @Sendable (ArrivalEntry) throws -> Bool
    let reserve: @Sendable ([ArrivalEntry], BackendArrivalW8Delete.Lease) async throws -> Reservation
    let fresh: @Sendable () async throws -> ArrivalVerifiedIndex
    let publish: @Sendable ([ArrivalEntry]) async throws -> ArrivalIndexPublished
    let accepted: @Sendable (String) async throws -> ArrivalIndexPublished?
    let verifiedPublication: @Sendable (ArrivalIndexPublished) async throws -> ArrivalVerifiedIndex
    let acknowledge: @Sendable (String, String) async throws -> Void
    let name: @Sendable (String) async throws -> String
    let now: @Sendable () -> Int64

    init(current: @escaping @Sendable () async throws -> Bool,
      checkCommit: @escaping @Sendable () throws -> Void,
      caller: @escaping @Sendable () throws -> BackendArrivalB10Scope,
      checkCaller: @escaping @Sendable (BackendArrivalB10Scope) throws -> Void,
      choice: @escaping @Sendable (ArrivalEntry) throws -> Bool,
      reserve: @escaping @Sendable ([ArrivalEntry], BackendArrivalW8Delete.Lease) async throws -> Reservation,
      fresh: @escaping @Sendable () async throws -> ArrivalVerifiedIndex,
      publish: @escaping @Sendable ([ArrivalEntry]) async throws -> ArrivalIndexPublished,
      verifiedPublication: @escaping @Sendable (ArrivalIndexPublished) async throws -> ArrivalVerifiedIndex,
      publisher: BackendArrivalCatalogPublisher,
      name: @escaping @Sendable (String) async throws -> String,
      now: @escaping @Sendable () -> Int64 = { CloudSyncBytes.now() }) {
      self.current = current
      self.checkCommit = checkCommit
      self.caller = caller
      self.checkCaller = checkCaller
      self.choice = choice
      self.reserve = reserve
      self.fresh = fresh
      self.publish = publish
      self.verifiedPublication = verifiedPublication
      accepted = { try await publisher.acceptedPublication(requestId: $0) }
      acknowledge = { try await publisher.acknowledgePublication(requestId: $0, ownerId: $1) }
      self.name = name
      self.now = now
    }

    init(current: @escaping @Sendable () async throws -> Bool,
      checkCommit: @escaping @Sendable () throws -> Void,
      caller: @escaping @Sendable () throws -> BackendArrivalB10Scope,
      checkCaller: @escaping @Sendable (BackendArrivalB10Scope) throws -> Void,
      choice: @escaping @Sendable (ArrivalEntry) throws -> Bool,
      reserve: @escaping @Sendable ([ArrivalEntry], BackendArrivalW8Delete.Lease) async throws -> Reservation,
      fresh: @escaping @Sendable () async throws -> ArrivalVerifiedIndex,
      publish: @escaping @Sendable ([ArrivalEntry]) async throws -> ArrivalIndexPublished,
      accepted: @escaping @Sendable (String) async throws -> ArrivalIndexPublished?,
      verifiedPublication: @escaping @Sendable (ArrivalIndexPublished) async throws -> ArrivalVerifiedIndex,
      acknowledge: @escaping @Sendable (String, String) async throws -> Void,
      name: @escaping @Sendable (String) async throws -> String,
      now: @escaping @Sendable () -> Int64) {
      self.current = current
      self.checkCommit = checkCommit
      self.caller = caller
      self.checkCaller = checkCaller
      self.choice = choice
      self.reserve = reserve
      self.fresh = fresh
      self.publish = publish
      self.accepted = accepted
      self.verifiedPublication = verifiedPublication
      self.acknowledge = acknowledge
      self.name = name
      self.now = now
    }
  }

  private let subject: String
  private let deviceId: String
  private let epoch: Int
  private let account: CloudArrivalWriteLifetime
  private let active = CloudArrivalWriteLifetime()
  private let retained: BackendArrivalB2CodeOwners.Retained
  private let custody: BackendArrivalCodeCustody
  private let unlock: any ArrivalUnlockPort
  private let content: Content
  private let ports: Ports
  private var stopped = false
  private var mutating = false
  private var stages: Set<String> = []
  private var stageFailures: [String: any Error] = [:]
  private struct Work: Sendable {
    let cancel: @Sendable () -> Void
    let drain: @Sendable () async -> Void
  }
  private var work: [UUID: Work] = [:]

  /// Called once by the retained Code graph after account activation. A resolver is inert.
  static func attach(_ context: BackendArrivalComposition.AttachmentContext,
    retained: BackendArrivalB2CodeOwners.Retained?, keeper: sending BackendCloudVersionKeeper?,
    unlock: any ArrivalUnlockPort, ports: Ports,
    members: @escaping @Sendable (ArrivalEntry) async throws -> [MemberOriginal]) async throws -> BackendArrivalCodeKeeper? {
    guard context.capabilities.enabled, context.capabilities.storageEntitled,
      Set([CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat]).isSubset(of: Set(context.capabilities.formats)) else { return nil }
    try await context.check()
    guard let retained, let keeper else { throw Failure.unavailable }
    let content = try await context.engine.arrivalContent()
    let stage = try await context.engine.arrivalReceiveStage()
    try await context.check()
    return try .init(subject: context.subject, deviceId: context.device.deviceId,
      epoch: context.capabilities.unlock.epoch, account: context.lifetime, retained: retained,
      keeper: keeper, unlock: unlock, content: .init(content: content, stage: stage, members: members), ports: ports)
  }

  init(subject: String, deviceId: String, epoch: Int, account: CloudArrivalWriteLifetime,
    retained: BackendArrivalB2CodeOwners.Retained, keeper: BackendCloudVersionKeeper,
    unlock: any ArrivalUnlockPort, content: Content, ports: Ports) throws {
    try CloudArrivalWire.uuid(subject)
    try CloudArrivalWire.uuid(deviceId)
    guard epoch > 0, retained.ledger.folder != nil else { throw Failure.unavailable }
    self.subject = subject
    self.deviceId = deviceId
    self.epoch = epoch
    self.account = account
    self.retained = retained
    self.unlock = unlock
    self.content = content
    self.ports = ports
    custody = try account.withMutation { try BackendArrivalCodeCustody(keeper: keeper, subject: subject) }
  }

  public nonisolated var lease: BackendArrivalW8Delete.Lease { .init(account: account, attachment: active) }

  private func check() async throws {
    try lease.check()
    guard !stopped, try await ports.current() else { throw Failure.unavailable }
    try lease.check()
  }

  private func keys() async throws -> BackendArrivalCodeCustody.Keys {
    try await check()
    var roots: [Int: Data] = [:]
    for number in try custody.epochs().union([epoch]).sorted() {
      roots[number] = try await unlock.rootKey(storageClass: .secrets, keyEpoch: number)
      try await check()
    }
    return .init(currentEpoch: epoch, roots: roots)
  }

  private func owned<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await check()
    guard !mutating else { throw ArrivalReceiveFailure.ownerBusy }
    mutating = true
    let id = UUID(), task = Task { try await operation() }
    work[id] = .init(cancel: { task.cancel() }, drain: { _ = await task.result })
    defer { work[id] = nil; mutating = false }
    return try await withTaskCancellationHandler {
      let result = try await task.value
      try await check()
      return result
    } onCancel: { task.cancel() }
  }

  public func stop() async {
    stopped = true
    active.invalidate()
    let pending = Array(work.values)
    for item in pending { item.cancel() }
    for item in pending { await item.drain() }
    // The shared G06 stage is not drained globally: only this adapter's handles belong to it.
    // Failed abandon remains tracked and is retried by a subsequent stop/drain call.
    for id in Array(stages) {
      do { try await content.abandon(id); stages.remove(id); stageFailures[id] = nil }
      catch { stageFailures[id] = error }
    }
  }

  public func drain() async throws {
    await stop()
    for id in Array(stages) { try await content.abandon(id); stages.remove(id); stageFailures[id] = nil }
    guard stages.isEmpty else { throw Failure.unavailable }
  }

  public func drainFailures() -> Int { stageFailures.count }

  private func commit(_ reservation: Reservation, lease: BackendArrivalW8Delete.Lease,
    entries: [ArrivalEntry], operation: () throws -> Void) throws {
    guard lease.account === account else { throw ArrivalFailure.identityMismatch }
    try reservation.withCommit {
      try lease.withMutation {
        guard !stopped else { throw CancellationError() }
        try ports.checkCommit()
        try lease.require(entries)
        try reservation.check(entries)
        for entry in entries where try !ports.choice(entry) { throw ArrivalReceiveFailure.ownerBusy }
        try operation()
      }
    }
  }

  private func reserve(_ entries: [ArrivalEntry], _ lease: BackendArrivalW8Delete.Lease) async throws -> Reservation {
    guard let loan = Self.writerLoan else { return try await ports.reserve(entries, lease) }
    guard loan.account === account, lease.account === account else { throw ArrivalFailure.identityMismatch }
    let value = loan.reservation
    return .init(withCommit: value.withCommit, check: value.check, remove: value.remove,
      verifyRemoved: value.verifyRemoved, prepare: value.prepare, restage: value.restage,
      apply: value.apply, verifyApplied: value.verifyApplied, release: {})
  }

  private func validate(_ entry: ArrivalEntry) throws {
    try entry.validate()
    guard entry.kind == "code", entry.storageClass == .secrets,
      entry.payloadType == BackendArrivalW2Code.payloadType, entry.projectId != nil, entry.rootId != nil,
      entry.path?.anchor == .project else { throw Failure.invalidOriginal }
    if entry.removed == nil {
      guard let repo = entry.payload.raw["repoId"].string,
        BackendArrivalW2Code.recordId(repoId: repo) == entry.recordId else { throw Failure.invalidOriginal }
    }
  }

  private func verify(_ original: ArrivalPinnedRangeStage.Original,
    expectedBytes: Int64, expectedHash: String) async throws {
    guard !original.sourceId.isEmpty, !original.originalId.isEmpty, original.rawBytes == expectedBytes,
      original.rawSha256 == expectedHash, original.storageClass == .secrets, original.keyEpoch > 0 else {
      throw Failure.invalidOriginal
    }
    var offset: Int64 = 0, digest = SHA256()
    while offset < expectedBytes {
      try await check()
      let maximum = Int(min(Int64(CloudArrivalBundle.readBufferBytes), expectedBytes - offset))
      let bytes = try await content.read(original, offset, maximum)
      guard !bytes.isEmpty, bytes.count <= maximum else { throw Failure.invalidOriginal }
      digest.update(data: bytes)
      offset += Int64(bytes.count)
    }
    guard try await content.read(original, expectedBytes, 1).isEmpty,
      digest.finalize().map({ String(format: "%02x", $0) }).joined() == expectedHash else {
      throw ArrivalReceiveFailure.ownerVerification
    }
  }

  private func manifest(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) async throws -> ArrivalGitCaptureResult {
    try validate(entry)
    guard entry.removed == nil, original.keyEpoch == entry.keyEpoch else { throw Failure.invalidOriginal }
    try await content.bind(entry, original)
    try await verify(original, expectedBytes: entry.rawBytes.value, expectedHash: entry.rawSha256)
    // Only the typed reconstruction manifest is decoded here. Packs, LFS and working-file bytes
    // remain bounded reads from their own immutable originals.
    let bytes = try await metadata(original)
    let result = try JSONDecoder().decode(ArrivalGitCaptureResult.self, from: bytes)
    _ = try BackendArrivalW2Code.manifest(result)
    guard result.facts.repoId == entry.payload.raw["repoId"].string,
      result.facts.snapshotId == entry.versionId, result.facts.parents == entry.parents,
      result.facts.projectId == entry.projectId, result.facts.rootId == entry.rootId,
      result.facts.path == entry.path, result.facts.sourceStable else { throw Failure.invalidOriginal }
    return result
  }

  private func metadata(_ original: ArrivalPinnedRangeStage.Original) async throws -> Data {
    var bytes = Data(), offset: Int64 = 0
    while offset < original.rawBytes {
      let part = try await content.read(original, offset, CloudArrivalBundle.readBufferBytes)
      guard !part.isEmpty, part.count <= CloudArrivalBundle.readBufferBytes,
        Int64(part.count) <= original.rawBytes - offset else { throw Failure.invalidOriginal }
      bytes.append(part)
      offset += Int64(part.count)
    }
    return bytes
  }

  private func verifyMembers(_ members: [MemberOriginal], capture: ArrivalGitCaptureResult) async throws {
    let expected = Set(capture.files.map { $0.entryId + "\n" + $0.versionId })
    guard members.count == expected.count, Set(members.map { $0.entryId + "\n" + $0.versionId }) == expected else {
      throw Failure.incompleteMembers
    }
    for file in capture.files {
      guard let member = members.first(where: { $0.entryId == file.entryId && $0.versionId == file.versionId }),
        member.original.storageClass == file.storageClass else { throw Failure.incompleteMembers }
      try CloudArrivalWire.uuid(member.versionId)
      try CloudArrivalWire.uuid(member.deviceId)
      for parent in member.parents { try CloudArrivalWire.uuid(parent) }
      try member.path?.validate()
      if file.role == .workingFile {
        let facts = capture.facts.worktrees.flatMap(\.files).filter { $0.recordId == file.entryId }
        guard facts.count == 1, let fact = facts.first, fact.path == member.path,
          fact.sha256 == member.original.rawSha256, fact.bytes == member.original.rawBytes else {
          throw Failure.incompleteMembers
        }
      } else if member.path != nil { throw Failure.incompleteMembers }
      try await verify(member.original, expectedBytes: file.bytes.value, expectedHash: file.sha256)
    }
  }

  public func retainOriginal(_ entry: ArrivalEntry, material: ArrivalPinnedRangeStage.Original) async throws {
    try await owned { try await self.retain(entry, original: material) }
  }

  private func retain(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) async throws {
    let capture = try await manifest(entry, original: original)
    let members = try await content.members(entry)
    try await verifyMembers(members, capture: capture)
    let keys = try await keys()
    let reservation = try await reserve([entry], lease)
    do {
      try commit(reservation, lease: lease, entries: [entry]) {
        try custody.database.transaction {
          let material = try custody.retain(entry, original: original, members: members, keys: keys)
          try custody.pin(material, action: "original:" + entry.versionId)
        }
      }
      await reservation.release()
    } catch { await reservation.release(); throw error }
  }

  /// Receive adapters can stage a never-local historical original without another cache. No
  /// finish receipt is treated as owner admission until retainOriginal verifies its entire closure.
  public func receiveOriginal(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original,
    read: @escaping @Sendable (Int64, Int) async throws -> Data) async throws {
    try await owned {
      try await self.receive(entry, original: original, read: read)
    }
  }

  private func receive(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original,
    read: @escaping @Sendable (Int64, Int) async throws -> Data) async throws {
    try validate(entry)
    let id = try await content.begin(original)
    stages.insert(id)
    do {
      var offset: Int64 = 0
      while offset < original.rawBytes {
        try await check()
        let maximum = Int(min(Int64(CloudArrivalBundle.readBufferBytes), original.rawBytes - offset))
        let bytes = try await read(offset, maximum)
        guard !bytes.isEmpty, bytes.count <= maximum else { throw Failure.invalidOriginal }
        try await content.accept(id, offset, bytes)
        offset += Int64(bytes.count)
      }
      guard try await content.finish(id) == original else { throw Failure.invalidOriginal }
      try await content.retainStage(entry, original, id)
      try await retain(entry, original: original)
      try await content.abandon(id)
      stages.remove(id)
    } catch {
      // The receive failure is the answer. A failed abandon stays tracked (counted by
      // drainFailures and retried by stop/drain) instead of replacing that failure.
      do { try await content.abandon(id); stages.remove(id); stageFailures[id] = nil }
      catch let abandonFailure { stageFailures[id] = abandonFailure }
      throw error
    }
  }

  public func arrivalW8Item(_ entry: ArrivalEntry) async throws -> CloudDeleteItem? {
    guard entry.kind == "code" else { return nil }
    try validate(entry)
    try await check()
    // Routing uses current verified identity only, never a Bin/manual lookup.
    return item(entry)
  }

  private func item(_ entry: ArrivalEntry) -> CloudDeleteItem {
    .init(id: BackendArrivalW8Delete.identity(entry), kind: "code",
      name: entry.path?.segments.last ?? "Code", place: entry.projectId)
  }

  public func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) async throws -> CloudDeleteMark? {
    try validate(entry)
    try await check()
    guard lease.account === account else { throw ArrivalFailure.identityMismatch }
    return try lease.withMutation {
      try ports.checkCommit()
      try lease.require([entry])
      return try custody.marks.mark(at: custody.itemKey(entry))
    }
  }

  public func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    guard lease.account === account else { throw ArrivalFailure.identityMismatch }
    return try await owned { try await self.perform(action, lease: lease) }
  }

  /// Only the receiver-created capability supplies account and authenticated service time.
  /// A current generation retaining an older tombstone cannot reset that removal's deadline:
  /// callers hand over the original historical deletion generation as well.
  public func acceptCatalog(_ index: ArrivalVerifiedIndex) async throws {
    try await owned {
      try await self.acceptVerifiedCatalog(index)
    }
  }

  private func acceptVerifiedCatalog(_ index: ArrivalVerifiedIndex) async throws {
    guard index.isForAccount(subject), index.scanComplete, index.inventory.complete,
      let publication = index.publication, publication.generation == index.generation,
      publication.inventory == index.inventory, publication.members == index.members,
      let accepted = publication.committedAt else { throw BackendArrivalW8Delete.Failure.invalidHistory }
    _ = try BackendArrivalW8Delete.retentionEnd(accepted)
    let entries = index.entries.filter { $0.kind == "code" }
    for entry in entries { try validate(entry) }
    let keys = try await keys(), reservation = try await reserve(entries, lease)
    do {
      try commit(reservation, lease: lease, entries: entries) {
        let id = (index.projectId ?? "account") + ":" + String(index.generation.value)
        let catalog = BackendArrivalCodeCustody.Catalog(entries: entries, publication: publication)
        if let old = try custody.read(BackendArrivalCodeCustody.Catalog.self, category: "catalog", id: id, keys: keys) {
          guard old == catalog else { throw Failure.changed }
        } else { try custody.write(catalog, category: "catalog", id: id, keys: keys) }
      }
      await reservation.release()
    } catch { await reservation.release(); throw error }
  }

  private func perform(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    try lease.check()
    let keys = try await keys()
    switch action {
    case .remove: throw BackendArrivalW8Delete.Failure.invalidHistory
    case .binGroups:
      let rows = try binned(keys: keys)
      let grouped = Dictionary(grouping: rows, by: { $0.1.intent.group })
      var groups: [CloudBinGroup] = []
      for id in grouped.keys.sorted() {
        guard let members = grouped[id], let first = members.first else { throw Failure.changed }
        let name = try await ports.name(first.1.intent.mac)
        try await check()
        try lease.check()
        groups.append(.init(id: id, by: first.1.intent.by, macName: name,
          session: first.1.intent.session, agent: first.1.intent.agent, at: first.1.intent.at,
          items: members.map { item($0.0.entry) }))
      }
      return .groups(groups)
    case .restore(let selected, let fresh, let group):
      return .entries(try await restore(selected, fresh: fresh, group: group, lease: lease, keys: keys))
    case .putBack(let group):
      let index = try await fresh()
      let selected = try binned(keys: keys).filter { $0.1.intent.group == group }.map { $0.0.entry }
      let authored = try await restore(selected, fresh: index.entries, group: group, lease: lease, keys: keys)
      try await publishRestoration(authored, lease: lease)
      return .items(authored.map(item))
    case .useVersion(let id, let version):
      let records = try custody.all(BackendArrivalCodeCustody.Record.self, category: "record", keys: keys)
      guard let record = records.first(where: { $0.identity == id }),
        let selected = record.materials.first(where: { $0.entry.versionId == version }),
        record.head != nil, (record.deadlines[version] ?? 0) > ports.now() else { throw Failure.changed }
      let index = try await fresh()
      let authored = try await restore([selected.entry], fresh: index.entries, group: nil, lease: lease, keys: keys)
      try await publishRestoration(authored, lease: lease)
      return .done
    case .recordPublication(let pending, let receipt), .published(let pending, let receipt):
      let id = try actionId(pending)
      guard let saved = try custody.read(BackendArrivalCodeCustody.Action.self, category: "action", id: id, keys: keys),
        saved.pending == pending else { throw Failure.invalidReceipt }
      if saved.acknowledged {
        guard saved.receipt == receipt else { throw Failure.invalidReceipt }
        return .done
      }
      let accepted = try await ports.accepted(receipt.requestId)
      guard accepted == receipt || (accepted == nil && saved.receipt == receipt && saved.applied) else {
        throw Failure.invalidReceipt
      }
      let verified = try await ports.verifiedPublication(receipt)
      try verifyPublication(verified, pending: pending, receipt: receipt)
      if case .published = action {
        try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: receipt)
        guard BackendArrivalB9KeeperTransactions.acceptedIndex?.isForAccount(subject) == true else {
          throw ArrivalFailure.identityMismatch
        }
        for entry in saved.expected { try await verifyRetained(entry, keys: keys) }
      }
      let reservation = try await reserve(saved.expected, lease)
      do {
        try commit(reservation, lease: lease, entries: saved.expected) {
          try requireCaller(saved.caller)
          try lease.require(pending.entries)
          try recordPublication(pending, receipt: receipt, keys: keys, final: {
            if case .published = action { return true }
            return false
          }())
          if case .published = action {
            for entry in pending.entries { try applyRemoval(entry, reservation: reservation, keys: keys) }
            guard var completed = try custody.read(BackendArrivalCodeCustody.Action.self, category: "action", id: id, keys: keys) else {
              throw Failure.changed
            }
            completed.applied = true
            try custody.write(completed, category: "action", id: id, keys: keys)
          }
        }
        await reservation.release()
      } catch { await reservation.release(); throw error }
      if case .published = action {
        // Local acceptance and exact originals are already FULL-synchronous and read back.
        // A lost acknowledgement leaves the durable action available for the same replay.
        try await ports.acknowledge(receipt.requestId, ownerId)
        let acknowledgement = try await reserve(saved.expected, lease)
        do {
          try commit(acknowledgement, lease: lease, entries: saved.expected) {
            guard var completed = try custody.read(BackendArrivalCodeCustody.Action.self, category: "action", id: id, keys: keys),
              completed.applied, completed.receipt == receipt else { throw Failure.changed }
            completed.acknowledged = true
            try custody.write(completed, category: "action", id: id, keys: keys)
          }
          await acknowledgement.release()
        } catch { await acknowledgement.release(); throw error }
      }
      return .done
    default: break
    }

    let entries: [ArrivalEntry]
    switch action {
    case .delete(_, let selected, _, _), .catalog(let selected): entries = selected
    case .removeVerified(let entry, _, _, _): entries = [entry]
    case .bringBack(let items, _), .purge(let items):
      entries = try selected(items, keys: keys)
    case .notHere, .binGroups, .pending: entries = []
    case .remove, .restore, .putBack, .useVersion, .recordPublication, .published:
      throw BackendArrivalW8Delete.Failure.unexpectedAnswer
    }
    for entry in entries { try validate(entry) }
    switch action {
    case .delete(_, let entries, _, _):
      for entry in entries {
        guard try custody.record(entry, keys: keys)?.head == entry,
          try custody.marks.mark(at: custody.itemKey(entry)) == nil else { throw Failure.changed }
      }
      for entry in entries { try await verifyRetained(entry, keys: keys) }
    case .removeVerified(let entry, _, _, _):
      if let record = try custody.record(entry, keys: keys) {
        for material in record.materials where entry.parents.contains(material.entry.versionId) {
          try await verifyRetained(material.entry, keys: keys)
        }
      }
    default: break
    }
    let reservation = try await reserve(entries, lease)
    do {
      var answer: BackendArrivalW8Delete.OwnerAnswer = .done
      try commit(reservation, lease: lease, entries: entries) {
        answer = try synchronous(action, lease: lease, reservation: reservation, keys: keys)
      }
      await reservation.release()
      return answer
    } catch { await reservation.release(); throw error }
  }

  private var ownerId: String { "code:" + subject }

  private func captureCaller() throws -> BackendArrivalCodeCustody.Caller {
    let caller = BackendArrivalCodeCustody.Caller(try ports.caller())
    guard caller.subject == subject else { throw ArrivalFailure.identityMismatch }
    return caller
  }

  private func requireCaller(_ caller: BackendArrivalCodeCustody.Caller) throws {
    guard caller.subject == subject else { throw ArrivalFailure.identityMismatch }
    try ports.checkCaller(caller.scope())
  }

  private func actionId(_ pending: BackendArrivalW8Delete.PendingPublication) throws -> String {
    try pending.validate()
    return CloudSyncBytes.hash(try CloudSyncCanonical.encode(
      BackendArrivalW8Delete.PendingPublication(entries: pending.entries, intent: pending.intent)))
  }

  private func verifyPublication(_ index: ArrivalVerifiedIndex,
    pending: BackendArrivalW8Delete.PendingPublication, receipt: ArrivalIndexPublished) throws {
    guard index.isForAccount(subject) else { throw ArrivalFailure.identityMismatch }
    try BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(index) {
      try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: receipt)
    }
  }

  private func verifyRetained(_ entry: ArrivalEntry, keys: BackendArrivalCodeCustody.Keys) async throws {
    let material = try custody.material(entry, keys: keys)
    try await verify(material.original, expectedBytes: entry.rawBytes.value, expectedHash: entry.rawSha256)
    for member in material.members {
      try await verify(member.original, expectedBytes: member.original.rawBytes, expectedHash: member.original.rawSha256)
    }
  }

  private func selected(_ items: [CloudDeleteItem], keys: BackendArrivalCodeCustody.Keys) throws -> [ArrivalEntry] {
    guard !items.isEmpty, Set(items.map(\.id)).count == items.count, items.allSatisfy({ $0.kind == "code" }) else {
      throw Failure.changed
    }
    let records = try custody.all(BackendArrivalCodeCustody.Record.self, category: "record", keys: keys)
    return try items.map { item in
      guard let record = records.first(where: { $0.identity == item.id }),
        let entry = record.head ?? record.materials.last?.entry else { throw Failure.changed }
      return entry
    }
  }

  private func synchronous(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease, reservation: Reservation,
    keys: BackendArrivalCodeCustody.Keys) throws -> BackendArrivalW8Delete.OwnerAnswer {
    switch action {
    case .catalog(let entries):
      try custody.database.transaction {
        for entry in entries {
          let material = try custody.material(entry, keys: keys)
          guard var record = try custody.record(entry, keys: keys) else { throw Failure.missingOriginal }
          if let head = record.head, head != entry {
            guard try custody.preferred(entry, over: head, record: record) else { continue }
            let previous = try custody.material(head, keys: keys)
            let until = try BackendArrivalW8Delete.retentionEnd(ports.now())
            try custody.replaceCurrent(previous, until: until)
            record.deadlines[head.versionId] = until
          }
          // Catalog adoption cannot clear a person's lasting local mark.
          record.head = entry
          try custody.pin(material, action: "current:" + entry.versionId)
          try custody.unpin(material, action: "original:" + entry.versionId)
          try custody.save(record, keys: keys)
        }
      }
      return .done
    case .delete(let items, let entries, let scope, let actor):
      let caller = try captureCaller()
      try requireCaller(caller)
      guard actor.mac == deviceId, !entries.isEmpty, Set(items.map(\.id)) == Set(entries.map { item($0).id }),
        items.count == entries.count, items.allSatisfy({ $0.kind == "code" }) else { throw Failure.changed }
      for entry in entries {
        guard try custody.record(entry, keys: keys)?.head == entry,
          try custody.marks.mark(at: custody.itemKey(entry)) == nil else { throw Failure.changed }
        _ = try custody.material(entry, keys: keys)
      }
      let pending = try BackendArrivalB9KeeperTransactions.pending(entries: entries, intent: actor.intent(place: "", scope: scope))
      let id = try actionId(pending)
      if let old = try custody.read(BackendArrivalCodeCustody.Action.self, category: "action", id: id, keys: keys) {
        guard old.expected == entries, old.actor == actor, old.caller == caller else { throw Failure.changed }
      } else {
        try custody.database.transaction {
          for (original, removed) in zip(entries, pending.entries) {
            try prepareRemoval(original: original, removed: removed,
              intent: BackendArrivalW8Delete.intent(removed), accepted: nil, generation: nil, keys: keys)
          }
          try custody.write(BackendArrivalCodeCustody.Action(pending: pending, expected: entries,
            actor: actor, caller: caller, applied: false, receipt: nil, acknowledged: false), category: "action", id: id, keys: keys)
        }
      }
      return .group(.init(id: actor.group, by: actor.by, macName: actor.macName,
        session: actor.session, agent: actor.agent, at: actor.at, items: items))
    case .removeVerified(let entry, let intent, let generation, let accepted):
      guard generation.value > 0, try BackendArrivalW8Delete.intent(entry) == intent else { throw Failure.invalidReceipt }
      _ = try BackendArrivalW8Delete.retentionEnd(accepted)
      let catalogs = try custody.all(BackendArrivalCodeCustody.Catalog.self, category: "catalog", keys: keys)
      guard catalogs.contains(where: { catalog in
        catalog.entries.contains(entry) && catalog.publication.generation == generation
          && catalog.publication.committedAt == accepted && catalog.publication.deleteIntent?.group == intent.group
          && catalog.publication.deleteIntent?.mac == intent.mac && catalog.publication.createdBy == intent.mac
      }) else { throw Failure.invalidReceipt }
      guard var record = try custody.record(entry, keys: keys) else { throw Failure.missingOriginal }
      if let old = record.removals.first(where: { $0.entry.versionId == entry.versionId }) {
        guard old.entry == entry, old.intent == intent, old.acceptedAt == accepted, old.generation == generation else {
          throw Failure.invalidReceipt
        }
      } else {
        let parents = record.materials.filter { entry.parents.contains($0.entry.versionId) }
        guard let head = record.head ?? (parents.count == 1 ? parents.first?.entry : nil), entry.parents.contains(head.versionId),
          try custody.marks.mark(at: custody.itemKey(entry)) == nil,
          catalogs.contains(where: { $0.entries.contains(head) }) else { throw Failure.changed }
        try prepareRemoval(original: head, removed: entry, intent: intent, accepted: accepted, generation: generation, keys: keys)
        guard let updated = try custody.record(entry, keys: keys) else { throw Failure.changed }
        record = updated
      }
      try applyRemoval(entry, reservation: reservation, keys: keys)
      return .receipt(.init(recordId: entry.recordId, versionId: entry.versionId,
        rawSha256: entry.rawSha256, normalizedSha256: entry.normalizedSha256))
    case .bringBack(let items, let destination):
      let entries = try selected(items, keys: keys)
      try custody.database.transaction {
        for entry in entries {
          let place = custody.itemKey(entry)
          guard let mark = try custody.marks.mark(at: place),
            (mark.mark == .notOnThisMac && destination == .thisMac)
              || (mark.mark == .onlyOnThisMac && destination == .cloud) else { throw Failure.changed }
          try custody.marks.clearMark(at: place)
        }
      }
      return .items(items)
    case .notHere:
      let records = try custody.all(BackendArrivalCodeCustody.Record.self, category: "record", keys: keys)
      return .marks(try records.compactMap { record in
        guard let entry = record.head ?? record.materials.last?.entry,
          let mark = try custody.marks.mark(at: custody.itemKey(entry)) else { return nil }
        return .init(item: item(entry), mark: mark.mark, at: mark.at)
      })
    case .pending:
      let actions = try custody.all(BackendArrivalCodeCustody.Action.self, category: "action", keys: keys)
      return .pending(actions.filter { !$0.acknowledged }.map {
        .init(entries: $0.pending.entries, intent: $0.pending.intent, publicationReceipt: $0.receipt)
      })
    case .purge:
      throw BackendArrivalCodeFailure.unavailable
    case .remove, .restore, .putBack, .useVersion, .recordPublication, .published, .binGroups:
      throw BackendArrivalW8Delete.Failure.unexpectedAnswer
    }
  }

  private func prepareRemoval(original: ArrivalEntry, removed: ArrivalEntry, intent: CloudDeleteIntent,
    accepted: Int64?, generation: ArrivalCounter?, keys: BackendArrivalCodeCustody.Keys) throws {
    guard var record = try custody.record(original, keys: keys), record.head == nil || record.head == original,
      removed.parents.contains(original.versionId), try BackendArrivalW8Delete.intent(removed) == intent else { throw Failure.changed }
    let material = try custody.material(original, keys: keys)
    let removal = BackendArrivalCodeCustody.Removal(originalVersion: original.versionId, entry: removed,
      intent: intent, acceptedAt: accepted, generation: generation, applied: false, restored: false)
    record.removals.append(removal)
    if let accepted { record.deadlines[original.versionId] = try BackendArrivalW8Delete.retentionEnd(accepted) }
    try custody.bin(material, removal: removal)
    try custody.save(record, keys: keys)
  }

  private func applyRemoval(_ entry: ArrivalEntry, reservation: Reservation,
    keys: BackendArrivalCodeCustody.Keys) throws {
    guard var record = try custody.record(entry, keys: keys),
      let index = record.removals.firstIndex(where: { $0.entry == entry }) else { throw Failure.changed }
    if record.removals[index].applied { return }
    let removal = record.removals[index]
    guard let material = record.materials.first(where: { $0.entry.versionId == removal.originalVersion }) else {
      throw Failure.missingOriginal
    }
    _ = try custody.material(material.entry, keys: keys)
    // Intent, original references and accepted receive metadata are durable BEFORE physical removal.
    if removal.intent.scope == .everywhere {
      try reservation.remove(material.entry, entry)
      try reservation.verifyRemoved(material.entry, entry)
    }
    try custody.database.transaction {
      if removal.intent.scope == .cloud {
        try custody.marks.putMark(.init(place: custody.itemKey(entry), mark: .onlyOnThisMac, at: removal.intent.at))
      }
      record.head = nil
      record.removals[index].applied = true
      try custody.save(record, keys: keys)
    }
  }

  private func recordPublication(_ pending: BackendArrivalW8Delete.PendingPublication,
    receipt: ArrivalIndexPublished, keys: BackendArrivalCodeCustody.Keys, final: Bool) throws {
    let accepted = try BackendArrivalB9KeeperTransactions.acceptedAt(pending, receipt: receipt)
    let id = try actionId(pending)
    guard var saved = try custody.read(BackendArrivalCodeCustody.Action.self, category: "action", id: id, keys: keys),
      saved.pending == pending, saved.receipt == nil || saved.receipt == receipt else { throw Failure.invalidReceipt }
    let until = try BackendArrivalW8Delete.retentionEnd(accepted)
    try custody.database.transaction {
      if final { for entry in pending.entries {
        guard var record = try custody.record(entry, keys: keys),
          let index = record.removals.firstIndex(where: { $0.entry == entry && $0.intent.group == pending.intent.group }),
          let material = record.materials.first(where: { $0.entry.versionId == record.removals[index].originalVersion }) else {
          throw Failure.changed
        }
        record.removals[index].acceptedAt = accepted
        record.removals[index].generation = receipt.generation
        try custody.bin(material, removal: record.removals[index])
        record.deadlines[material.entry.versionId] = until
        try custody.save(record, keys: keys)
      } }
      saved.receipt = receipt
      // Keep the receipt replayable even after local acceptance; G09's durable owner ack is next.
      saved.acknowledged = false
      try custody.write(saved, category: "action", id: id, keys: keys)
    }
  }

  private func fresh() async throws -> ArrivalVerifiedIndex {
    let index = try await ports.fresh()
    try await check()
    guard index.isForAccount(subject), index.scanComplete, index.inventory.complete,
      index.projectId == nil, let publication = index.publication,
      publication.generation == index.generation, publication.inventory == index.inventory,
      publication.members == index.members else { throw BackendArrivalW8Delete.Failure.invalidHistory }
    return index
  }

  private func binned(keys: BackendArrivalCodeCustody.Keys) throws
    -> [(BackendArrivalCodeCustody.Material, BackendArrivalCodeCustody.Removal)] {
    var result: [(BackendArrivalCodeCustody.Material, BackendArrivalCodeCustody.Removal)] = []
    for record in try custody.all(BackendArrivalCodeCustody.Record.self, category: "record", keys: keys) {
      for removal in record.removals where removal.applied && !removal.restored {
        if let accepted = removal.acceptedAt,
          try BackendArrivalW8Delete.retentionEnd(accepted) <= ports.now() { continue }
        guard let material = record.materials.first(where: { $0.entry.versionId == removal.originalVersion }) else {
          throw Failure.missingOriginal
        }
        result.append((material, removal))
      }
    }
    return result
  }

  private func restore(_ selected: [ArrivalEntry], fresh supplied: [ArrivalEntry], group: String?,
    lease: BackendArrivalW8Delete.Lease, keys: BackendArrivalCodeCustody.Keys) async throws -> [ArrivalEntry] {
    guard !selected.isEmpty, Set(selected.map(BackendArrivalW8Delete.identity)).count == selected.count else { throw Failure.changed }
    let caller = try captureCaller()
    let index = try await fresh()
    guard index.entries == supplied else { throw Failure.changed }
    for entry in selected {
      try validate(entry)
      let material = try custody.material(entry, keys: keys)
      try await verify(material.original, expectedBytes: entry.rawBytes.value, expectedHash: entry.rawSha256)
      for member in material.members {
        try await verify(member.original, expectedBytes: member.original.rawBytes, expectedHash: member.original.rawSha256)
      }
      let current = supplied.filter { BackendArrivalW8Delete.identity($0) == BackendArrivalW8Delete.identity(entry) }
      if let group {
        guard !current.isEmpty, current.allSatisfy({ $0.removed?.group == group }),
          try binned(keys: keys).contains(where: { $0.0.entry == entry && $0.1.intent.group == group && $0.1.acceptedAt != nil }) else {
          throw Failure.changed
        }
      } else {
        guard current.count == 1, current[0].removed == nil,
          try custody.record(entry, keys: keys)?.head == current[0] else { throw Failure.changed }
      }
    }
    let reservation = try await reserve(selected, lease)
    do {
      let operationId = UUID().uuidString.lowercased()
      let authored = try await reservation.prepare(selected, supplied, operationId)
      guard authored.count == selected.count,
        Set(authored.map { BackendArrivalW8Delete.identity($0.entry) }) == Set(selected.map(BackendArrivalW8Delete.identity)),
        Set(authored.map { $0.entry.versionId }).count == authored.count else { throw Failure.incompleteMembers }
      for value in authored {
        try validate(value.entry)
        guard let old = selected.first(where: { BackendArrivalW8Delete.identity($0) == BackendArrivalW8Delete.identity(value.entry) }),
          value.entry.versionId != old.versionId, value.entry.removed == nil,
          value.entry.originDeviceId == deviceId,
          Set(supplied.filter { BackendArrivalW8Delete.identity($0) == BackendArrivalW8Delete.identity(old) }.map(\.versionId))
            .union([old.versionId]).isSubset(of: Set(value.entry.parents)) else { throw Failure.invalidOriginal }
        let capture = try await manifest(value.entry, original: value.material)
        let selectedMaterial = try custody.material(old, keys: keys)
        let selectedCapture = try await manifest(old, original: selectedMaterial.original)
        try validateRestoredClosure(capture, selected: selectedCapture)
        for member in value.members {
          guard let original = selectedMaterial.members.first(where: { $0.entryId == member.entryId }) else { throw Failure.incompleteMembers }
          if member.versionId == original.versionId {
            guard member == original else { throw Failure.invalidOriginal }
          } else {
            guard member.deviceId == deviceId, member.parents.contains(original.versionId) else { throw Failure.invalidOriginal }
          }
        }
        try await verifyMembers(value.members, capture: capture)
        try await content.register(value.entry, value.material)
      }
      let freshAgain = try await fresh()
      guard freshAgain.generation == index.generation, freshAgain.entries == supplied else { throw Failure.changed }
      var retained: [BackendArrivalCodeCustody.Material] = []
      try commit(reservation, lease: lease, entries: selected + authored.map(\.entry)) {
        try requireCaller(caller)
        try custody.database.transaction {
          for value in authored {
            let original = try custody.retain(value.entry, original: value.material, members: value.members, keys: keys)
            try custody.pin(original, action: "restore:" + operationId)
            retained.append(original)
          }
          try custody.write(BackendArrivalCodeCustody.Restoration(id: operationId, selected: selected, fresh: supplied,
            authored: retained, group: group, caller: caller, applied: false, receipt: nil), category: "restore", id: operationId, keys: keys)
        }
        try finishRestore(.init(id: operationId, selected: selected, fresh: supplied,
          authored: retained, group: group, caller: caller, applied: false, receipt: nil), reservation: reservation, keys: keys)
      }
      await reservation.release()
      return authored.map(\.entry)
    } catch { await reservation.release(); throw error }
  }

  private func publishRestoration(_ entries: [ArrivalEntry], lease: BackendArrivalW8Delete.Lease) async throws {
    // Common union/CAS keeps every unrelated fresh head, including a concurrent addition.
    let published = try await ports.publish(entries)
    guard try await ports.accepted(published.requestId) == published else { throw Failure.invalidReceipt }
    let index = try await ports.verifiedPublication(published)
    guard index.isForAccount(subject), index.scanComplete, let publication = index.publication,
      publication.requestId == published.requestId, publication.generation == published.generation,
      publication.descriptorHash == published.descriptorHash, publication.inventory == published.inventory,
      publication.committedAt == published.committedAt, entries.allSatisfy({ index.entries.contains($0) }) else {
      throw Failure.invalidReceipt
    }
    let keys = try await keys(), reservation = try await reserve(entries, lease)
    do {
      try commit(reservation, lease: lease, entries: entries) {
        let restores = try custody.all(BackendArrivalCodeCustody.Restoration.self, category: "restore", keys: keys)
        guard var restore = restores.first(where: { $0.applied && $0.authored.map(\.entry) == entries }) else { throw Failure.changed }
        guard restore.receipt == nil || restore.receipt == published else { throw Failure.invalidReceipt }
        restore.receipt = published
        try custody.write(restore, category: "restore", id: restore.id, keys: keys)
      }
      await reservation.release()
    } catch { await reservation.release(); throw error }
    try await ports.acknowledge(published.requestId, ownerId)
  }

  private func validateRestoredClosure(_ authored: ArrivalGitCaptureResult, selected: ArrivalGitCaptureResult) throws {
    let current = authored.facts, original = selected.facts
    guard current.repoId == original.repoId, current.projectId == original.projectId, current.rootId == original.rootId,
      current.path == original.path, current.objectFormat == original.objectFormat, current.remotes == original.remotes,
      current.refs == original.refs, current.head == original.head, current.stashes == original.stashes,
      current.worktrees == original.worktrees, current.submodules == original.submodules, current.lfs == original.lfs,
      current.requiredObjectIds == original.requiredObjectIds, authored.files.count == selected.files.count else {
      throw Failure.invalidOriginal
    }
    for file in authored.files {
      guard let original = selected.files.first(where: { $0.entryId == file.entryId }),
        file.role == original.role, file.bytes == original.bytes, file.sha256 == original.sha256,
        file.prerequisites == original.prerequisites, file.full == original.full,
        file.storageClass == original.storageClass else { throw Failure.invalidOriginal }
    }
  }

  private func finishRestore(_ restoration: BackendArrivalCodeCustody.Restoration,
    reservation: Reservation, keys: BackendArrivalCodeCustody.Keys) throws {
    try requireCaller(restoration.caller)
    let entries = restoration.authored.map(\.entry)
    try reservation.apply(entries)
    try reservation.verifyApplied(entries)
    try custody.database.transaction {
      for material in restoration.authored {
        let entry = material.entry
        guard var record = try custody.record(entry, keys: keys) else { throw Failure.missingOriginal }
        if let previous = record.head, previous != entry {
          let until = try BackendArrivalW8Delete.retentionEnd(ports.now())
          try custody.replaceCurrent(custody.material(previous, keys: keys), until: until)
          record.deadlines[previous.versionId] = until
        }
        record.head = entry
        for i in record.removals.indices where restoration.group == record.removals[i].intent.group {
          record.removals[i].restored = true
        }
        try custody.pin(material, action: "current:" + entry.versionId)
        try custody.unpin(material, action: "original:" + entry.versionId)
        try custody.marks.clearMark(at: custody.itemKey(entry))
        try custody.removeBin(entry)
        try custody.save(record, keys: keys)
      }
      var completed = restoration
      completed.applied = true
      try custody.write(completed, category: "restore", id: completed.id, keys: keys)
    }
  }

  /// Replayed by the retained attachment's existing ready/reconnect event. This installs no
  /// timer or watcher. The true writer restages the SAME authored revision and settles an
  /// interrupted physical commit by its operation receipt, rather than observing mere absence.
  public func resumeRestorations() async throws {
    try await owned { try await self.resumeRestorationsOwned() }
  }

  private func resumeRestorationsOwned() async throws {
    let keys = try await keys()
    let restorations = try custody.all(BackendArrivalCodeCustody.Restoration.self, category: "restore", keys: keys)
    for var restoration in restorations {
      try requireCaller(restoration.caller)
      let entries = restoration.authored.map(\.entry)
      if !restoration.applied {
        let current = try await fresh()
        let ids = Set(restoration.selected.map(BackendArrivalW8Delete.identity))
        let before = restoration.fresh.filter { ids.contains(BackendArrivalW8Delete.identity($0)) }
        let now = current.entries.filter { ids.contains(BackendArrivalW8Delete.identity($0)) }
        guard now == before || entries.allSatisfy({ now.contains($0) }) else { throw Failure.changed }
        for material in restoration.authored { try await verifyRetained(material.entry, keys: keys) }
        let reservation = try await reserve(restoration.selected, lease)
        do {
          try await reservation.restage(restoration.authored.map { .init(entry: $0.entry, material: $0.original, members: $0.members) }, restoration.id)
          let stillCurrent = try await fresh()
          guard stillCurrent.generation == current.generation, stillCurrent.entries == current.entries else { throw Failure.changed }
          try commit(reservation, lease: lease, entries: restoration.selected + entries) {
            try finishRestore(restoration, reservation: reservation, keys: keys)
          }
          await reservation.release()
        } catch { await reservation.release(); throw error }
        restoration.applied = true
      }
      if let receipt = restoration.receipt {
        // Acknowledging an already locally recorded receipt is idempotent at G09.
        try await ports.acknowledge(receipt.requestId, ownerId)
      } else {
        let current = try await fresh()
        if entries.allSatisfy({ current.entries.contains($0) }), let publication = current.publication {
          guard let receipt = try await ports.accepted(publication.requestId),
            receipt.generation == publication.generation, receipt.descriptorHash == publication.descriptorHash,
            receipt.inventory == publication.inventory, receipt.committedAt == publication.committedAt else { throw Failure.invalidReceipt }
          let reservation = try await reserve(entries, lease)
          do {
            try commit(reservation, lease: lease, entries: entries) {
              restoration.receipt = receipt
              try custody.write(restoration, category: "restore", id: restoration.id, keys: keys)
            }
            await reservation.release()
          } catch { await reservation.release(); throw error }
          try await ports.acknowledge(receipt.requestId, ownerId)
        } else {
          let ids = Set(entries.map(BackendArrivalW8Delete.identity))
          guard current.entries.filter({ ids.contains(BackendArrivalW8Delete.identity($0)) })
            == restoration.fresh.filter({ ids.contains(BackendArrivalW8Delete.identity($0)) }) else { throw Failure.changed }
          try await publishRestoration(entries, lease: lease)
        }
      }
    }
  }

  public func retireExpiredVersions() async throws {
    throw BackendArrivalCodeFailure.unavailable
  }

  /// Causal competitor lookup uses G11's actual per-file original, never an mtime revision.
  private func memberAncestor(_ target: String, of member: BackendArrivalCodeCustody.MemberVersion,
    known: [BackendArrivalCodeCustody.MemberVersion]) throws -> Bool {
    var versions: [String: BackendArrivalCodeCustody.MemberVersion] = [:]
    for value in known where value.path == member.path {
      if let previous = versions[value.id], previous != value { throw Failure.changed }
      versions[value.id] = value
    }
    var queue = member.parents, visited = Set<String>()
    while let id = queue.popLast() {
      if id == target { return true }
      guard visited.insert(id).inserted else { continue }
      guard let parent = versions[id] else { throw Failure.missingOriginal }
      queue += parent.parents
    }
    return false
  }

  public func competitor(repositoryId: String, relativePath: String, fingerprint: String,
    incoming: MemberOriginal) async throws -> ArrivalGitRestoreWorkingVersion? {
    let keys = try await keys()
    guard let path = incoming.path, path.anchor == .project else { throw Failure.invalidOriginal }
    let records = try custody.all(BackendArrivalCodeCustody.Record.self, category: "record", keys: keys)
    let heads = records.compactMap { record -> BackendArrivalCodeCustody.Material? in
      guard let head = record.head, head.payload.raw["repoId"].string == repositoryId else { return nil }
      return record.materials.first { $0.entry == head }
    }
    guard heads.count == 1, let head = heads.first,
      let current = head.members.first(where: { $0.path == path && $0.original.rawSha256 == fingerprint }) else {
      throw Failure.missingOriginal
    }
    let reservation = try await reserve([head.entry], lease)
    do {
      try commit(reservation, lease: lease, entries: [head.entry]) {
        guard try custody.record(head.entry, keys: keys)?.head == head.entry else { throw Failure.changed }
        let local = try retained.ledger.arrivalOriginal(repositoryId: repositoryId, relativePath: relativePath, fingerprint: fingerprint)
        guard current.versionId == local.id, current.deviceId == local.deviceId, current.parents == local.parents,
          current.modifiedNanoseconds / 1_000_000 == local.modifiedAt else { throw Failure.missingOriginal }
      }
      await reservation.release()
    } catch { await reservation.release(); throw error }
    let members = records.flatMap(\.materials).flatMap(\.members).filter { $0.path == path }
    if current.versionId == incoming.versionId {
      guard current == incoming else { throw Failure.changed }
      return nil
    }
    let known = records.flatMap(\.memberAncestry) + (members + [incoming]).map(BackendArrivalCodeCustody.MemberVersion.init)
    if try memberAncestor(current.versionId, of: .init(incoming), known: known)
      || memberAncestor(incoming.versionId, of: .init(current), known: known) { return nil }
    return .init(modifiedNanoseconds: current.modifiedNanoseconds, originDeviceId: current.deviceId, versionId: current.versionId)
  }

  public func retainConflict(_ conflict: ArrivalGitRestoreWorkingConflict) async throws {
    try await owned {
      let keys = try await self.keys()
      try await self.retainConflict(conflict, keys: keys)
    }
  }

  private func retainConflict(_ conflict: ArrivalGitRestoreWorkingConflict, keys: BackendArrivalCodeCustody.Keys) async throws {
    let loser = conflict.incomingWins ? conflict.local : conflict.incoming
    let records = try custody.all(BackendArrivalCodeCustody.Record.self, category: "record", keys: keys)
    let materials = records.flatMap(\.materials)
    let members = materials.flatMap(\.members).filter { $0.path == conflict.path }
    func matching(_ value: ArrivalGitRestoreWorkingVersion) -> MemberOriginal? {
      members.first { $0.versionId == value.versionId && $0.deviceId == value.originDeviceId
        && $0.modifiedNanoseconds == value.modifiedNanoseconds }
    }
    guard let local = matching(conflict.local), let incoming = matching(conflict.incoming),
      let material = materials.first(where: { $0.members.contains { $0.versionId == loser.versionId && $0.path == conflict.path } }) else {
      throw Failure.missingOriginal
    }
    let known = records.flatMap(\.memberAncestry) + members.map(BackendArrivalCodeCustody.MemberVersion.init)
    guard try !memberAncestor(local.versionId, of: .init(incoming), known: known),
      try !memberAncestor(incoming.versionId, of: .init(local), known: known) else { throw Failure.changed }
    for member in material.members { try await verify(member.original, expectedBytes: member.original.rawBytes, expectedHash: member.original.rawSha256) }
    let reservation = try await reserve([material.entry], lease)
    do {
      try commit(reservation, lease: lease, entries: [material.entry]) {
        guard var record = try custody.record(material.entry, keys: keys) else { throw Failure.missingOriginal }
        let until = try record.deadlines[material.entry.versionId] ?? BackendArrivalW8Delete.retentionEnd(ports.now())
        try custody.database.transaction {
          try custody.replaceCurrent(material, until: until)
          record.deadlines[material.entry.versionId] = max(record.deadlines[material.entry.versionId] ?? 0, until)
          try custody.save(record, keys: keys)
        }
      }
      await reservation.release()
    } catch { await reservation.release(); throw error }
  }

  public func manualAccess() async throws -> BackendArrivalComposition.ManualAccess {
    try await manualAccess(allowBin: true)
  }

  public func manualAccess(allowBin: Bool) async throws -> BackendArrivalComposition.ManualAccess {
    // This guard precedes checks, key access, keeper enumeration and history.
    guard allowBin else { throw BackendArrivalW8Delete.Failure.manualOnly }
    try await check()
    return .init(owners: { [self] in try await check(); return ["code": self] },
      contents: { [self] in try await manualRows() },
      open: { [self] id, version in try await manualOpen(id, version: version) },
      useVersion: { [self] id, version in _ = try await arrivalW8Perform(.useVersion(id, version), lease: lease) })
  }

  private func manualRows() async throws -> [BackendCloudContents.Item] {
    let keys = try await keys(), records = try custody.all(BackendArrivalCodeCustody.Record.self, category: "record", keys: keys)
    let bins = try binned(keys: keys)
    var result: [BackendCloudContents.Item] = []
    for record in records {
      let binned = bins.first(where: { $0.0.entry.recordId == record.materials.first?.entry.recordId })
      guard let entry = record.head ?? binned?.0.entry else { continue }
      let device = try await ports.name(entry.originDeviceId)
      try await check()
      var row = BackendCloudContents.Item(id: record.identity, kind: .projects, name: item(entry).name,
        place: nil, changedBy: device, changedAt: entry.modifiedAt, presence: [], onDevices: [], history: [],
        bytes: entry.rawBytes.value, entries: nil, note: nil, isText: false)
      row.deleteItems = [item(entry)]
      row.folder = ["Code"] + Array(entry.path?.segments.dropLast() ?? [])
      row.canOpen = true
      row.canRemove = record.head != nil
      if let removal = binned?.1 {
        row.state = .inBin(removedAt: removal.intent.at)
        row.canPutBack = removal.acceptedAt != nil
      }
      row.localMark = try custody.marks.mark(at: custody.itemKey(entry))?.mark
      for material in record.materials where material.entry != record.head {
        guard let until = record.deadlines[material.entry.versionId], until > ports.now() else { continue }
        row.versions.append(.init(id: material.entry.versionId, at: material.entry.modifiedAt,
          device: try await ports.name(material.entry.originDeviceId), bytes: material.entry.rawBytes.value, keptUntil: until))
      }
      result.append(row)
    }
    try await check()
    return result
  }

  private func manualOpen(_ id: String, version: String?) async throws -> Data? {
    let keys = try await keys(), records = try custody.all(BackendArrivalCodeCustody.Record.self, category: "record", keys: keys)
    guard let record = records.first(where: { $0.identity == id }) else { return nil }
    let entry: ArrivalEntry
    if let version {
      guard let material = record.materials.first(where: { $0.entry.versionId == version }),
        record.head == material.entry || (record.deadlines[version] ?? 0) > ports.now() else { throw Failure.changed }
      entry = material.entry
    } else if let head = record.head { entry = head }
    else {
      guard let material = try binned(keys: keys).first(where: { BackendArrivalW8Delete.identity($0.0.entry) == id })?.0 else { throw Failure.changed }
      entry = material.entry
    }
    let material = try custody.material(entry, keys: keys)
    // The manual model opens the reconstruction manifest; individual Code files use the
    // bounded member reader below, so opening a pack never assembles the repository in Data.
    _ = try await manifest(entry, original: material.original)
    return try await metadata(material.original)
  }

  public func readManualMember(_ id: String, version: String, entryId: String,
    offset: Int64, maximumBytes: Int, allowBin: Bool) async throws -> Data {
    throw BackendArrivalCodeFailure.unavailable
  }

  // Compatible legacy owner calls still route through this exact writer and its leases.
  public func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by actor: CloudDeleteActor) async throws -> CloudBinGroup {
    let keys = try await keys(), entries = try selected(items, keys: keys)
    guard case .group(let group) = try await arrivalW8Perform(.delete(items, entries, scope, actor), lease: lease) else { throw Failure.changed }
    return group
  }
  public func bringBack(_ items: [CloudDeleteItem], to destination: CloudBringBackDestination) async throws -> [CloudDeleteItem] {
    guard case .items(let items) = try await arrivalW8Perform(.bringBack(items, destination), lease: lease) else { throw Failure.changed }
    return items
  }
  public func notHere() async throws -> [CloudNotHereItem] {
    guard case .marks(let rows) = try await arrivalW8Perform(.notHere, lease: lease) else { throw Failure.changed }
    return rows
  }
  public func binGroups() async throws -> [CloudBinGroup] {
    guard case .groups(let rows) = try await arrivalW8Perform(.binGroups, lease: lease) else { throw Failure.changed }
    return rows
  }
  public func putBackGroup(_ group: String) async throws -> [CloudDeleteItem] {
    guard case .items(let rows) = try await arrivalW8Perform(.putBack(group), lease: lease) else { throw Failure.changed }
    return rows
  }
  public func deleteForGood(_ items: [CloudDeleteItem]) async throws {
    _ = try await arrivalW8Perform(.purge(items), lease: lease)
  }
  public func canDeleteEverywhere() async -> Bool {
    do { try await check(); return true } catch { return false }
  }
}
