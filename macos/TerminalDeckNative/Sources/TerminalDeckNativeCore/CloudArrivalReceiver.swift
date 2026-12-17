import Foundation
import CryptoKit

/// The transport adapter uses committed-object download tickets and the existing shared transfer slots.
/// It retains successful sealed parts across invocations; retry lists contain only failed parts.
public protocol ArrivalReceivePartPort: Sendable {
  func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer
  func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data
}
public protocol ArrivalReceiveTrustPort: Sendable {
  /// Resolve an active registered author in this account, never a key supplied by an incoming object.
  func authorKey(deviceId: String) async throws -> CloudPublicJWK
}
/// Optional placement capability: a durable completed intent can be verified without downloading its parts again.
public protocol ArrivalPlacementRecoveryPort: Sendable {
  func recover(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt?
}
public struct ArrivalPartIdentity: Hashable, Sendable {
  public let bundleId: String
  public let partNumber: Int
  public init(bundleId: String, partNumber: Int) {
    self.bundleId = bundleId
    self.partNumber = partNumber
  }
}
public enum ArrivalReceiveFailure: Error, Equatable, Sendable {
  case invalidIndex, unknownIndex, incompleteScan, ownerBusy, ownerVerification, unsafePath, journalConflict
  case diskShortage(neededBytes: Int64), diskIO, interrupted, unsupportedPlacement
}
public struct ArrivalRetainedItem: Sendable {
  public let recordId: String
  public let reason: String
  public let neededBytes: Int64?
}
public struct ArrivalIntentionalAbsence: Sendable {
  public let entry: ArrivalEntry
  public let reason: ArrivalLocalDisposition
}
public struct ArrivalReceiveResult: Sendable {
  public let receipts: [ArrivalPlacementReceipt]
  public let retained: [ArrivalRetainedItem]
  public let retryParts: Set<ArrivalPartIdentity>
  public var intentionalAbsences: [ArrivalIntentionalAbsence] = []
}
/// Metadata proof for one original. Transport envelopes are deliberately absent from this set.
public struct ArrivalVerifiedOriginal: Equatable, Sendable {
  public let kind: String
  public let projectId: String?
  public let recordId: String
  public let versionId: String
  public let rawBytes: ArrivalCounter
  public let rawSha256: String
  public let normalizedSha256: String?

  fileprivate init(kind: String, projectId: String?, recordId: String, versionId: String,
    rawBytes: ArrivalCounter, rawSha256: String, normalizedSha256: String?) {
    self.kind = kind
    self.projectId = projectId
    self.recordId = recordId
    self.versionId = versionId
    self.rawBytes = rawBytes
    self.rawSha256 = rawSha256
    self.normalizedSha256 = normalizedSha256
  }
}

/// An ordinary proof is useful while secrets are locked, but cannot authorize whole-set completion.
public struct ArrivalCatalogClassCut: Sendable {
  public let publication: ArrivalIndexAnswer
  public let ordinaryEntries: [ArrivalEntry]
  public let protectedPartitions: [ArrivalInventoryPartition]
  public let protectedReferenceEntries: [ArrivalEntry]
  public let protectedVerified: Bool
  fileprivate let ordinaryProof: ArrivalVerifiedIndex

  fileprivate init(publication: ArrivalIndexAnswer, ordinaryEntries: [ArrivalEntry],
    protectedPartitions: [ArrivalInventoryPartition], protectedReferenceEntries: [ArrivalEntry],
    protectedVerified: Bool, ordinaryProof: ArrivalVerifiedIndex) {
    self.publication = publication
    self.ordinaryEntries = ordinaryEntries
    self.protectedPartitions = protectedPartitions
    self.protectedReferenceEntries = protectedReferenceEntries
    self.protectedVerified = protectedVerified
    self.ordinaryProof = ordinaryProof
  }
}

/// Only the transport which actually performed the request may supply a measurement. Cache reads
/// return nil; the receiver publishes a sample only after authenticating the downloaded part.
public struct ArrivalReceiveDownload: Sendable {
  public let bytes: Data
  public let elapsedNanoseconds: UInt64?
  public init(bytes: Data, elapsedNanoseconds: UInt64?) {
    self.bytes = bytes
    self.elapsedNanoseconds = elapsedNanoseconds
  }
}
public protocol ArrivalReceiveMeasuredPartPort: ArrivalReceivePartPort {
  func downloadMeasured(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> ArrivalReceiveDownload
}

public struct ArrivalVerifiedIndex: Sendable {
  fileprivate let subject: String
  public let generation: ArrivalCounter
  public let projectId: String?
  public let scanComplete: Bool
  public let entries: [ArrivalEntry]
  public let inventory: ArrivalInventory
  public let members: [ArrivalIndexMember]?
  public let publication: ArrivalIndexAnswer?
  /// Signed catalogue inventory remains unchanged. These separately authenticated original facts
  /// replace a code envelope with its disjoint child files, across all current entries.
  public let sourceOriginals: [ArrivalVerifiedOriginal]?
  public let sourceInventory: ArrivalInventoryRoot?
  public func isForAccount(_ subject: String) -> Bool { self.subject == subject }

  fileprivate init(subject: String, generation: ArrivalCounter, projectId: String?, scanComplete: Bool,
    entries: [ArrivalEntry], inventory: ArrivalInventory, members: [ArrivalIndexMember]?) {
    self.subject = subject
    self.generation = generation
    self.projectId = projectId
    self.scanComplete = scanComplete
    self.entries = entries
    self.inventory = inventory
    self.members = members
    self.publication = nil
    self.sourceOriginals = nil
    self.sourceInventory = nil
  }

  fileprivate init(subject: String, generation: ArrivalCounter, projectId: String?, scanComplete: Bool,
    entries: [ArrivalEntry], inventory: ArrivalInventory, members: [ArrivalIndexMember]?, publication: ArrivalIndexAnswer) {
    self.subject = subject
    self.generation = generation
    self.projectId = projectId
    self.scanComplete = scanComplete
    self.entries = entries
    self.inventory = inventory
    self.members = members
    self.publication = publication
    self.sourceOriginals = nil
    self.sourceInventory = nil
  }

  fileprivate init(subject: String, generation: ArrivalCounter, projectId: String?, scanComplete: Bool,
    entries: [ArrivalEntry], inventory: ArrivalInventory, members: [ArrivalIndexMember]?,
    publication: ArrivalIndexAnswer, originals: [ArrivalVerifiedOriginal]) throws {
    self.subject = subject
    self.generation = generation
    self.projectId = projectId
    self.scanComplete = scanComplete
    self.entries = entries
    self.inventory = inventory
    self.members = members
    self.publication = publication
    self.sourceOriginals = originals
    self.sourceInventory = try ArrivalWholeSetProof.originals(originals)
  }
}

/// Inert until explicitly called by the joined composition. No legacy engine, key store or settings are changed.
public actor CloudArrivalReceiver {
  private let subject: String
  private let parts: any ArrivalReceivePartPort
  private let trust: any ArrivalReceiveTrustPort
  private let unlock: any ArrivalUnlockPort
  private let placement: any ArrivalPlacementPort
  private let disposition: @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition
  private let removal: @Sendable (ArrivalEntry) async throws -> ArrivalPlacementReceipt
  private let placementOrder: @Sendable (ArrivalEntry) -> Int
  private var running = false
  private var transferObservers: [UUID: TransferObservation] = [:]
  private var sampledParts = Set<ArrivalPartIdentity>()

  public init(subject: String, parts: any ArrivalReceivePartPort, trust: any ArrivalReceiveTrustPort,
    unlock: any ArrivalUnlockPort, placement: any ArrivalPlacementPort,
    disposition: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition = { _ in .required },
    removal: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalPlacementReceipt = { _ in throw ArrivalReceiveFailure.unsupportedPlacement }) {
    self.subject = subject
    self.parts = parts
    self.trust = trust
    self.unlock = unlock
    self.placement = placement
    self.disposition = disposition
    self.removal = removal
    self.placementOrder = { _ in 0 }
  }

  public init(subject: String, parts: any ArrivalReceivePartPort, trust: any ArrivalReceiveTrustPort,
    unlock: any ArrivalUnlockPort, placement: any ArrivalPlacementPort,
    disposition: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition,
    removal: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalPlacementReceipt,
    placementOrder: @escaping @Sendable (ArrivalEntry) -> Int) {
    self.subject = subject; self.parts = parts; self.trust = trust; self.unlock = unlock
    self.placement = placement; self.disposition = disposition; self.removal = removal
    self.placementOrder = placementOrder
  }

  /// Verify the publication signature using the service's exact read reconstruction, then sealed index objects.
  /// Index records are metadata only; plaintext payload buffering stays bounded to one sealed part.
  public func readIndex(_ answer: ArrivalIndexAnswer, projectId: String?) async throws -> ArrivalVerifiedIndex {
    guard !running else { throw ArrivalReceiveFailure.interrupted }
    running = true
    defer { running = false }
    let metadata = try await indexDescriptors(answer, projectId: projectId)
    let descriptors = metadata.map(\.descriptor)
    let authors = Dictionary(uniqueKeysWithValues: metadata.map { ($0.descriptor.bundleId, $0.authorSignPublicJwk) })
    var header: ArrivalIndexHeader?
    var entries: [ArrivalEntry] = []
    var line = Data()
    var lastKey: [String]?
    for descriptor in descriptors {
      var digest = SHA256()
      guard let key = authors[descriptor.bundleId] else { throw ArrivalFailure.invalidSignature }
      var root = try await unlock.rootKey(storageClass: descriptor.storageClass, keyEpoch: descriptor.keyEpoch)
      defer { root.resetBytes(in: 0..<root.count) }
      for part in descriptor.parts {
        try Task.checkCancellation()
        let transfer = try await download(descriptor, partNumber: part.n)
        var plain = try CloudArrivalBundle.openPart(transfer.bytes, descriptor: descriptor, partNumber: part.n,
          subject: subject, rootKey: root, authorKey: key)
        try await authenticatedTransfer(transfer, descriptor: descriptor, partNumber: part.n)
        defer { plain.resetBytes(in: 0..<plain.count) }
        digest.update(data: plain)
        for byte in plain {
          if byte != 10 {
            guard line.count < CloudArrivalWire.maximumManifestBytes else { throw ArrivalReceiveFailure.invalidIndex }
            line.append(byte)
            continue
          }
          let raw = try CloudArrivalWire.decode(CloudValue.self, from: line, maximumBytes: CloudArrivalWire.maximumManifestBytes)
          guard try CloudArrivalWire.encode(raw, maximumBytes: CloudArrivalWire.maximumManifestBytes) == line else {
            throw ArrivalReceiveFailure.invalidIndex
          }
          if header == nil {
            let value = try CloudArrivalWire.decode(ArrivalIndexHeader.self, from: line, maximumBytes: CloudArrivalWire.maximumManifestBytes)
            guard value.projectId == projectId, value.generation == answer.generation else { throw ArrivalReceiveFailure.invalidIndex }
            header = value
          } else {
            let entry = try CloudArrivalWire.decode(ArrivalEntry.self, from: line, maximumBytes: CloudArrivalWire.maximumManifestBytes)
            guard projectId == nil || entry.projectId == projectId else { throw ArrivalReceiveFailure.invalidIndex }
            let sortKey = projectId == nil ? [entry.kind, entry.projectId ?? "", entry.recordId, entry.versionId]
              : [entry.kind, entry.recordId, entry.versionId]
            if let lastKey, !lastKey.lexicographicallyPrecedes(sortKey, by: Self.ordered) { throw ArrivalReceiveFailure.invalidIndex }
            lastKey = sortKey
            entries.append(entry)
          }
          line.removeAll(keepingCapacity: true)
        }
      }
      guard Self.hex(digest.finalize()) == descriptor.manifestSha256 else { throw ArrivalFailure.checksumMismatch }
    }
    guard let header, line.isEmpty else { throw ArrivalReceiveFailure.invalidIndex }
    try Self.verifyInventory(entries, inventory: answer.inventory, projectId: projectId)
    let measured = projectId == nil ? entries.filter { $0.removed == nil } : entries
    guard header.bytes.value == (try ArrivalWholeSetProof.records(measured)).bytes else {
      throw ArrivalReceiveFailure.invalidIndex
    }
    let walk = try OriginalWalk(subject: subject, members: answer.members, descriptor: { id in
      try await self.memberDescriptor(id)
    }, open: { metadata in try await self.openBundle(metadata) })
    let originals = try await walk.verify(entries)
    try Task.checkCancellation()
    return try .init(subject: subject, generation: answer.generation, projectId: projectId,
      scanComplete: header.scanComplete && answer.inventory.complete, entries: entries,
      inventory: answer.inventory, members: answer.members, publication: answer, originals: originals)
  }

  /// Inventory's nullable-project NDJSON shape, supplied explicitly to the generic account codec.
  public nonisolated static func validateAccountCatalogLine(_ line: Data, first: Bool) throws {
    if first {
      let header = try CloudArrivalWire.decode(ArrivalIndexHeader.self, from: line)
      try header.validate()
      guard header.projectId == nil else { throw ArrivalReceiveFailure.invalidIndex }
    } else {
      try CloudArrivalWire.decode(ArrivalEntry.self, from: line).validate()
    }
  }

  public func readAccountCatalog(_ answer: ArrivalIndexAnswer) async throws -> ArrivalVerifiedIndex {
    try await readIndex(answer, projectId: nil)
  }

  public func readCatalogClassCut(_ answer: ArrivalIndexAnswer) async throws -> ArrivalCatalogClassCut {
    guard !running else { throw ArrivalReceiveFailure.interrupted }
    running = true
    defer { running = false }
    let descriptors = try await indexDescriptors(answer, projectId: nil)
    // A mixed legacy secrets index cannot be relabelled ordinary. Its original full-index API
    // still opens it with the secrets root; the new class codec requires brain index objects.
    guard descriptors.allSatisfy({ $0.descriptor.storageClass == .brain }) else {
      throw ArrivalFailure.unavailable
    }
    let stream = CatalogRead(descriptors: descriptors, open: { metadata, number in
      try await self.openIndexPart(metadata, partNumber: number)
    })
    let decoded: (ordinaryEntries: [ArrivalEntry], protectedReferenceEntries: [ArrivalEntry])
    let header: ArrivalIndexHeader
    do {
      header = try await stream.readHeader()
      guard header.projectId == nil, header.generation == answer.generation,
        header.bytes == answer.inventory.bytes else { throw ArrivalReceiveFailure.invalidIndex }
      decoded = try await ArrivalCatalogClassCodec.decode(read: { offset, maximum in
        try await stream.readEntries(offset: offset, maximum: maximum)
      })
      try await stream.finish()
    } catch {
      await stream.discard()
      throw error
    }
    await stream.discard()
    let ordinary = decoded.ordinaryEntries, references = decoded.protectedReferenceEntries
    guard ordinary.allSatisfy({ $0.storageClass == .brain }),
      references.allSatisfy({ $0.storageClass == .secrets && $0.path == nil && !$0.slices.isEmpty &&
        ($0.payload.raw == .null || $0.payload.raw == .object([])) }) else {
      throw ArrivalReceiveFailure.invalidIndex
    }
    // Reference identity/length/hash lines must be the signed originals, not substitute counts.
    // This proves the ordinary subset even in a mixed kind/project partition. It does not prove
    // that the unopened protected originals have been decrypted or placed.
    let all = ordinary + references
    try Self.verifyInventory(all, inventory: answer.inventory, projectId: nil)
    let members = try Self.memberMap(answer.members)
    for entry in all where entry.removed == nil {
      var length: Int64 = 0
      for slice in entry.slices {
        guard members[slice.bundleId] != nil, slice.length.value > 0,
          length <= entry.rawBytes.value - slice.length.value else { throw ArrivalReceiveFailure.invalidIndex }
        length += slice.length.value
      }
      guard entry.slices.isEmpty || length == entry.rawBytes.value else { throw ArrivalReceiveFailure.invalidIndex }
    }
    // Ordinary members are independently resolved and signed; protected members remain exact
    // opaque signed references. Fetching/decrypting them here would recreate the P0 dependency.
    let walk = try OriginalWalk(subject: subject, members: answer.members, requireWholeMembership: false,
      descriptor: { try await self.memberDescriptor($0) }, open: { try await self.openBundle($0) })
    _ = try await walk.verify(ordinary)
    if references.isEmpty {
      guard await walk.used == Set(members.keys) else { throw ArrivalReceiveFailure.invalidIndex }
    }
    let protectedKeys = Set(try references.map { try Self.partition($0.kind, $0.projectId) })
    let partitions = try (answer.inventory.leaves ?? []).filter {
      protectedKeys.contains(try Self.partition($0.kind, $0.projectId))
    }
    guard references.isEmpty || answer.inventory.leaves != nil else { throw ArrivalReceiveFailure.invalidIndex }
    try Task.checkCancellation()
    // Keep partial placement inside this receiver's private capability path. This proof cannot
    // issue full-index completion or S14 removal context, even when all ordinary files arrive.
    let ordinaryProof = ArrivalVerifiedIndex(subject: subject, generation: answer.generation, projectId: nil,
      scanComplete: false, entries: ordinary, inventory: answer.inventory, members: answer.members)
    return .init(publication: answer, ordinaryEntries: ordinary, protectedPartitions: partitions,
      protectedReferenceEntries: references, protectedVerified: references.isEmpty && header.scanComplete && answer.inventory.complete,
      ordinaryProof: ordinaryProof)
  }

  public func receive(_ cut: ArrivalCatalogClassCut) async throws -> ArrivalReceiveResult {
    try await receive(cut.ordinaryProof)
  }

  public func arrivalObserveTransfers(_ receive: @escaping @Sendable (ArrivalTransferSample) async -> Void) async -> UUID {
    let token = UUID()
    transferObservers[token] = TransferObservation(token, receive)
    return token
  }

  public func arrivalRemoveTransferObserver(_ token: UUID) async {
    guard let observation = transferObservers[token] else { return }
    await observation.stop()
    if transferObservers[token] === observation { transferObservers.removeValue(forKey: token) }
  }

  private actor TransferObservation {
    @TaskLocal static var current: UUID?
    let token: UUID
    let receive: @Sendable (ArrivalTransferSample) async -> Void
    var active = true
    var inFlight = 0
    var drains: [CheckedContinuation<Void, Never>] = []
    init(_ token: UUID, _ receive: @escaping @Sendable (ArrivalTransferSample) async -> Void) {
      self.token = token
      self.receive = receive
    }
    func deliver(_ sample: ArrivalTransferSample) async {
      guard active else { return }
      inFlight += 1
      await Self.$current.withValue(token) { await receive(sample) }
      inFlight -= 1
      if inFlight == 0 {
        let pending = drains
        drains.removeAll()
        for drain in pending { drain.resume() }
      }
    }
    func stop() async {
      active = false
      // An observer can detach its own graph from inside delivery. Waiting for that same
      // callback would deadlock; external removals still drain every in-flight invocation.
      if Self.current == token { return }
      if inFlight > 0 { await withCheckedContinuation { drains.append($0) } }
    }
  }

  private func download(_ descriptor: ArrivalDescriptor, partNumber: Int) async throws -> ArrivalReceiveDownload {
    try Task.checkCancellation()
    if let measured = parts as? any ArrivalReceiveMeasuredPartPort {
      return try await measured.downloadMeasured(descriptor: descriptor, partNumber: partNumber)
    }
    let bytes = try await parts.download(descriptor: descriptor, partNumber: partNumber)
    return .init(bytes: bytes, elapsedNanoseconds: nil)
  }

  private func authenticatedTransfer(_ transfer: ArrivalReceiveDownload, descriptor: ArrivalDescriptor,
    partNumber: Int) async throws {
    try Task.checkCancellation()
    guard let elapsed = transfer.elapsedNanoseconds, elapsed > 0, !transfer.bytes.isEmpty,
      let part = descriptor.parts.first(where: { $0.n == partNumber }),
      Int64(transfer.bytes.count) == part.bytes.value,
      CloudSecretsCrypto.hash(transfer.bytes) == part.sha256 else { return }
    let identity = ArrivalPartIdentity(bundleId: descriptor.bundleId, partNumber: partNumber)
    guard sampledParts.insert(identity).inserted else { return }
    let sample = ArrivalTransferSample(direction: .download, bundleId: descriptor.bundleId,
      partNumber: partNumber, bytes: part.bytes.value, elapsedNanoseconds: elapsed)
    for observation in Array(transferObservers.values) { await observation.deliver(sample) }
    try Task.checkCancellation()
  }

  private func memberDescriptor(_ id: String) async throws -> ArrivalDescriptorAnswer {
    try Task.checkCancellation()
    let metadata = try await parts.descriptor(bundleId: id)
    try Task.checkCancellation()
    try metadata.validate()
    guard metadata.descriptor.bundleId == id else { throw ArrivalFailure.checksumMismatch }
    try CloudArrivalBundle.verifyDescriptor(metadata.descriptor, subject: subject, authorKey: metadata.authorSignPublicJwk)
    return metadata
  }

  private func openBundle(_ metadata: ArrivalDescriptorAnswer) async throws -> ArrivalOpenedBundle {
    let descriptor = metadata.descriptor
    guard descriptor.format == CloudArrivalWire.bundleFormat, descriptor.parts.count == 1 else {
      throw ArrivalFailure.invalidLayout
    }
    var root = try await unlock.rootKey(storageClass: descriptor.storageClass, keyEpoch: descriptor.keyEpoch)
    defer { root.resetBytes(in: 0..<root.count) }
    let transfer = try await download(descriptor, partNumber: 1)
    let opened = try CloudArrivalBundle.open(transfer.bytes, descriptor: descriptor, subject: subject,
      rootKey: root, authorKey: metadata.authorSignPublicJwk)
    try await authenticatedTransfer(transfer, descriptor: descriptor, partNumber: 1)
    return opened
  }

  private func openIndexPart(_ metadata: ArrivalDescriptorAnswer, partNumber: Int) async throws -> Data {
    let descriptor = metadata.descriptor
    var root = try await unlock.rootKey(storageClass: descriptor.storageClass, keyEpoch: descriptor.keyEpoch)
    defer { root.resetBytes(in: 0..<root.count) }
    let transfer = try await download(descriptor, partNumber: partNumber)
    let bytes = try CloudArrivalBundle.openPart(transfer.bytes, descriptor: descriptor, partNumber: partNumber,
      subject: subject, rootKey: root, authorKey: metadata.authorSignPublicJwk)
    try await authenticatedTransfer(transfer, descriptor: descriptor, partNumber: partNumber)
    return bytes
  }

  private static func memberMap(_ members: [ArrivalIndexMember]?) throws -> [String: String] {
    var result: [String: String] = [:]
    for member in members ?? [] {
      try CloudArrivalWire.uuid(member.bundleId)
      try CloudArrivalWire.hash(member.descriptorHash)
      guard result.updateValue(member.descriptorHash, forKey: member.bundleId) == nil else {
        throw ArrivalReceiveFailure.invalidIndex
      }
    }
    return result
  }

  private func indexDescriptors(_ answer: ArrivalIndexAnswer, projectId: String?) async throws -> [ArrivalDescriptorAnswer] {
    try Task.checkCancellation()
    try CloudArrivalWire.uuid(subject)
    if let projectId { try CloudArrivalWire.stableId(projectId) }
    try CloudArrivalWire.uuid(answer.requestId)
    try CloudArrivalWire.uuid(answer.createdBy)
    try CloudArrivalWire.hash(answer.descriptorHash)
    try answer.inventory.validate()
    _ = try Self.memberMap(answer.members)
    guard answer.v == 2, answer.generation.value > 0, !answer.indexBundleIds.isEmpty,
      Set(answer.indexBundleIds).count == answer.indexBundleIds.count else { throw ArrivalReceiveFailure.invalidIndex }
    guard let author = answer.publisherSignPublicJwk else { throw ArrivalFailure.invalidSignature }
    let request = ArrivalPublishIndexRequest(requestId: answer.requestId, scope: projectId == nil ? "account" : "project", projectId: projectId,
      parentGeneration: try .init(answer.generation.value - 1), descriptorHash: answer.descriptorHash,
      indexBundleIds: answer.indexBundleIds, inventory: answer.inventory, signature: answer.signature,
      members: answer.members, deleteIntent: answer.deleteIntent)
    try CloudSecretsCrypto.verify(answer.signature, bytes: CloudArrivalWire.indexSignatureMessage(subject: subject, request: request), key: author)
    var descriptors: [ArrivalDescriptorAnswer] = []
    for id in answer.indexBundleIds {
      let metadata = try await memberDescriptor(id)
      guard metadata.descriptor.projectId == projectId, metadata.descriptor.format == CloudArrivalWire.indexFormat else {
        throw ArrivalReceiveFailure.invalidIndex
      }
      descriptors.append(metadata)
    }
    let hashes = descriptors.map { CloudValue(.object([.init("bundleId", .string($0.descriptor.bundleId)),
      .init("descriptorHash", .string($0.descriptorHash))])) }
    let hash: String
    if let first = descriptors.first, descriptors.count == 1 { hash = first.descriptorHash }
    else { hash = CloudSecretsCrypto.hash(try CloudArrivalWire.encode(hashes)) }
    guard hash == answer.descriptorHash else { throw ArrivalFailure.checksumMismatch }
    return descriptors
  }

  private static func partition(_ kind: String, _ project: String?) throws -> Data {
    try CloudArrivalWire.encode([kind, project])
  }

  private static func verifyInventory(_ entries: [ArrivalEntry], inventory: ArrivalInventory, projectId: String?) throws {
    // Check the full set as well as active entries: duplicate removal rows must not bypass identity checks.
    _ = try ArrivalWholeSetProof.records(entries)
    let active = projectId == nil ? entries.filter { $0.removed == nil } : entries
    let actual = try ArrivalWholeSetProof.records(active)
    guard actual.count == inventory.items.value, actual.bytes == inventory.bytes.value,
      Set(entries.map(\.kind)).isSubset(of: Set(inventory.kinds.map(\.kind))) else { throw ArrivalReceiveFailure.invalidIndex }
    let kinds = try inventory.kinds.map { kind -> ArrivalInventoryLeaf in
      let proof = try ArrivalWholeSetProof.records(active.filter { $0.kind == kind.kind })
      guard proof.count == kind.items.value, proof.bytes == kind.bytes.value, proof.root == kind.root else {
        throw ArrivalReceiveFailure.invalidIndex
      }
      return .init(id: kind.kind, summary: proof)
    }
    let whole = try ArrivalWholeSetProof.branches(kinds)
    guard whole.root == inventory.root, whole.count == actual.count, whole.bytes == actual.bytes else {
      throw ArrivalReceiveFailure.invalidIndex
    }
    if let leaves = inventory.leaves {
      var covered = Set<Data>()
      for leaf in leaves {
        let key = try partition(leaf.kind, leaf.projectId)
        guard covered.insert(key).inserted else { throw ArrivalReceiveFailure.invalidIndex }
        let proof = try ArrivalWholeSetProof.records(active.filter { $0.kind == leaf.kind && $0.projectId == leaf.projectId })
        guard proof.count == leaf.items.value, proof.bytes == leaf.bytes.value, proof.root == leaf.root else {
          throw ArrivalReceiveFailure.invalidIndex
        }
      }
      for entry in active where try !covered.contains(partition(entry.kind, entry.projectId)) {
        throw ArrivalReceiveFailure.invalidIndex
      }
    }
  }

  /// The codec sees a sequential bounded reader, never the complete plaintext index. A decoder
  /// which stops at a valid prefix cannot issue a cut: finish also checks all object digests/EOF.
  private actor CatalogRead {
    let descriptors: [ArrivalDescriptorAnswer]
    let open: @Sendable (ArrivalDescriptorAnswer, Int) async throws -> Data
    var object = 0
    var part = 0
    var offset: Int64 = 0
    var headerBytes: Int64 = 0
    var buffer = Data()
    var consumed = 0
    var digest = SHA256()
    init(descriptors: [ArrivalDescriptorAnswer], open: @escaping @Sendable (ArrivalDescriptorAnswer, Int) async throws -> Data) {
      self.descriptors = descriptors
      self.open = open
    }
    func readHeader() async throws -> ArrivalIndexHeader {
      var line = Data()
      while true {
        let bytes = try await read(offset: offset, maximum: 1)
        guard let byte = bytes.first else { throw ArrivalReceiveFailure.invalidIndex }
        if byte == 10 { break }
        guard line.count < CloudArrivalWire.maximumManifestBytes else { throw ArrivalReceiveFailure.invalidIndex }
        line.append(byte)
      }
      let raw = try CloudArrivalWire.decode(CloudValue.self, from: line, maximumBytes: CloudArrivalWire.maximumManifestBytes)
      guard try CloudArrivalWire.encode(raw, maximumBytes: CloudArrivalWire.maximumManifestBytes) == line else {
        throw ArrivalReceiveFailure.invalidIndex
      }
      let header = try CloudArrivalWire.decode(ArrivalIndexHeader.self, from: line, maximumBytes: CloudArrivalWire.maximumManifestBytes)
      try header.validate()
      headerBytes = offset
      return header
    }
    func readEntries(offset: Int64, maximum: Int) async throws -> Data {
      guard offset == self.offset - headerBytes else { throw ArrivalFailure.invalidLayout }
      return try await read(offset: self.offset, maximum: maximum)
    }
    func read(offset: Int64, maximum: Int) async throws -> Data {
      try Task.checkCancellation()
      guard offset == self.offset, maximum > 0 else {
        throw ArrivalFailure.invalidLayout
      }
      while consumed == buffer.count {
        buffer.resetBytes(in: 0..<buffer.count)
        buffer.removeAll(keepingCapacity: false)
        consumed = 0
        guard object < descriptors.count else { return Data() }
        let metadata = descriptors[object]
        if part == metadata.descriptor.parts.count {
          guard CloudArrivalReceiver.hex(digest.finalize()) == metadata.descriptor.manifestSha256 else {
            throw ArrivalFailure.checksumMismatch
          }
          object += 1
          part = 0
          digest = SHA256()
          continue
        }
        let number = metadata.descriptor.parts[part].n
        buffer = try await open(metadata, number)
        digest.update(data: buffer)
        part += 1
      }
      let count = min(maximum, CloudArrivalBundle.readBufferBytes, buffer.count - consumed)
      guard self.offset <= Int64.max - Int64(count) else { throw ArrivalFailure.invalidLayout }
      let result = buffer.subdata(in: consumed..<consumed + count)
      consumed += count
      self.offset += Int64(count)
      return result
    }
    func finish() async throws {
      guard try await read(offset: offset, maximum: 1).isEmpty else { throw ArrivalReceiveFailure.invalidIndex }
    }
    func discard() {
      buffer.resetBytes(in: 0..<buffer.count)
      buffer.removeAll(keepingCapacity: false)
    }
  }

  private actor OriginalWalk {
    struct Range {
      let original: Data
      let fileOffset: Int64
      let slice: ArrivalSlice
    }
    let subject: String
    let members: [String: String]
    let hasMembers: Bool
    let requireWholeMembership: Bool
    let descriptor: @Sendable (String) async throws -> ArrivalDescriptorAnswer
    let open: @Sendable (ArrivalDescriptorAnswer) async throws -> ArrivalOpenedBundle
    var used = Set<String>()
    var metadata: [String: ArrivalDescriptorAnswer] = [:]
    var originals: [Data: ArrivalVerifiedOriginal] = [:]
    var ranges: [ArrivalPartIdentity: [Range]] = [:]
    var cached: (String, ArrivalOpenedBundle)?
    init(subject: String, members: [ArrivalIndexMember]?, requireWholeMembership: Bool = true,
      descriptor: @escaping @Sendable (String) async throws -> ArrivalDescriptorAnswer,
      open: @escaping @Sendable (ArrivalDescriptorAnswer) async throws -> ArrivalOpenedBundle) throws {
      self.subject = subject
      self.members = try CloudArrivalReceiver.memberMap(members)
      self.hasMembers = members != nil
      self.requireWholeMembership = requireWholeMembership
      self.descriptor = descriptor
      self.open = open
    }

    private func identity(_ original: ArrivalVerifiedOriginal) throws -> Data {
      try CloudArrivalWire.encode(CloudValue(.array([.string(original.kind), original.projectId.map(NativeRPCValue.string) ?? .null,
        .string(original.recordId), .string(original.versionId)])))
    }
    private func insert(_ original: ArrivalVerifiedOriginal) throws -> Data {
      let key = try identity(original)
      if let prior = originals[key], prior != original { throw ArrivalReceiveFailure.invalidIndex }
      originals[key] = original
      return key
    }
    private func bound(_ slice: ArrivalSlice, entry: ArrivalEntry, retained: Bool) async throws -> ArrivalDescriptorAnswer {
      try Task.checkCancellation()
      let value: ArrivalDescriptorAnswer
      if let existing = metadata[slice.bundleId] { value = existing }
      else {
        value = try await descriptor(slice.bundleId)
        metadata[slice.bundleId] = value
      }
      let object = value.descriptor
      guard object.bundleId == slice.bundleId, object.format == CloudArrivalWire.bundleFormat,
        object.kind == entry.kind, object.projectId == entry.projectId, object.storageClass == entry.storageClass,
        (retained ? object.keyEpoch <= entry.keyEpoch : object.keyEpoch == entry.keyEpoch),
        object.parts.contains(where: { $0.n == slice.partNumber }),
        !hasMembers || members[slice.bundleId] == value.descriptorHash else { throw ArrivalReceiveFailure.invalidIndex }
      used.insert(slice.bundleId)
      return value
    }
    private func range(_ slice: ArrivalSlice, original: Data, offset: Int64) throws {
      try CloudArrivalWire.uuid(slice.bundleId)
      try CloudArrivalWire.hash(slice.sha256)
      guard slice.offset.value <= Int64.max - slice.length.value else { throw ArrivalFailure.invalidLayout }
      let key = ArrivalPartIdentity(bundleId: slice.bundleId, partNumber: slice.partNumber)
      let value = Range(original: original, fileOffset: offset, slice: slice)
      for prior in ranges[key] ?? [] {
        if prior.original == original, prior.fileOffset == offset, prior.slice == slice { return }
        guard slice.offset.value + slice.length.value <= prior.slice.offset.value ||
          prior.slice.offset.value + prior.slice.length.value <= slice.offset.value else { throw ArrivalReceiveFailure.invalidIndex }
      }
      ranges[key, default: []].append(value)
    }
    private func declaredFiles(_ capture: ArrivalGitCaptureResult) throws {
      // The capture manifest is authoritative for byte ranges. Discovery facts must neither
      // omit a file from that manifest nor name an original which has no retained payload.
      guard Set(capture.files.map(\.entryId)).count == capture.files.count else { throw ArrivalReceiveFailure.invalidIndex }
      let working = capture.files.filter { $0.role == .workingFile }
      let expected = capture.facts.worktrees.flatMap(\.files)
      guard Set(working.map(\.entryId)) == Set(expected.map(\.recordId)) else { throw ArrivalReceiveFailure.invalidIndex }
      for tree in capture.facts.worktrees {
        try tree.path.validate()
        guard Set(tree.workingFiles).count == tree.workingFiles.count,
          Set(tree.workingFiles) == Set(tree.files.map(\.recordId)) else { throw ArrivalReceiveFailure.invalidIndex }
        for file in tree.files {
          try file.path.validate()
          guard file.path.anchor == tree.path.anchor, file.path.projectId == tree.path.projectId,
            file.path.rootId == tree.path.rootId, file.path.segments.starts(with: tree.path.segments),
            file.path.segments.count > tree.path.segments.count,
            let original = working.first(where: { $0.entryId == file.recordId }),
            original.bytes.value == file.bytes, original.sha256 == file.sha256 else { throw ArrivalReceiveFailure.invalidIndex }
        }
      }
      let lfs = capture.files.filter { $0.role == .lfs }
      guard Set(lfs.map(\.entryId)) == Set(capture.facts.lfs.map(\.recordId)) else { throw ArrivalReceiveFailure.invalidIndex }
      for file in capture.facts.lfs {
        guard let original = lfs.first(where: { $0.entryId == file.recordId }), original.bytes.value == file.size,
          original.sha256 == file.oid else { throw ArrivalReceiveFailure.invalidIndex }
      }
      let history = capture.files.filter { $0.role == .history }.flatMap { file in
        file.slices.map { CloudArrivalRepositoryFacts.HistoryObject(bundleId: $0.bundleId,
          prerequisites: file.prerequisites, sha256: file.sha256, full: file.full) }
      }
      guard history == capture.facts.historyObjects else { throw ArrivalReceiveFailure.invalidIndex }
    }
    private func bytes(entry: ArrivalEntry, id: String, version: String, length: Int64, hash: String,
      slices: [ArrivalSlice], retained: Bool, original: Data, collect: Bool) async throws -> Data {
      var result = Data(), digest = SHA256(), offset: Int64 = 0
      for slice in slices {
        guard slice.length.value > 0, offset <= length - slice.length.value else { throw ArrivalFailure.invalidLayout }
        let value = try await bound(slice, entry: entry, retained: retained)
        let opened: ArrivalOpenedBundle
        if let cached, cached.0 == slice.bundleId { opened = cached.1 }
        else {
          opened = try await open(value)
          cached = (slice.bundleId, opened)
        }
        let matching = opened.manifest.filter { $0.entryId == id && $0.versionId == version && $0.fileOffset.value == offset &&
          $0.partOffset == slice.offset && $0.length == slice.length && $0.sha256 == slice.sha256 }
        guard matching.count == 1, slice.offset.value <= Int64(opened.payload.count) - slice.length.value else {
          throw ArrivalReceiveFailure.invalidIndex
        }
        try range(slice, original: original, offset: offset)
        var chunk = opened.payload.subdata(in: Int(slice.offset.value)..<Int(slice.offset.value + slice.length.value))
        defer { chunk.resetBytes(in: 0..<chunk.count) }
        guard CloudSecretsCrypto.hash(chunk) == slice.sha256 else { throw ArrivalFailure.checksumMismatch }
        digest.update(data: chunk)
        if collect { result.append(chunk) }
        offset += slice.length.value
      }
      guard offset == length, CloudArrivalReceiver.hex(digest.finalize()) == hash else { throw ArrivalFailure.checksumMismatch }
      return result
    }
    func verify(_ entries: [ArrivalEntry]) async throws -> [ArrivalVerifiedOriginal] {
      for entry in entries where entry.removed == nil {
        try Task.checkCancellation()
        let outer = ArrivalVerifiedOriginal(kind: entry.kind, projectId: entry.projectId, recordId: entry.recordId,
          versionId: entry.versionId, rawBytes: entry.rawBytes, rawSha256: entry.rawSha256, normalizedSha256: entry.normalizedSha256)
        if entry.kind == "code", entry.payloadType == "td-arrival-code-1" {
          guard hasMembers, entry.storageClass == .secrets else { throw ArrivalReceiveFailure.invalidIndex }
          var body = try await bytes(entry: entry, id: entry.recordId, version: entry.versionId,
            length: entry.rawBytes.value, hash: entry.rawSha256, slices: entry.slices, retained: false,
            original: identity(outer), collect: true)
          defer { body.resetBytes(in: 0..<body.count) }
          let capture = try JSONDecoder().decode(ArrivalGitCaptureResult.self, from: body)
          let encoder = JSONEncoder()
          encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
          let facts = capture.facts
          guard try encoder.encode(capture) == body, facts.sourceStable,
            facts.snapshotId == entry.versionId, facts.projectId == entry.projectId, facts.rootId == entry.rootId,
            facts.path == entry.path, facts.parents == entry.parents, facts.path.anchor == .project,
            facts.path.projectId == facts.projectId, facts.path.rootId == facts.rootId,
            entry.payload.raw["repoId"].string == facts.repoId,
            entry.recordId == "git-repository-" + CloudSecretsCrypto.hash(Data(facts.repoId.utf8)),
            capture.files.contains(where: { $0.role == .history && $0.full && $0.prerequisites.isEmpty }) else {
            throw ArrivalReceiveFailure.invalidIndex
          }
          try declaredFiles(capture)
          var files = Set<Data>()
          for file in capture.files {
            try CloudArrivalWire.recordId(file.entryId)
            try CloudArrivalWire.uuid(file.versionId)
            try CloudArrivalWire.hash(file.sha256)
            guard file.storageClass == .secrets else { throw ArrivalReceiveFailure.invalidIndex }
            let original = ArrivalVerifiedOriginal(kind: entry.kind, projectId: entry.projectId, recordId: file.entryId,
              versionId: file.versionId, rawBytes: file.bytes, rawSha256: file.sha256, normalizedSha256: nil)
            let key = try insert(original)
            guard files.insert(key).inserted else { throw ArrivalReceiveFailure.invalidIndex }
            _ = try await bytes(entry: entry, id: file.entryId, version: file.versionId, length: file.bytes.value,
              hash: file.sha256, slices: file.slices, retained: true, original: key, collect: false)
          }
        } else {
          let key = try insert(outer)
          var offset: Int64 = 0
          for slice in entry.slices {
            guard slice.length.value > 0, offset <= entry.rawBytes.value - slice.length.value else { throw ArrivalFailure.invalidLayout }
            _ = try await bound(slice, entry: entry, retained: false)
            try range(slice, original: key, offset: offset)
            offset += slice.length.value
          }
          guard entry.slices.isEmpty || offset == entry.rawBytes.value else { throw ArrivalFailure.invalidLayout }
        }
      }
      if hasMembers && requireWholeMembership, used != Set(members.keys) { throw ArrivalReceiveFailure.invalidIndex }
      cached = nil
      let result = originals.keys.sorted { $0.lexicographicallyPrecedes($1) }.compactMap { originals[$0] }
      _ = try ArrivalWholeSetProof.originals(result)
      return result
    }
  }

  public func receive(_ index: ArrivalVerifiedIndex) async throws -> ArrivalReceiveResult {
    guard index.subject == subject else { throw ArrivalFailure.identityMismatch }
    guard !running else { throw ArrivalReceiveFailure.interrupted }
    running = true
    defer { running = false }
    var receipts: [ArrivalPlacementReceipt] = []
    var retained: [ArrivalRetainedItem] = []
    var retry: Set<ArrivalPartIdentity> = []
    var absences: [ArrivalIntentionalAbsence] = []
    // Only the last opened bundle is cached, avoiding a whole-project plaintext cache.
    var cached: (ArrivalDescriptor, ArrivalOpenedBundle)?
    let ordered = index.entries.enumerated().sorted {
      let left = placementOrder($0.element), right = placementOrder($1.element)
      return left == right ? $0.offset < $1.offset : left < right
    }
    for (_, entry) in ordered {
      try Task.checkCancellation()
      var staged = false
      var commitStarted = false
      do {
        if entry.removed != nil {
          let receipt = try await removal(entry)
          try Self.validate(receipt, entry: entry)
          receipts.append(receipt)
          continue
        }
        let local = try await disposition(entry)
        if local != .required {
          absences.append(.init(entry: entry, reason: local))
          continue
        }
        staged = true
        try await placement.stage(entry: entry)
        try Task.checkCancellation()
        if let recovery = placement as? any ArrivalPlacementRecoveryPort {
          commitStarted = true
          if let receipt = try await recovery.recover(entry: entry) {
            try Self.validate(receipt, entry: entry)
            receipts.append(receipt)
            staged = false
            continue
          }
          commitStarted = false
        }
        var digest = SHA256()
        var offset: Int64 = 0
        for slice in entry.slices {
          let identity = ArrivalPartIdentity(bundleId: slice.bundleId, partNumber: slice.partNumber)
          guard !retry.contains(identity) else { throw ArrivalFailure.checksumMismatch }
          let descriptor: ArrivalDescriptor
          let opened: ArrivalOpenedBundle
          if let cached, cached.0.bundleId == slice.bundleId { (descriptor, opened) = cached }
          else {
            do {
              let metadata = try await memberDescriptor(slice.bundleId)
              descriptor = metadata.descriptor
              if let members = index.members {
                guard members.contains(.init(bundleId: descriptor.bundleId, descriptorHash: metadata.descriptorHash)) else {
                  throw ArrivalFailure.checksumMismatch
                }
              }
              guard descriptor.bundleId == slice.bundleId, descriptor.projectId == entry.projectId,
                descriptor.kind == entry.kind, descriptor.storageClass == entry.storageClass,
                descriptor.keyEpoch == entry.keyEpoch, slice.partNumber == 1 else { throw ArrivalFailure.invalidLayout }
              opened = try await openBundle(metadata)
              cached = (descriptor, opened)
            } catch {
              retry.insert(identity)
              throw error
            }
          }
          guard descriptor.projectId == entry.projectId, descriptor.kind == entry.kind,
            descriptor.storageClass == entry.storageClass, descriptor.keyEpoch == entry.keyEpoch,
            slice.partNumber == 1,
            let manifest = opened.manifest.first(where: { $0.entryId == entry.recordId && $0.versionId == entry.versionId
              && $0.fileOffset.value == offset && $0.partOffset == slice.offset && $0.length == slice.length && $0.sha256 == slice.sha256 }),
            manifest.length.value > 0, offset <= entry.rawBytes.value - manifest.length.value,
            slice.offset.value <= Int64(opened.payload.count) - slice.length.value else { throw ArrivalFailure.invalidLayout }
          let start = Int(slice.offset.value), end = start + Int(slice.length.value)
          let bytes = opened.payload.subdata(in: start..<end)
          guard CloudSecretsCrypto.hash(bytes) == slice.sha256 else { throw ArrivalFailure.checksumMismatch }
          digest.update(data: bytes)
          try Task.checkCancellation()
          try await placement.write(entry: entry, offset: try .init(offset), bytes: bytes)
          offset += slice.length.value
        }
        if entry.slices.isEmpty && entry.rawBytes.value > 0 {
          let canonical = try CloudArrivalWire.encode(entry.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes)
          guard canonical.count == entry.rawBytes.value, CloudSecretsCrypto.hash(canonical) == entry.rawSha256 else {
            throw ArrivalFailure.checksumMismatch
          }
          digest.update(data: canonical)
          try Task.checkCancellation()
          try await placement.write(entry: entry, offset: .zero, bytes: canonical)
          offset = Int64(canonical.count)
        }
        guard offset == entry.rawBytes.value else { throw ArrivalFailure.invalidLayout }
        guard Self.hex(digest.finalize()) == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
        try Task.checkCancellation()
        commitStarted = true
        receipts.append(try await place(entry))
        staged = false
      } catch {
        if staged {
          if !commitStarted { try await placement.abandon(entry: entry) }
          else if let recovery = placement as? any ArrivalPlacementRecoveryPort {
            // A rename may have committed before its acknowledgement was lost. Only the
            // owner can prove that there is no committed intent to retain for restart.
            if let receipt = try await recovery.recover(entry: entry) { try Self.validate(receipt, entry: entry) }
            else { try await placement.abandon(entry: entry) }
          }
          // Owners without recovery retain an uncertain intent; deletion would destroy proof.
        }
        if error is CancellationError { throw error }
        let needed: Int64?
        if case ArrivalReceiveFailure.diskShortage(let bytes) = error { needed = bytes } else { needed = nil }
        retained.append(.init(recordId: entry.recordId, reason: Self.reason(error), neededBytes: needed))
      }
    }
    return .init(receipts: receipts, retained: retained, retryParts: retry, intentionalAbsences: absences)
  }

  public func place(_ entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
    try Task.checkCancellation()
    let receipt = try await placement.verifyAndCommit(entry: entry)
    try Self.validate(receipt, entry: entry)
    return receipt
  }
  private static func validate(_ receipt: ArrivalPlacementReceipt, entry: ArrivalEntry) throws {
    guard receipt.recordId == entry.recordId, receipt.versionId == entry.versionId,
      receipt.rawSha256 == entry.rawSha256, receipt.normalizedSha256 == entry.normalizedSha256 else {
      throw ArrivalReceiveFailure.ownerVerification
    }
  }
  private static func reason(_ error: any Error) -> String {
    switch error {
    case ArrivalReceiveFailure.diskShortage: return "disk_space"
    case ArrivalReceiveFailure.ownerBusy: return "owner_active"
    case ArrivalReceiveFailure.unsafePath: return "unsafe_path"
    case ArrivalReceiveFailure.ownerVerification: return "owner_verification"
    case ArrivalFailure.unsupportedFormat, ArrivalReceiveFailure.unsupportedPlacement: return "unsupported"
    default: return "verification_or_io"
    }
  }
  fileprivate static func ordered(_ a: String, _ b: String) -> Bool { a.utf16.lexicographicallyPrecedes(b.utf16) }
  fileprivate static func hex(_ bytes: SHA256.Digest) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
}

public struct ArrivalInventoryRoot: Codable, Equatable, Sendable {
  public let count: Int64
  public let bytes: Int64
  public let root: String
  public init(count: Int64, bytes: Int64, root: String) {
    self.count = count
    self.bytes = bytes
    self.root = root
  }
}
public struct ArrivalInventoryLeaf: Sendable {
  public let id: String
  public let summary: ArrivalInventoryRoot
  public init(id: String, summary: ArrivalInventoryRoot) {
    self.id = id
    self.summary = summary
  }
}
/// Pure whole-set comparison. Missing/failed sources and unknown indexes never prove an empty set.
public enum ArrivalWholeSetProof {
  private struct ReceiptIdentity: Hashable {
    let record: String
    let version: String
    let raw: String
    let normalized: String?
    init(_ receipt: ArrivalPlacementReceipt) {
      record = receipt.recordId
      version = receipt.versionId
      raw = receipt.rawSha256
      normalized = receipt.normalizedSha256
    }
    init(_ entry: ArrivalEntry) {
      record = entry.recordId
      version = entry.versionId
      raw = entry.rawSha256
      normalized = entry.normalizedSha256
    }
  }
  private struct EntryIdentity: Hashable {
    let kind: String
    let project: String?
    let record: String
    let version: String
    init(_ entry: ArrivalEntry) {
      kind = entry.kind
      project = entry.projectId
      record = entry.recordId
      version = entry.versionId
    }
  }
  public static func records(_ entries: [ArrivalEntry]) throws -> ArrivalInventoryRoot {
    for entry in entries { try entry.validate() }
    return try originals(entries.map { .init(kind: $0.kind, projectId: $0.projectId, recordId: $0.recordId,
      versionId: $0.versionId, rawBytes: $0.rawBytes, rawSha256: $0.rawSha256, normalizedSha256: $0.normalizedSha256) })
  }
  public static func originals(_ entries: [ArrivalVerifiedOriginal]) throws -> ArrivalInventoryRoot {
    var digest = SHA256()
    digest.update(data: Data("td-inventory-2\n".utf8))
    var bytes: Int64 = 0
    var identities: Set<Data> = []
    var lines: [Data] = []
    for entry in entries {
      try CloudArrivalWire.stableId(entry.kind)
      if let project = entry.projectId { try CloudArrivalWire.stableId(project) }
      try CloudArrivalWire.recordId(entry.recordId)
      try CloudArrivalWire.uuid(entry.versionId)
      try CloudArrivalWire.hash(entry.rawSha256)
      if let hash = entry.normalizedSha256 { try CloudArrivalWire.hash(hash) }
      guard bytes <= Int64.max - entry.rawBytes.value else { throw ArrivalFailure.invalidLayout }
      bytes += entry.rawBytes.value
      let identity = try CloudArrivalWire.encode(CloudValue(.array([.string(entry.kind), entry.projectId.map(NativeRPCValue.string) ?? .null,
        .string(entry.recordId), .string(entry.versionId)])))
      guard identities.insert(identity).inserted else { throw ArrivalReceiveFailure.invalidIndex }
      var fields: [NativeRPCValue.Field] = [
        .init("kind", .string(entry.kind)), .init("projectId", entry.projectId.map(NativeRPCValue.string) ?? .null),
        .init("recordId", .string(entry.recordId)), .init("versionId", .string(entry.versionId)),
        .init("rawBytes", .string(String(entry.rawBytes.value))), .init("rawSha256", .string(entry.rawSha256))
      ]
      if let normalized = entry.normalizedSha256 { fields.append(.init("normalizedSha256", .string(normalized))) }
      lines.append(try CloudArrivalWire.encode(CloudValue(.object(fields))))
    }
    for line in lines.sorted(by: { CloudArrivalReceiver.ordered(String(decoding: $0, as: UTF8.self), String(decoding: $1, as: UTF8.self)) }) {
      digest.update(data: line)
      digest.update(data: Data([10]))
    }
    return .init(count: Int64(entries.count), bytes: bytes, root: CloudArrivalReceiver.hex(digest.finalize()))
  }
  public static func branches(_ leaves: [ArrivalInventoryLeaf]) throws -> ArrivalInventoryRoot {
    guard Set(leaves.map(\.id)).count == leaves.count else { throw ArrivalReceiveFailure.invalidIndex }
    var count: Int64 = 0, bytes: Int64 = 0
    var digest = SHA256()
    for leaf in leaves.sorted(by: { CloudArrivalReceiver.ordered($0.id, $1.id) }) {
      try CloudArrivalWire.hash(leaf.summary.root)
      guard leaf.summary.count >= 0, leaf.summary.bytes >= 0,
        count <= Int64.max - leaf.summary.count, bytes <= Int64.max - leaf.summary.bytes else { throw ArrivalFailure.invalidLayout }
      count += leaf.summary.count
      bytes += leaf.summary.bytes
      let line = CloudValue(.object([.init("id", .string(leaf.id)), .init("count", .string(String(leaf.summary.count))),
        .init("bytes", .string(String(leaf.summary.bytes))), .init("root", .string(leaf.summary.root))]))
      digest.update(data: try CloudArrivalWire.encode(line))
      digest.update(data: Data([10]))
    }
    return .init(count: count, bytes: bytes, root: CloudArrivalReceiver.hex(digest.finalize()))
  }
  /// A satisfied local required set does not claim that excluded Cloud bytes are physically here.
  public static func requiredSetIsComplete(index: ArrivalVerifiedIndex, result: ArrivalReceiveResult) -> Bool {
    guard index.scanComplete, result.retained.isEmpty, result.retryParts.isEmpty,
      result.receipts.count + result.intentionalAbsences.count == index.entries.count else { return false }
    var receipts: [ReceiptIdentity: Int] = [:]
    for receipt in result.receipts { receipts[ReceiptIdentity(receipt), default: 0] += 1 }
    var absences: [EntryIdentity: ArrivalIntentionalAbsence] = [:]
    for absence in result.intentionalAbsences {
      guard absence.reason != .required, absence.entry.removed == nil,
        absences.updateValue(absence, forKey: EntryIdentity(absence.entry)) == nil else { return false }
    }
    var seen = Set<EntryIdentity>()
    for entry in index.entries {
      let identity = EntryIdentity(entry)
      guard seen.insert(identity).inserted else { return false }
      if let absence = absences.removeValue(forKey: identity) {
        guard absence.entry == entry else { return false }
      } else {
        let key = ReceiptIdentity(entry)
        guard let remaining = receipts[key], remaining > 0 else { return false }
        receipts[key] = remaining - 1
      }
    }
    return receipts.values.allSatisfy { $0 == 0 } && absences.isEmpty
  }

  public static func isHere(index: ArrivalVerifiedIndex?, localEntries: [ArrivalEntry], result: ArrivalReceiveResult,
    expectedSources: Set<String>?, completedSources: Set<String>, failedScans: Int) throws -> Bool {
    guard let index, index.scanComplete, result.retained.isEmpty, result.retryParts.isEmpty, result.intentionalAbsences.isEmpty,
      result.receipts.count == index.entries.count else { return false }
    guard requiredSetIsComplete(index: index, result: result) else { return false }
    return try isHere(generation: index.generation, localGeneration: index.generation,
      expectedSources: expectedSources, completedSources: completedSources, failedScans: failedScans, waiting: 0,
      expected: records(index.entries), local: records(localEntries), ownerVerified: true)
  }
  public static func isHere(generation: ArrivalCounter, localGeneration: ArrivalCounter,
    expectedSources: Set<String>?, completedSources: Set<String>, failedScans: Int, waiting: Int,
    expected: ArrivalInventoryRoot?, local: ArrivalInventoryRoot, ownerVerified: Bool) -> Bool {
    guard let expectedSources, let expected, generation == localGeneration, failedScans == 0, waiting == 0,
      ownerVerified, expectedSources == completedSources else { return false }
    return expected == local
  }
}

/// These decisions come from the device's released mark/choice stores. They never travel in the catalog.
public enum ArrivalLocalDisposition: String, Equatable, Sendable {
  case required
  case notOnThisDevice = "not_on_this_device"
  case syncOff = "sync_off"
  case onlyOnThisDevice = "only_here"
}

/// One shared pump is supplied to both this adapter and the sender.
public struct ArrivalReceiveTransport: ArrivalReceiveMeasuredPartPort {
  private let transport: any ArrivalTransportPort
  private let pump: ArrivalTransferPump
  private let cache: CloudArrivalJournal
  private let priority: @Sendable (ArrivalDescriptor) -> ArrivalPriority
  public init(transport: any ArrivalTransportPort, pump: ArrivalTransferPump, cache: CloudArrivalJournal,
    priority: @escaping @Sendable (ArrivalDescriptor) -> ArrivalPriority = { descriptor in
      if descriptor.format == CloudArrivalWire.indexFormat || ["memory", "rules", "seats", "settings", "keys", "ai-settings"].contains(descriptor.kind) { return .firstUse }
      if descriptor.kind == "code" { return .code }
      return descriptor.cipherBytes.value <= CloudArrivalWire.maximumPartBytes ? .smallFiles : .archive
    }) {
    self.transport = transport
    self.pump = pump
    self.cache = cache
    self.priority = priority
  }
  public func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
    try await transport.descriptor(bundleId: bundleId)
  }
  public func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data {
    try await downloadMeasured(descriptor: descriptor, partNumber: partNumber).bytes
  }
  public func downloadMeasured(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> ArrivalReceiveDownload {
    guard let part = descriptor.parts.first(where: { $0.n == partNumber }) else { throw ArrivalFailure.invalidLayout }
    do {
      if let bytes = try await cache.cached(bundleId: descriptor.bundleId, part: part) {
        return .init(bytes: bytes, elapsedNanoseconds: nil)
      }
    } catch ArrivalFailure.checksumMismatch {
      try await cache.discardCached(bundleId: descriptor.bundleId, partNumber: partNumber)
    } catch ArrivalFailure.invalidLayout {
      try await cache.discardCached(bundleId: descriptor.bundleId, partNumber: partNumber)
    }
    let hash = try CloudArrivalWire.descriptorHash(descriptor)
    return try await pump.withSlot(priority: priority(descriptor)) {
      let answer = try await transport.tickets(bundleId: descriptor.bundleId,
        request: .init(requestId: UUID().uuidString.lowercased(), direction: "download", partNumbers: [partNumber], descriptorHash: hash))
      guard answer.tickets.count == 1, let ticket = answer.tickets.first,
        ticket.n == partNumber, ticket.method == "GET" else { throw ArrivalFailure.invalidWire }
      let started = DispatchTime.now().uptimeNanoseconds
      let bytes = try await transport.download(part: part, ticket: ticket)
      let finished = DispatchTime.now().uptimeNanoseconds
      try Task.checkCancellation()
      guard bytes.count == part.bytes.value, CloudSecretsCrypto.hash(bytes) == part.sha256 else {
        throw ArrivalFailure.checksumMismatch
      }
      try await cache.stage(bundleId: descriptor.bundleId, part: part, ciphertext: bytes)
      return .init(bytes: bytes, elapsedNanoseconds: finished >= started ? finished - started : nil)
    }
  }
}
