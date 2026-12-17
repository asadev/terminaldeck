import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

/// References into the engine's G06 stage, never another raw store, key owner or sender.
/// The owning kind retains authorship, marks, history, grants and publication acknowledgement.
public actor BackendArrivalOriginalContent {
  public enum Failure: Error, Equatable, Sendable { case cleanup }
  private struct Reference: Codable, Equatable, Sendable {
    let subject: String
    let entry: ArrivalEntry
    let original: ArrivalPinnedRangeStage.Original
    let stageOriginal: ArrivalPinnedRangeStage.Original
    let stageId: String
    var accepted: Int64
    var complete: Bool
    var sourceVerified: Bool
    var authored: Bool
  }
  private struct Envelope: Codable, Sendable {
    let storageClass: CloudStorageClass
    let epoch: Int
    let sealed: Data
  }

  private let subject: String
  private let stage: ArrivalPinnedRangeStage
  private let unlock: any ArrivalUnlockPort
  private let account: CloudArrivalWriteLifetime
  private let attached = CloudArrivalWriteLifetime()
  private let current: @Sendable () async throws -> Void
  private let disposition: @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition
  private let changed: @Sendable (String) async -> Void
  private var database: BackendCloudBrainFilesDatabase?
  private var writer: BackendAccountWriterLease?
  private var stopped = false
  private var busy = Set<String>()
  private var operations: [UUID: @Sendable () -> Void] = [:]
  private var draining: [CheckedContinuation<Void, Never>] = []

  /// G53 calls this once, after binding G06, at authenticated enabled-account activation.
  /// Missing G73 throws; factories must obtain this same instance from Engine.arrivalContent().
  public static func attach(_ context: BackendArrivalComposition.AttachmentContext) async throws -> BackendArrivalOriginalContent {
    guard context.capabilities.enabled, context.capabilities.storageEntitled,
      Set([CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat]).isSubset(of: Set(context.capabilities.formats))
    else { throw ArrivalFailure.featureDisabled }
    try await context.check()
    guard await context.engine.subject == context.subject,
      await context.engine.directory.standardizedFileURL == context.directory.standardizedFileURL
    else { throw ArrivalFailure.identityMismatch }
    let stage = try await context.engine.arrivalReceiveStage()
    let unlock = await context.engine.unlock
    let routes = await context.engine.routes
    let content = try Self(directory: context.directory.appendingPathComponent("original-references", isDirectory: true),
      subject: context.subject, stage: stage, unlock: unlock, lifetime: context.lifetime,
      current: { try await context.check() }, disposition: { try await routes.disposition($0) },
      changed: { await context.engine.sourceChanged($0) })
    do {
      try await context.engine.attach(.init(id: "original-content-lifetime", start: {
        try await content.replayAuthored()
      }, event: { type in
        if type == "sources.ready" || type == "hello" { try await content.replayAuthored() }
      }, catalog: { index, _ in try await content.acknowledge(index) }, stop: { await content.stop() }))
      try await context.check()
      return content
    } catch {
      await content.stop()
      throw error
    }
  }

  /// Only dependency injection for the retained account graph and scratch owner tests.
  /// No default directory, global cache, key generation, transport or native provider IO.
  init(directory: URL, subject: String, stage: ArrivalPinnedRangeStage, unlock: any ArrivalUnlockPort,
    lifetime: CloudArrivalWriteLifetime, current: @escaping @Sendable () async throws -> Void,
    disposition: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition,
    changed: @escaping @Sendable (String) async -> Void) throws {
    try CloudArrivalWire.uuid(subject)
    guard directory.isFileURL else { throw ArrivalFailure.invalidWire }
    self.subject = subject
    self.stage = stage
    self.unlock = unlock
    self.account = lifetime
    self.current = current
    self.disposition = disposition
    self.changed = changed
    let opened = try lifetime.withMutation {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try BackendArrivalProjects.Disk.local.verifyRoot(directory)
      let file = directory.appendingPathComponent("references.sqlite")
      var info = stat()
      if lstat(file.path, &info) == 0 {
        guard info.st_mode & S_IFMT == S_IFREG else { throw ArrivalFailure.unavailable }
      } else if errno != ENOENT { throw ArrivalFailure.unavailable }
      // This is the sole writer of its reference index, including across process restarts.
      let writer = try BackendAccountWriterLease(file: file)
      let database = try BackendCloudBrainFilesDatabase(path: file.path, engineTables: false)
      try database.exec("""
        CREATE TABLE IF NOT EXISTS pinned_originals(
          id TEXT PRIMARY KEY, partition_id TEXT NOT NULL, authored INTEGER NOT NULL,
          identity_hash TEXT NOT NULL, wake_kind TEXT, envelope BLOB NOT NULL);
        CREATE INDEX IF NOT EXISTS pinned_authored ON pinned_originals(partition_id,authored,id);
        """)
      return (database, writer)
    }
    self.database = opened.0
    self.writer = opened.1
  }

  private func check(_ entry: ArrivalEntry? = nil) async throws {
    try attached.check()
    try account.check()
    guard !stopped else { throw CancellationError() }
    try await current()
    if let entry {
      guard try await disposition(entry) == .required else { throw ArrivalFailure.unavailable }
    }
    try attached.check()
    try account.check()
    guard !stopped else { throw CancellationError() }
  }

  /// The index actor is its actual writer. Ambient kind authority keeps the original owner's
  /// final grant/expected-head check and attachment fence, in addition to this adapter's fence.
  private func mutation<T>(_ operation: () throws -> T) throws -> T {
    guard !stopped else { throw CancellationError() }
    if let authority = BackendArrivalW3Keys.mutationAuthority, authority.account !== account { throw ArrivalFailure.identityMismatch }
    if let lease = BackendArrivalW3Keys.keeperLease, lease.account !== account { throw ArrivalFailure.identityMismatch }
    if let authority = BackendArrivalW4AI.mutationAuthority, authority.lifetime !== account { throw ArrivalFailure.identityMismatch }
    if let authority = BackendArrivalW5Browser.mutationAuthority, authority.lifetime !== account { throw ArrivalFailure.identityMismatch }
    if let inherited = CloudArrivalWriteLifetime.current, inherited !== account { throw ArrivalFailure.identityMismatch }
    // The existing scoped helper owns lock ordering and avoids recursively acquiring its account.
    let authority = BackendArrivalW3Keys.mutationAuthority ?? .init(account: account, attachment: attached)
    return try CloudArrivalWriteLifetime.$current.withValue(account) {
      try BackendArrivalW3Keys.$mutationAuthority.withValue(authority) {
        try BackendArrivalW3Keys.$additionalOwnerFences.withValue(BackendArrivalW3Keys.additionalOwnerFences + [attached]) {
          try BackendArrivalW3Keys.withCurrentOwnerMutation {
            func browserMutation() throws -> T {
              if let browser = BackendArrivalW5Browser.mutationAuthority { return try browser.withMutation(operation) }
              return try operation()
            }
            if let ai = BackendArrivalW4AI.mutationAuthority { return try ai.withMutation { try browserMutation() } }
            return try browserMutation()
          }
        }
      }
    }
  }

  func requireAccount(_ expected: String) async throws {
    guard expected == subject else { throw ArrivalFailure.identityMismatch }
    try await check()
    try mutation {}
  }

  private func run<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try await check()
    let id = UUID(), task = Task { try await work() }
    operations[id] = { task.cancel() }
    defer {
      operations[id] = nil
      if operations.isEmpty {
        if stopped { closeIndex() }
        let waiters = draining
        draining.removeAll()
        for waiter in waiters { waiter.resume() }
      }
    }
    return try await withTaskCancellationHandler(operation: {
      let result = try await task.value
      try Task.checkCancellation()
      return result
    }, onCancel: { task.cancel() })
  }

  private nonisolated func identifier(source: String, original: String) throws -> String {
    CloudSecretsCrypto.hash(try CloudArrivalWire.encode(["td-arrival-original-reference-1", subject, source, original]))
  }
  private nonisolated func identifier(_ original: ArrivalPinnedRangeStage.Original) throws -> String {
    try identifier(source: original.sourceId, original: original.originalId)
  }
  private nonisolated func partition(kind: String, project: String?) throws -> String {
    CloudSecretsCrypto.hash(try CloudArrivalWire.encode(CloudValue(.array([
      .string("td-arrival-authored-partition-1"), .string(subject), .string(kind), project.map(NativeRPCValue.string) ?? .null
    ]))))
  }
  private nonisolated func descriptor(_ entry: ArrivalEntry) -> ArrivalPinnedRangeStage.Original {
    .init(sourceId: entry.recordId, originalId: entry.versionId, rawBytes: entry.rawBytes.value,
      rawSha256: entry.rawSha256, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
  }
  private nonisolated func validate(_ original: ArrivalPinnedRangeStage.Original) throws {
    try CloudArrivalWire.stableId(original.sourceId)
    try CloudArrivalWire.uuid(original.originalId)
    try CloudArrivalWire.hash(original.rawSha256)
    guard original.rawBytes >= 0, original.keyEpoch > 0 else { throw ArrivalFailure.invalidWire }
  }
  private nonisolated func validate(_ entry: ArrivalEntry) throws {
    try entry.validate()
    guard entry.removed == nil else { throw ArrivalFailure.invalidWire }
    try validate(descriptor(entry))
  }
  private nonisolated func identity(_ entry: ArrivalEntry) throws -> Data {
    let value = try CloudArrivalWire.decode(CloudValue.self,
      from: CloudArrivalWire.encode(entry, maximumBytes: CloudArrivalWire.maximumManifestBytes))
    return try CloudArrivalWire.encode(CloudValue(value.raw.setting("slices", .array([]))),
      maximumBytes: CloudArrivalWire.maximumManifestBytes)
  }
  private nonisolated func aad(_ id: String, _ envelope: Envelope) -> Data {
    Data("TD-ARRIVAL-ORIGINAL-REFERENCE-1\n\(subject)\n\(id)\n\(envelope.storageClass.rawValue)\n\(envelope.epoch)".utf8)
  }
  private func key(storage: CloudStorageClass, epoch: Int) async throws -> Data {
    let root = try await unlock.rootKey(storageClass: storage, keyEpoch: epoch)
    guard root.count == 32 else { throw ArrivalFailure.unavailable }
    return CloudSecretsCrypto.derive(root, salt: Data(SHA256.hash(data: Data(subject.utf8))),
      info: "TD-ARRIVAL-ORIGINAL-REFERENCES-1\n\(storage.rawValue)\n\(epoch)")
  }
  private func db() throws -> BackendCloudBrainFilesDatabase {
    guard let database, !stopped else { throw CancellationError() }
    return database
  }
  private func envelope(_ id: String) throws -> Data? {
    try mutation { try db().first("SELECT envelope FROM pinned_originals WHERE id=?", [.text(id)])?.data(0) }
  }
  private func load(_ id: String) async throws -> Reference? {
    guard let saved = try envelope(id) else { return nil }
    let envelope = try CloudArrivalWire.decode(Envelope.self, from: saved)
    let key = try await key(storage: envelope.storageClass, epoch: envelope.epoch)
    try await check()
    var plaintext = try AES.GCM.open(AES.GCM.SealedBox(combined: envelope.sealed),
      using: SymmetricKey(data: key), authenticating: aad(id, envelope))
    defer { plaintext.resetBytes(in: 0..<plaintext.count) }
    let value = try CloudArrivalWire.decode(Reference.self, from: plaintext)
    try validate(value.entry)
    try validate(value.original)
    try validate(value.stageOriginal)
    guard value.subject == subject, try identifier(descriptor(value.entry)) == id,
      value.entry.storageClass == envelope.storageClass, value.entry.keyEpoch == envelope.epoch,
      value.original.storageClass == envelope.storageClass, value.original.keyEpoch == envelope.epoch,
      value.entry.rawBytes.value == value.original.rawBytes, value.entry.rawSha256 == value.original.rawSha256,
      !value.stageId.isEmpty, value.accepted >= 0, value.accepted <= value.original.rawBytes,
      value.original == descriptor(value.entry), value.stageOriginal.sourceId == value.original.sourceId,
      value.stageOriginal.rawBytes == value.original.rawBytes, value.stageOriginal.rawSha256 == value.original.rawSha256,
      value.stageOriginal.storageClass == value.original.storageClass, value.stageOriginal.keyEpoch == value.original.keyEpoch,
      !value.sourceVerified || value.accepted == value.original.rawBytes,
      !value.complete || value.sourceVerified, !value.authored || value.complete
    else { throw ArrivalFailure.identityMismatch }
    // Refuse a row swapped while a key was opening; retries must reopen its actual current value.
    guard try self.envelope(id) == saved else { throw ArrivalReceiveFailure.ownerBusy }
    return value
  }
  private func save(_ value: Reference, expected: Reference?) async throws {
    let id = try identifier(descriptor(value.entry))
    let key = try await key(storage: value.entry.storageClass, epoch: value.entry.keyEpoch)
    try await check(value.entry)
    let header = Envelope(storageClass: value.entry.storageClass, epoch: value.entry.keyEpoch, sealed: Data())
    let box = try AES.GCM.seal(CloudArrivalWire.encode(value), using: SymmetricKey(data: key), authenticating: aad(id, header))
    guard let sealed = box.combined else { throw ArrivalFailure.invalidLayout }
    let data = try CloudArrivalWire.encode(Envelope(storageClass: header.storageClass, epoch: header.epoch, sealed: sealed))
    let partition = try partition(kind: value.entry.kind, project: value.entry.projectId)
    let identityHash = CloudSecretsCrypto.hash(try identity(value.entry))
    // A coarse public kind is a wake hint, not original metadata or evidence of completeness.
    // Unknown kinds remain sealed and are retried by their real source's ready/start event.
    let wakeKind: DeckMemorySQL = BackendArrivalCatalogRuntime.contentKinds.contains(value.entry.kind) ? .text(value.entry.kind) : .null
    try mutation {
      let database = try db()
      try database.transaction {
        // Expected-state comparison and durable commit occur without a suspension under the writer.
        let before = try database.first("SELECT envelope FROM pinned_originals WHERE id=?", [.text(id)])?.data(0)
        if let expected {
          guard let before else { throw ArrivalFailure.identityMismatch }
          let old = try CloudArrivalWire.decode(Envelope.self, from: before)
          guard old.storageClass == header.storageClass, old.epoch == header.epoch else { throw ArrivalFailure.identityMismatch }
          let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: old.sealed), using: SymmetricKey(data: key), authenticating: aad(id, old))
          guard try CloudArrivalWire.decode(Reference.self, from: bytes) == expected else { throw ArrivalReceiveFailure.ownerBusy }
        } else if before != nil { throw ArrivalReceiveFailure.ownerBusy }
        try database.run("INSERT OR REPLACE INTO pinned_originals(id,partition_id,authored,identity_hash,wake_kind,envelope) VALUES(?,?,?,?,?,?)",
          [.text(id), .text(partition), .int(value.authored ? 1 : 0), .text(identityHash), wakeKind, .blob(data)])
      }
      // FULL synchronous SQLite commits before an independent read/decrypt comparison.
      guard let readback = try database.first("SELECT envelope FROM pinned_originals WHERE id=?", [.text(id)])?.data(0) else {
        throw ArrivalFailure.checksumMismatch
      }
      let reopened = try CloudArrivalWire.decode(Envelope.self, from: readback)
      let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: reopened.sealed), using: SymmetricKey(data: key), authenticating: aad(id, reopened))
      guard try CloudArrivalWire.decode(Reference.self, from: bytes) == value else { throw ArrivalFailure.checksumMismatch }
    }
  }

  public func retain(entry: ArrivalEntry,
    read: @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original {
    try await run { try await self.retainWork(entry, read: read) }
  }
  private func retainWork(_ entry: ArrivalEntry,
    read: @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original {
    try validate(entry)
    try await check(entry)
    let original = descriptor(entry), id = try identifier(original)
    guard busy.insert(id).inserted else { throw ArrivalReceiveFailure.ownerBusy }
    defer { busy.remove(id) }
    var reference: Reference
    if let held = try await load(id) {
      guard try identity(held.entry) == identity(entry), held.original == original else { throw ArrivalFailure.identityMismatch }
      if held.complete { try await check(entry); return try mutation { original } }
      reference = held
    } else {
      let stageId = try await stage.begin(original)
      let made = Reference(subject: subject, entry: entry, original: original, stageOriginal: original, stageId: stageId,
        accepted: 0, complete: false, sourceVerified: false, authored: false)
      do { try await save(made, expected: nil) }
      catch {
        let failure = error
        do { try await stage.abandon(stageId: stageId) }
        catch { throw Failure.cleanup }
        throw failure
      }
      reference = made
    }
    // Re-read the accepted prefix too: a changed mutable source cannot splice a new tail onto
    // a previously accepted prefix. Only a completed immutable pin can outlive its source.
    var offset: Int64 = 0, digest = SHA256()
    while offset < original.rawBytes {
      try await check(entry)
      let maximum = Int(min(Int64(CloudArrivalBundle.readBufferBytes), original.rawBytes - offset))
      let bytes: Data
      if reference.sourceVerified {
        bytes = try await stage.read(stageId: reference.stageId, offset: offset, maximumBytes: maximum)
      } else {
        bytes = try await read(offset, maximum)
        try await check(entry)
        guard !bytes.isEmpty, bytes.count <= maximum else { throw ArrivalFailure.invalidLayout }
        if offset < reference.accepted {
          let count = Int(min(Int64(bytes.count), reference.accepted - offset))
          let prefix = try await acceptedBytes(reference, offset: offset, count: count)
          guard prefix == bytes.prefix(count) else { throw ArrivalFailure.checksumMismatch }
        }
        if offset + Int64(bytes.count) > reference.accepted {
          try await stage.accept(stageId: reference.stageId, offset: offset, bytes: bytes)
        }
      }
      guard !bytes.isEmpty, bytes.count <= maximum else { throw ArrivalFailure.invalidLayout }
      digest.update(data: bytes)
      offset += Int64(bytes.count)
      if offset > reference.accepted {
        let previous = reference
        reference.accepted = offset
        try await save(reference, expected: previous)
      }
    }
    if !reference.sourceVerified {
      // Probe the actual source after its declared end, including an empty source.
      guard try await read(original.rawBytes, 1).isEmpty else { throw ArrivalFailure.invalidLayout }
      try await check(entry)
    }
    guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == original.rawSha256 else {
      throw ArrivalFailure.checksumMismatch
    }
    if !reference.sourceVerified {
      let previous = reference
      reference.sourceVerified = true
      try await save(reference, expected: previous)
    }
    let finished = try await stage.finish(stageId: reference.stageId)
    guard finished == reference.stageOriginal else { throw ArrivalFailure.identityMismatch }
    try await verify(reference)
    let previous = reference
    reference.complete = true
    try await save(reference, expected: previous)
    return original
  }

  private func acceptedBytes(_ reference: Reference, offset: Int64, count: Int) async throws -> Data {
    var bytes = Data()
    while bytes.count < count {
      try await check(reference.entry)
      let next = try await stage.read(stageId: reference.stageId, offset: offset + Int64(bytes.count), maximumBytes: count - bytes.count)
      guard !next.isEmpty, next.count <= count - bytes.count else { throw ArrivalFailure.invalidLayout }
      bytes.append(next)
    }
    return bytes
  }

  /// Independent digest of reopened accepted slices; never a comparison of echoed descriptors.
  private func verify(_ reference: Reference) async throws {
    var digest = SHA256(), offset: Int64 = 0
    while offset < reference.original.rawBytes {
      try await check(reference.entry)
      let maximum = Int(min(Int64(CloudArrivalBundle.readBufferBytes), reference.original.rawBytes - offset))
      let bytes = try await stage.read(stageId: reference.stageId, offset: offset, maximumBytes: maximum)
      guard !bytes.isEmpty, bytes.count <= maximum else { throw ArrivalFailure.invalidLayout }
      digest.update(data: bytes)
      offset += Int64(bytes.count)
    }
    guard try await stage.read(stageId: reference.stageId, offset: offset, maximumBytes: 1).isEmpty,
      digest.finalize().map({ String(format: "%02x", $0) }).joined() == reference.original.rawSha256
    else { throw ArrivalFailure.checksumMismatch }
  }

  public func read(_ original: ArrivalPinnedRangeStage.Original, offset: Int64, maximumBytes: Int) async throws -> Data {
    try await run { try await self.readWork(original, offset: offset, maximumBytes: maximumBytes) }
  }
  private func readWork(_ original: ArrivalPinnedRangeStage.Original, offset: Int64, maximumBytes: Int) async throws -> Data {
    try validate(original)
    guard offset >= 0, offset <= original.rawBytes, maximumBytes > 0 else { throw ArrivalFailure.invalidLayout }
    guard let reference = try await load(identifier(original)), reference.complete, reference.original == original,
      descriptor(reference.entry) == original else { throw ArrivalFailure.unavailable }
    try await check(reference.entry)
    let maximum = min(maximumBytes, CloudArrivalBundle.readBufferBytes)
    var bytes = Data()
    repeat {
      let part = try await stage.read(stageId: reference.stageId, offset: offset + Int64(bytes.count), maximumBytes: maximum - bytes.count)
      try await check(reference.entry)
      guard part.count <= maximum - bytes.count, Int64(part.count) <= original.rawBytes - offset - Int64(bytes.count),
        offset + Int64(bytes.count) == original.rawBytes || !part.isEmpty else { throw ArrivalFailure.invalidLayout }
      bytes.append(part)
    } while bytes.count < maximum && offset + Int64(bytes.count) < original.rawBytes
    return try mutation { bytes }
  }

  public func registerAuthored(entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) async throws {
    try await run { try await self.registerWork(entry, original: original) }
  }
  private func registerWork(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) async throws {
    try validate(entry)
    try validate(original)
    try await check(entry)
    // The actual kind author supplies the new metadata against its fresh head. The immutable
    // restored body may still name an older original: preserve that provenance, without copying
    // its raw stage or manufacturing parents/authors/times for the new restoration.
    let sourceId = try identifier(original), targetId = try identifier(descriptor(entry))
    let reserved = Set([sourceId, targetId])
    guard busy.isDisjoint(with: reserved) else { throw ArrivalReceiveFailure.ownerBusy }
    busy.formUnion(reserved)
    defer { busy.subtract(reserved) }
    guard let source = try await load(sourceId), source.complete else { throw ArrivalFailure.unavailable }
    guard source.original == original else { throw ArrivalFailure.identityMismatch }
    guard source.entry.recordId == entry.recordId, source.entry.kind == entry.kind,
      source.entry.projectId == entry.projectId, source.entry.rootId == entry.rootId,
      original.rawBytes == entry.rawBytes.value, original.rawSha256 == entry.rawSha256,
      original.storageClass == entry.storageClass, original.keyEpoch == entry.keyEpoch else { throw ArrivalFailure.identityMismatch }
    try await verify(source)
    let held = try await load(targetId)
    if let held {
      guard held.complete, held.original == descriptor(entry), try identity(held.entry) == identity(entry) else {
        throw ArrivalFailure.identityMismatch
      }
      if !held.authored {
        var registered = held
        registered.authored = true
        try await save(registered, expected: held)
      }
    } else {
      let registered = Reference(subject: subject, entry: entry, original: descriptor(entry), stageOriginal: source.stageOriginal,
        stageId: source.stageId, accepted: original.rawBytes, complete: true, sourceVerified: true, authored: true)
      try await save(registered, expected: nil)
    }
    try await check(entry)
    await changed(entry.kind)
  }

  /// Account source-queue/bootstrap use only. The caller MUST check unrestricted account reach
  /// before owner/index access, and install its existing synchronous grant check for final reads.
  /// Scoped callers keep their real scoped owner route; this helper cannot widen one to a project.
  public nonisolated func source(over owner: any ArrivalSourcePort,
    accountRead: @escaping @Sendable () async throws -> Void) -> any ArrivalSourcePort {
    AuthoredSource(owner: owner, content: self, accountRead: accountRead)
  }
  private struct AuthoredSource: ArrivalSourcePort {
    let owner: any ArrivalSourcePort
    let content: BackendArrivalOriginalContent
    let accountRead: @Sendable () async throws -> Void
    func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
      try await accountRead()
      try await content.check()
      let snapshot = try await owner.snapshot(projectId: projectId, kind: kind)
      try await accountRead()
      try await content.check()
      guard snapshot.scanComplete else { throw ArrivalReceiveFailure.incompleteScan }
      let rows = AuthoredRows(snapshot.entries, content: content, projectId: projectId, kind: kind, accountRead: accountRead)
      return .init(scanComplete: true, entries: AsyncThrowingStream(unfolding: { try await rows.next() }))
    }
    func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data {
      try await accountRead()
      if let original = try await content.retained(entry) {
        let bytes = try await content.read(original, offset: offset.value, maximumBytes: maximumBytes)
        try await accountRead()
        return try await content.authorizeRead(entry, bytes: bytes)
      }
      guard maximumBytes > 0, offset.value <= entry.rawBytes.value else { throw ArrivalFailure.invalidLayout }
      let maximum = min(maximumBytes, CloudArrivalBundle.readBufferBytes)
      let bytes = try await owner.read(entry: entry, offset: offset, maximumBytes: maximum)
      guard bytes.count <= maximum, Int64(bytes.count) <= entry.rawBytes.value - offset.value,
        offset.value == entry.rawBytes.value || !bytes.isEmpty else { throw ArrivalFailure.invalidLayout }
      try await accountRead()
      return try await content.authorizeRead(entry, bytes: bytes)
    }
  }
  private func authorizeRead(_ entry: ArrivalEntry, bytes: Data) async throws -> Data {
    try await check(entry)
    return try mutation { bytes }
  }
  private func authorizedEntry(_ entry: ArrivalEntry) async throws -> ArrivalEntry {
    try await check(entry)
    return try mutation { entry }
  }
  /// A supplier can reopen only the exact Entry association already accepted by this owner.
  public func original(for entry: ArrivalEntry) async throws -> ArrivalPinnedRangeStage.Original? {
    try await retained(entry)
  }
  private func retained(_ entry: ArrivalEntry) async throws -> ArrivalPinnedRangeStage.Original? {
    try validate(entry)
    try await check(entry)
    guard let held = try await load(identifier(descriptor(entry))) else { return nil }
    guard try identity(held.entry) == identity(entry), held.complete else { throw ArrivalFailure.identityMismatch }
    return held.original
  }
  private func nextAuthored(after: String, project: String?, kind: String) async throws -> (String, ArrivalEntry)? {
    try await check()
    let partition = try partition(kind: kind, project: project)
    let id = try mutation { try db().first("SELECT id FROM pinned_originals WHERE partition_id=? AND authored=1 AND id>? ORDER BY id LIMIT 1",
      [.text(partition), .text(after)])?.string(0) }
    guard let id else { return nil }
    guard let held = try await load(id), held.authored, held.entry.projectId == project, held.entry.kind == kind else {
      throw ArrivalFailure.identityMismatch
    }
    try await check(held.entry)
    return (id, held.entry)
  }
  private actor AuthoredRows {
    var iterator: AsyncThrowingStream<ArrivalEntry, Error>.Iterator?
    let content: BackendArrivalOriginalContent
    let project: String?
    let kind: String
    let accountRead: @Sendable () async throws -> Void
    var pulling = false
    var seen: [String: String] = [:]
    var after = ""
    init(_ stream: AsyncThrowingStream<ArrivalEntry, Error>, content: BackendArrivalOriginalContent, projectId: String?, kind: String,
      accountRead: @escaping @Sendable () async throws -> Void) {
      self.iterator = stream.makeAsyncIterator()
      self.content = content
      self.project = projectId
      self.kind = kind
      self.accountRead = accountRead
    }
    func next() async throws -> ArrivalEntry? {
      guard !pulling else { throw ArrivalReceiveFailure.ownerBusy }
      pulling = true
      defer { pulling = false }
      try await accountRead()
      try await content.check()
      if var iterator {
        let next = try await iterator.next(isolation: self)
        self.iterator = iterator
        if let next {
          guard next.kind == kind, next.projectId == project else { throw ArrivalFailure.identityMismatch }
          try await accountRead()
          try await content.check(next)
          let id = try content.identifier(content.descriptor(next))
          let identity = CloudSecretsCrypto.hash(try content.identity(next))
          if let old = seen[id], old != identity { throw ArrivalFailure.identityMismatch }
          seen[id] = identity
          return try await content.authorizedEntry(next)
        }
        self.iterator = nil
      }
      while let (id, entry) = try await content.nextAuthored(after: after, project: project, kind: kind) {
        try await accountRead()
        after = id
        let identity = CloudSecretsCrypto.hash(try content.identity(entry))
        if let old = seen[id] {
          guard old == identity else { throw ArrivalFailure.identityMismatch }
          continue
        }
        seen[id] = identity
        return try await content.authorizedEntry(entry)
      }
      return nil
    }
  }

  private func acknowledge(_ index: ArrivalVerifiedIndex) async throws {
    guard index.publication != nil else { return }
    try await run {
      for entry in index.entries where entry.removed == nil {
        try await self.acknowledgeEntry(entry)
      }
    }
  }
  private func acknowledgeEntry(_ entry: ArrivalEntry) async throws {
    try await check()
    let id = try identifier(descriptor(entry)), hash = CloudSecretsCrypto.hash(try identity(entry))
    guard !busy.contains(id) else { return }
    // This clears a wake hint only, not the encrypted authored reference, a raw pin, an owner
    // receipt or a placement fact. A protected-key wait must not block ordinary reception.
    _ = try mutation {
      try db().run("UPDATE pinned_originals SET authored=0 WHERE id=? AND identity_hash=? AND authored=1", [.text(id), .text(hash)])
    }
  }

  func replayAuthored() async throws {
    try await run {
      var after = "", kinds = Set<String>()
      while let next = try await self.replayRow(after: after) {
        after = next.0
        kinds.insert(next.1)
      }
      for kind in kinds.sorted() { try await self.check(); await self.changed(kind) }
    }
  }
  private func replayRow(after: String) async throws -> (String, String)? {
    try await check()
    // Wake hints contain only known protocol kinds; opening a protected root is deferred to
    // that actual source, which reports its own failed/waiting inventory through the batcher.
    let row = try mutation { try db().first("SELECT id,wake_kind FROM pinned_originals WHERE authored=1 AND wake_kind IS NOT NULL AND id>? ORDER BY id LIMIT 1", [.text(after)]) }
    guard let row else { return nil }
    guard let id = row.string(0), let kind = row.string(1), BackendArrivalCatalogRuntime.contentKinds.contains(kind) else {
      throw ArrivalFailure.checksumMismatch
    }
    return (id, kind)
  }

  private func closeIndex() {
    database?.close()
    database = nil
    writer = nil
  }

  public func stop() async {
    guard !stopped else {
      if !operations.isEmpty { await withCheckedContinuation { draining.append($0) } }
      return
    }
    attached.invalidate()
    stopped = true
    for cancel in operations.values { cancel() }
    if !operations.isEmpty { await withCheckedContinuation { draining.append($0) } }
    closeIndex()
    // G53 owns the shared G06 stage/transfer observers. Retained and crash-pending encrypted
    // slices survive this adapter's stop; abandoning them here would destroy restart recovery.
  }
}
