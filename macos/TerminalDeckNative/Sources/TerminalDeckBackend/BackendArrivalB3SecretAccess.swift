import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

/// Optional compare-and-replace at an existing credential writer, for a person's Use this version.
public protocol BackendArrivalB3ReplacingSecret: CloudSecretsLogicalStore {
  func arrivalReplace(_ record: CloudSecretRecord, expecting: CloudSecretRecord?) async throws -> CloudApplyStatus
}

/// Account adapter over the retained secrets graph and its ciphertext keeper. No key/store factory lives here.
public actor BackendArrivalB3SecretAccess {
  @TaskLocal static var ownerLease: ObjectIdentifier?
  public enum Failure: Error, Sendable { case unavailable, changed, invalidMaterial, historicalEpoch, missingWriter, invalidScalar, ambiguousReference, stageCleanup }
  public struct Raw: Codable, Equatable, Sendable {
    public let subject: CloudSubject
    public let storageClass: CloudStorageClass
    public let epoch: Int
    public let bytes: Int64
    public let sha256: String
    public let parts: [String]
    public let partSha256: [String]?
    public let partIndex: String?
    public let partIndexDepth: Int?
    public init(subject: CloudSubject, epoch: Int, bytes: Int64, sha256: String, parts: [String]) {
      self.subject = subject; storageClass = .secrets; self.epoch = epoch
      self.bytes = bytes; self.sha256 = sha256; self.parts = parts
      partSha256 = nil; partIndex = nil; partIndexDepth = nil
    }
    public init(subject: CloudSubject, epoch: Int, bytes: Int64, sha256: String, parts: [String], partSha256: [String]) {
      self.subject = subject; storageClass = .secrets; self.epoch = epoch
      self.bytes = bytes; self.sha256 = sha256; self.parts = parts
      self.partSha256 = partSha256; partIndex = nil; partIndexDepth = nil
    }
    public init(subject: CloudSubject, epoch: Int, bytes: Int64, sha256: String, parts: [String],
      partIndex: String, partIndexDepth: Int) {
      self.subject = subject; storageClass = .secrets; self.epoch = epoch
      self.bytes = bytes; self.sha256 = sha256; self.parts = parts
      partSha256 = nil; self.partIndex = partIndex; self.partIndexDepth = partIndexDepth
    }
  }
  private struct PartRange: Codable, Sendable {
    let first: Int64
    let count: Int64
    let reference: String
  }
  private struct PartPage: Codable, Sendable {
    let subject: CloudSubject
    let epoch: Int
    let first: Int64
    let count: Int64
    let depth: Int
    let parts: [String]
    let hashes: [String]
    let children: [PartRange]
  }
  private static let pageWidth = 128
  private struct Ledger: Codable {
    var values: [BackendArrivalW3Keys.Value] = []
    var aliases: [String: BackendArrivalKeys.Sealed] = [:]
    var catalog: [ArrivalEntry] = []
    var accepted: [ArrivalIndexAnswer] = []
    var generations: [String: ArrivalCounter] = [:]
  }
  private struct CredentialIndex: Codable {
    var records: [String: BackendArrivalKeys.Sealed] = [:]
  }
  private let subject: CloudSubject
  private let deviceId: String
  private weak var graph: BackendCloudSecretsGraph?
  private let content: CloudSecretsContent
  private let local: any CloudSecretsLocalKeyPort
  private let custody: BackendCloudSecretsConflicts
  private let lifetime: CloudArrivalWriteLifetime
  private let current: @Sendable () async throws -> Void
  private let root: @Sendable (Int) async throws -> Data
  private var serverReference: (@Sendable (String) async throws -> BackendArrivalServerCredentialReference?)?
  private var originalContent: BackendArrivalOriginalContent?
  private var receiveStage: ArrivalPinnedRangeStage?
  private var catalogStamp: UInt64 = 0
  private var credentialBusy = false
  private var credentialWaiters: [CheckedContinuation<Void, Never>] = []

  public init(subject: CloudSubject, deviceId: String, graph: BackendCloudSecretsGraph,
    content: CloudSecretsContent, local: any CloudSecretsLocalKeyPort, custody: BackendCloudSecretsConflicts,
    lifetime: CloudArrivalWriteLifetime, check: @escaping @Sendable () async throws -> Void,
    root: @escaping @Sendable (Int) async throws -> Data) {
    self.subject = subject; self.deviceId = deviceId; self.graph = graph; self.content = content
    self.local = local; self.custody = custody; self.lifetime = lifetime; current = check; self.root = root
  }
  // An owning graph may inject its existing stage; the original public initializer remains intact.
  init(subject: CloudSubject, deviceId: String, graph: BackendCloudSecretsGraph,
    content: CloudSecretsContent, local: any CloudSecretsLocalKeyPort, custody: BackendCloudSecretsConflicts,
    lifetime: CloudArrivalWriteLifetime, check: @escaping @Sendable () async throws -> Void,
    root: @escaping @Sendable (Int) async throws -> Data, receiveStage: ArrivalPinnedRangeStage) {
    self.subject = subject; self.deviceId = deviceId; self.graph = graph; self.content = content
    self.local = local; self.custody = custody; self.lifetime = lifetime; current = check; self.root = root
    self.receiveStage = receiveStage
  }
  private func check() async throws {
    try Task.checkCancellation()
    try lifetime.check()
    if let authority = BackendArrivalW3Keys.mutationAuthority {
      guard authority.account === lifetime else { throw Failure.changed }
      try authority.attachment.check()
    }
    try await current()
    guard let graph, !(await graph.isSealed()) else { throw Failure.unavailable }
    let graphFence = try await graph.arrivalMutationFence()
    guard let key = try await local.read(), key.subject == subject, key.deviceId == deviceId,
      key.acknowledged != false else { throw CloudFailure.secretsLocked }
    try lifetime.check()
    try graphFence.check()
    try BackendArrivalW3Keys.mutationAuthority?.attachment.check()
  }
  private func withCustodyWriter<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
    try await check()
    if let authority = BackendArrivalW3Keys.mutationAuthority, authority.account !== lifetime { throw Failure.changed }
    if let lease = BackendArrivalW3Keys.keeperLease, lease.account !== lifetime { throw Failure.changed }
    if let current = CloudArrivalWriteLifetime.current, current !== lifetime { throw Failure.changed }
    guard let graph else { throw Failure.unavailable }
    let fence = try await graph.arrivalMutationFence()
    let fences = BackendArrivalW3Keys.additionalOwnerFences
    return try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
      try await BackendArrivalW3Keys.$additionalOwnerFences.withValue(fences + [fence], operation: operation)
    }
  }
  private func retainCiphertext(_ bytes: Data) async throws -> String {
    let custody = custody
    return try await withCustodyWriter { try await custody.arrivalRetain(bytes) }
  }
  private func writeIndex(_ name: String, reference: String) async throws {
    let custody = custody
    try await withCustodyWriter { try await custody.arrivalIndex(name, reference: reference) }
  }
  private func epoch() async throws -> Int {
    try await check()
    let state = await content.state(storageClass: .secrets)
    guard state.available else { throw CloudFailure.secretsLocked }
    return state.epoch
  }
  public func seal(_ bytes: Data) async throws -> BackendArrivalKeys.Sealed {
    try await seal(byteCount: Int64(bytes.count)) { offset, maximum in
      guard offset >= 0, offset <= Int64(bytes.count) else { throw Failure.invalidMaterial }
      let start = Int(offset)
      return bytes.subdata(in: start..<min(bytes.count, start + maximum))
    }
  }
  /// Large inputs enter this bounded range path directly; no small-file read or unbounded fallback.
  public func seal(byteCount: Int64, read: @Sendable (Int64, Int) throws -> Data) async throws -> BackendArrivalKeys.Sealed {
    let epoch = try await epoch()
    return try await sealRanges(byteCount: byteCount, keyEpoch: epoch, read: { try read($0, $1) })
  }
  private func sealRanges(byteCount: Int64, keyEpoch: Int,
    read: @Sendable (Int64, Int) async throws -> Data) async throws -> BackendArrivalKeys.Sealed {
    guard byteCount >= 0, keyEpoch > 0 else { throw Failure.invalidMaterial }
    // The current account must still be unlocked even when retaining an authorized historical original.
    _ = try await epoch()
    var key = try await root(keyEpoch)
    defer { key.resetBytes(in: 0..<key.count) }
    var parts: [String] = []
    var hashes: [String] = []
    var pages: [PartRange] = []
    var partCount: Int64 = 0
    var offset: Int64 = 0
    var digest = SHA256()
    repeat {
      try await check()
      let maximum = Int(min(Int64(CloudWire.maximumPlainChunkBytes), byteCount - offset))
      let bytes: Data
      if maximum == 0 { bytes = Data() }
      else { bytes = try await read(offset, maximum) }
      guard bytes.count == maximum else { throw Failure.changed }
      digest.update(data: bytes)
      hashes.append(CloudSecretsCrypto.hash(bytes))
      let envelope = try CloudSecretsCrypto.sealContent(bytes, root: key, sub: subject.sub,
        blobId: UUID().uuidString.lowercased(), purpose: .secret, epoch: keyEpoch, codec: .identity)
      try await check()
      parts.append(try await retainCiphertext(CloudWire.canonical(envelope)))
      offset += Int64(bytes.count)
      partCount += 1
      if parts.count == Self.pageWidth {
        let page = PartPage(subject: subject, epoch: keyEpoch, first: partCount - Int64(parts.count),
          count: Int64(parts.count), depth: 0, parts: parts, hashes: hashes, children: [])
        pages.append(try await retainPage(page, key: key))
        parts.removeAll(keepingCapacity: true); hashes.removeAll(keepingCapacity: true)
      }
    } while offset < byteCount
    let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
    let raw: Raw
    if pages.isEmpty {
      raw = Raw(subject: subject, epoch: keyEpoch, bytes: byteCount, sha256: hash, parts: parts, partSha256: hashes)
    } else {
      if !parts.isEmpty {
        pages.append(try await retainPage(.init(subject: subject, epoch: keyEpoch,
          first: partCount - Int64(parts.count), count: Int64(parts.count), depth: 0,
          parts: parts, hashes: hashes, children: []), key: key))
      }
      var depth = 0
      while pages.count > 1 {
        depth += 1
        var parents: [PartRange] = []
        for start in Swift.stride(from: 0, to: pages.count, by: Self.pageWidth) {
          let children = Array(pages[start..<min(start + Self.pageWidth, pages.count)])
          let count = children.reduce(Int64(0)) { $0 + $1.count }
          parents.append(try await retainPage(.init(subject: subject, epoch: keyEpoch,
            first: children[0].first, count: count, depth: depth, parts: [], hashes: [], children: children), key: key))
        }
        pages = parents
      }
      guard let page = pages.first, page.first == 0, page.count == partCount else { throw Failure.invalidMaterial }
      raw = Raw(subject: subject, epoch: keyEpoch, bytes: byteCount, sha256: hash, parts: [],
        partIndex: page.reference, partIndexDepth: depth)
    }
    // Manifest hashes, lengths and associations remain inside the existing account custody seal.
    let manifest = try CloudSecretsCrypto.sealContent(CloudWire.canonical(raw), root: key, sub: subject.sub,
      blobId: UUID().uuidString.lowercased(), purpose: .secret, epoch: keyEpoch, codec: .identity)
    try await check()
    let reference = try await retainCiphertext(CloudWire.canonical(manifest))
    try await check()
    return .init(reference: reference, rawBytes: byteCount, rawSha256: hash)
  }
  private func retainPage(_ page: PartPage, key: Data) async throws -> PartRange {
    try await check()
    let envelope = try CloudSecretsCrypto.sealContent(CloudWire.canonical(page), root: key, sub: subject.sub,
      blobId: UUID().uuidString.lowercased(), purpose: .secret, epoch: page.epoch, codec: .identity)
    let reference = try await retainCiphertext(CloudWire.canonical(envelope))
    try await check()
    return .init(first: page.first, count: page.count, reference: reference)
  }
  private struct OpenedEnvelope {
    let bytes: Data
    let epoch: Int
  }
  private func openedEnvelope(_ reference: String, epoch expectedEpoch: Int? = nil) async throws -> OpenedEnvelope {
    try await check()
    // arrivalRead independently checks the ciphertext SHA-256 against its durable opaque handle.
    let bytes = try await custody.arrivalRead(reference)
    let envelope = try CloudWire.decode(CloudContentEnvelope.self, from: bytes, maximumBytes: CloudWire.maximumBlobBytes)
    guard envelope.storageClass == .secrets, envelope.purpose == .secret, envelope.epoch > 0,
      expectedEpoch == nil || expectedEpoch == envelope.epoch else { throw Failure.invalidMaterial }
    var key = try await root(envelope.epoch)
    defer { key.resetBytes(in: 0..<key.count) }
    try await check()
    let plain = try CloudSecretsCrypto.openContent(envelope, root: key, sub: subject.sub, epoch: envelope.epoch)
    try await check()
    return .init(bytes: plain, epoch: envelope.epoch)
  }
  private func openEnvelope(_ reference: String, epoch expectedEpoch: Int? = nil) async throws -> Data {
    try await openedEnvelope(reference, epoch: expectedEpoch).bytes
  }
  private static func validHash(_ hash: String) -> Bool {
    hash.utf8.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
  private func rawManifest(reference: String) async throws -> Raw {
    guard Self.validHash(reference) else { throw Failure.invalidMaterial }
    let opened = try await openedEnvelope(reference)
    let raw = try CloudWire.decode(Raw.self, from: opened.bytes, maximumBytes: CloudWire.maximumPlainChunkBytes)
    let stride = Int64(CloudWire.maximumPlainChunkBytes)
    guard raw.subject == subject, raw.storageClass == .secrets, raw.epoch == opened.epoch, raw.epoch > 0,
      raw.bytes >= 0, Self.validHash(raw.sha256) else { throw Failure.invalidMaterial }
    let count = max(1, raw.bytes / stride + (raw.bytes % stride == 0 ? 0 : 1))
    if let index = raw.partIndex {
      // The bound follows from a signed-64-bit length and the fanout, rather than a material-size cap.
      var maximumDepth = 0, capacity = Int64(Self.pageWidth)
      while capacity < count {
        maximumDepth += 1
        if capacity > Int64.max / Int64(Self.pageWidth) { break }
        capacity *= Int64(Self.pageWidth)
      }
      guard Self.validHash(index), raw.parts.isEmpty, raw.partSha256 == nil,
        let depth = raw.partIndexDepth, depth == maximumDepth else { throw Failure.invalidMaterial }
    } else {
      guard raw.partIndexDepth == nil, Int64(raw.parts.count) == count,
        raw.parts.allSatisfy(Self.validHash) else { throw Failure.invalidMaterial }
      if let hashes = raw.partSha256 {
        guard hashes.count == raw.parts.count, hashes.allSatisfy(Self.validHash) else { throw Failure.invalidMaterial }
      }
    }
    return raw
  }
  /// Opens a sealed manifest or an imported alias in the same durable, account-checked custody.
  /// The reference is kept opaque; no process-local descriptor table is used.
  public func material(reference: String) async throws -> BackendArrivalKeys.Sealed {
    try await check()
    guard !reference.isEmpty, !reference.contains("\0") else { throw Failure.invalidMaterial }
    let ledger = try await loadLedger()
    let alias = ledger.aliases[reference]
    let raw = try await rawManifest(reference: alias?.reference ?? reference)
    if let alias {
      guard alias.rawBytes == raw.bytes, alias.rawSha256 == raw.sha256,
        ledger.aliases[alias.reference] == nil else { throw Failure.invalidMaterial }
    }
    try await check()
    return .init(reference: reference, rawBytes: raw.bytes, rawSha256: raw.sha256)
  }
  private func manifest(_ material: BackendArrivalKeys.Sealed) async throws -> Raw {
    guard !material.reference.isEmpty, !material.reference.contains("\0"), material.rawBytes >= 0, Self.validHash(material.rawSha256) else { throw Failure.invalidMaterial }
    let ledger = try await loadLedger()
    let local = ledger.aliases[material.reference] ?? material
    guard local.rawBytes == material.rawBytes, local.rawSha256 == material.rawSha256,
      ledger.aliases[local.reference] == nil else { throw Failure.invalidMaterial }
    let raw = try await rawManifest(reference: local.reference)
    guard raw.bytes == material.rawBytes, raw.sha256 == material.rawSha256 else { throw Failure.invalidMaterial }
    return raw
  }
  private func partAddress(_ index: Int64, raw: Raw) async throws -> (reference: String, hash: String?) {
    guard let root = raw.partIndex, let depth = raw.partIndexDepth else {
      return (raw.parts[Int(index)], raw.partSha256?[Int(index)])
    }
    let stride = Int64(CloudWire.maximumPlainChunkBytes)
    let count = max(1, raw.bytes / stride + (raw.bytes % stride == 0 ? 0 : 1))
    var range = PartRange(first: 0, count: count, reference: root)
    var remainingDepth = depth
    while true {
      let page = try CloudWire.decode(PartPage.self, from: await openEnvelope(range.reference, epoch: raw.epoch), maximumBytes: CloudWire.maximumPlainChunkBytes)
      guard page.subject == subject, page.epoch == raw.epoch, page.first == range.first,
        page.count == range.count, page.depth == remainingDepth,
        index >= page.first, index - page.first < page.count else { throw Failure.invalidMaterial }
      if remainingDepth == 0 {
        guard page.children.isEmpty, page.parts.count <= Self.pageWidth,
          Int64(page.parts.count) == page.count, page.hashes.count == page.parts.count,
          page.parts.allSatisfy(Self.validHash), page.hashes.allSatisfy(Self.validHash) else { throw Failure.invalidMaterial }
        let local = Int(index - page.first)
        return (page.parts[local], page.hashes[local])
      }
      guard page.parts.isEmpty, page.hashes.isEmpty, !page.children.isEmpty,
        page.children.count <= Self.pageWidth else { throw Failure.invalidMaterial }
      var next = page.first
      var selected: PartRange?
      for child in page.children {
        guard child.first == next, child.count > 0, Self.validHash(child.reference),
          child.count <= page.count - (next - page.first) else { throw Failure.invalidMaterial }
        if index >= next, index - next < child.count { selected = child }
        next += child.count
      }
      guard next - page.first == page.count, let selected else { throw Failure.invalidMaterial }
      range = selected
      remainingDepth -= 1
    }
  }
  private func part(_ index: Int64, raw: Raw) async throws -> Data {
    let address = try await partAddress(index, raw: raw)
    let bytes = try await openEnvelope(address.reference, epoch: raw.epoch)
    let stride = Int64(CloudWire.maximumPlainChunkBytes)
    let expected = Int(min(stride, raw.bytes - index * stride))
    guard bytes.count == expected else { throw ArrivalFailure.checksumMismatch }
    if let hash = address.hash {
      guard CloudSecretsCrypto.hash(bytes) == hash else { throw ArrivalFailure.checksumMismatch }
    }
    return bytes
  }
  public func open(_ material: BackendArrivalKeys.Sealed) async throws -> Data {
    let raw = try await manifest(material)
    var bytes = Data()
    let stride = Int64(CloudWire.maximumPlainChunkBytes)
    let count = max(1, raw.bytes / stride + (raw.bytes % stride == 0 ? 0 : 1))
    for index in 0..<count { bytes.append(try await part(index, raw: raw)) }
    guard Int64(bytes.count) == raw.bytes, BackendArrivalKeys.Disk.hash(bytes) == raw.sha256 else { throw ArrivalFailure.checksumMismatch }
    try await check()
    return bytes
  }
  /// Only intersecting chunks are opened. Each ciphertext handle, AEAD, size and available
  /// plaintext chunk digest is independently checked; the caller verifies the whole original before activation.
  public func read(_ material: BackendArrivalKeys.Sealed, offset: Int64, maximumBytes: Int) async throws -> Data {
    guard offset >= 0, maximumBytes > 0 else { throw Failure.invalidMaterial }
    let raw = try await manifest(material)
    guard offset <= raw.bytes else { throw Failure.invalidMaterial }
    let count = Int(min(Int64(maximumBytes), min(Int64(CloudWire.maximumPlainChunkBytes), raw.bytes - offset)))
    let stride = Int64(CloudWire.maximumPlainChunkBytes)
    var result = Data()
    var position = offset
    while result.count < count {
      let index = position / stride
      let bytes = try await part(index, raw: raw)
      let start = Int(position % stride)
      let length = min(count - result.count, bytes.count - start)
      result.append(bytes.subdata(in: start..<(start + length)))
      position += Int64(length)
    }
    try await check()
    return result
  }
  private func credentialLock() async {
    if !credentialBusy { credentialBusy = true; return }
    await withCheckedContinuation { credentialWaiters.append($0) }
  }
  private func credentialUnlock() {
    if credentialWaiters.isEmpty { credentialBusy = false } else { credentialWaiters.removeFirst().resume() }
  }
  public func credentialReference(exactURL: String) async throws -> String {
    await credentialLock(); defer { credentialUnlock() }
    try await check()
    let indexName = "credentials-" + CloudSecretsCrypto.hash(try CloudWire.canonical(subject))
    var index = CredentialIndex()
    if let saved = try await custody.arrivalIndex(indexName) {
      index = try CloudWire.decode(CredentialIndex.self, from: await openEnvelope(saved), maximumBytes: CloudWire.maximumPlainChunkBytes)
    }
    for (id, material) in index.records {
      let record = try CloudWire.decode(CloudSecretRecord.self, from: await open(material), maximumBytes: CloudWire.maximumPlainChunkBytes)
      if record.sourceId == "arrival-credentials", record.recordId == id,
        record.domain == CloudSecretsDomain.app.rawValue, record.payload.raw["exactURL"].string == exactURL { return id }
    }
    let id = UUID().uuidString.lowercased()
    let record = CloudSecretRecord(sourceId: "arrival-credentials", recordId: id, domain: CloudSecretsDomain.app.rawValue,
      payload: .init(.object([.init("exactURL", .string(exactURL))])))
    index.records[id] = try await seal(CloudWire.canonical(record))
    let epoch = try await epoch()
    let envelope = try await content.seal(CloudWire.canonical(index), blobId: UUID().uuidString.lowercased(),
      storageClass: .secrets, purpose: .secret, epoch: epoch, codec: .identity)
    let reference = try await retainCiphertext(CloudWire.canonical(envelope))
    try await check()
    try await writeIndex(indexName, reference: reference)
    return id
  }
  /// The native supplier binds the pure reference snapshot from the already-activated server owner.
  /// It does not capture, repair or migrate credentials during discovery.
  public func bindServerReferences(_ read: @escaping @Sendable (String) async throws -> BackendArrivalServerCredentialReference?) async throws {
    try await check()
    if serverReference == nil { serverReference = read }
  }
  private func credentialIndex() async throws -> CredentialIndex {
    let name = "credentials-" + CloudSecretsCrypto.hash(try CloudWire.canonical(subject))
    guard let saved = try await custody.arrivalIndex(name) else { return CredentialIndex() }
    return try CloudWire.decode(CredentialIndex.self, from: await openEnvelope(saved), maximumBytes: CloudWire.maximumPlainChunkBytes)
  }
  private func credentialOwner(_ record: CloudSecretRecord) async throws -> any CloudSecretsLogicalStore {
    guard let graph else { throw Failure.unavailable }
    let stores = try await graph.arrivalOwners().2.filter { $0.sourceId == record.sourceId && $0.domain.rawValue == record.domain }
    guard stores.count == 1, let owner = stores.first else { throw Failure.unavailable }
    try await owner.validate(record)
    try await check()
    return owner
  }
  /// Retains an exact typed record supplied by its existing credential owner. This is internal
  /// runtime custody, never a tool for arbitrary plaintext or a new source inventory.
  public func credentialReference(record: CloudSecretRecord) async throws -> String {
    try await check()
    _ = try await credentialOwner(record)
    await credentialLock(); defer { credentialUnlock() }
    var index = try await credentialIndex()
    for (reference, material) in index.records {
      let retained = try CloudWire.decode(CloudSecretRecord.self, from: await open(material), maximumBytes: CloudWire.maximumPlainChunkBytes)
      if retained == record { return reference }
    }
    let reference = UUID().uuidString.lowercased()
    index.records[reference] = try await seal(CloudWire.canonical(record))
    let epoch = try await epoch()
    let envelope = try await content.seal(CloudWire.canonical(index), blobId: UUID().uuidString.lowercased(),
      storageClass: .secrets, purpose: .secret, epoch: epoch, codec: .identity)
    let saved = try await retainCiphertext(CloudWire.canonical(envelope))
    try await check()
    try await writeIndex("credentials-" + CloudSecretsCrypto.hash(try CloudWire.canonical(subject)), reference: saved)
    try await check()
    return reference
  }
  private func serverCredential(_ reference: BackendArrivalServerCredentialReference) async throws -> CloudSecretRecord {
    guard let graph else { throw Failure.unavailable }
    let stores = try await graph.arrivalOwners().2.filter { $0.domain == .server }
    guard stores.count == 1, let saved = stores.first as? BackendProjectSecretFilesSavedDeleteOwner else { throw Failure.unavailable }
    // The pure provider, rather than a string prefix or a guessed keychain address, binds the handle to this row.
    let matches = try await saved.arrivalKnown().filter { $0.record.recordId == reference.serverId }
    guard matches.count == 1, let original = matches.first,
      try await saved.arrivalDisposition(original.record.recordId) == .required else { throw Failure.unavailable }
    try await saved.validate(original.record)
    let current = try await saved.arrivalKnown().filter { $0.record.recordId == reference.serverId }
    guard current == [original], try await saved.arrivalDisposition(original.record.recordId) == .required else { throw Failure.changed }
    try await check()
    return original.record
  }
  /// Internal runtime consumer only; never include this value in an MCP response or audit.
  public func credential(reference: String) async throws -> CloudSecretRecord {
    try await resolvedCredential(reference: reference, field: nil)
  }
  private func resolvedCredential(reference: String, field: String?) async throws -> CloudSecretRecord {
    try await check()
    guard !reference.isEmpty, !reference.contains("\0") else { throw Failure.invalidMaterial }
    let index = try await credentialIndex()
    let server = try await serverReference?(reference)
    guard server == nil || index.records[reference] == nil else { throw Failure.ambiguousReference }
    let record: CloudSecretRecord
    if let server {
      guard server.reference == reference, !server.serverId.isEmpty else { throw Failure.invalidMaterial }
      if let field, let declared = server.field, field != declared { throw Failure.invalidScalar }
      record = try await serverCredential(server)
      guard let current = try await serverReference?(reference), current.reference == server.reference,
        current.serverId == server.serverId, current.field == server.field else { throw Failure.changed }
    } else {
      guard let material = index.records[reference] else { throw Failure.unavailable }
      record = try CloudWire.decode(CloudSecretRecord.self, from: await open(material), maximumBytes: CloudWire.maximumPlainChunkBytes)
      guard record.recordId == reference || record.sourceId != "arrival-credentials" else { throw Failure.invalidMaterial }
      if record.sourceId != "arrival-credentials" { _ = try await credentialOwner(record) }
    }
    try await check()
    return record
  }
  /// Selects a declared string property of the actual credential format. No recursive search,
  /// fallback spelling, URL extraction or conversion of structured/number/bool values is permitted.
  public func scalar(reference: String, field: String) async throws -> String {
    try await check()
    guard !field.isEmpty, !field.contains("\0") else { throw Failure.invalidScalar }
    let record = try await resolvedCredential(reference: reference, field: field)
    let value = try Self.declaredScalar(record, field: field)
    try await check()
    return value
  }
  static func declaredScalar(_ record: CloudSecretRecord, field: String) throws -> String {
    let value: String?
    switch CloudSecretsDomain(rawValue: record.domain) {
    case .server:
      let typed = try BackendCloudSecretsRecords.decode(BackendCloudSecretsServerValue.self, record,
        source: record.sourceId, domain: .server)
      _ = try typed.credential()
      switch field {
      case "password": value = typed.password
      case "privateKey": value = typed.privateKey
      case "passphrase": value = typed.passphrase
      default: throw Failure.invalidScalar
      }
    case .apiKey:
      let typed = try BackendCloudSecretsRecords.decode(BackendCloudSecretsAPIValue.self, record,
        source: record.sourceId, domain: .apiKey)
      guard field == "key" else { throw Failure.invalidScalar }
      value = typed.key
    case .taskConnection:
      let typed = try BackendCloudSecretsRecords.decode(BackendCloudSecretsTaskStore.Value.self, record,
        source: record.sourceId, domain: .taskConnection)
      guard field == "token" else { throw Failure.invalidScalar }
      value = typed.token
    case .whatsapp:
      let typed = try BackendCloudSecretsRecords.decode(WhatsAppKeyValue.self, record,
        source: record.sourceId, domain: .whatsapp)
      guard field == "key" else { throw Failure.invalidScalar }
      value = typed.key
    case .browserPassword:
      let typed = try BackendCloudSecretsRecords.decode(BackendCloudBrowserPassword.self, record,
        source: record.sourceId, domain: .browserPassword)
      try typed.validate()
      guard record.recordId == typed.identity, field == "password" else { throw Failure.invalidScalar }
      value = typed.password
    case .app:
      // Voice's existing value declares a single scalar key. Other app formats require their
      // own typed declaration; a structured GitHub/MCP record is never stringified here.
      let typed = try BackendCloudSecretsRecords.decode(BackendCloudSecretsVoiceValue.self, record,
        source: record.sourceId, domain: .app)
      guard field == "key" else { throw Failure.invalidScalar }
      value = typed.key
    default: throw Failure.invalidScalar
    }
    guard let value, !value.contains("\0") else { throw Failure.invalidScalar }
    return value
  }
  private func ledgerName() throws -> String { "keys-" + CloudSecretsCrypto.hash(try CloudWire.canonical(subject)) }
  private func loadLedger() async throws -> Ledger {
    try await check()
    guard let reference = try await custody.arrivalIndex(ledgerName()) else { return Ledger() }
    return try CloudWire.decode(Ledger.self, from: await openEnvelope(reference), maximumBytes: CloudWire.maximumPlainChunkBytes)
  }
  private func saveLedger(_ ledger: Ledger) async throws {
    let epoch = try await epoch()
    let envelope = try await content.seal(CloudWire.canonical(ledger), blobId: UUID().uuidString.lowercased(),
      storageClass: .secrets, purpose: .secret, epoch: epoch, codec: .identity)
    let reference = try await retainCiphertext(CloudWire.canonical(envelope))
    try await check()
    try await writeIndex(ledgerName(), reference: reference)
  }
  public func known() async throws -> [BackendArrivalW3Keys.Value] {
    try await check()
    let ledger = try await loadLedger()
    var current: [String: BackendArrivalW3Keys.Value] = [:]
    for value in ledger.values {
      if case .logical = value { continue }
      if let catalog = ledger.catalog.first(where: { $0.recordId == value.identity.recordId }) {
        if catalog.removed != nil { continue }
        if catalog.versionId == value.identity.versionId { current[value.identity.recordId] = value }
      } else { current[value.identity.recordId] = value }
    }
    // A verified head whose body has not arrived is unavailable, not an older head or an empty source.
    // Logical bodies belong to their retained logical owners, which Native composes separately.
    for entry in ledger.catalog where entry.removed == nil && entry.payload.raw["logicalSource"].string == nil {
      guard current[entry.recordId]?.identity.versionId == entry.versionId else { throw Failure.unavailable }
    }
    try await check()
    return current.values.sorted { $0.identity.recordId < $1.identity.recordId }
  }
  public func retain(_ value: BackendArrivalW3Keys.Value) async throws {
    try value.validate()
    if case .logical = value { throw Failure.unavailable }
    await credentialLock(); defer { credentialUnlock() }
    var ledger = try await loadLedger()
    if let old = ledger.values.first(where: { $0.identity.versionId == value.identity.versionId }) {
      guard old == value else { throw Failure.changed }
      return
    }
    ledger.values.append(value)
    try await saveLedger(ledger)
  }
  public func retainOriginal(_ material: BackendArrivalKeys.Sealed, bytes: Data) async throws {
    let epoch = try await epoch()
    try await retainOriginal(material, bytes: bytes, keyEpoch: epoch)
  }
  public func retainOriginal(_ material: BackendArrivalKeys.Sealed, bytes: Data, keyEpoch: Int) async throws {
    guard Int64(bytes.count) == material.rawBytes, BackendArrivalKeys.Disk.hash(bytes) == material.rawSha256 else { throw ArrivalFailure.checksumMismatch }
    try await retainOriginal(material, keyEpoch: keyEpoch) { offset, maximum in
      let start = Int(offset)
      return bytes.subdata(in: start..<(start + maximum))
    }
  }
  private func retainOriginal(_ material: BackendArrivalKeys.Sealed, keyEpoch: Int,
    read: @Sendable (Int64, Int) async throws -> Data) async throws {
    try await check()
    guard !material.reference.isEmpty, !material.reference.contains("\0"),
      material.rawBytes >= 0, Self.validHash(material.rawSha256), keyEpoch > 0 else { throw Failure.invalidMaterial }
    await credentialLock(); defer { credentialUnlock() }
    var ledger = try await loadLedger()
    if let old = ledger.aliases[material.reference] {
      let raw = try await rawManifest(reference: old.reference)
      guard old.rawBytes == material.rawBytes, old.rawSha256 == material.rawSha256,
        raw.epoch == keyEpoch, raw.bytes == material.rawBytes, raw.sha256 == material.rawSha256 else { throw Failure.changed }
      try await verifyOriginal(old)
      return
    }
    let sealed = try await sealRanges(byteCount: material.rawBytes, keyEpoch: keyEpoch, read: read)
    guard sealed.rawBytes == material.rawBytes, sealed.rawSha256 == material.rawSha256 else { throw ArrivalFailure.checksumMismatch }
    // Reopen and independently verify the ciphertext before publishing an alias or acknowledging its stage.
    try await verifyOriginal(sealed)
    if sealed.reference == material.reference { return }
    ledger.aliases[material.reference] = sealed
    try await saveLedger(ledger)
    guard try await loadLedger().aliases[material.reference] == sealed else { throw ArrivalFailure.checksumMismatch }
  }
  private func verifyOriginal(_ material: BackendArrivalKeys.Sealed) async throws {
    let raw = try await rawManifest(reference: material.reference)
    guard raw.bytes == material.rawBytes, raw.sha256 == material.rawSha256 else { throw Failure.invalidMaterial }
    var digest = SHA256()
    var offset: Int64 = 0
    repeat {
      let bytes = try await part(offset / Int64(CloudWire.maximumPlainChunkBytes), raw: raw)
      digest.update(data: bytes)
      offset += Int64(bytes.count)
    } while offset < raw.bytes
    guard offset == raw.bytes, digest.finalize().map({ String(format: "%02x", $0) }).joined() == raw.sha256 else { throw ArrivalFailure.checksumMismatch }
    try await check()
  }
  /// Runtime retention accounting only. The canonical collector still decides reachability from
  /// every current/version/Bin/pending/receipt holder, including the manifest's encrypted index pages.
  public func rawReferences(_ material: BackendArrivalKeys.Sealed) async throws -> Set<String> {
    await credentialLock(); defer { credentialUnlock() }
    let raw = try await manifest(material)
    let ledger = try await loadLedger()
    let local = ledger.aliases[material.reference] ?? material
    var references: Set<String> = [local.reference]
    if raw.partIndex == nil { return references.union(raw.parts) }
    guard let root = raw.partIndex, let depth = raw.partIndexDepth else { throw Failure.invalidMaterial }
    let stride = Int64(CloudWire.maximumPlainChunkBytes)
    let count = max(1, raw.bytes / stride + (raw.bytes % stride == 0 ? 0 : 1))
    var pending: [(PartRange, Int)] = [(.init(first: 0, count: count, reference: root), depth)]
    while let (range, depth) = pending.popLast() {
      let page = try CloudWire.decode(PartPage.self, from: await openEnvelope(range.reference, epoch: raw.epoch),
        maximumBytes: CloudWire.maximumPlainChunkBytes)
      guard page.subject == subject, page.epoch == raw.epoch, page.first == range.first,
        page.count == range.count, page.depth == depth else { throw Failure.invalidMaterial }
      references.insert(range.reference)
      if depth == 0 {
        guard page.children.isEmpty, page.parts.count <= Self.pageWidth,
          Int64(page.parts.count) == page.count, page.hashes.count == page.parts.count,
          page.parts.allSatisfy(Self.validHash), page.hashes.allSatisfy(Self.validHash) else { throw Failure.invalidMaterial }
        references.formUnion(page.parts)
      } else {
        guard page.parts.isEmpty, page.hashes.isEmpty, !page.children.isEmpty,
          page.children.count <= Self.pageWidth else { throw Failure.invalidMaterial }
        var next = page.first
        for child in page.children {
          guard child.first == next, child.count > 0, Self.validHash(child.reference),
            child.count <= page.count - (next - page.first) else { throw Failure.invalidMaterial }
          pending.append((child, depth - 1))
          next += child.count
        }
        guard next - page.first == page.count else { throw Failure.invalidMaterial }
      }
    }
    try await check()
    return references
  }
  /// The engine owns creation and draining. This adapter only retains that account's exact instances.
  public func bindContent(_ content: BackendArrivalOriginalContent, stage: ArrivalPinnedRangeStage) async throws {
    try await check()
    guard originalContent == nil || originalContent === content,
      receiveStage == nil || receiveStage === stage else { throw Failure.changed }
    originalContent = content; receiveStage = stage
  }
  public func retain(entry: ArrivalEntry, material: BackendArrivalKeys.Sealed) async throws -> ArrivalPinnedRangeStage.Original {
    try await validateMaterial(material, entry: entry)
    guard let originalContent else { throw Failure.unavailable }
    let original = try await originalContent.retain(entry: entry, read: { offset, maximum in
      try await self.read(material, offset: offset, maximumBytes: maximum)
    })
    try await check()
    return original
  }
  public func registerAuthored(entry: ArrivalEntry, material: BackendArrivalKeys.Sealed) async throws {
    let original = try await retain(entry: entry, material: material)
    guard let originalContent else { throw Failure.unavailable }
    try await originalContent.registerAuthored(entry: entry, original: original)
    try await check()
  }
  private func validateMaterial(_ material: BackendArrivalKeys.Sealed, entry: ArrivalEntry) async throws {
    try await check()
    try entry.validate()
    let raw = try await manifest(material)
    guard entry.removed == nil, entry.storageClass == raw.storageClass, entry.keyEpoch == raw.epoch,
      entry.rawBytes.value == raw.bytes, entry.rawSha256 == raw.sha256 else { throw Failure.invalidMaterial }
  }
  /// Receives only a finished encrypted stage from the engine's retained account stage owner.
  /// Exact stage cleanup never drains a sibling's transfer or the shared engine.
  public func retainOriginal(_ material: BackendArrivalKeys.Sealed, original: ArrivalPinnedRangeStage.Original,
    stageId: String) async throws {
    try await check()
    guard let stage = receiveStage, !stageId.isEmpty, !original.sourceId.isEmpty, !original.originalId.isEmpty,
      original.storageClass == .secrets, original.keyEpoch > 0,
      original.rawBytes == material.rawBytes, original.rawSha256 == material.rawSha256 else { throw Failure.invalidMaterial }
    do {
      guard try await stage.finish(stageId: stageId) == original else { throw Failure.changed }
      try await retainOriginal(material, keyEpoch: original.keyEpoch) { offset, maximum in
        var bytes = Data()
        while bytes.count < maximum {
          let remaining = maximum - bytes.count
          let part = try await stage.read(stageId: stageId, offset: offset + Int64(bytes.count), maximumBytes: remaining)
          guard !part.isEmpty, part.count <= remaining else { throw Failure.changed }
          bytes.append(part)
        }
        return bytes
      }
      try await check()
      try await stage.abandon(stageId: stageId)
    } catch let primary {
      do { try await stage.abandon(stageId: stageId) }
      catch { throw Failure.stageCleanup }
      throw primary
    }
  }
  public func catalog(_ index: ArrivalVerifiedIndex, result: ArrivalReceiveResult?) async throws {
    try await check()
    guard index.isForAccount(subject.sub), index.scanComplete else { throw ArrivalReceiveFailure.incompleteScan }
    await credentialLock(); defer { credentialUnlock() }
    var ledger = try await loadLedger()
    let partition = index.projectId ?? "account"
    if let previous = ledger.generations[partition] {
      guard index.generation.value >= previous.value else { throw Failure.changed }
      if index.generation == previous {
        let previousEntries = ledger.catalog.filter { index.projectId == nil || $0.projectId == index.projectId }
        guard previousEntries == index.entries.filter({ $0.kind == "keys" }) else { throw Failure.changed }
        return
      }
    }
    let incoming = index.entries.filter { $0.kind == "keys" }
    if index.projectId == nil { ledger.catalog = incoming }
    else {
      ledger.catalog.removeAll { $0.projectId == index.projectId }
      ledger.catalog += incoming
    }
    // Verified publication/retention time is supplied solely by S14's receiver capability.
    guard let publication = index.publication else { throw Failure.unavailable }
    ledger.accepted.append(publication)
    ledger.generations[partition] = index.generation
    try await saveLedger(ledger)
    catalogStamp &+= 1
  }
  public func originalFile(_ location: BackendArrivalKeys.Location, material: BackendArrivalKeys.Sealed,
    deviceId: String, paths: BackendArrivalPaths) async throws -> BackendArrivalKeys.Identity {
    await credentialLock(); defer { credentialUnlock() }
    var ledger = try await loadLedger()
    let files = ledger.values.compactMap { value -> BackendArrivalKeys.Record? in
      if case .file(let file) = value, file.location.file == location.file { return file }
      return nil
    }
    try await check()
    guard deviceId == self.deviceId else { throw Failure.changed }
    let raw = try await manifest(material)
    let heads = files.filter { value in !files.contains { $0.identity.parents.contains(value.identity.versionId) } }
    guard files.isEmpty || heads.count == 1 else { throw Failure.changed }
    let previous = heads.first
    let published = ledger.catalog.filter { $0.kind == "keys" && $0.path == location.file }
    if let entry = published.first {
      guard published.count == 1, entry.removed == nil, let previous,
        previous.identity.recordId == entry.recordId else { throw Failure.changed }
      var pending = [previous.identity.versionId]
      var visited: Set<String> = []
      var includesPublished = false
      while let next = pending.popLast() {
        guard visited.insert(next).inserted else { continue }
        if next == entry.versionId { includesPublished = true; break }
        guard let parent = files.first(where: { $0.identity.versionId == next }) else { throw Failure.changed }
        pending += parent.identity.parents
      }
      guard includesPublished else { throw Failure.changed }
    }
    if let previous, previous.sealed.rawSha256 == material.rawSha256,
      previous.sealed.rawBytes == material.rawBytes { return previous.identity }
    // A reversion to older bytes is a new edit of the current head, not a resurrection of
    // that older version. Unretained historical authors/times remain unknown (D09).
    let identity = BackendArrivalKeys.Identity(recordId: previous?.identity.recordId ?? UUID().uuidString.lowercased(),
      versionId: UUID().uuidString.lowercased(), parents: previous.map { [$0.identity.versionId] } ?? [],
      originDeviceId: deviceId, modifiedAt: 0)
    let ssh: BackendArrivalSSH.Configuration?
    if location.format == .ssh {
      let bytes = try await open(material)
      ssh = try BackendArrivalSSH.capture(bytes, paths: paths,
        relativeTo: URL(fileURLWithPath: paths.project(location.file)).deletingLastPathComponent().path)
    } else { ssh = nil }
    let record = BackendArrivalKeys.Record(identity: identity, location: location, sealed: material, keyEpoch: raw.epoch, ssh: ssh)
    try record.validate()
    ledger.values.append(.file(record))
    try await saveLedger(ledger)
    return identity
  }
  public func captureFile(_ location: BackendArrivalKeys.Location, paths: BackendArrivalPaths,
    authority: BackendArrivalB1FileAuthority, sourceId: String? = nil) async throws -> BackendArrivalKeys.Sealed {
    try await check()
    guard let sourceId, !sourceId.isEmpty else { throw Failure.missingWriter }
    guard location.format != .managedKeychain, !BackendArrivalKeys.excludedAuthentication(location.file) else { throw Failure.invalidMaterial }
    let stamp = catalogStamp
    let path = try paths.project(location.file)
    let reservation = try await authority.reserveArrivalOwner(sourceId: sourceId, entry: nil, lifetime: lifetime)
    do {
      // The actual registered owner reserves OS/session/host writers across sealing awaits.
      // Each synchronous read/open still rechecks current marks, choices and root/account fences.
      let descriptor = try CaptureDescriptor(path: path, reservation: reservation)
      let material = try await seal(byteCount: descriptor.bytes) { offset, maximum in
        try reservation.withCommit { try descriptor.read(offset: offset, maximum: maximum) }
      }
      try reservation.withCommit { try descriptor.verify() }
      try await check()
      guard stamp == catalogStamp else { throw Failure.changed }
      let ledger = try await loadLedger()
      guard stamp == catalogStamp else { throw Failure.changed }
      var result = material
      if let current = ledger.values.last(where: { value in
        if case .file(let original) = value { return original.location == location }
        return false
      }), case .file(let original) = current,
        original.sealed.rawBytes == material.rawBytes, original.sealed.rawSha256 == material.rawSha256 {
        _ = try await manifest(original.sealed)
        result = original.sealed
      }
      try reservation.withCommit { try descriptor.verify() }
      await reservation.release()
      return result
    } catch {
      await reservation.release()
      throw error
    }
  }
  private static func openRegular(_ path: String) throws -> Int32 {
    let url = URL(fileURLWithPath: path)
    var parent = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard parent >= 0 else { throw Failure.unavailable }
    defer { Darwin.close(parent) }
    for segment in url.deletingLastPathComponent().path.split(separator: "/") {
      let next = openat(parent, String(segment), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard next >= 0 else { throw ArrivalPathFailure.unsafeParent }
      Darwin.close(parent); parent = next
    }
    let descriptor = openat(parent, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw Failure.unavailable }
    return descriptor
  }
  private final class CaptureDescriptor: @unchecked Sendable {
    let descriptor: Int32
    let bytes: Int64
    private let original: stat
    private let path: String
    init(path: String, reservation: BackendArrivalB1FileAuthority.ArrivalOwnerReservation) throws {
      var opened: Int32 = -1
      var info = stat()
      do {
        try reservation.withCommit {
          opened = try BackendArrivalB3SecretAccess.openRegular(path)
          guard fstat(opened, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure.invalidMaterial }
        }
      } catch {
        if opened >= 0 { Darwin.close(opened) }
        throw error
      }
      descriptor = opened; bytes = Int64(info.st_size); original = info; self.path = path
    }
    deinit { Darwin.close(descriptor) }
    func verify() throws {
      let named = try BackendArrivalB3SecretAccess.openRegular(path)
      defer { Darwin.close(named) }
      var atPath = stat()
      guard fstat(named, &atPath) == 0, atPath.st_dev == original.st_dev, atPath.st_ino == original.st_ino,
        atPath.st_mode & S_IFMT == S_IFREG else { throw Failure.changed }
      var current = stat()
      guard fstat(descriptor, &current) == 0, current.st_dev == original.st_dev, current.st_ino == original.st_ino,
        current.st_size == original.st_size, current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
        current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec,
        current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
        current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec else { throw Failure.changed }
    }
    func read(offset: Int64, maximum: Int) throws -> Data {
      try verify()
      var bytes = Data(count: maximum)
      let count = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, maximum, off_t(offset)) }
      guard count == maximum else { throw Failure.changed }
      try verify()
      return bytes
    }
  }
  /// Uses the common bulk placement journal and the real file owner at final commit.
  public func commitFile(_ record: BackendArrivalKeys.Record, paths: BackendArrivalPaths,
    authority: BackendArrivalB1FileAuthority) async throws -> BackendArrivalKeys.Outcome {
    try await check()
    try record.validate()
    guard record.location.format == .bytes else {
      guard record.sealed.rawBytes <= 8 * 1024 * 1024 else { throw Failure.unavailable }
      return try await BackendArrivalW3Keys.commitLoose(record, paths: paths, open: { try await self.open($0) })
    }
    let entry = ArrivalEntry(kind: "keys", recordId: record.identity.recordId,
      projectId: record.location.file.projectId, rootId: record.location.file.rootId,
      versionId: record.identity.versionId, parents: record.identity.parents, originDeviceId: record.identity.originDeviceId,
      modifiedAt: record.identity.modifiedAt, storageClass: .secrets, keyEpoch: record.keyEpoch,
      platforms: [.macos], path: record.location.file, payloadType: "td-arrival-key-material-1", payload: .init(.object([])),
      rawBytes: try ArrivalCounter(record.sealed.rawBytes), rawSha256: record.sealed.rawSha256, slices: [])
    let projection = FileProjection(paths: paths)
    let writer = FileWriter(authority: authority, lifetime: lifetime)
    let placement = CloudArrivalPlacement(subject: subject.sub, projection: projection, owner: writer)
    try await placement.stage(entry: entry)
    var offset: Int64 = 0
    var digest = SHA256()
    while offset < record.sealed.rawBytes {
      let bytes = try await read(record.sealed, offset: offset, maximumBytes: CloudArrivalBundle.readBufferBytes)
      guard !bytes.isEmpty else { throw Failure.invalidMaterial }
      digest.update(data: bytes)
      try await placement.write(entry: entry, offset: ArrivalCounter(offset), bytes: bytes)
      offset += Int64(bytes.count)
    }
    let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
    guard hash == record.sealed.rawSha256 else { throw ArrivalFailure.checksumMismatch }
    _ = try await placement.verifyAndCommit(entry: entry)
    return .applied
  }
  private struct FileProjection: ArrivalPlacementProjectionPort {
    let paths: BackendArrivalPaths
    func destination(entry: ArrivalEntry) throws -> ArrivalPlacementDestination {
      guard let path = entry.path, let anchor = paths.anchors.first(where: {
        $0.identity.anchor == path.anchor && $0.identity.projectId == path.projectId && $0.identity.rootId == path.rootId
      }) else { throw Failure.unavailable }
      _ = try paths.project(path)
      return .init(root: URL(fileURLWithPath: anchor.localPath), segments: path.segments, mode: 0o600)
    }
    func project(entry: ArrivalEntry, original: Read, write: Write) throws { throw Failure.unavailable }
    func normalizedHash(entry: ArrivalEntry, read: Read) throws -> String { throw Failure.unavailable }
  }
  private static func requirePrivateParent(_ destination: URL) throws {
    var parent = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard parent >= 0 else { throw Failure.unavailable }
    defer { Darwin.close(parent) }
    for segment in destination.deletingLastPathComponent().path.split(separator: "/") {
      let next = openat(parent, String(segment), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard next >= 0 else { throw ArrivalPathFailure.unsafeParent }
      Darwin.close(parent); parent = next
    }
    var info = stat()
    guard fstat(parent, &info) == 0, info.st_mode & 0o777 == 0o700 else { throw ArrivalPathFailure.unsafeParent }
  }
  private struct FileWriter: ArrivalPlacementOwnerPort {
    let authority: BackendArrivalB1FileAuthority
    let lifetime: CloudArrivalWriteLifetime
    func withExclusivePlacement(entry: ArrivalEntry, destination: URL,
      operation: () throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt {
      try authority.withPlacement(entry: entry, destination: destination, lifetime: lifetime) {
        try BackendArrivalB3SecretAccess.requirePrivateParent(destination)
        return try BackendArrivalW3Keys.withCurrentOwnerMutationInsideAccount(operation)
      }
    }
    func verify(entry: ArrivalEntry, destination: URL) throws -> Bool {
      let descriptor = try BackendArrivalB3SecretAccess.openRegular(destination.path)
      defer { Darwin.close(descriptor) }
      var info = stat()
      guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_mode & 0o777 == 0o600, Int64(info.st_size) == entry.rawBytes.value else { return false }
      var digest = SHA256()
      var offset: Int64 = 0
      while offset < entry.rawBytes.value {
        var buffer = Data(count: Int(min(Int64(CloudArrivalBundle.readBufferBytes), entry.rawBytes.value - offset)))
        let maximum = buffer.count
        let count = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, maximum, off_t(offset)) }
        guard count == buffer.count else { return false }
        digest.update(data: buffer); offset += Int64(count)
      }
      return digest.finalize().map { String(format: "%02x", $0) }.joined() == entry.rawSha256
    }
  }
  public static func entry(_ original: BackendArrivalW3Keys.Logical, kind: String = "keys") throws -> ArrivalEntry {
    if kind == "browser-logins" {
      return try BackendArrivalBrowserPasswords.entry(original.record, versionId: original.identity.versionId,
        parents: original.identity.parents, originDeviceId: original.identity.originDeviceId,
        modifiedAt: original.identity.modifiedAt, keyEpoch: original.keyEpoch)
    }
    let package = BackendArrivalW3Keys.Package(value: .logical(original), materials: [])
    return try BackendArrivalW3Keys.Session.entry(package, body: CloudWire.canonical(package))
  }
  public static func validate(_ entry: ArrivalEntry, original: BackendArrivalW3Keys.Logical) throws {
    guard entry.removed == nil else { throw Failure.invalidMaterial }
    let expected: ArrivalEntry
    if entry.kind == "browser-logins" {
      expected = try BackendArrivalBrowserPasswords.entry(original.record, versionId: original.identity.versionId,
        parents: original.identity.parents, originDeviceId: original.identity.originDeviceId,
        modifiedAt: original.identity.modifiedAt, keyEpoch: original.keyEpoch)
    } else {
      let package = BackendArrivalW3Keys.Package(value: .logical(original), materials: [])
      expected = try BackendArrivalW3Keys.Session.entry(package, body: CloudWire.canonical(package))
    }
    guard entry.recordId == expected.recordId, entry.versionId == expected.versionId,
      entry.parents == expected.parents, entry.originDeviceId == expected.originDeviceId,
      entry.modifiedAt == expected.modifiedAt, entry.storageClass == expected.storageClass,
      entry.keyEpoch == expected.keyEpoch, entry.path == expected.path, entry.projectId == expected.projectId,
      entry.rootId == expected.rootId, entry.payload == expected.payload, entry.payloadType == expected.payloadType,
      entry.rawSha256 == expected.rawSha256, entry.rawBytes == expected.rawBytes,
      entry.normalizedSha256 == expected.normalizedSha256 else { throw Failure.changed }
  }
  public func admitBrowser(_ owner: BackendProjectSecretFilesSavedDeleteOwner,
    lifetime: CloudArrivalWriteLifetime) async throws {
    try await check()
    guard let graph else { throw Failure.unavailable }
    try await graph.admitBrowser(owner, lifetime: lifetime)
    try await check()
  }
}
