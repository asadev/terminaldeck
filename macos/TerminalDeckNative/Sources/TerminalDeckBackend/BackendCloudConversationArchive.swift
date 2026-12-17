import Foundation
import Darwin
import CryptoKit
import TerminalDeckNativeCore

/// Owns only a new Cloud archive directory under the account's Cloud folder. It never writes a provider transcript store.
/// Operations are kept in one append-only index, loaded once; chunk plaintext is kept once per immutable blob.
public actor BackendCloudConversationArchive {
  public nonisolated let subjectHash: String
  private let persistence: BackendTaskPersistence
  private let content: any CloudContentPort
  private let log: BackendCloudConversationLog
  private var loaded = false
  private var operations: [String: CloudOperation] = [:]
  /// Manifest and archive-marker ids per conversation file, and every id named as a parent.
  private var fileOperations: [String: [String]] = [:]
  private var referenced = Set<String>()
  private var arrivalOwners: ArrivalOwners?
  private var arrivalAdmissions: [String: ArrivalAdmission] = [:]
  private var arrivalCurrent: [String: String] = [:]
  private var arrivalPins: [ArrivalPins] = []
  private var arrivalFacts: [BackendArrivalDelegatedEvidence.Fact]?
  public init(directory: URL, content: any CloudContentPort, subjectHash: String) throws {
    try BackendCloudConversationAccount.check(directory, subjectHash: subjectHash)
    self.subjectHash = subjectHash
    persistence = try .init(directory: directory, ownership: .exclusive); self.content = content
    log = try .init(directory: directory, name: "index.log")
  }
  private func load() throws {
    guard !loaded else { return }
    let lines = try BackendArrivalW4AI.withCurrentOwnerMutation { try log.lines() }
    for line in lines {
      if try NativeRPCValue.parseJSON(line).has("arrivalOriginal") {
        let admission = try JSONDecoder().decode(ArrivalIndexLine.self, from: line).arrivalOriginal
        try admission.validate()
        guard operations[admission.original.versionId] == admission.original.archiveOperation else { throw CloudFailure.checksumMismatch }
        remember(admission)
      } else { remember(try JSONDecoder().decode(CloudOperation.self, from: line)) }
    }
    loaded = true
  }
  private func remember(_ op: CloudOperation) {
    operations[op.opId] = op
    if ["file", "archive"].contains(op.payload.raw["kind"].string ?? "") {
      fileOperations[op.entityId, default: []].append(op.opId)
      referenced.formUnion(op.parents)
    }
  }
  private func operation(_ id: String) throws -> CloudOperation? { try load(); return operations[id] }

  // MARK: Validation

  private static func hex64(_ value: String?) -> Bool { value.map { $0.count == 64 && $0.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) } ?? false }
  private static let manifestKeys: Set<String> = ["v", "kind", "provider", "profileId", "profileIds", "fileId", "relativePath", "relativePrefix",
                                                  "bytes", "chunks", "chunkBytes", "chunkDigest", "pages"]
  private static let markerKeys: Set<String> = ["v", "kind", "provider", "profileId", "profileIds", "fileId", "relativePath", "relativePrefix", "archivedRevision"]
  public static func validate(_ op: CloudOperation) throws {
    try CloudSyncPack.validate([op])
    let p = op.payload.raw
    guard p["v"].number == 1, let provider = p["provider"].string.flatMap(CloudConversationProvider.init(rawValue:)),
      op.domain == provider.domain, let file = p["fileId"].string, hex64(file), op.source.recordId == file else { throw CloudFailure.invalidRequest }
    let keys = Set((p.fields ?? []).map(\.key))
    switch p["kind"].string {
    case "chunk":
      let legacy: Set<String> = ["v", "kind", "provider", "fileId", "offset", "length", "plainHash", "blob"]
      guard op.kind == .append, op.parents.isEmpty, keys == legacy || keys == legacy.union(["custodyId"]) else { throw CloudFailure.invalidRequest }
      let entry = try CloudConversationChunkEntry.parse(.array([p["offset"], p["length"], p["plainHash"]]))
      guard op.opId == (try CloudConversationIdentity.chunkOperation(fileID: file, entry: entry)),
        op.entityId == CloudConversationIdentity.chunkEntity(fileID: file, entry: entry), op.source.offset == entry.offset else { throw CloudFailure.invalidRequest }
      let blob = try JSONDecoder().decode(CloudBlobRef.self, from: p["blob"].encodedJSON())
      let expected: String
      if let custody = p["custodyId"].string {
        // New local raw admission uses an opaque encryption id. A cancelled seal need not
        // ask the crypto owner to reuse an id/nonce on retry. The immutable operation still
        // binds the exact file/offset/plain hash AND this ciphertext reference.
        try CloudArrivalWire.uuid(custody)
        expected = custody
      } else {
        guard !p.has("custodyId") else { throw CloudFailure.invalidRequest }
        expected = try CloudConversationIdentity.blob(fileID: file, deviceID: op.originDevice, offset: entry.offset, plainHash: entry.hash)
      }
      guard blob.storageClass == .brain, blob.purpose == .brain, blob.blobId == expected else { throw CloudFailure.invalidRequest }
    case "list":
      guard op.kind == .put, op.parents.isEmpty, keys == ["v", "kind", "provider", "fileId", "first", "entries"],
        let first = p["first"].number, first >= 0, first.rounded() == first, first < 1e15,
        Int(first) % CloudConversationIdentity.listPageEntries == 0,
        let rows = p["entries"].elements, (1...CloudConversationIdentity.listPageEntries).contains(rows.count) else { throw CloudFailure.invalidRequest }
      let entries = try rows.map(CloudConversationChunkEntry.parse)
      guard op.opId == (try CloudConversationIdentity.listOperation(fileID: file, first: Int(first), entries: entries)),
        op.entityId == file + "/l/" + op.opId else { throw CloudFailure.invalidRequest }
    case "file":
      guard op.entityId == file, keys == manifestKeys || keys == manifestKeys.union(["branch"]),
        (op.kind == .put && op.parents.isEmpty) || (op.kind == .supersede && op.parents.count == 1),
        let bytes = p["bytes"].string.flatMap(Int64.init), bytes >= 0, String(bytes) == p["bytes"].string,
        let count = p["chunks"].number, count >= 0, count.rounded() == count, count < 1e15,
        let chunkBytes = p["chunkBytes"].number, chunkBytes >= 1, chunkBytes <= Double(CloudWire.maximumPlainChunkBytes),
        let digest = p["chunkDigest"].string, let pages = p["pages"].elements,
        pages.count == (Int(count) + CloudConversationIdentity.listPageEntries - 1) / CloudConversationIdentity.listPageEntries,
        pages.allSatisfy({ $0.string.flatMap(UUID.init(uuidString:)) != nil }),
        op.opId == (try CloudConversationIdentity.manifestOperation(fileID: file, digest: digest, bytes: bytes, parent: op.parents.first)) else { throw CloudFailure.invalidRequest }
      try names(p)
    case "archive":
      guard op.kind == .archive, op.entityId == file, keys == markerKeys || keys == markerKeys.union(["branch"]),
        let previous = p["archivedRevision"].string, op.parents == [previous],
        op.opId == (try CloudConversationIdentity.uuid(["conversation-archive", file, previous])) else { throw CloudFailure.invalidRequest }
      try names(p)
    default: throw CloudFailure.unsupportedFormat
    }
  }
  private static func names(_ p: NativeRPCValue) throws {
    guard let profile = p["profileId"].string, !profile.isEmpty, let profiles = p["profileIds"].elements,
      profiles.allSatisfy({ $0.string?.isEmpty == false }), profiles.contains(.string(profile)),
      let relative = p["relativePath"].string, CloudConversationEnumerator.safeRelative(relative),
      let prefix = p["relativePrefix"].string, prefix.isEmpty || CloudConversationEnumerator.safeRelative(prefix) else { throw CloudFailure.invalidRequest }
    if p.has("branch") { _ = try CloudConversationBranch.parse(p["branch"]) }
  }

  // MARK: Import

  /// Validate/decrypt one chunk at a time into unlisted staging files before publishing any operation.
  public func prepare(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> [String: URL] {
    try load()
    guard Set(files.map(\.blobId)).count == files.count else { throw CloudFailure.invalidRequest }
    let byID = Dictionary(uniqueKeysWithValues: files.map { ($0.blobId, $0) })
    var staged: [String: URL] = [:], used = Set<String>()
    for op in operations {
      try Self.validate(op)
      if let old = self.operations[op.opId] {
        guard old == op else { throw CloudFailure.idReused }
        if op.payload.raw["kind"].string == "chunk" { let id = try blobID(op); if byID[id] != nil { used.insert(id) } }
        continue
      }
      guard op.payload.raw["kind"].string == "chunk" else { continue }
      let ref = try JSONDecoder().decode(CloudBlobRef.self, from: op.payload.raw["blob"].encodedJSON())
      let length = Int(op.payload.raw["length"].number!), hash = op.payload.raw["plainHash"].string
      guard let file = byID[ref.blobId], file.reference == ref else { throw CloudFailure.invalidRequest }
      if let existing = try persistence.readOwnedBytes(ref.blobId + ".bytes", maximumBytes: CloudWire.maximumPlainChunkBytes),
         existing.count == length, CloudSyncBytes.hash(existing) == hash {
        staged[op.opId] = try persistence.file(ref.blobId + ".bytes"); used.insert(ref.blobId); continue
      }
      let reader = try BackendTaskPersistence(directory: file.localURL.deletingLastPathComponent())
      guard let sealed = try reader.readOwnedBytes(file.localURL.lastPathComponent, maximumBytes: CloudWire.maximumBlobBytes) else { throw CloudFailure.unavailable }
      try CloudSyncBytes.verify(sealed, ref: ref)
      let envelope = try JSONDecoder().decode(CloudContentEnvelope.self, from: sealed)
      guard envelope.storageClass == .brain, envelope.purpose == .brain, envelope.blobId == ref.blobId, envelope.epoch == ref.keyEpoch else { throw CloudFailure.invalidRequest }
      let plain = try await content.open(envelope)
      guard plain.count == length, CloudSyncBytes.hash(plain) == hash else { throw CloudFailure.checksumMismatch }
      let name = "prepared-" + ref.blobId + ".bytes"
      try put(plain, named: name)
      staged[op.opId] = try persistence.file(name); used.insert(ref.blobId)
    }
    guard used == Set(files.map(\.blobId)) else { throw CloudFailure.invalidRequest }
    return staged
  }
  public func apply(_ incoming: [CloudOperation], staged: [String: URL]) throws -> [CloudItemResult] {
    try load()
    let existing = Set(incoming.filter { operations[$0.opId] != nil }.map(\.opId))
    // Chunks, then their lists, then manifests, then markers; the result order still follows the input.
    func rank(_ op: CloudOperation) -> Int { switch op.payload.raw["kind"].string { case "chunk": 0; case "list": 1; case "file": 2; default: 3 } }
    for op in incoming.sorted(by: { (rank($0), $0.opId) < (rank($1), $1.opId) }) {
      try Self.validate(op)
      if let old = operations[op.opId] { guard old == op else { throw CloudFailure.idReused }; continue }
      switch op.payload.raw["kind"].string {
      case "chunk":
        let id = try blobID(op), stagedName = "prepared-" + id + ".bytes", activeName = id + ".bytes"
        let stagedURL = try persistence.file(stagedName), activeURL = try persistence.file(activeName)
        guard let file = staged[op.opId], file == stagedURL || file == activeURL,
          let bytes = try persistence.readOwnedBytes(file.lastPathComponent, maximumBytes: CloudWire.maximumPlainChunkBytes),
          bytes.count == Int(op.payload.raw["length"].number!), CloudSyncBytes.hash(bytes) == op.payload.raw["plainHash"].string else { throw CloudFailure.checksumMismatch }
        try put(bytes, named: activeName)
      case "file": _ = try entries(op)
      case "archive": try verifyArchive(op)
      default: break
      }
      try BackendArrivalW3Keys.withCurrentOwnerMutation {
        try log.append([try JSONEncoder().encode(op)])
        remember(op)
      }
    }
    guard try retained(incoming) else { throw CloudFailure.checksumMismatch }
    for file in Set(staged.values) where file.lastPathComponent.hasPrefix("prepared-") { try BackendArrivalW3Keys.withCurrentOwnerMutation { try persistence.remove(file.lastPathComponent) } }
    return incoming.map { .init(entityId: $0.entityId, status: existing.contains($0.opId) ? .alreadyPresent : .applied) }
  }
  /// The actual archive actor is the writer lease. The account/attachment guard encloses its
  /// final synchronous import, including collision checks, durable raw refs and independent readback.
  public func apply(_ incoming: [CloudOperation], staged: [String: URL],
    authority: BackendArrivalW4AI.Authority) throws -> [CloudItemResult] {
    guard CloudSyncBytes.hash(Data(authority.subject.utf8)) == subjectHash else { throw CloudFailure.unsafeConfiguration }
    if let keys = BackendArrivalW3Keys.mutationAuthority, keys.account !== authority.lifetime {
      throw CloudFailure.unsafeConfiguration
    }
    if let current = CloudArrivalWriteLifetime.current, current !== authority.lifetime { throw CancellationError() }
    return try authority.withMutation {
      // This exact account is already held. Nested archive writes must not reacquire its NSLock.
      try CloudArrivalWriteLifetime.$current.withValue(nil) { try apply(incoming, staged: staged) }
    }
  }
  public func retained(_ incoming: [CloudOperation]) throws -> Bool {
    try load()
    for op in incoming {
      guard operations[op.opId] == op else { return false }
      switch op.payload.raw["kind"].string {
      case "chunk":
        guard let data = try persistence.readOwnedBytes(try blobID(op) + ".bytes", maximumBytes: CloudWire.maximumPlainChunkBytes),
              CloudSyncBytes.hash(data) == op.payload.raw["plainHash"].string else { return false }
      case "file": _ = try entries(op)
      case "archive": try verifyArchive(op)
      default: break
      }
    }
    return true
  }
  private func put(_ bytes: Data, named name: String) throws {
    if let old = try persistence.readOwnedBytes(name, maximumBytes: max(CloudWire.maximumBlobBytes, bytes.count)) {
      guard old == bytes else { throw CloudFailure.idReused }; return
    }
    try BackendArrivalW4AI.withCurrentOwnerMutation {
      try persistence.writeBytes(name, data: bytes, replace: false)
    }
  }
  private func blobID(_ operation: CloudOperation) throws -> String {
    try JSONDecoder().decode(CloudBlobRef.self, from: operation.payload.raw["blob"].encodedJSON()).blobId
  }
  /// The manifest's complete chunk list. Chunk bytes were hashed when written; here only presence and size are checked.
  private func entries(_ manifest: CloudOperation) throws -> [CloudConversationChunkEntry] {
    let p = manifest.payload.raw
    guard p["kind"].string == "file", let file = p["fileId"].string, let count = p["chunks"].number,
      let expected = p["bytes"].string.flatMap(Int64.init), let pages = p["pages"].elements else { throw CloudFailure.invalidRequest }
    var result: [CloudConversationChunkEntry] = []
    for (index, page) in pages.enumerated() {
      guard let id = page.string, let list = operations[id], list.payload.raw["kind"].string == "list", list.payload.raw["fileId"].string == file,
        list.payload.raw["first"].number == Double(index * CloudConversationIdentity.listPageEntries) else { throw CloudFailure.checksumMismatch }
      result += try (list.payload.raw["entries"].elements ?? []).map(CloudConversationChunkEntry.parse)
    }
    var offset: Int64 = 0
    for entry in result {
      guard entry.offset == offset, let chunk = operations[try CloudConversationIdentity.chunkOperation(fileID: file, entry: entry)],
        chunk.originDevice == manifest.originDevice, chunk.source.sourceId == manifest.source.sourceId else { throw CloudFailure.checksumMismatch }
      var info = stat()
      guard lstat(try persistence.file(try blobID(chunk) + ".bytes").path, &info) == 0, Int(info.st_size) == entry.length else { throw CloudFailure.checksumMismatch }
      offset += Int64(entry.length)
    }
    guard result.count == Int(count), offset == expected, CloudConversationIdentity.digest(result) == p["chunkDigest"].string else { throw CloudFailure.checksumMismatch }
    return result
  }
  private func verifyArchive(_ marker: CloudOperation) throws {
    guard let previousID = marker.payload.raw["archivedRevision"].string, let previous = operations[previousID],
      previous.entityId == marker.entityId, previous.domain == marker.domain, previous.source.sourceId == marker.source.sourceId else { throw CloudFailure.checksumMismatch }
    if previous.payload.raw["kind"].string == "file" { _ = try entries(previous) }
  }

  // MARK: Reading (never leases or launches anything)

  /// Current versions only: one row per conversation file (a file removed at its source shows its last version).
  public func manifests(provider: CloudConversationProvider? = nil, after: String? = nil, limit: Int = 50) throws -> [CloudOperation] {
    guard (1...200).contains(limit) else { throw CloudFailure.invalidRequest }
    try load()
    var result: [CloudOperation] = []
    for fileID in fileOperations.keys {
      for head in try heads(fileID: fileID) {
        let shown = head.kind == .archive ? head.payload.raw["archivedRevision"].string.flatMap { operations[$0] } : head
        guard let shown, shown.payload.raw["kind"].string == "file", provider == nil || shown.domain == provider?.domain else { continue }
        if let after, shown.opId <= after { continue }
        result.append(shown)
      }
    }
    return Array(result.sorted { $0.opId < $1.opId }.prefix(limit))
  }
  /// Heads of one file's version graph. More than one head means two kept versions.
  public func heads(fileID: String) throws -> [CloudOperation] {
    try load()
    return (fileOperations[fileID] ?? []).filter { !referenced.contains($0) }.compactMap { operations[$0] }.sorted { $0.opId < $1.opId }
  }
  public func history(fileID: String) throws -> [CloudOperation] {
    try load()
    return (fileOperations[fileID] ?? []).compactMap { operations[$0] }.sorted { $0.opId < $1.opId }
  }
  public func claudeSupport(mainManifestID: String, conversationID: String) throws -> [CloudOperation] {
    let main = try metadata(manifestID: mainManifestID)
    guard main.payload.raw["provider"].string == "claude", let relative = main.payload.raw["relativePath"].string,
      URL(fileURLWithPath: relative).lastPathComponent == conversationID + ".jsonl" else { throw CloudFailure.unsupportedFormat }
    let folder = relative.split(separator: "/").dropLast().joined(separator: "/")
    let prefix = folder.isEmpty ? "" : folder + "/"
    var result: [CloudOperation] = []
    for (fileID, ids) in fileOperations where fileID != main.entityId {
      guard let sample = ids.first.flatMap({ operations[$0] }), sample.source.sourceId == main.source.sourceId, sample.domain == main.domain,
        let path = sample.payload.raw["relativePath"].string,
        path.hasPrefix(prefix + conversationID + "/") || path == prefix + "sessions-index.json" else { continue }
      let heads = try heads(fileID: fileID)
      guard heads.count == 1 else { throw CloudFailure.versionChanged }
      if heads[0].kind == .archive {
        guard let id = heads[0].payload.raw["archivedRevision"].string else { throw CloudFailure.invalidRequest }
        result.append(try metadata(manifestID: id))
      } else { result.append(heads[0]) }
    }
    return result.sorted { $0.entityId < $1.entityId }
  }
  public func chunkAt(manifestID: String, index: Int) throws -> Data? {
    let manifest = try metadata(manifestID: manifestID)
    guard index >= 0 else { throw CloudFailure.invalidRequest }
    let list = try entries(manifest)
    guard index < list.count else { return nil }
    return try bytes(manifest, list[index])
  }
  private func bytes(_ manifest: CloudOperation, _ entry: CloudConversationChunkEntry) throws -> Data {
    let file = manifest.payload.raw["fileId"].string!
    guard let chunk = operations[try CloudConversationIdentity.chunkOperation(fileID: file, entry: entry)],
      let data = try persistence.readOwnedBytes(try blobID(chunk) + ".bytes", maximumBytes: CloudWire.maximumPlainChunkBytes),
      data.count == entry.length, CloudSyncBytes.hash(data) == entry.hash else { throw CloudFailure.checksumMismatch }
    return data
  }
  public func metadata(manifestID: String) throws -> CloudOperation {
    guard let op = try operation(manifestID), op.payload.raw["kind"].string == "file" else { throw CloudFailure.invalidRequest }
    try Self.validate(op)
    return op
  }
  public func read(manifestID: String, offset: Int64, limit: Int) throws -> Data {
    guard offset >= 0, (1...CloudWire.maximumPlainChunkBytes).contains(limit) else { throw CloudFailure.invalidRequest }
    let manifest = try metadata(manifestID: manifestID)
    var result = Data()
    for entry in try entries(manifest) where entry.offset + Int64(entry.length) > offset {
      let data = try bytes(manifest, entry)
      let from = Int(max(0, offset - entry.offset))
      result.append(data.subdata(in: from..<min(data.count, from + limit - result.count)))
      if result.count == limit { break }
    }
    return result
  }

  /// A range names the ORIGINAL encrypted blob, including its historical class and epoch.
  /// Nothing is copied into a second archive or converted from visible messages.
  public struct ArrivalRawReference: Sendable, Equatable {
    public let offset: Int64
    public let length: Int
    public let plainSha256: String
    public let blob: CloudBlobRef
  }
  public struct ArrivalRawMaterial: Sendable {
    public let original: CloudOperation
    public let references: [ArrivalRawReference]
    public let raw: BackendArrivalChats.Raw
    public let sha256: String
    /// The explicit epoch is the material class selected by the authenticated bulk owner. Legacy
    /// chunk epochs stay on rawReferences; neither is inferred from the current device's clock.
    public func arrivalOriginal(keyEpoch: Int) throws -> BackendArrivalChats.Original {
      try .init(versionId: original.revision, parents: original.parents, originDeviceId: original.originDevice,
        modifiedAt: original.createdAt, keyEpoch: keyEpoch, rawSha256: sha256, byteLength: raw.length,
        archiveOperation: original, rawReferences: references.map(\.blob))
    }
  }

  /// Pin an exact retained revision, not the current head. Each range retains immutable chunk
  /// identity and verifies it on every bounded read, even if another revision arrives.
  public func arrivalRawMaterial(manifestID: String) throws -> ArrivalRawMaterial {
    let original = try metadata(manifestID: manifestID)
    let list = try entries(original)
    var references: [ArrivalRawReference] = []
    var pinned: [ArrivalPinnedChunk] = []
    for entry in list {
      let id = try CloudConversationIdentity.chunkOperation(fileID: original.entityId, entry: entry)
      guard let operation = operations[id] else { throw CloudFailure.unavailable }
      let ref = try JSONDecoder().decode(CloudBlobRef.self, from: operation.payload.raw["blob"].encodedJSON())
      let file = try persistence.file(ref.blobId + ".bytes")
      let handle = try ArrivalPinnedChunk(file: file, offset: entry.offset, length: entry.length, hash: entry.hash)
      pinned.append(handle)
      references.append(.init(offset: entry.offset, length: entry.length, plainSha256: entry.hash, blob: ref))
    }
    guard let length = original.payload.raw["bytes"].string.flatMap(Int64.init) else { throw CloudFailure.invalidRequest }
    let handles = pinned
    let raw = BackendArrivalChats.Raw(length: length, read: { offset, maximum in
      guard offset >= 0, offset <= length, maximum >= 0 else { throw BackendArrivalChats.Failure.invalidRange }
      let count = Int(min(Int64(min(maximum, BackendArrivalChatPaths.bufferBytes)), length - offset))
      var result = Data()
      for handle in handles where handle.offset + Int64(handle.length) > offset && result.count < count {
        let from = max(offset, handle.offset)
        guard from == offset + Int64(result.count) else { throw CloudFailure.checksumMismatch }
        let wanted = min(count - result.count, Int(handle.offset + Int64(handle.length) - from))
        result.append(try handle.read(from - handle.offset, wanted))
      }
      guard result.count == count else { throw CloudFailure.checksumMismatch }
      return result
    }, unchanged: {
      for handle in handles { guard try handle.unchanged() else { return false } }
      return true
    })
    let hash = try BackendArrivalChatPaths.digest(length: length, read: raw.read).sha256
    guard try raw.unchanged() else { throw BackendArrivalChats.Failure.changedSource }
    return .init(original: original, references: references, raw: raw, sha256: hash)
  }

  public enum ArrivalFailure: Error, Equatable, Sendable {
    case unavailable, wrongAccount, changedBinding, invalidOriginal, rangeReceipt
  }

  /// Account activation retains these SAME owners. The two range callbacks are the shared
  /// bulk owner's durable slice writer and independent descriptor/manifest verification;
  /// this archive never constructs a sender, packer, cache, watcher or receive stage.
  public struct ArrivalOwners: Sendable {
    public let context: BackendArrivalComposition.AttachmentContext
    public let keys: BackendCloudConversationHomeKeys
    public let branches: BackendCloudConversationBranches
    public let reconciler: BackendCloudConversationReconciler
    public let files: BackendArrivalB1FileAuthority
    public let secrets: BackendArrivalB3SecretAccess
    public let homes: @Sendable () async throws -> BackendCloudConversationHomes.ArrivalSelection
    public let resolve: @Sendable (CloudConversationFile) async throws -> BackendArrivalChats.Source
    public let disposition: @Sendable (String) async throws -> BackendArrivalChats.CaptureDisposition
    public let storeRange: @Sendable (BackendArrivalChats.Source, ArrivalPinnedRangeStage.Original, Int64, Int, String) async throws -> ArrivalSlice
    public let verifyRange: @Sendable (BackendArrivalChats.Source, ArrivalPinnedRangeStage.Original, Int64, Int, String, ArrivalSlice) async throws -> Void

    public init(context: BackendArrivalComposition.AttachmentContext, keys: BackendCloudConversationHomeKeys,
      branches: BackendCloudConversationBranches, reconciler: BackendCloudConversationReconciler,
      files: BackendArrivalB1FileAuthority, secrets: BackendArrivalB3SecretAccess,
      homes: @escaping @Sendable () async throws -> BackendCloudConversationHomes.ArrivalSelection,
      resolve: @escaping @Sendable (CloudConversationFile) async throws -> BackendArrivalChats.Source,
      disposition: @escaping @Sendable (String) async throws -> BackendArrivalChats.CaptureDisposition,
      storeRange: @escaping @Sendable (BackendArrivalChats.Source, ArrivalPinnedRangeStage.Original, Int64, Int, String) async throws -> ArrivalSlice,
      verifyRange: @escaping @Sendable (BackendArrivalChats.Source, ArrivalPinnedRangeStage.Original, Int64, Int, String, ArrivalSlice) async throws -> Void) {
      self.context = context
      self.keys = keys
      self.branches = branches
      self.reconciler = reconciler
      self.files = files
      self.secrets = secrets
      self.homes = homes
      self.resolve = resolve
      self.disposition = disposition
      self.storeRange = storeRange
      self.verifyRange = verifyRange
    }
  }

  /// Called once by the authenticated enabled-account source graph, before G17 is requested.
  /// There is deliberately no legacy/off/free fallback that opens ambient provider homes.
  public func arrivalBind(_ owners: ArrivalOwners) throws {
    let context = owners.context
    guard context.capabilities.enabled, context.capabilities.storageEntitled else { throw ArrivalFailure.unavailable }
    guard CloudSyncBytes.hash(Data(context.subject.utf8)) == subjectHash,
      owners.keys.subjectHash == subjectHash, owners.reconciler.subjectHash == subjectHash else { throw ArrivalFailure.wrongAccount }
    try BackendCloudConversationAccount.check(owners.branches.directory, subjectHash: subjectHash)
    try context.lifetime.check()
    if let old = arrivalOwners {
      guard old.context.lifetime === context.lifetime, old.context.engine === context.engine,
        old.secrets === owners.secrets, old.keys === owners.keys, old.branches === owners.branches,
        old.reconciler === owners.reconciler, old.files === owners.files else { throw ArrivalFailure.changedBinding }
      return
    }
    arrivalOwners = owners
  }

  /// An old account's detach cannot remove the replacement account's binding. No shared owner
  /// is stopped here. Pins contain no open descriptors, observations or transfer-stage handles.
  public func arrivalDetach(lifetime: CloudArrivalWriteLifetime) {
    guard arrivalOwners?.context.lifetime === lifetime else { return }
    for pins in arrivalPins { pins.clear() }
    arrivalPins.removeAll()
    arrivalFacts = nil
    arrivalOwners = nil
  }

  /// Ownership does not consult marks, admit originals or publish capture evidence.
  public func arrivalOwnershipRoots(authority: BackendArrivalW4AI.Authority) async throws
    -> (roots: [CloudConversationRoot], containers: [URL]) {
    let owners = try arrivalBinding(authority)
    let selection = try await owners.homes()
    let inventory = try await authority.call { try await selection.discover(keys: owners.keys, branches: owners.branches) }
    try await owners.context.check()
    _ = try arrivalBinding(authority)
    guard inventory.blockedSources.isEmpty, !inventory.roots.isEmpty else {
      throw BackendArrivalChats.Failure.incompleteInventory
    }
    return (inventory.roots, [selection.accountLogins, selection.agents])
  }

  public func arrivalCapture(paths: BackendArrivalPaths,
    secrets: BackendArrivalB3SecretAccess, content: BackendArrivalOriginalContent,
    authority: BackendArrivalW4AI.Authority) async throws -> BackendArrivalChats.CapturePorts {
    let owners = try arrivalBinding(authority)
    guard owners.secrets === secrets else { throw ArrivalFailure.wrongAccount }
    try await owners.context.check()
    try await authority.check()
    guard try await owners.context.engine.arrivalContent() === content else { throw ArrivalFailure.changedBinding }
    _ = try arrivalBinding(authority)
    let pins = ArrivalPins()
    arrivalPins.append(pins)
    return .init(paths: paths, inventory: { [self] in
      try await captureInventory(owners: owners, authority: authority, pins: pins)
    }, disposition: { id in
      try await authority.check()
      let result = try await owners.disposition(id)
      try await authority.check()
      return result
    }, open: { source in
      try authority.checkSynchronous()
      return try pins.open(source, authority: authority)
    }, store: { [self] source, version, raw, offset, length, hash in
      try await storeRange(source: source, version: version, raw: raw, offset: offset,
        length: length, hash: hash, owners: owners, content: content, authority: authority, pins: pins)
    })
  }

  public func arrivalEvidence(authority: BackendArrivalW4AI.Authority) throws -> [BackendArrivalDelegatedEvidence.Fact] {
    _ = try arrivalBinding(authority)
    guard let arrivalFacts else { throw BackendArrivalChats.Failure.incompleteInventory }
    return arrivalFacts
  }

  /// G64/G19 call after assembling the real record and its verified ranges. A custody-only
  /// descriptor is never offered as a catalog record or as a person-only keeper map.
  public func arrivalRetainOriginal(_ entry: ArrivalEntry, content: BackendArrivalOriginalContent,
    keeper: any BackendArrivalRawChatKeeping, authority: BackendArrivalW4AI.Authority) async throws {
    let owners = try arrivalBinding(authority)
    guard try await owners.context.engine.arrivalContent() === content else { throw ArrivalFailure.changedBinding }
    let record = try BackendArrivalChats.decode(entry)
    guard let original = record.original, let operation = original.archiveOperation else { throw ArrivalFailure.invalidOriginal }
    let material = try arrivalRawMaterial(manifestID: original.versionId)
    guard material.original == operation, material.sha256 == original.rawSha256,
      material.raw.length == original.byteLength, material.references.map(\.blob) == original.rawReferences else {
      throw ArrivalFailure.invalidOriginal
    }
    let custody = try arrivalCustodyEntry(recordId: record.recordId,
      workingDirectory: record.workingDirectory, original: original)
    let pinned = try await content.retain(entry: custody, read: { offset, maximum in
      try authority.checkSynchronous()
      return try material.raw.read(offset, maximum)
    })
    guard pinned.rawBytes == original.byteLength, pinned.rawSha256 == original.rawSha256,
      pinned.storageClass == entry.storageClass, pinned.keyEpoch == entry.keyEpoch else { throw ArrivalFailure.invalidOriginal }
    try await authority.check()
    _ = try arrivalBinding(authority)
    try await keeper.retainOriginal(entry, original: pinned)
    try await authority.check()
    _ = try arrivalBinding(authority)
  }

  /// Import into this archive's raw custody before any native placement. The verified record
  /// carries the old manifest and ordered encrypted references; plaintext is read only from
  /// the retained account content owner. Recomputed list identities must match that manifest.
  public func arrivalAdoptOriginal(_ entry: ArrivalEntry, original pinned: ArrivalPinnedRangeStage.Original,
    content: BackendArrivalOriginalContent, authority: BackendArrivalW4AI.Authority) async throws {
    let owners = try arrivalBinding(authority)
    guard try await owners.context.engine.arrivalContent() === content else { throw ArrivalFailure.changedBinding }
    let record = try BackendArrivalChats.decode(entry)
    guard let original = record.original, let manifest = original.archiveOperation,
      manifest.source.sourceId == record.sourceId, manifest.payload.raw["provider"].string == record.provider.rawValue,
      pinned.rawBytes == record.byteLength, pinned.rawSha256 == record.rawSha256,
      pinned.storageClass == .brain, pinned.keyEpoch == record.keyEpoch,
      let width = manifest.payload.raw["chunkBytes"].number, width >= 1,
      width <= Double(CloudWire.maximumPlainChunkBytes), width.rounded() == width else { throw ArrivalFailure.invalidOriginal }
    try Self.validate(manifest)
    let identity = try ArrivalAdmission.captureKey(record: record.recordId, home: record.homeId, source: record.sourceId)
    try authority.withMutation { try load() }
    let expected = arrivalCurrent[identity]
    var chunks: [CloudConversationChunkEntry] = []
    var digest = SHA256()
    var offset: Int64 = 0
    for ref in original.rawReferences {
      try await authority.check()
      _ = try arrivalBinding(authority)
      guard offset < record.byteLength else { throw ArrivalFailure.invalidOriginal }
      let count = Int(min(Int64(width), record.byteLength - offset))
      var bytes = Data()
      while bytes.count < count {
        let maximum = min(BackendArrivalChatPaths.bufferBytes, count - bytes.count)
        let next = try await content.read(pinned, offset: offset + Int64(bytes.count), maximumBytes: maximum)
        guard !next.isEmpty, next.count <= maximum else { throw ArrivalFailure.invalidOriginal }
        bytes.append(next)
      }
      let chunk = CloudConversationChunkEntry(offset: offset, length: count, hash: CloudSyncBytes.hash(bytes))
      digest.update(data: bytes)
      // Same field order as local admission, so re-adopting this archive's own original is
      // byte-identical to the chunk operation it already holds (never an idReused collision).
      var fields: [NativeRPCValue.Field] = [
        .init("v", .number(1)), .init("kind", .string("chunk")), .init("provider", .string(record.provider.rawValue)),
        .init("fileId", .string(manifest.entityId)), .init("offset", .string(String(offset))),
        .init("length", .number(Double(count))), .init("plainHash", .string(chunk.hash))
      ]
      if ref.blobId != (try CloudConversationIdentity.blob(fileID: manifest.entityId,
        deviceID: manifest.originDevice, offset: offset, plainHash: chunk.hash)) {
        fields.append(.init("custodyId", .string(ref.blobId)))
      }
      fields.append(.init("blob", try NativeRPCValue.parseJSON(JSONEncoder().encode(ref))))
      let payload: NativeRPCValue = .object(fields)
      let operation = try arrivalImportedOperation(manifest: manifest,
        id: CloudConversationIdentity.chunkOperation(fileID: manifest.entityId, entry: chunk),
        entity: CloudConversationIdentity.chunkEntity(fileID: manifest.entityId, entry: chunk),
        payload: payload, offset: offset, kind: .append)
      try authority.withMutation {
        try CloudArrivalWriteLifetime.$current.withValue(nil) {
          try self.put(bytes, named: ref.blobId + ".bytes")
          let url = try self.persistence.file(ref.blobId + ".bytes")
          _ = try self.apply([operation], staged: [operation.opId: url])
        }
      }
      chunks.append(chunk)
      offset += Int64(count)
    }
    guard offset == record.byteLength,
      digest.finalize().map({ String(format: "%02x", $0) }).joined() == record.rawSha256,
      CloudConversationIdentity.digest(chunks) == manifest.payload.raw["chunkDigest"].string else { throw ArrivalFailure.invalidOriginal }
    var pages: [String] = []
    var lists: [CloudOperation] = []
    for first in stride(from: 0, to: chunks.count, by: CloudConversationIdentity.listPageEntries) {
      let values = Array(chunks[first..<min(chunks.count, first + CloudConversationIdentity.listPageEntries)])
      let id = try CloudConversationIdentity.listOperation(fileID: manifest.entityId, first: first, entries: values)
      pages.append(id)
      lists.append(try arrivalImportedOperation(manifest: manifest, id: id, entity: manifest.entityId + "/l/" + id,
        payload: .object([.init("v", .number(1)), .init("kind", .string("list")),
          .init("provider", .string(record.provider.rawValue)), .init("fileId", .string(manifest.entityId)),
          .init("first", .number(Double(first))), .init("entries", .array(values.map(\.value)))]), offset: nil, kind: .put))
    }
    guard manifest.payload.raw["pages"].elements == pages.map(NativeRPCValue.string),
      manifest.payload.raw["chunks"].number == Double(chunks.count),
      try await content.read(pinned, offset: offset, maximumBytes: 1).isEmpty else { throw ArrivalFailure.invalidOriginal }
    try await authority.check()
    _ = try arrivalBinding(authority)
    try authority.withMutation {
      try CloudArrivalWriteLifetime.$current.withValue(nil) {
        guard self.arrivalCurrent[identity] == expected else { throw BackendArrivalChats.Failure.ownerConflict }
        _ = try self.apply(lists + [manifest], staged: [:])
        let material = try self.arrivalRawMaterial(manifestID: manifest.opId)
        guard material.sha256 == record.rawSha256 else { throw CloudFailure.checksumMismatch }
        try self.appendAdmission(.init(record, original: original))
      }
    }
  }

  private func arrivalImportedOperation(manifest: CloudOperation, id: String, entity: String,
    payload: NativeRPCValue, offset: Int64?, kind: CloudOperationKind) throws -> CloudOperation {
    let value = CloudValue(payload)
    let operation = CloudOperation(v: 1, opId: id, originDevice: manifest.originDevice, domain: manifest.domain,
      entityId: entity, revision: id, parents: [], kind: kind,
      source: .init(sourceId: manifest.source.sourceId, recordId: manifest.entityId, offset: offset), createdAt: 0,
      payload: value, payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(value)))
    try Self.validate(operation)
    return operation
  }

  private func arrivalBinding(_ authority: BackendArrivalW4AI.Authority) throws -> ArrivalOwners {
    try authority.checkSynchronous()
    guard CloudSyncBytes.hash(Data(authority.subject.utf8)) == subjectHash else { throw ArrivalFailure.wrongAccount }
    guard let owners = arrivalOwners else { throw ArrivalFailure.unavailable }
    guard owners.context.lifetime === authority.lifetime, owners.context.subject == authority.subject,
      owners.context.device.deviceId == authority.deviceId else { throw ArrivalFailure.changedBinding }
    return owners
  }

  private func captureInventory(owners: ArrivalOwners, authority: BackendArrivalW4AI.Authority,
    pins: ArrivalPins) async throws -> BackendArrivalChats.Inventory {
    _ = try arrivalBinding(authority)
    // Clear proof before suspension, so a failed refresh cannot expose the last success as current.
    arrivalFacts = nil
    let selection = try await owners.homes()
    try await owners.context.check()
    let inventory = try await authority.call { try await selection.discover(keys: owners.keys, branches: owners.branches) }
    let cut = try await BackendCloudConversationHomes.arrivalCut(inventory, admit: { [self] file in
      try await authority.check()
      let source = try await owners.resolve(file)
      // Resolution supplies identities only. Never let a resolver substitute another file to read.
      guard source.file.root.sourceID == file.root.sourceID, source.file.root.directory == file.root.directory,
        source.file.relativePath == file.relativePath, source.file.stamp == file.stamp,
        source.file.bytes == file.bytes, source.provider == file.root.provider,
        source.profileId == file.root.profileID, source.profileIds == file.root.profileIDs,
        source.file.root.relativePrefix == file.root.relativePrefix, source.file.root.singleFile == file.root.singleFile,
        source.file.root.branch == file.root.branch else { throw ArrivalFailure.invalidOriginal }
      guard case .active = try await owners.disposition(source.recordId) else { return nil }
      let admitted = try await arrivalAdmit(source, authority: authority, files: owners.files)
      let material = try await self.arrivalRawMaterial(manifestID: admitted.original.versionId)
      let resolved = admitted.source(file)
      try pins.insert(resolved, raw: material.raw)
      return resolved
    }, check: { [self] in
      try await owners.context.check()
      try await authority.check()
      _ = try await self.arrivalBinding(authority)
    })
    _ = try arrivalBinding(authority)
    arrivalFacts = cut.evidence
    return cut.inventory
  }

  private func storeRange(source: BackendArrivalChats.Source, version: String, raw: BackendArrivalChats.Raw,
    offset: Int64, length: Int, hash: String, owners: ArrivalOwners,
    content: BackendArrivalOriginalContent, authority: BackendArrivalW4AI.Authority,
    pins: ArrivalPins) async throws -> ArrivalSlice {
    _ = try arrivalBinding(authority)
    guard let original = source.original, original.versionId == version, offset >= 0, length > 0,
      length <= CloudArrivalBundle.maximumFileSliceBytes, offset <= original.byteLength,
      Int64(length) <= original.byteLength - offset, raw.length == original.byteLength else { throw ArrivalFailure.invalidOriginal }
    let pinned = try pins.open(source, authority: authority)
    guard try raw.unchanged(), try pinned.unchanged(),
      try BackendArrivalChatPaths.digest(length: Int64(length), read: { position, count in
        try pinned.read(offset + position, count)
      }).sha256 == hash else { throw BackendArrivalChats.Failure.changedSource }
    // This is a custody descriptor, not a fabricated provider-chat-2 record or transport slice.
    let entry = try arrivalCustodyEntry(source, original: original)
    let retained: ArrivalPinnedRangeStage.Original
    if let held = try pins.retained(source) { retained = held }
    else {
      retained = try await content.retain(entry: entry, read: { position, maximum in
        try authority.checkSynchronous()
        return try pinned.read(position, maximum)
      })
    }
    try CloudArrivalWire.stableId(retained.sourceId)
    try CloudArrivalWire.stableId(retained.originalId)
    guard retained.rawBytes == original.byteLength, retained.rawSha256 == original.rawSha256,
      retained.storageClass == .brain, retained.keyEpoch == original.keyEpoch else { throw ArrivalFailure.invalidOriginal }
    try pins.remember(source, original: retained)
    try await authority.check()
    guard case .active = try await owners.disposition(source.recordId) else { throw BackendArrivalChats.Failure.changedSource }
    let slice = try await owners.storeRange(source, retained, offset, length, hash)
    guard slice.length.value == Int64(length), slice.sha256 == hash,
      slice.partNumber == 1 else { throw ArrivalFailure.rangeReceipt }
    try CloudArrivalWire.uuid(slice.bundleId)
    try await owners.verifyRange(source, retained, offset, length, hash, slice)
    try await authority.check()
    _ = try arrivalBinding(authority)
    return slice
  }

  private func arrivalCustodyEntry(_ source: BackendArrivalChats.Source,
    original: BackendArrivalChats.Original) throws -> ArrivalEntry {
    try arrivalCustodyEntry(recordId: source.recordId, workingDirectory: source.workingDirectory, original: original)
  }

  private func arrivalCustodyEntry(recordId: String, workingDirectory: PortablePath,
    original: BackendArrivalChats.Original) throws -> ArrivalEntry {
    .init(kind: "chats", recordId: recordId, projectId: workingDirectory.projectId,
      rootId: workingDirectory.rootId, versionId: original.versionId, parents: original.parents,
      originDeviceId: original.originDeviceId, modifiedAt: original.modifiedAt, storageClass: .brain,
      keyEpoch: original.keyEpoch, platforms: [.macos], payloadType: "provider-chat-original-2",
      payload: try CloudWire.decode(CloudValue.self, from: CloudWire.canonical(original)),
      rawBytes: try .init(original.byteLength), rawSha256: original.rawSha256, slices: [])
  }

  /// First admission is a new, durable local original; its source mtime is evidence about the
  /// captured file, not a claim to recover a lost historical author. Imported originals are exact.
  /// Chunk bytes and all causal losers stay in the existing archive, including after restart.
  func arrivalAdmit(_ source: BackendArrivalChats.Source, authority: BackendArrivalW4AI.Authority,
    files: BackendArrivalB1FileAuthority) async throws -> ArrivalAdmission {
    try authority.checkSynchronous()
    guard CloudSyncBytes.hash(Data(authority.subject.utf8)) == subjectHash else { throw ArrivalFailure.wrongAccount }
    try load()
    for id in [source.recordId, source.homeId, source.conversationId] { try CloudArrivalWire.stableId(id) }
    try source.workingDirectory.validate()
    let identity = try ArrivalAdmission.captureKey(record: source.recordId, home: source.homeId, source: source.sourceId)
    let fileID = try source.original?.archiveOperation?.entityId ?? CloudSyncBytes.hash(CloudWire.canonical([
      "arrival-provider-file-2", source.recordId, source.homeId, source.sourceId, authority.deviceId
    ]))
    let expected = arrivalCurrent[identity]
    let prior = try expected.map { try metadata(manifestID: $0) }
    var raw: BackendArrivalChats.Raw?
    try Self.sourceMutation(source, authority: authority, files: files) { raw = try BackendArrivalChats.open(source) }
    guard let raw, raw.length == source.file.bytes else { throw ArrivalFailure.invalidOriginal }
    let guarded = BackendArrivalChats.Raw(length: raw.length, read: { offset, count in
      var bytes = Data()
      try Self.sourceMutation(source, authority: authority, files: files) { bytes = try raw.read(offset, count) }
      return bytes
    }, unchanged: { try raw.unchanged() })
    let digest = try BackendArrivalChatPaths.digest(length: raw.length, read: guarded.read).sha256
    if let imported = source.original {
      guard let operation = imported.archiveOperation,
        try metadata(manifestID: imported.versionId) == operation,
        imported.byteLength == raw.length, imported.rawSha256 == digest else { throw ArrivalFailure.invalidOriginal }
      let material = try arrivalRawMaterial(manifestID: imported.versionId)
      guard material.sha256 == digest, material.references.map(\.blob) == imported.rawReferences else { throw ArrivalFailure.invalidOriginal }
      let admission = ArrivalAdmission(source, original: imported)
      try finishAdmission(admission, expected: expected, source: source, raw: raw, authority: authority, files: files)
      return admission
    }
    if let prior {
      let material = try arrivalRawMaterial(manifestID: prior.opId)
      if material.sha256 == digest, material.raw.length == raw.length,
        let held = arrivalAdmissions[prior.opId], ArrivalAdmission(source, original: held.original) == held {
        let admission = ArrivalAdmission(source, original: held.original)
        try finishAdmission(admission, expected: expected, source: source, raw: raw, authority: authority, files: files)
        return admission
      }
    }
    let state = await self.content.state(storageClass: .brain)
    guard state.available, state.epoch > 0 else { throw CloudFailure.unavailable }
    var entries: [CloudConversationChunkEntry] = []
    var offset: Int64 = 0
    while offset < raw.length {
      try await authority.check()
      let wanted = Int(min(Int64(BackendArrivalChatPaths.bufferBytes), raw.length - offset))
      let bytes = try guarded.read(offset, wanted)
      // The manifest declares one fixed chunk width; a receiver re-derives every boundary from it.
      guard bytes.count == wanted else { throw BackendArrivalChats.Failure.changedSource }
      let chunk = CloudConversationChunkEntry(offset: offset, length: bytes.count, hash: CloudSyncBytes.hash(bytes))
      let chunkID = try CloudConversationIdentity.chunkOperation(fileID: fileID, entry: chunk)
      if let held = operations[chunkID] {
        try Self.validate(held)
        guard held.originDevice == authority.deviceId, held.source.sourceId == source.sourceId,
          try self.bytes(held, chunk) == bytes else { throw CloudFailure.checksumMismatch }
        entries.append(chunk)
        offset += Int64(bytes.count)
        continue
      }
      let blobID = UUID().uuidString.lowercased()
      let envelope = try await self.content.seal(bytes, blobId: blobID, storageClass: .brain,
        purpose: .brain, epoch: state.epoch, codec: .identity)
      guard try await self.content.open(envelope) == bytes else { throw CloudFailure.checksumMismatch }
      let sealed = try CloudSyncCanonical.encode(envelope)
      let ref = CloudSyncBytes.blob(sealed, envelope: envelope)
      let payload: NativeRPCValue = .object([
        .init("v", .number(1)), .init("kind", .string("chunk")), .init("provider", .string(source.provider.rawValue)),
        .init("fileId", .string(fileID)), .init("offset", .string(String(offset))), .init("length", .number(Double(bytes.count))),
        .init("plainHash", .string(chunk.hash)), .init("custodyId", .string(blobID)),
        .init("blob", try NativeRPCValue.parseJSON(JSONEncoder().encode(ref)))
      ])
      let operation = try arrivalOperation(source: source, fileID: fileID, authority: authority,
        id: chunkID,
        entity: CloudConversationIdentity.chunkEntity(fileID: fileID, entry: chunk), kind: .append,
        parents: [], offset: offset, at: 0, payload: payload)
      try Self.sourceMutation(source, authority: authority, files: files) {
        try self.put(sealed, named: blobID + ".envelope")
        try self.put(bytes, named: blobID + ".bytes")
        if self.operations[operation.opId] == nil {
          try self.log.append([try JSONEncoder().encode(operation)])
          self.remember(operation)
        } else if self.operations[operation.opId] != operation { throw CloudFailure.idReused }
      }
      entries.append(chunk)
      offset += Int64(bytes.count)
    }
    var lists: [CloudOperation] = []
    var pages: [String] = []
    for first in stride(from: 0, to: entries.count, by: CloudConversationIdentity.listPageEntries) {
      let values = Array(entries[first..<min(entries.count, first + CloudConversationIdentity.listPageEntries)])
      let id = try CloudConversationIdentity.listOperation(fileID: fileID, first: first, entries: values)
      pages.append(id)
      lists.append(try arrivalOperation(source: source, fileID: fileID, authority: authority, id: id,
        entity: fileID + "/l/" + id, kind: .put, parents: [], offset: nil, at: 0,
        payload: .object([.init("v", .number(1)), .init("kind", .string("list")), .init("provider", .string(source.provider.rawValue)),
          .init("fileId", .string(fileID)), .init("first", .number(Double(first))), .init("entries", .array(values.map(\.value)))])))
    }
    let chain = CloudConversationIdentity.digest(entries)
    let parent = prior?.opId
    let id = try CloudConversationIdentity.manifestOperation(fileID: fileID, digest: chain, bytes: raw.length, parent: parent)
    var payload: NativeRPCValue = .object([
      .init("v", .number(1)), .init("kind", .string("file")), .init("provider", .string(source.provider.rawValue)),
      .init("profileId", .string(source.profileId)), .init("profileIds", .array(source.profileIds.map(NativeRPCValue.string))),
      .init("fileId", .string(fileID)), .init("relativePath", .string(source.file.relativePath)),
      .init("relativePrefix", .string(source.file.root.relativePrefix)), .init("bytes", .string(String(raw.length))),
      .init("chunks", .number(Double(entries.count))), .init("chunkBytes", .number(Double(BackendArrivalChatPaths.bufferBytes))),
      .init("chunkDigest", .string(chain)), .init("pages", .array(pages.map(NativeRPCValue.string)))
    ])
    if let branch = source.file.root.branch { payload = payload.setting("branch", branch.value) }
    let proposed = try arrivalOperation(source: source, fileID: fileID, authority: authority, id: id,
      entity: fileID, kind: parent == nil ? .put : .supersede, parents: parent.map { [$0] } ?? [],
      offset: nil, at: source.file.modifiedAt, payload: payload)
    let manifest = operations[id] ?? proposed
    guard manifest.payload == proposed.payload, manifest.parents == proposed.parents,
      manifest.source == proposed.source, manifest.originDevice == proposed.originDevice else { throw CloudFailure.idReused }
    // A crash after the manifest but before its admission line is recovered by replaying this
    // deterministic original. Neither a fresh timestamp nor a fresh UUID is substituted.
    var admission: ArrivalAdmission?
    try Self.sourceMutation(source, authority: authority, files: files) {
      guard self.arrivalCurrent[identity] == expected, try raw.unchanged() else { throw BackendArrivalChats.Failure.changedSource }
      _ = try self.apply(lists + [manifest], staged: [:])
      let material = try self.arrivalRawMaterial(manifestID: id)
      guard material.sha256 == digest else { throw CloudFailure.checksumMismatch }
      admission = ArrivalAdmission(source, original: try material.arrivalOriginal(keyEpoch: state.epoch))
      if let admission { try self.appendAdmission(admission) }
    }
    guard let admission else { throw ArrivalFailure.invalidOriginal }
    return admission
  }

  private static func sourceMutation(_ source: BackendArrivalChats.Source, authority: BackendArrivalW4AI.Authority,
    files: BackendArrivalB1FileAuthority, operation: () throws -> Void) throws {
    if let keys = BackendArrivalW3Keys.mutationAuthority, keys.account !== authority.lifetime { throw ArrivalFailure.wrongAccount }
    try files.withCapture(sourceId: source.sourceId) {
      try BackendArrivalB1FileAuthority.withMutation(account: authority.lifetime) {
        func commit() throws {
          try authority.withAttachmentMutation(under: authority.lifetime) {
            try CloudArrivalWriteLifetime.$current.withValue(nil, operation: operation)
          }
        }
        if BackendArrivalW3Keys.mutationAuthority != nil {
          // B1 acquired the account. S15 acquires its attachment inside that account, then
          // W4 acquires its own attachment. Clear only the redundant routing tag while all
          // three real guards remain held, so transitive writes cannot recursively relock it.
          try BackendArrivalW3Keys.withCurrentOwnerMutationInsideAccount {
            try BackendArrivalW3Keys.$mutationAuthority.withValue(nil, operation: commit)
          }
        } else {
          try commit()
        }
      }
    }
  }

  private func finishAdmission(_ admission: ArrivalAdmission, expected: String?, source: BackendArrivalChats.Source,
    raw: BackendArrivalChats.Raw, authority: BackendArrivalW4AI.Authority, files: BackendArrivalB1FileAuthority) throws {
    try Self.sourceMutation(source, authority: authority, files: files) {
      guard self.arrivalCurrent[try admission.captureKey] == expected, try raw.unchanged() else { throw BackendArrivalChats.Failure.changedSource }
      try self.appendAdmission(admission)
    }
  }

  private func arrivalOperation(source: BackendArrivalChats.Source, fileID: String, authority: BackendArrivalW4AI.Authority,
    id: String, entity: String, kind: CloudOperationKind, parents: [String], offset: Int64?, at: Int64,
    payload: NativeRPCValue) throws -> CloudOperation {
    let value = CloudValue(payload)
    let operation = CloudOperation(v: 1, opId: id, originDevice: authority.deviceId, domain: source.provider.domain,
      entityId: entity, revision: id, parents: parents, kind: kind,
      source: .init(sourceId: source.sourceId, recordId: fileID, offset: offset), createdAt: at,
      payload: value, payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(value)))
    try Self.validate(operation)
    return operation
  }

  private func appendAdmission(_ admission: ArrivalAdmission) throws {
    try admission.validate()
    if let old = arrivalAdmissions[admission.original.versionId] {
      guard old == admission else { throw CloudFailure.idReused }
    } else {
      let bytes = try JSONEncoder().encode(ArrivalIndexLine(arrivalOriginal: admission))
      try log.append([bytes])
      guard try log.lines().last == bytes else { throw CloudFailure.checksumMismatch }
    }
    remember(admission)
  }

  private func remember(_ admission: ArrivalAdmission) {
    arrivalAdmissions[admission.original.versionId] = admission
    if let operation = admission.original.archiveOperation {
      // Validation precedes every call, so this key is already known to be encodable.
      arrivalCurrent[admission.recordId + "\0" + admission.homeId + "\0" + operation.source.sourceId] = admission.original.versionId
    }
  }

  private struct ArrivalIndexLine: Codable {
    let arrivalOriginal: ArrivalAdmission
  }

  struct ArrivalAdmission: Codable, Equatable, Sendable {
    let recordId: String
    let homeId: String
    let conversationId: String
    let workingDirectory: PortablePath
    let format: BackendArrivalChatPaths.Format
    let layout: String
    let links: [String]
    let name: String
    let original: BackendArrivalChats.Original
    var fileID: String { original.archiveOperation?.entityId ?? "" }
    var captureKey: String {
      get throws {
        guard let operation = original.archiveOperation else { throw ArrivalFailure.invalidOriginal }
        return try Self.captureKey(record: recordId, home: homeId, source: operation.source.sourceId)
      }
    }
    static func captureKey(record: String, home: String, source: String) throws -> String {
      for id in [record, home, source] { try CloudArrivalWire.stableId(id) }
      return record + "\0" + home + "\0" + source
    }

    init(_ source: BackendArrivalChats.Source, original: BackendArrivalChats.Original) {
      recordId = source.recordId
      homeId = source.homeId
      conversationId = source.conversationId
      workingDirectory = source.workingDirectory
      format = source.format
      layout = source.layout
      links = source.links
      name = source.name
      self.original = original
    }
    init(_ record: BackendArrivalChats.Record, original: BackendArrivalChats.Original) {
      recordId = record.recordId
      homeId = record.homeId
      conversationId = record.conversationId
      workingDirectory = record.workingDirectory
      format = record.sourceFormat
      layout = record.layout
      links = record.links
      name = record.name
      self.original = original
    }
    func validate() throws {
      for id in [recordId, homeId, conversationId] + links { try CloudArrivalWire.stableId(id) }
      try workingDirectory.validate()
      guard original.archiveOperation != nil, BackendArrivalChatPaths.safeConversation(conversationId),
        CloudConversationEnumerator.safeRelative(layout), Set(links).count == links.count else { throw ArrivalFailure.invalidOriginal }
    }
    func source(_ file: CloudConversationFile) -> BackendArrivalChats.Source {
      .init(recordId: recordId, homeId: homeId, file: file, conversationId: conversationId,
        workingDirectory: workingDirectory, format: format, layout: layout, links: links, name: name, original: original)
    }
  }

}

/// Only immutable read handles cross CapturePorts' synchronous open boundary. The durable
/// source of truth is still the archive index and raw chunks; this map owns no history or bytes.
private final class ArrivalPins: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [String: (BackendArrivalChats.Original, BackendArrivalChats.Raw)] = [:]
  private var originals: [String: ArrivalPinnedRangeStage.Original] = [:]
  private var closed = false
  private func key(_ source: BackendArrivalChats.Source) throws -> String {
    guard let original = source.original else { throw BackendCloudConversationArchive.ArrivalFailure.invalidOriginal }
    // This is a transient capability lookup, not a file/home/original identity.
    let metadata = BackendCloudConversationArchive.ArrivalAdmission(source, original: original)
    return try CloudConversationIdentity.uuid([source.sourceId, CloudSyncBytes.hash(CloudWire.canonical(metadata)),
      source.file.root.directory.path, source.file.relativePath, source.file.stamp, source.profileId,
      source.profileIds.joined(separator: "\0"), source.file.root.relativePrefix])
  }
  func insert(_ source: BackendArrivalChats.Source, raw: BackendArrivalChats.Raw) throws {
    guard let original = source.original, raw.length == original.byteLength else { throw BackendCloudConversationArchive.ArrivalFailure.invalidOriginal }
    let key = try key(source)
    try lock.withLock {
      guard !closed else { throw CancellationError() }
      if let prior = values[key], prior.0 != original { throw CloudFailure.idReused }
      values[key] = (original, raw)
    }
  }
  func open(_ source: BackendArrivalChats.Source, authority: BackendArrivalW4AI.Authority) throws -> BackendArrivalChats.Raw {
    let key = try key(source)
    let held = try lock.withLock {
      guard !closed else { throw CancellationError() }
      return values[key]
    }
    guard let held, held.0 == source.original else { throw BackendCloudConversationArchive.ArrivalFailure.invalidOriginal }
    return .init(length: held.1.length, read: { offset, maximum in
      try authority.checkSynchronous()
      try self.checkOpen()
      let bytes = try held.1.read(offset, maximum)
      try self.checkOpen()
      try authority.checkSynchronous()
      return bytes
    }, unchanged: {
      try authority.checkSynchronous()
      try self.checkOpen()
      return try held.1.unchanged()
    })
  }
  private func checkOpen() throws {
    try lock.withLock { guard !closed else { throw CancellationError() } }
  }
  func retained(_ source: BackendArrivalChats.Source) throws -> ArrivalPinnedRangeStage.Original? {
    let key = try key(source)
    return try lock.withLock {
      guard !closed else { throw CancellationError() }
      return originals[key]
    }
  }
  func remember(_ source: BackendArrivalChats.Source, original: ArrivalPinnedRangeStage.Original) throws {
    let key = try key(source)
    try lock.withLock {
      guard !closed, values[key] != nil else { throw CancellationError() }
      if let held = originals[key], held != original { throw CloudFailure.idReused }
      originals[key] = original
    }
  }
  func clear() {
    lock.withLock {
      closed = true
      values.removeAll()
      originals.removeAll()
    }
  }
}


/// Pins the archive's immutable chunk identity without retaining one descriptor per chunk.
/// One bounded read opens at most one file, checking its original inode/stamp before and after.
private struct ArrivalPinnedChunk: Sendable {
  let offset: Int64
  let length: Int
  private let root: URL
  private let name: String
  private let stamp: String
  init(file: URL, offset: Int64, length: Int, hash: String) throws {
    root = file.deletingLastPathComponent()
    name = file.lastPathComponent
    let descriptor = try CloudConversationFileAccess.open(root: root, relativePath: name)
    defer { Darwin.close(descriptor) }
    stamp = try CloudConversationFileAccess.stamp(descriptor)
    guard try CloudConversationFileAccess.identity(descriptor).size == Int64(length) else { throw CloudFailure.checksumMismatch }
    self.offset = offset
    self.length = length
    let checked = try BackendArrivalChatPaths.digest(length: Int64(length), read: {
      try CloudConversationFileAccess.read(descriptor, at: $0, count: $1)
    })
    guard checked.sha256 == hash, try CloudConversationFileAccess.stamp(descriptor) == stamp else { throw CloudFailure.checksumMismatch }
  }
  func unchanged() throws -> Bool {
    let current = try CloudConversationFileAccess.open(root: root, relativePath: name)
    defer { Darwin.close(current) }
    return try CloudConversationFileAccess.stamp(current) == stamp
  }
  func read(_ position: Int64, _ maximum: Int) throws -> Data {
    guard position >= 0, maximum >= 0, position <= Int64(length),
      maximum <= BackendArrivalChatPaths.bufferBytes, Int64(maximum) <= Int64(length) - position else {
      throw BackendArrivalChats.Failure.invalidRange
    }
    let current = try CloudConversationFileAccess.open(root: root, relativePath: name)
    defer { Darwin.close(current) }
    guard try CloudConversationFileAccess.stamp(current) == stamp else { throw BackendArrivalChats.Failure.changedSource }
    let bytes = try CloudConversationFileAccess.read(current, at: position, count: maximum)
    guard bytes.count == maximum, try CloudConversationFileAccess.stamp(current) == stamp,
      try unchanged() else { throw BackendArrivalChats.Failure.changedSource }
    return bytes
  }
}
