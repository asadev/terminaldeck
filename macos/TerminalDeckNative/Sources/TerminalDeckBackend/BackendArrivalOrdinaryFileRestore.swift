import Foundation
import TerminalDeckNativeCore

/// An adapter to W1's retained placer and its keeper, never a second file owner.
public enum BackendArrivalOrdinaryFileRestore {
  /// Dependency scope only. Files still acquires the real writer and both lifetimes at each
  /// synchronous mutation; the presence of this value is deliberately not a lease.
  struct Owner: Sendable {
    let account: CloudArrivalWriteLifetime
    let check: @Sendable () async throws -> Void
    let files: BackendArrivalB1FileAuthority
    let placement: BackendArrivalW1Projects.Files
    let content: Originals
    let stage: ArrivalPinnedRangeStage
    let active: CloudArrivalWriteLifetime
  }
  /// Internal test ports exercise the adapter with scratch originals. Production construction
  /// wraps only Engine.arrivalContent(), never a per-factory attach or a second raw supplier.
  struct Originals: Sendable {
    let read: @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data
    let retain: @Sendable (ArrivalEntry, @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original
    let registerAuthored: @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void
    init(_ content: BackendArrivalOriginalContent) {
      read = { try await content.read($0, offset: $1, maximumBytes: $2) }
      retain = { try await content.retain(entry: $0, read: $1) }
      registerAuthored = { try await content.registerAuthored(entry: $0, original: $1) }
    }
    init(read: @escaping @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data,
      retain: @escaping @Sendable (ArrivalEntry, @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original,
      registerAuthored: @escaping @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void) {
      self.read = read; self.retain = retain; self.registerAuthored = registerAuthored
    }
  }
  @TaskLocal static var owner: Owner?

  public static func restore(entry: ArrivalEntry,
    original: ArrivalPinnedRangeStage.Original, destination: URL,
    files: BackendArrivalB1FileAuthority, stage: ArrivalPinnedRangeStage,
    lifetime: CloudArrivalWriteLifetime) async throws -> ArrivalPlacementReceipt {
    guard let owner, owner.files === files, owner.stage === stage,
      owner.account === lifetime else { throw ArrivalFailure.unavailable }
    try await owner.check()
    try owner.active.check()
    _ = try BackendArrivalProjects.ordinaryShape(entry)
    guard entry.removed == nil, original.storageClass == entry.storageClass,
      original.keyEpoch == entry.keyEpoch, original.rawBytes == entry.rawBytes.value,
      original.rawSha256 == entry.rawSha256 else { throw ArrivalFailure.identityMismatch }
    try await owner.placement.requireDestination(entry, destination: destination)

    // The shared content owner verifies immutable source/original identity. Replaying a stage
    // never obtains bytes from whatever happens to be at the live destination now.
    let handle = try await stage.begin(original)
    do {
      var offset: Int64 = 0
      while offset < original.rawBytes {
        try await owner.check()
        try owner.active.check()
        let count = Int(min(Int64(CloudArrivalBundle.readBufferBytes), original.rawBytes - offset))
        let bytes = try await owner.content.read(original, offset, count)
        guard bytes.count == count else { throw ArrivalReceiveFailure.incompleteScan }
        try await stage.accept(stageId: handle, offset: offset, bytes: bytes)
        offset += Int64(bytes.count)
      }
      // Also authenticate zero-byte originals through G05; an empty stage alone cannot
      // prove that this source/original identity exists in the retained account custody.
      guard try await owner.content.read(original, original.rawBytes, 1).isEmpty else { throw ArrivalFailure.identityMismatch }
      guard try await stage.finish(stageId: handle) == original else { throw ArrivalFailure.identityMismatch }
      // A restoration is a genuinely authored head with retained original bytes. The common
      // owner binds that head before any destination mutation or source notification.
      let authored = try await owner.content.retain(entry) { offset, maximum in
        try await stage.read(stageId: handle, offset: offset, maximumBytes: maximum)
      }
      guard authored.rawBytes == entry.rawBytes.value, authored.rawSha256 == entry.rawSha256,
        authored.storageClass == entry.storageClass, authored.keyEpoch == entry.keyEpoch else { throw ArrivalFailure.identityMismatch }
      try await owner.placement.stage(entry: entry)
      offset = 0
      while offset < authored.rawBytes {
        let count = Int(min(Int64(CloudArrivalBundle.readBufferBytes), authored.rawBytes - offset))
        let bytes = try await stage.read(stageId: handle, offset: offset, maximumBytes: count)
        guard bytes.count == count else { throw ArrivalReceiveFailure.incompleteScan }
        try await owner.placement.write(entry: entry, offset: ArrivalCounter(offset), bytes: bytes)
        offset += Int64(bytes.count)
      }
      try await owner.placement.prepareHistory(entry: entry, original: authored)
      let receipt = try await owner.placement.verifyAndCommit(entry: entry)
      try await owner.check()
      try owner.active.check()
      try await owner.content.registerAuthored(entry, authored)
      try await owner.placement.historyAuthored(entry: entry, original: authored)
      try await stage.abandon(stageId: handle)
      return receipt
    } catch {
      // A failed placement keeps W1's prepared/placed record and the pinned original. On
      // cancellation only this invocation's receive handle is drained, never the shared stage.
      let primary = error
      if primary is CancellationError {
        do { try await stage.abandon(stageId: handle) }
        catch { throw CleanupFailure(primary: primary, cleanup: error) }
      }
      throw primary
    }
  }

  struct CleanupFailure: Error {
    let primary: any Error
    let cleanup: any Error
  }

  /// Common publisher acceptance is fsynced by the same source owner before its exact
  /// acknowledgement. Retrying after a crash reuses the accepted service time and request.
  static func acknowledgePublication(requestId: String, ownerId: String, sourceId: String,
    entry: ArrivalEntry, files: BackendArrivalB1FileAuthority, lifetime: CloudArrivalWriteLifetime,
    publisher: BackendArrivalCatalogPublisher,
    record: @Sendable (ArrivalIndexPublished) throws -> Void,
    acknowledged: @Sendable (ArrivalIndexPublished) throws -> Void) async throws {
    try CloudArrivalWire.uuid(requestId)
    guard !ownerId.isEmpty, !sourceId.isEmpty else { throw ArrivalFailure.identityMismatch }
    let reservation = try await files.reserveArrivalOwner(sourceId: sourceId, entry: entry, lifetime: lifetime)
    do {
      guard let receipt = try await publisher.acceptedPublication(requestId: requestId), receipt.requestId == requestId else {
        throw BackendArrivalW8Delete.Failure.unavailable
      }
      try reservation.withCommit { try record(receipt) }
      try await publisher.acknowledgePublication(requestId: requestId, ownerId: ownerId)
      try reservation.withCommit { try acknowledged(receipt) }
      await reservation.release()
    } catch {
      await reservation.release()
      throw error
    }
  }

  /// Durable metadata in the EXISTING keeper connection. Its owning actor calls these methods
  /// inside its actual Exclusion/reservation and final account/attachment/grant commit. No
  /// filesystem or publisher work occurs during construction, including off/legacy factories.
  struct History {
    struct Restoration: Codable, Equatable, Sendable {
      let selected: ArrivalEntry
      let entry: ArrivalEntry
      let original: ArrivalPinnedRangeStage.Original
      let group: String
      var request: ArrivalPublishIndexRequest?
      var placed: Bool
      var authored: Bool
      var publication: ArrivalIndexPublished?
      var acknowledged: Bool
    }
    let database: BackendCloudBrainFilesDatabase
    let keeper: BackendCloudVersionKeeper

    func install() throws {
      try database.exec("""
        CREATE TABLE IF NOT EXISTS arrival_file_bodies(record_id TEXT NOT NULL,version_id TEXT NOT NULL,original BLOB NOT NULL,
          PRIMARY KEY(record_id,version_id));
        CREATE TABLE IF NOT EXISTS arrival_file_restores(record_id TEXT NOT NULL,version_id TEXT NOT NULL,body BLOB NOT NULL,
          PRIMARY KEY(record_id,version_id));
        """)
    }
    func remember(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) throws {
      _ = try BackendArrivalProjects.ordinaryShape(entry)
      guard entry.removed == nil, entry.rawBytes.value == original.rawBytes,
        entry.rawSha256 == original.rawSha256, entry.storageClass == original.storageClass,
        entry.keyEpoch == original.keyEpoch else { throw ArrivalFailure.identityMismatch }
      let body = try CloudWire.canonical(entry), pinned = try CloudWire.canonical(original)
      try database.transaction {
        if let saved = try database.first("SELECT body FROM arrival_file_entries WHERE record_id=? AND version_id=?",
          [.text(entry.recordId), .text(entry.versionId)])?.data(0), saved != body { throw CloudFailure.idReused }
        if let saved = try database.first("SELECT original FROM arrival_file_bodies WHERE record_id=? AND version_id=?",
          [.text(entry.recordId), .text(entry.versionId)])?.data(0), saved != pinned { throw CloudFailure.idReused }
        try database.run("INSERT OR IGNORE INTO arrival_file_entries(record_id,version_id,body) VALUES (?,?,?)",
          [.text(entry.recordId), .text(entry.versionId), .blob(body)])
        try database.run("INSERT OR IGNORE INTO arrival_file_bodies(record_id,version_id,original) VALUES (?,?,?)",
          [.text(entry.recordId), .text(entry.versionId), .blob(pinned)])
      }
    }
    /// A false manual capability is refused before looking up any historical entry or body.
    func original(for entry: ArrivalEntry, allowBin: Bool) throws -> ArrivalPinnedRangeStage.Original {
      guard allowBin else { throw BackendArrivalW8Delete.Failure.manualOnly }
      guard let row = try database.first("SELECT e.body,b.original FROM arrival_file_entries e JOIN arrival_file_bodies b USING(record_id,version_id) WHERE e.record_id=? AND e.version_id=?",
        [.text(entry.recordId), .text(entry.versionId)]), let body = row.data(0), let original = row.data(1),
        body == (try CloudWire.canonical(entry)) else { throw BackendArrivalW8Delete.Failure.invalidHistory }
      return try JSONDecoder().decode(ArrivalPinnedRangeStage.Original.self, from: original)
    }
    func prepare(selected: ArrivalEntry, entry: ArrivalEntry, current: ArrivalEntry,
      group: String, allowBin: Bool) throws -> Restoration {
      guard allowBin else { throw BackendArrivalW8Delete.Failure.manualOnly }
      try CloudArrivalWire.uuid(group)
      try entry.validate()
      guard selected.removed == nil, entry.removed == nil, current.removed != nil,
        selected.recordId == entry.recordId, current.recordId == entry.recordId,
        selected.kind == entry.kind, current.kind == entry.kind,
        selected.path == entry.path, current.path == entry.path,
        selected.payload == entry.payload, selected.storageClass == entry.storageClass,
        selected.keyEpoch == entry.keyEpoch, selected.rawBytes == entry.rawBytes,
        selected.rawSha256 == entry.rawSha256, selected.normalizedSha256 == entry.normalizedSha256,
        entry.versionId != selected.versionId, entry.slices.isEmpty, entry.parents.contains(current.versionId) else {
        throw BackendArrivalW8Delete.Failure.changed
      }
      let original = try original(for: selected, allowBin: true)
      let record = Restoration(selected: selected, entry: entry, original: original, group: group, request: nil,
        placed: false, authored: false, publication: nil, acknowledged: false)
      if let held = try restoration(entry) {
        guard held.selected == selected, held.entry == entry, held.original == original,
          held.group == group else { throw CloudFailure.idReused }
        return held
      }
      try save(record)
      return record
    }
    func placed(_ entry: ArrivalEntry, receipt: ArrivalPlacementReceipt,
      authored: ArrivalPinnedRangeStage.Original) throws {
      guard var record = try restoration(entry), record.entry == entry,
        receipt.recordId == entry.recordId, receipt.versionId == entry.versionId,
        receipt.rawSha256 == entry.rawSha256, receipt.normalizedSha256 == entry.normalizedSha256 else {
        throw ArrivalReceiveFailure.ownerVerification
      }
      try remember(entry, original: authored)
      record.placed = true
      record.authored = true
      try save(record)
    }
    /// Must be called from the common publisher's durable prepare handoff, before sending.
    /// Neither a removal group nor a fabricated UUID is the publisher's request identity.
    func expectPublication(entry: ArrivalEntry, request: ArrivalPublishIndexRequest) throws {
      try CloudArrivalWire.uuid(request.requestId)
      guard request.scope == "account", request.projectId == nil, request.deleteIntent == nil,
        request.parentGeneration.value < Int64.max else { throw BackendArrivalW8Delete.Failure.invalidHistory }
      try request.inventory.validate()
      try CloudArrivalWire.hash(request.descriptorHash)
      guard var record = try restoration(entry), record.entry == entry,
        record.placed, record.authored else { throw BackendArrivalW8Delete.Failure.changed }
      if let held = record.request, held != request { throw CloudFailure.idReused }
      record.request = request
      try save(record)
    }
    func recordPublication(entry: ArrivalEntry, receipt: ArrivalIndexPublished) throws {
      guard var record = try restoration(entry), record.entry == entry,
        record.placed, record.authored, let request = record.request, receipt.v == 2, receipt.requestId == request.requestId,
        receipt.parentGeneration == request.parentGeneration, receipt.generation.value == request.parentGeneration.value + 1,
        receipt.descriptorHash == request.descriptorHash, receipt.inventory == request.inventory, receipt.sequence.value > 0,
        receipt.committedAt > 0 else { throw BackendArrivalW8Delete.Failure.invalidHistory }
      if let held = record.publication, held != receipt { throw CloudFailure.idReused }
      record.publication = receipt
      try save(record)
    }
    func acknowledged(entry: ArrivalEntry, receipt: ArrivalIndexPublished) throws {
      guard var record = try restoration(entry), record.entry == entry,
        record.publication == receipt else { throw BackendArrivalW8Delete.Failure.invalidHistory }
      record.acknowledged = true
      try save(record)
    }
    func pending(allowBin: Bool) throws -> [Restoration] {
      guard allowBin else { throw BackendArrivalW8Delete.Failure.manualOnly }
      return try database.rows("SELECT body FROM arrival_file_restores ORDER BY record_id,version_id").map { row in
        guard let bytes = row.data(0) else { throw ArrivalFailure.invalidWire }
        return try JSONDecoder().decode(Restoration.self, from: bytes)
      }.filter { !$0.acknowledged }
    }
    func restoration(_ entry: ArrivalEntry) throws -> Restoration? {
      guard let bytes = try database.first("SELECT body FROM arrival_file_restores WHERE record_id=? AND version_id=?",
        [.text(entry.recordId), .text(entry.versionId)])?.data(0) else { return nil }
      return try JSONDecoder().decode(Restoration.self, from: bytes)
    }
    private func save(_ record: Restoration) throws {
      try database.run("INSERT OR REPLACE INTO arrival_file_restores(record_id,version_id,body) VALUES (?,?,?)",
        [.text(record.entry.recordId), .text(record.entry.versionId), .blob(try CloudWire.canonical(record))])
    }

  }
}
