import CryptoKit
import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore
import WebKit

/// G65 has no independent browser, profile registry, plaintext cache or publication owner.
/// The caller supplies a projection of its retained writer for this one operation. The task
/// local transports that projection; only G28 and Owner's final commit acquire authority.
@MainActor
enum NativeArrivalWebKitImport {
  typealias Site = NativeArrivalB7SiteValues

  enum Reason: String, Codable, Sendable {
    case incompleteStream, invalidSchema, unsupportedGenerator, unsupportedValue
    case binaryMaterialUnavailable, independentReadback, archiveUnsupported
    case blobNotSupported, fileNotSupported, hostValueNotSupported
    case originContextUnavailable, nativeWriteFailed
  }

  /// Carries only an exact origin and a fixed diagnostic, never a row, key, value or native
  /// exception description. The existing progress owner must count this site as not arrived.
  struct NotCarried: Error, Equatable, Sendable {
    let site: String?
    let reason: Reason
  }

  enum Failure: Error, Equatable, Sendable {
    case ownerUnavailable, wrongBinding, wrongOriginal, staleRevision, invalidReceipt
    case rollbackFailed, cleanupFailed
  }

  struct Previous: Sendable {
    let original: ArrivalPinnedRangeStage.Original
    let stream: Site.Stream
  }

  /// These are operations of the SAME native writer, not a substitute production store.
  /// retainPrevious must retain a complete, reopened, protected original before prepare.
  /// prepare durably binds both originals and expected revision before ANY WebKit mutation.
  /// replace drains every issued request even on cancellation. commit runs synchronously
  /// under the actual writer's lease and rechecks account, attachment, profile, marks,
  /// choices, original caller grants and expected head there. Rollback is the reservation's
  /// cleanup authority: it remains usable after revocation, but can restore only its prior cut.
  @MainActor protocol Owner: AnyObject, Sendable {
    func retainPrevious(profileID: String, expectedRevision: String) async throws -> Previous
    func prepare(incoming: Verified, previous: Verified,
      authority: BackendArrivalW5Browser.Authority) async throws -> UUID
    func replace(_ reservation: UUID, incoming: Verified,
      authority: BackendArrivalW5Browser.Authority) async throws
    func reopen(_ reservation: UUID) async throws -> Site.Stream
    func commit(_ reservation: UUID, entry: ArrivalEntry, expectedRevision: String,
      authority: BackendArrivalW5Browser.Authority) throws -> ArrivalPlacementReceipt
    func rollback(_ reservation: UUID, previous: Verified) async throws
    func reopenPrevious(_ reservation: UUID) async throws -> Site.Stream
    /// Removes only this reservation's pending state. Replaced originals remain with its
    /// existing keeper for the decided retention period, including after successful placement.
    func release(_ reservation: UUID) async throws
  }

  /// A verified replayable stream in the engine's protected range stage. The initializer is
  /// private so an owner cannot turn an unverified stream into a successful readback fact.
  struct Verified: Sendable {
    let profileID: String
    let revision: String
    let original: ArrivalPinnedRangeStage.Original
    let summary: Summary
    private let stage: ArrivalPinnedRangeStage
    fileprivate let stageID: String

    fileprivate init(profileID: String, revision: String,
      original: ArrivalPinnedRangeStage.Original, summary: Summary,
      stage: ArrivalPinnedRangeStage, stageID: String) {
      self.profileID = profileID
      self.revision = revision
      self.original = original
      self.summary = summary
      self.stage = stage
      self.stageID = stageID
    }

    func stream() -> Site.Stream {
      .init(profileID: profileID, revision: revision,
        frames: Site.decode(profileID: profileID, revision: revision) { [stage, stageID] offset, maximum in
          try await stage.read(stageId: stageID, offset: offset, maximumBytes: maximum)
        })
    }
  }

  @MainActor struct Binding: Sendable {
    let bridge: NativeBrowserDataBridge
    let authority: BackendArrivalW5Browser.Authority
    let entry: ArrivalEntry
    let original: ArrivalPinnedRangeStage.Original
    let expectedRevision: String
    let owner: any Owner
    let transaction: @MainActor @Sendable
      (@escaping @MainActor @Sendable () async throws -> ArrivalPlacementReceipt) async throws -> ArrivalPlacementReceipt

    /// Internal assembly is explicit because G65's frozen signature contains a bridge, not
    /// its composition owner. Construct only after authenticated enabled-account admission.
    init(browser: NativeCompositionBrowser, bridge: NativeBrowserDataBridge,
      authority: BackendArrivalW5Browser.Authority, entry: ArrivalEntry,
      original: ArrivalPinnedRangeStage.Original, expectedRevision: String, owner: any Owner) throws {
      guard browser.dataBridge === bridge else { throw Failure.wrongBinding }
      self.bridge = bridge
      self.authority = authority
      self.entry = entry
      self.original = original
      self.expectedRevision = expectedRevision
      self.owner = owner
      let record = try BackendArrivalBrowser.record(entry)
      transaction = { operation in
        try await browser.arrivalWithProfileTransaction(profileID: record.profileId,
          lifetime: authority.lifetime, operation: operation)
      }
    }

    /// Injected owner reservations are used by scratch tests. There is no default transaction
    /// and no production construction of a fixture or independent writer beside the browser.
    init(bridge: NativeBrowserDataBridge, authority: BackendArrivalW5Browser.Authority,
      entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original,
      expectedRevision: String, owner: any Owner,
      transaction: @escaping @MainActor @Sendable
        (@escaping @MainActor @Sendable () async throws -> ArrivalPlacementReceipt) async throws -> ArrivalPlacementReceipt) {
      self.bridge = bridge
      self.authority = authority
      self.entry = entry
      self.original = original
      self.expectedRevision = expectedRevision
      self.owner = owner
      self.transaction = transaction
    }
  }

  @TaskLocal static var binding: Binding?

  static func place(_ payload: Site.Payload, profileID: String, bridge: NativeBrowserDataBridge,
    stage: ArrivalPinnedRangeStage,
    authority: BackendArrivalW5Browser.Authority) async throws -> ArrivalPlacementReceipt {
    try await authority.check()
    guard let binding else { throw Failure.ownerUnavailable }
    guard binding.bridge === bridge, binding.authority === authority else { throw Failure.wrongBinding }
    try validate(binding, profileID: profileID)
    switch payload {
    case .sealedProfileArchive(let archivedProfile, _, _):
      guard archivedProfile == profileID else { throw Failure.wrongBinding }
      // Decker's 26 Nov probe ruling supersedes the original Q2 fallback: the tested
      // public API cannot archive IndexedDB. Never try a live database directory copy.
      throw NotCarried(site: nil, reason: .archiveUnsupported)
    case .logical(let stream):
      guard stream.profileID == profileID, stream.revision == binding.entry.versionId else {
        throw Failure.wrongOriginal
      }
      return try await binding.transaction {
        try await BackendArrivalW5Browser.$mutationAuthority.withValue(authority) {
          try await placeLogical(stream, binding: binding, stage: stage)
        }
      }
    }
  }

  private static func validate(_ binding: Binding, profileID: String) throws {
    try binding.entry.validate()
    let record = try BackendArrivalBrowser.record(binding.entry)
    let original = binding.original
    guard BackendBrowserProfiles.validID(profileID), record.profileId == profileID,
      record.recordType == .siteData, binding.entry.removed == nil,
      binding.entry.storageClass == .secrets, !binding.expectedRevision.isEmpty else {
      throw Failure.wrongBinding
    }
    guard !original.sourceId.isEmpty, original.originalId == binding.entry.versionId,
      original.rawBytes == binding.entry.rawBytes.value,
      original.rawSha256 == binding.entry.rawSha256,
      original.storageClass == binding.entry.storageClass,
      original.keyEpoch == binding.entry.keyEpoch else { throw Failure.wrongOriginal }
    if let entry = BackendArrivalW5Browser.importedEntry, entry != binding.entry { throw Failure.wrongOriginal }
    if let current = CloudArrivalWriteLifetime.current, current !== binding.authority.lifetime {
      throw Failure.wrongBinding
    }
  }

  private static func placeLogical(_ stream: Site.Stream, binding: Binding,
    stage: ArrivalPinnedRangeStage) async throws -> ArrivalPlacementReceipt {
    let authority = binding.authority
    let owner = binding.owner
    var stages: [String] = []
    var reservation: UUID?
    var prior: Verified?
    do {
      try await authority.check()
      let incoming = try await retain(stream, original: binding.original, stage: stage, stages: &stages)
      try await authority.check()
      let previous = try await owner.retainPrevious(profileID: stream.profileID,
        expectedRevision: binding.expectedRevision)
      guard previous.stream.profileID == stream.profileID,
        previous.stream.revision == binding.expectedRevision,
        previous.original.originalId == binding.expectedRevision,
        previous.original.sourceId == binding.original.sourceId,
        previous.original.storageClass == .secrets else { throw Failure.staleRevision }
      let retained = try await retain(previous.stream, original: previous.original, stage: stage, stages: &stages)
      prior = retained
      try await authority.check()
      let token = try await owner.prepare(incoming: incoming, previous: retained, authority: authority)
      reservation = token
      try await authority.check()
      try await owner.replace(token, incoming: incoming, authority: authority)
      let actual = try await owner.reopen(token)
      try await verify(actual, against: incoming)
      try await authority.check()
      // Owner.commit must acquire its REAL lease; withMutation here would only manufacture
      // a second guard and could recursively acquire a lifetime the writer already holds.
      let receipt = try owner.commit(token, entry: binding.entry,
        expectedRevision: binding.expectedRevision, authority: authority)
      guard receipt.recordId == binding.entry.recordId, receipt.versionId == binding.entry.versionId,
        receipt.rawSha256 == binding.entry.rawSha256,
        receipt.normalizedSha256 == binding.entry.normalizedSha256 else { throw Failure.invalidReceipt }
      try await owner.release(token)
      reservation = nil
      try await abandon(stages, stage: stage)
      stages.removeAll()
      return receipt
    } catch {
      let failure = error
      // An awaited child cleanup task does not inherit cancellation. It cannot escape the
      // held G28 operation; account/profile retirement must drain it before releasing G28.
      let token = reservation
      let previous = prior
      let cleanupStages = stages
      let cleanup = Task { @MainActor in
        var rollbackFailed = false
        if let token, let previous {
          do {
            try await owner.rollback(token, previous: previous)
            let restored = try await owner.reopenPrevious(token)
            try await verify(restored, against: previous)
          } catch { rollbackFailed = true }
          if !rollbackFailed {
            do { try await owner.release(token) } catch { throw Failure.cleanupFailed }
          }
        }
        // A failed rollback retains both protected stages for the actual owner's durable
        // recovery record. Destroying the only prior bytes here would defeat recovery.
        if rollbackFailed { throw Failure.rollbackFailed }
        try await abandon(cleanupStages, stage: stage)
      }
      do { try await cleanup.value } catch { throw error }
      throw failure
    }
  }

  private actor RangeSink {
    let stage: ArrivalPinnedRangeStage
    let id: String
    var offset: Int64 = 0
    init(stage: ArrivalPinnedRangeStage, id: String) { self.stage = stage; self.id = id }
    func append(_ bytes: Data) async throws {
      guard !bytes.isEmpty else { return }
      // The codec owns frame boundaries, the common range owner owns slice bounds. Never
      // assume a long localStorage value fits into one read-buffer-sized stage acceptance.
      var position = 0
      while position < bytes.count {
        let count = min(bytes.count - position, CloudArrivalBundle.readBufferBytes)
        let (next, overflow) = offset.addingReportingOverflow(Int64(count))
        guard !overflow else { throw BackendArrivalB7Failure.invalidContent }
        try await stage.accept(stageId: id, offset: offset, bytes: bytes.subdata(in: position..<(position + count)))
        offset = next
        position += count
      }
    }
  }

  private static func retain(_ stream: Site.Stream, original: ArrivalPinnedRangeStage.Original,
    stage: ArrivalPinnedRangeStage, stages: inout [String]) async throws -> Verified {
    guard original.storageClass == .secrets, original.originalId == stream.revision else { throw Failure.wrongOriginal }
    let id = try await stage.begin(original)
    stages.append(id)
    let sink = RangeSink(stage: stage, id: id)
    try await Site.encode(stream) { bytes in try await sink.append(bytes) }
    guard try await stage.finish(stageId: id) == original else { throw Failure.wrongOriginal }
    let reopened = Site.Stream(profileID: stream.profileID, revision: stream.revision,
      frames: Site.decode(profileID: stream.profileID, revision: stream.revision) { offset, maximum in
        try await stage.read(stageId: id, offset: offset, maximumBytes: maximum)
      })
    let summary = try await inspect(reopened)
    return .init(profileID: stream.profileID, revision: stream.revision, original: original,
      summary: summary, stage: stage, stageID: id)
  }

  private static func verify(_ stream: Site.Stream, against expected: Verified) async throws {
    guard stream.profileID == expected.profileID, stream.revision == expected.revision else { throw Failure.wrongBinding }
    let observed = try await inspect(stream)
    guard observed == expected.summary else {
      let site = expected.summary.origins.first { observed.siteDigests[$0] != expected.summary.siteDigests[$0] }
        ?? observed.origins.first { expected.summary.siteDigests[$0] == nil }
        ?? expected.summary.origins.first
      throw NotCarried(site: site, reason: .independentReadback)
    }
  }

  private static func abandon(_ ids: [String], stage: ArrivalPinnedRangeStage) async throws {
    var failed = false
    for id in ids {
      do { try await stage.abandon(stageId: id) } catch { failed = true }
    }
    if failed { throw Failure.cleanupFailed }
  }

  struct Summary: Equatable, Sendable {
    let origins: [String]
    let siteDigests: [String: String]
    let localValues: Int64
    let databases: Int64
    let stores: Int64
    let indexes: Int64
    let rows: Int64
    let digest: String
  }

  static func inspect(_ stream: Site.Stream) async throws -> Summary {
    guard BackendBrowserProfiles.validID(stream.profileID), !stream.revision.isEmpty else { throw Failure.wrongBinding }
    var validator = Validator()
    for try await frame in stream.frames {
      try Task.checkCancellation()
      try validator.accept(frame)
    }
    return try validator.finish()
  }

  /// Only schema/name metadata is retained here; rows and binary contents remain streamed.
  /// Duplicate primary keys are refused by the native writer's add operation, not by an
  /// ever-growing process-memory set of every row key.
  struct Validator {
    private struct StoreShape {
      let keyPath: Site.KeyPath
      let autoIncrement: Bool
      let next: Double?
      var indexes: Set<Data> = []
      var hasRows = false
    }
    private var active: String?
    private var originNames: Set<String> = []
    private var orderedOrigins: [String] = []
    private var localNames: Set<Data> = []
    private var databases: [Data: [Data: StoreShape]] = [:]
    private var completed = false
    private var hash = SHA256()
    private var siteHash = SHA256()
    private var siteDigests: [String: String] = [:]
    private var localCount: Int64 = 0
    private var databaseCount: Int64 = 0
    private var storeCount: Int64 = 0
    private var indexCount: Int64 = 0
    private var rowCount: Int64 = 0
    private var codec = Site.FrameValidator()

    mutating func accept(_ frame: Site.Frame) throws {
      guard !completed else { throw NotCarried(site: active, reason: .incompleteStream) }
      switch frame {
      case .origin(let origin):
        guard active == nil, BackendBrowserPasswords.origin(origin) == origin,
          originNames.insert(origin).inserted else { throw NotCarried(site: active, reason: .invalidSchema) }
        active = origin
        siteHash = SHA256()
        orderedOrigins.append(origin)
        localNames.removeAll(keepingCapacity: true)
        databases.removeAll(keepingCapacity: true)
      case .localStorage(let origin, let key, _):
        try require(origin)
        guard localNames.insert(Data(key.utf8)).inserted else { throw NotCarried(site: active, reason: .invalidSchema) }
        try Self.add(&localCount)
      case .database(let origin, let name, let version):
        try require(origin)
        guard version > 0, version <= 9_007_199_254_740_991,
          databases[Data(name.utf8)] == nil else { throw NotCarried(site: active, reason: .invalidSchema) }
        databases[Data(name.utf8)] = [:]
        try Self.add(&databaseCount)
      case .store(let origin, let database, let name, let keyPath, let autoIncrement, let next):
        try require(origin)
        guard var stores = databases[Data(database.utf8)], stores[Data(name.utf8)] == nil else {
          throw NotCarried(site: active, reason: .invalidSchema)
        }
        if autoIncrement {
          guard let next, next.isFinite, next >= 1, next.rounded() == next,
            next <= 9_007_199_254_740_992 else { throw NotCarried(site: active, reason: .unsupportedGenerator) }
          switch keyPath {
          case .compound, .compoundUTF16, .string(""): throw NotCarried(site: active, reason: .invalidSchema)
          case .stringUTF16(let units) where units.isEmpty: throw NotCarried(site: active, reason: .invalidSchema)
          case .none, .string, .stringUTF16: break
          }
        } else if next != nil { throw NotCarried(site: active, reason: .invalidSchema) }
        stores[Data(name.utf8)] = .init(keyPath: keyPath, autoIncrement: autoIncrement, next: next)
        databases[Data(database.utf8)] = stores
        try Self.add(&storeCount)
      case .index(let origin, let database, let store, let index):
        try require(origin)
        guard var shape = databases[Data(database.utf8)]?[Data(store.utf8)], !shape.hasRows,
          shape.indexes.insert(Data(index.name.utf8)).inserted else { throw NotCarried(site: active, reason: .invalidSchema) }
        if case .none = index.keyPath { throw NotCarried(site: active, reason: .invalidSchema) }
        if index.multiEntry {
          switch index.keyPath {
          case .compound, .compoundUTF16: throw NotCarried(site: active, reason: .invalidSchema)
          case .none, .string, .stringUTF16: break
          }
        }
        databases[Data(database.utf8)]?[Data(store.utf8)] = shape
        try Self.add(&indexCount)
      case .row(let origin, let database, let store, let row):
        try require(origin)
        guard var shape = databases[Data(database.utf8)]?[Data(store.utf8)] else {
          throw NotCarried(site: active, reason: .invalidSchema)
        }
        try row.key.validate()
        try row.value.validate()
        for node in row.value.nodes {
          switch node {
          case .object, .objectUTF16, .array, .map, .set, .date, .regexp, .regexpUTF16, .buffer, .view: break
          case .blob: throw NotCarried(site: active, reason: .blobNotSupported)
          case .file, .fileUTF16: throw NotCarried(site: active, reason: .fileNotSupported)
          case .arrayProperties, .imageData: throw NotCarried(site: active, reason: .hostValueNotSupported)
          }
        }
        if shape.autoIncrement, let next = shape.next, case .number(let key) = row.key,
          key >= next { throw NotCarried(site: active, reason: .invalidSchema) }
        shape.hasRows = true
        databases[Data(database.utf8)]?[Data(store.utf8)] = shape
        try Self.add(&rowCount)
      case .endOrigin(let origin):
        try require(origin)
        active = nil
        localNames.removeAll(keepingCapacity: true)
        databases.removeAll(keepingCapacity: true)
      case .complete:
        guard active == nil else { throw NotCarried(site: active, reason: .incompleteStream) }
        completed = true
      case .content, .endContent:
        try codec.accept(frame)
        // Rows fingerprint authenticated handle contents, independent of transport chunking.
        return
      case .utf16, .notCarried, .incomplete, .unavailableSite:
        throw NativeArrivalWebKitImport.unsupported(frame)
      }
      try codec.accept(frame)
      let bytes = try NativeArrivalWebKitImport.fingerprint(frame)
      var length = UInt64(bytes.count).bigEndian
      withUnsafeBytes(of: &length) { hash.update(data: Data($0)) }
      hash.update(data: bytes)
      if case .complete = frame { return }
      withUnsafeBytes(of: &length) { siteHash.update(data: Data($0)) }
      siteHash.update(data: bytes)
      if case .endOrigin(let origin) = frame {
        siteDigests[origin] = siteHash.finalize().map { String(format: "%02x", $0) }.joined()
      }
    }

    func finish() throws -> Summary {
      guard completed, active == nil else { throw NotCarried(site: active, reason: .incompleteStream) }
      try codec.finish()
      return .init(origins: orderedOrigins, siteDigests: siteDigests, localValues: localCount, databases: databaseCount,
        stores: storeCount, indexes: indexCount, rows: rowCount,
        digest: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private func require(_ origin: String) throws {
      guard active == origin else { throw NotCarried(site: active, reason: .invalidSchema) }
    }

    private static func add(_ count: inout Int64) throws {
      let (next, overflow) = count.addingReportingOverflow(1)
      guard !overflow else { throw BackendArrivalB7Failure.invalidContent }
      count = next
    }
  }

  /// This is a readback fingerprint, not a second transfer codec. Content-handle UUIDs are
  /// transport references; independent capture may mint different ones for the same bytes.
  /// Their authenticated length/hash and every semantic field remain in the comparison.
  private enum Fingerprint: Codable {
    case origin(String), local(String, String, String), database(String, String, UInt64)
    case store(String, String, String, Site.KeyPath, Bool, Double?)
    case index(String, String, String, Site.Index), row(String, String, String, Site.Row)
    case end(String), complete
  }

  nonisolated private static func fingerprint(_ frame: Site.Frame) throws -> Data {
    let value: Fingerprint
    switch frame {
    case .origin(let origin): value = .origin(origin)
    case .localStorage(let origin, let key, let text): value = .local(origin, key, text)
    case .database(let origin, let name, let version): value = .database(origin, name, version)
    case .store(let origin, let database, let name, let path, let auto, let next):
      value = .store(origin, database, name, path, auto, next)
    case .index(let origin, let database, let store, let index): value = .index(origin, database, store, index)
    case .row(let origin, let database, let store, let row):
      let nodes = row.value.nodes.map { node -> Site.Node in
        if case .buffer(let h) = node { return .buffer(stable(h)) }
        if case .blob(let h, let mime) = node { return .blob(stable(h), mime: mime) }
        if case .file(let h, let mime, let name, let modified) = node {
          return .file(stable(h), mime: mime, name: name, modifiedAt: modified)
        }
        return node
      }
      value = .row(origin, database, store, .init(key: stable(row.key),
        value: .init(root: row.value.root, nodes: nodes)))
    case .endOrigin(let origin): value = .end(origin)
    case .complete: value = .complete
    case .utf16, .notCarried, .incomplete, .content, .endContent, .unavailableSite:
      throw unsupported(frame)
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(value)
  }

  nonisolated private static func stable(_ key: Site.Key) -> Site.Key {
    switch key {
    case .binary(let h): return .binary(stable(h))
    case .array(let keys): return .array(keys.map(stable))
    case .number(let number): return .number(number == 0 ? 0 : number)
    case .date(let number): return .date(number == 0 ? 0 : number)
    case .string, .stringUTF16: return key
    }
  }

  nonisolated private static func stable(_ h: Site.Handle) -> Site.Handle {
    .init(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)), bytes: h.bytes, sha256: h.sha256)
  }

  /// New codec frames do not imply a native writer for their material or names.
  nonisolated private static func unsupported(_ frame: Site.Frame) -> NotCarried {
    switch frame {
    case .utf16(let frame):
      let origin: String
      switch frame {
      case .localStorage(let value, _, _), .database(let value, _, _), .store(let value, _, _, _, _, _),
        .index(let value, _, _, _, _, _, _), .row(let value, _, _, _): origin = value
      }
      return .init(site: origin, reason: .unsupportedValue)
    case .notCarried(let origin, let reason), .unavailableSite(let origin, let reason):
      let failure: Reason
      switch reason {
      case .blob: failure = .blobNotSupported
      case .file: failure = .fileNotSupported
      case .keyGenerator: failure = .unsupportedGenerator
      case .independentReadback: failure = .independentReadback
      case .nativeWrite: failure = .nativeWriteFailed
      case .cryptoKey, .structuredClone, .originInventory, .nativeRead, .websiteDataType: failure = .unsupportedValue
      }
      return .init(site: origin, reason: failure)
    case .content, .endContent: return .init(site: nil, reason: .binaryMaterialUnavailable)
    case .incomplete: return .init(site: nil, reason: .incompleteStream)
    case .origin, .localStorage, .database, .store, .index, .row, .endOrigin, .complete:
      return .init(site: nil, reason: .unsupportedValue)
    }
  }
}

extension NativeArrivalWebKitImport {
  private struct StorePlan {
    let name: String
    let path: Site.KeyPath
    let auto: Bool
    let next: Double?
    var indexes: [Site.Index] = []
    var schema: Site.Store {
      .init(name: name, keyPath: path, autoIncrement: auto, nextGeneratedKey: next, indexes: indexes, rows: [])
    }
  }
  private struct DatabasePlan {
    let name: String
    let version: UInt64
    var stores: [StorePlan] = []
    var schema: Site.Database { .init(name: name, version: version, stores: stores.map(\.schema)) }
  }

  /// The actual reserved writer can use this replay as its replace/rollback implementation.
  /// Both inputs must already be protected, complete cuts. Only schemas are held in memory;
  /// values are replayed from the verified range stage and binary reads stay owner-provided.
  /// The factory must bind the SAME reserved account/profile store for every origin. It
  /// must never create a profile, navigate a person's tab, or supply a default data store.
  static func replay(_ incoming: Verified, replacing previous: Verified,
    page: @escaping @MainActor (String) throws -> Page,
    read: @escaping @Sendable (Site.Handle, Int64, Int) async throws -> Data) async throws {
    guard incoming.profileID == previous.profileID,
      incoming.original.sourceId == previous.original.sourceId else { throw Failure.wrongBinding }
    var plans: [String: [DatabasePlan]] = [:]
    for try await frame in incoming.stream().frames {
      try Task.checkCancellation()
      switch frame {
      case .origin(let origin): plans[origin] = []
      case .database(let origin, let name, let version):
        plans[origin, default: []].append(.init(name: name, version: version))
      case .store(let origin, let database, let name, let path, let auto, let next):
        guard let d = plans[origin]?.firstIndex(where: { Data($0.name.utf8) == Data(database.utf8) }) else {
          throw NotCarried(site: origin, reason: .invalidSchema)
        }
        plans[origin]?[d].stores.append(.init(name: name, path: path, auto: auto, next: next))
      case .index(let origin, let database, let store, let value):
        guard let d = plans[origin]?.firstIndex(where: { Data($0.name.utf8) == Data(database.utf8) }),
          let s = plans[origin]?[d].stores.firstIndex(where: { Data($0.name.utf8) == Data(store.utf8) }) else {
          throw NotCarried(site: origin, reason: .invalidSchema)
        }
        plans[origin]?[d].stores[s].indexes.append(value)
      case .localStorage, .row, .endOrigin, .complete, .content, .endContent: break
      case .utf16, .notCarried, .incomplete, .unavailableSite:
        throw unsupported(frame)
      }
    }
    // Complete replacement includes old origins absent from the incoming cut. Their prior
    // data is already retained, so a failure here is restored by the enclosing Owner.
    for origin in previous.summary.origins where plans[origin] == nil {
      let writer = try page(origin)
      do {
        try await writer.load()
        try await writer.installSchema([])
        writer.close()
      } catch { writer.close(); throw error }
    }
    var writer: Page?
    do {
      for try await frame in incoming.stream().frames {
        try Task.checkCancellation()
        switch frame {
        case .origin(let origin):
          guard writer == nil, let schema = plans[origin] else { throw NotCarried(site: origin, reason: .invalidSchema) }
          let next = try page(origin)
          writer = next
          try await next.load()
          try await next.installSchema(schema.map(\.schema))
        case .localStorage(let origin, let key, let value):
          guard let writer else { throw NotCarried(site: origin, reason: .invalidSchema) }
          try await writer.local(key: key, value: value)
        case .row(let origin, let database, let store, let row):
          guard let writer else { throw NotCarried(site: origin, reason: .invalidSchema) }
          try await writer.row(database: database, store: store, row: row, read: read)
        case .endOrigin(let origin):
          guard let ending = writer, let schema = plans[origin] else { throw NotCarried(site: origin, reason: .incompleteStream) }
          try await ending.generators(schema.map(\.schema))
          ending.close()
          writer = nil
        case .database, .store, .index, .content, .endContent: break
        case .complete:
          guard writer == nil else { throw NotCarried(site: nil, reason: .incompleteStream) }
        case .utf16, .notCarried, .incomplete, .unavailableSite:
          throw unsupported(frame)
        }
      }
      guard writer == nil else { throw NotCarried(site: nil, reason: .incompleteStream) }
    } catch {
      writer?.close()
      throw error
    }
  }

  /// Low-level supported WebKit transport for an already reserved profile. It deliberately
  /// does not conform to Owner: a WKWebView cannot supply a synchronous account/head CAS,
  /// durable prior-original custody, exhaustive inactive-origin discovery or crash settlement.
  /// No production supplier is manufactured by making this transport an Owner.
  @MainActor
  final class Page: NSObject, WKNavigationDelegate {
    private var view: WKWebView?
    private var navigation: WKNavigation?
    private var loaded: CheckedContinuation<Void, any Error>?
    private let origin: String
    private var closed = false
    private let world = WKContentWorld.world(name: "arrival-site-import")

    init(store: WKWebsiteDataStore, origin: String) throws {
      guard BackendBrowserPasswords.origin(origin) == origin else {
        throw NotCarried(site: nil, reason: .invalidSchema)
      }
      self.origin = origin
      super.init()
      let configuration = WKWebViewConfiguration()
      configuration.websiteDataStore = store
      configuration.defaultWebpagePreferences.allowsContentJavaScript = false
      configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
      configuration.userContentController = WKUserContentController()
      let view = WKWebView(frame: .zero, configuration: configuration)
      view.navigationDelegate = self
      self.view = view
    }

    func load() async throws {
      guard !closed, navigation == nil, loaded == nil, let view,
        let url = URL(string: origin + "/") else { throw Failure.ownerUnavailable }
      try await withTaskCancellationHandler {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { continuation in
          loaded = continuation
          // Public WKWebView.h: the supplied URL is never requested. No external page,
          // script or subresource is present. Verify the resulting origin before all IO.
          navigation = view.loadSimulatedRequest(URLRequest(url: url), responseHTML:
            "<!doctype html><meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; script-src 'none'; connect-src 'none'\"><title></title>")
          if navigation == nil { settle(Failure.ownerUnavailable) }
        }
      } onCancel: {
        Task { @MainActor [weak self] in self?.close() }
      }
      let observed = try await run(.object([.init("op", .string("origin"))]))
      guard observed.string == origin else { throw NotCarried(site: origin, reason: .originContextUnavailable) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
      decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
      let allowed = !closed && loaded != nil && action.targetFrame?.isMainFrame == true
        && action.request.url?.absoluteString == origin + "/"
      decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      guard navigation === self.navigation else { return }
      settle(nil)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
      settle(NotCarried(site: origin, reason: .originContextUnavailable))
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
      settle(NotCarried(site: origin, reason: .originContextUnavailable))
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
      close()
    }

    private func settle(_ error: (any Error)?) {
      let continuation = loaded
      loaded = nil
      if let error { continuation?.resume(throwing: error) }
      else { continuation?.resume() }
    }

    /// The containing writer must drain outstanding operations BEFORE close. This transport
    /// cannot certify WebKit cancellation or a service-worker/navigation exclusion barrier.
    func close() {
      guard !closed else { return }
      closed = true
      settle(CancellationError())
      view?.stopLoading()
      view?.navigationDelegate = nil
      view = nil
      navigation = nil
    }

    /// All schema must be known before opening the versionchange transaction. Rows travel
    /// separately; refusing nonempty schema rows prevents accidentally losing their contents.
    func installSchema(_ databases: [Site.Database]) async throws {
      guard databases.allSatisfy({ $0.stores.allSatisfy { $0.rows.isEmpty } }) else {
        throw NotCarried(site: origin, reason: .invalidSchema)
      }
      var check = Validator()
      try check.accept(.origin(origin))
      for database in databases {
        try check.accept(.database(origin: origin, name: database.name, version: database.version))
        for store in database.stores {
          try check.accept(.store(origin: origin, database: database.name, name: store.name,
            keyPath: store.keyPath, autoIncrement: store.autoIncrement, nextGeneratedKey: store.nextGeneratedKey))
          for index in store.indexes {
            try check.accept(.index(origin: origin, database: database.name, store: store.name, value: index))
          }
        }
      }
      try check.accept(.endOrigin(origin))
      try check.accept(.complete)
      _ = try check.finish()
      let shapes = databases.map { database in
        NativeRPCValue.object([.init("name", units(database.name)), .init("version", .number(Double(database.version))),
          .init("stores", .array(database.stores.map { store in
            .object([.init("name", units(store.name)), .init("path", path(store.keyPath)),
              .init("auto", .bool(store.autoIncrement)), .init("next", store.nextGeneratedKey.map(NativeRPCValue.number) ?? .null),
              .init("indexes", .array(store.indexes.map { index in
                .object([.init("name", units(index.name)), .init("path", path(index.keyPath)),
                  .init("unique", .bool(index.unique)), .init("multi", .bool(index.multiEntry))])
              }))])
          }))])
      }
      _ = try await run(.object([.init("op", .string("schema")), .init("databases", .array(shapes))]))
    }

    func local(key: String, value: String) async throws {
      _ = try await run(.object([.init("op", .string("local")), .init("key", units(key)), .init("value", units(value))]))
    }

    func removeLocal(key: String) async throws {
      _ = try await run(.object([.init("op", .string("remove")), .init("key", units(key))]))
    }

    func row(database: String, store: String, row: Site.Row,
      read: @escaping @Sendable (Site.Handle, Int64, Int) async throws -> Data) async throws {
      try row.key.validate()
      try row.value.validate()
      let packet = try rowPacket(row)
      var handles: [UUID: Site.Handle] = [:]
      try collect(row.key, into: &handles)
      for node in row.value.nodes {
        if case .buffer(let handle) = node { try collect(handle, into: &handles) }
        if case .blob = node { throw NotCarried(site: origin, reason: .blobNotSupported) }
        if case .file = node { throw NotCarried(site: origin, reason: .fileNotSupported) }
      }
      // The live page owns at most one row's binary graph. Protected durable storage remains
      // in the retained owner; no secret temporary file is opened by this transport.
      for handle in handles.values {
        _ = try await run(.object([.init("op", .string("buffer")), .init("id", .string(handle.id.uuidString)),
          .init("bytes", .string(String(handle.bytes)))]))
        var hash = SHA256()
        var offset: Int64 = 0
        while offset < handle.bytes {
          try Task.checkCancellation()
          let maximum = Int(min(Int64(CloudArrivalBundle.readBufferBytes), handle.bytes - offset))
          let bytes = try await read(handle, offset, maximum)
          guard !bytes.isEmpty, bytes.count <= maximum else { throw NotCarried(site: origin, reason: .binaryMaterialUnavailable) }
          hash.update(data: bytes)
          _ = try await run(.object([.init("op", .string("slice")), .init("id", .string(handle.id.uuidString)),
            .init("offset", .string(String(offset))), .init("base64", .string(bytes.base64EncodedString()))]))
          offset += Int64(bytes.count)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == handle.sha256 else {
          throw NotCarried(site: origin, reason: .binaryMaterialUnavailable)
        }
      }
      _ = try await run(.object([.init("op", .string("row")), .init("database", units(database)),
        .init("store", units(store)), .init("row", packet)]))
    }

    func generators(_ databases: [Site.Database]) async throws {
      for database in databases {
        for store in database.stores where store.autoIncrement {
          guard let next = store.nextGeneratedKey, next.isFinite, next >= 1,
            next.rounded() == next, next <= 9_007_199_254_740_992 else {
            throw NotCarried(site: origin, reason: .unsupportedGenerator)
          }
          _ = try await run(.object([.init("op", .string("generator")), .init("database", units(database.name)),
            .init("store", units(store.name)), .init("next", .number(next))]))
        }
      }
    }

    private func run(_ command: NativeRPCValue) async throws -> NativeRPCValue {
      guard !closed, let view else { throw Failure.ownerUnavailable }
      try Task.checkCancellation()
      do {
        let result = try await view.callAsyncJavaScript(Self.script,
          arguments: ["packet": command.foundation ?? NSNull(), "expectedOrigin": origin],
          in: nil, contentWorld: world)
        guard !closed, self.view === view else { throw CancellationError() }
        return try NativeRPCValue.fromFoundation(result ?? NSNull())
      } catch is CancellationError { throw CancellationError() }
      catch {
        let reason: Reason
        switch command["op"].string {
        case "schema": reason = .invalidSchema
        case "generator": reason = .unsupportedGenerator
        case "buffer", "slice": reason = .binaryMaterialUnavailable
        case "origin": reason = .originContextUnavailable
        default: reason = .nativeWriteFailed
        }
        throw NotCarried(site: origin, reason: reason)
      }
    }

    private func units(_ text: String) -> NativeRPCValue {
      .array(text.utf16.map { .number(Double($0)) })
    }
    private func units(_ text: [UInt16]) -> NativeRPCValue {
      .array(text.map { .number(Double($0)) })
    }
    private func path(_ path: Site.KeyPath) -> NativeRPCValue {
      switch path {
      case .none: return .null
      case .string(let value): return .object([.init("single", units(value))])
      case .compound(let values): return .object([.init("compound", .array(values.map(units)))])
      case .stringUTF16(let value): return .object([.init("single", units(value))])
      case .compoundUTF16(let values): return .object([.init("compound", .array(values.map(units)))])
      }
    }
    private func collect(_ key: Site.Key, into handles: inout [UUID: Site.Handle]) throws {
      switch key {
      case .binary(let h): try collect(h, into: &handles)
      case .array(let keys): for key in keys { try collect(key, into: &handles) }
      case .number, .date, .string, .stringUTF16: break
      }
    }
    private func collect(_ handle: Site.Handle, into handles: inout [UUID: Site.Handle]) throws {
      try handle.validate()
      if let prior = handles[handle.id], prior != handle { throw NotCarried(site: origin, reason: .binaryMaterialUnavailable) }
      handles[handle.id] = handle
    }
    private func key(_ key: Site.Key) -> NativeRPCValue {
      switch key {
      case .number(let value): return .array([.string("number"), .string(String(format: "%016llx", value.bitPattern))])
      case .date(let value): return .array([.string("date"), .string(String(format: "%016llx", value.bitPattern))])
      case .string(let value): return .array([.string("text"), units(value)])
      case .stringUTF16(let value): return .array([.string("text"), units(value)])
      case .binary(let h): return .array([.string("binary"), .string(h.id.uuidString)])
      case .array(let values): return .array([.string("array"), .array(values.map(self.key))])
      }
    }
    private func atom(_ atom: Site.Atom) -> NativeRPCValue {
      switch atom {
      case .undefined: return .array([.string("undefined")])
      case .null: return .array([.string("null")])
      case .bool(let value): return .array([.string("bool"), .bool(value)])
      case .string(let value): return .array([.string("text"), units(value)])
      case .stringUTF16(let value): return .array([.string("text"), units(value)])
      case .number(let value): return .array([.string("number"), .string(value)])
      case .bigint(let value): return .array([.string("bigint"), .string(value)])
      case .reference(let value): return .array([.string("ref"), .number(Double(value))])
      }
    }
    private func rowPacket(_ row: Site.Row) throws -> NativeRPCValue {
      let nodes = try row.value.nodes.map { node -> NativeRPCValue in
        switch node {
        case .object(let properties):
          return .array([.string("object"), .array(properties.map { .array([units($0.name), atom($0.value)]) })])
        case .objectUTF16(let properties):
          return .array([.string("object"), .array(properties.map { .array([units($0.name), atom($0.value)]) })])
        case .array(let length, let elements):
          return .array([.string("array"), .number(Double(length)), .array(elements.map { .array([.number(Double($0.index)), atom($0.value)]) })])
        case .map(let pairs): return .array([.string("map"), .array(pairs.map { .array([atom($0.key), atom($0.value)]) })])
        case .set(let values): return .array([.string("set"), .array(values.map(atom))])
        case .date(let value): return .array([.string("date"), .string(value)])
        case .regexp(let source, let flags): return .array([.string("regexp"), units(source), .string(flags)])
        case .regexpUTF16(let source, let flags): return .array([.string("regexp"), units(source), .string(flags)])
        case .buffer(let h): return .array([.string("buffer"), .string(h.id.uuidString)])
        case .view(let kind, let buffer, let offset, let length):
          return .array([.string("view"), .string(kind), .number(Double(buffer)), .number(Double(offset)), .number(Double(length))])
        case .blob: throw NotCarried(site: origin, reason: .blobNotSupported)
        case .file, .fileUTF16: throw NotCarried(site: origin, reason: .fileNotSupported)
        case .arrayProperties, .imageData: throw NotCarried(site: origin, reason: .hostValueNotSupported)
        }
      }
      return .object([.init("key", key(row.key)), .init("root", atom(row.value.root)), .init("nodes", .array(nodes))])
    }

    /// Fixed native script, never caller-supplied script/URL/tool access. An isolated content
    /// world and a simulated empty document prevent site code from observing import values.
    private static let script = #"""
    if (location.origin !== expectedOrigin) throw new Error('OriginChanged');
    const text = u => {
      let result = '';
      for (let i = 0; i < u.length; i += 4096) result += String.fromCharCode(...u.slice(i, i + 4096));
      return result;
    };
    const path = p => p === null ? null : ('single' in p ? text(p.single) : p.compound.map(text));
    const request = r => new Promise((ok, fail) => { r.onsuccess = () => ok(r.result); r.onerror = () => fail(new Error('RequestFailed')); });
    const completed = t => new Promise((ok, fail) => { t.oncomplete = () => ok(); t.onabort = () => fail(new Error('TransactionAborted')); t.onerror = () => {}; });
    const open = (name, version, upgrade) => new Promise((ok, fail) => {
      const r = version === undefined ? indexedDB.open(name) : indexedDB.open(name, version);
      let blocked = false;
      r.onblocked = () => { blocked = true; };
      r.onerror = () => fail(new Error('OpenFailed'));
      r.onupgradeneeded = () => {
        try { if (upgrade) upgrade(r.result); else r.transaction.abort(); }
        catch (e) { r.transaction.abort(); }
      };
      r.onsuccess = () => {
        const d = r.result;
        if (blocked) { d.close(); fail(new Error('Blocked')); return; }
        d.onversionchange = () => d.close(); ok(d);
      };
    });
    const erase = name => new Promise((ok, fail) => {
      const r = indexedDB.deleteDatabase(name);
      let blocked = false;
      r.onblocked = () => { blocked = true; };
      r.onerror = () => fail(new Error('DeleteFailed'));
      // IndexedDB has no cancel-request API. Never return while a destructive request
      // could still complete AFTER the writer has rolled back and released G28.
      r.onsuccess = () => blocked ? fail(new Error('Blocked')) : ok();
    });
    const state = globalThis.__arrivalImport ??= { buffers: new Map() };
    const buffer = id => { if (!state.buffers.has(id)) throw new Error('MissingBinary'); return state.buffers.get(id).buffer; };
    const key = k => {
      switch (k[0]) {
      case 'number': case 'date': {
        const b = new ArrayBuffer(8), v = new DataView(b); v.setBigUint64(0, BigInt('0x' + k[1]));
        const n = v.getFloat64(0); return k[0] === 'date' ? new Date(n) : n;
      }
      case 'text': return text(k[1]);
      case 'binary': return buffer(k[1]);
      case 'array': return k[1].map(key);
      default: throw new Error('UnknownKey');
      }
    };
    const decode = packet => {
      const shapes = packet.nodes, objects = new Array(shapes.length);
      const atom = a => {
        switch (a[0]) {
        case 'undefined': return undefined;
        case 'null': return null;
        case 'bool': return a[1];
        case 'text': return text(a[1]);
        case 'number': return Number(a[1]);
        case 'bigint': return BigInt(a[1]);
        case 'ref': return objects[a[1]];
        default: throw new Error('UnknownAtom');
        }
      };
      for (let i = 0; i < shapes.length; i++) {
        const n = shapes[i];
        switch (n[0]) {
        case 'object': objects[i] = {}; break;
        case 'array': objects[i] = new Array(n[1]); break;
        case 'map': objects[i] = new Map(); break;
        case 'set': objects[i] = new Set(); break;
        case 'date': objects[i] = new Date(Number(n[1])); break;
        case 'regexp': objects[i] = new RegExp(text(n[1]), n[2]); break;
        case 'buffer': objects[i] = buffer(n[1]); break;
        case 'view': break;
        default: throw new Error('UnsupportedClone');
        }
      }
      const views = {DataView,Int8Array,Uint8Array,Uint8ClampedArray,Int16Array,Uint16Array,Int32Array,Uint32Array,
        Float16Array:globalThis.Float16Array,Float32Array,Float64Array,BigInt64Array,BigUint64Array};
      for (let i = 0; i < shapes.length; i++) {
        const n = shapes[i];
        if (n[0] !== 'view') continue;
        const constructor = views[n[1]], backing = objects[n[2]];
        if (!constructor || !(backing instanceof ArrayBuffer)) throw new Error('InvalidView');
        // The model stores view length in BYTES, including typed arrays and DataView.
        const width = constructor.BYTES_PER_ELEMENT ?? 1;
        if (n[4] % width) throw new Error('UnalignedView');
        objects[i] = new constructor(backing, n[3], n[4] / width);
      }
      for (let i = 0; i < shapes.length; i++) {
        const n = shapes[i], o = objects[i];
        if (n[0] === 'object') for (const [k,v] of n[1]) Object.defineProperty(o,text(k),{value:atom(v),enumerable:true,writable:true,configurable:true});
        if (n[0] === 'array') for (const [k,v] of n[2]) o[k] = atom(v);
        if (n[0] === 'map') for (const [k,v] of n[1]) o.set(atom(k),atom(v));
        if (n[0] === 'set') for (const v of n[1]) o.add(atom(v));
      }
      return atom(packet.root);
    };
    const inline = (p, number) => {
      if (p === null) return {};
      if (typeof p !== 'string' || !p.length) throw new Error('UnsupportedGenerator');
      const root = {}, parts = p.split('.'); let o = root;
      for (let i = 0; i < parts.length; i++) {
        const value = i === parts.length - 1 ? number : {};
        Object.defineProperty(o,parts[i],{value,enumerable:true,writable:true,configurable:true}); o = value;
      }
      return root;
    };
    const nextKey = (db, store) => new Promise((ok,fail) => {
      const t = db.transaction(store,'readwrite'), s = t.objectStore(store);
      let next;
      t.onabort = () => next === undefined ? fail(new Error('GeneratorUnavailable')) : ok(next);
      t.oncomplete = () => fail(new Error('GeneratorCommitted'));
      t.onerror = () => {};
      const r = s.add(inline(s.keyPath,undefined));
      r.onsuccess = () => { next = r.result; t.abort(); };
    });
    switch (packet.op) {
    case 'origin': return location.origin;
    case 'schema': {
      if (typeof indexedDB.databases !== 'function') throw new Error('NoDatabaseInventory');
      const validPath = p => {
        if (p === null) return true;
        const paths = 'single' in p ? [text(p.single)] : p.compound.map(text);
        if (!paths.length) return false;
        return paths.every(p => p === '' || p.split('.').every(c => /^[\p{ID_Start}$_][\p{ID_Continue}$\u200c\u200d]*$/u.test(c)));
      };
      for (const d of packet.databases) for (const s of d.stores) {
        if (!validPath(s.path) || s.indexes.some(i => i.path === null || !validPath(i.path))) throw new Error('InvalidKeyPath');
      }
      localStorage.clear();
      for (const d of await indexedDB.databases()) { if (typeof d.name !== 'string') throw new Error('UnnamedDatabase'); await erase(d.name); }
      for (const shape of packet.databases) {
        const db = await open(text(shape.name), shape.version, db => {
          for (const st of shape.stores) {
            const s = db.createObjectStore(text(st.name),{keyPath:path(st.path),autoIncrement:st.auto});
            for (const idx of st.indexes) s.createIndex(text(idx.name),path(idx.path),{unique:idx.unique,multiEntry:idx.multi});
          }
        }); db.close();
      }
      return true;
    }
    case 'local': localStorage.setItem(text(packet.key),text(packet.value)); return true;
    case 'remove': localStorage.removeItem(text(packet.key)); return true;
    case 'buffer': {
      const length = Number(packet.bytes);
      if (!Number.isSafeInteger(length) || length < 0) throw new Error('BinaryLength');
      state.buffers.set(packet.id,{buffer:new ArrayBuffer(length),offset:0}); return true;
    }
    case 'slice': {
      const current = state.buffers.get(packet.id), offset = Number(packet.offset), bytes = atob(packet.base64);
      if (!current || offset !== current.offset || bytes.length > current.buffer.byteLength - offset) throw new Error('BinaryRange');
      const target = new Uint8Array(current.buffer);
      for (let i = 0; i < bytes.length; i++) target[offset+i] = bytes.charCodeAt(i);
      current.offset += bytes.length; return true;
    }
    case 'row': {
      for (const b of state.buffers.values()) if (b.offset !== b.buffer.byteLength) throw new Error('IncompleteBinary');
      const value = decode(packet.row), primary = key(packet.row.key), db = await open(text(packet.database));
      try {
        const t = db.transaction(text(packet.store),'readwrite'), done = completed(t), s = t.objectStore(text(packet.store));
        const r = s.keyPath === null ? s.add(value,primary) : s.add(value);
        // Inline key paths must resolve to the transmitted typed primary key as well.
        r.onsuccess = () => {
          try { if (indexedDB.cmp(r.result,primary) !== 0) t.abort(); }
          catch (e) { t.abort(); }
        };
        await done;
      } finally { db.close(); state.buffers.clear(); }
      return true;
    }
    case 'generator': {
      const db = await open(text(packet.database)), store = text(packet.store);
      try {
        const actual = await nextKey(db,store);
        if (actual > packet.next) throw new Error('GeneratorTooHigh');
        if (actual < packet.next) {
          const t = db.transaction(store,'readwrite'), done = completed(t), s = t.objectStore(store), sentinel = packet.next-1;
          // add/delete changes the real generator while preserving any existing row.
          const r = s.getKey(sentinel);
          r.onsuccess = () => {
            if (r.result !== undefined) { t.abort(); return; }
            if (s.keyPath === null) s.add({},sentinel); else s.add(inline(s.keyPath,sentinel));
            s.delete(sentinel);
          };
          await done;
        }
        if (await nextKey(db,store) !== packet.next) throw new Error('GeneratorMismatch');
      } finally { db.close(); }
      return true;
    }
    default: throw new Error('UnknownOperation');
    }
    """#
  }
}
