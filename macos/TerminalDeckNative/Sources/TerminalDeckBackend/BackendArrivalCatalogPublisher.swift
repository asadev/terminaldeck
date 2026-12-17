import Foundation
import Darwin
import TerminalDeckNativeCore

/// Signs complete account unions and retries CAS against a newly authenticated head. The journal
/// keeps the exact signed request before the first POST, so an ambiguous acknowledgement replays it.
public actor BackendArrivalCatalogPublisher {
  public struct Sealed: Sendable {
    public let descriptorHash: String
    public let indexBundleIds: [String]
    public let members: [ArrivalIndexMember]
    public init(descriptorHash: String, indexBundleIds: [String], members: [ArrivalIndexMember]) {
      self.descriptorHash = descriptorHash; self.indexBundleIds = indexBundleIds; self.members = members
    }
  }
  /// The stable real owner route plus the digest of its exact durable action, never an instance ID.
  public struct Recipient: Codable, Equatable, Sendable {
    public let ownerId: String
    public let actionId: String
    public init(ownerId: String, actionId: String) { self.ownerId = ownerId; self.actionId = actionId }
    func validate() throws {
      guard !ownerId.isEmpty, !ownerId.contains("\0"), BackendCloudVersionKeeper.isSha(actionId) else {
        throw ArrivalFailure.identityMismatch
      }
    }
  }
  // This carries delivery metadata through the compatible Engine.publish closure. The journal,
  // not this dynamic scope, owns persistence, and every journal commit acquires its writer fence.
  @TaskLocal public static var intendedRecipients: [Recipient] = []
  @TaskLocal static var acknowledgementAuthority: BackendArrivalW8Delete.Lease?
  @TaskLocal public static var currentClassCut: ArrivalCatalogClassCut?

  public struct Accepted: Codable, Equatable, Sendable {
    public let pending: Pending
    public let receipt: ArrivalIndexPublished
    public var acknowledgedOwners: Set<String>
    public init(pending: Pending, receipt: ArrivalIndexPublished, acknowledgedOwners: Set<String> = []) {
      self.pending = pending; self.receipt = receipt; self.acknowledgedOwners = acknowledgedOwners
    }
    public var awaitingOwners: Set<String> { Set(pending.recipients.map(\.ownerId)).subtracting(acknowledgedOwners) }
  }
  public struct Pending: Codable, Equatable, Sendable {
    public let subject: String
    public let observationHash: String
    public let request: ArrivalPublishIndexRequest
    public let recipients: [Recipient]
    public init(subject: String, observationHash: String, request: ArrivalPublishIndexRequest, recipients: [Recipient] = []) {
      self.subject = subject; self.observationHash = observationHash; self.request = request; self.recipients = recipients
    }
    private enum CodingKeys: String, CodingKey { case subject, observationHash, request, recipients }
    public init(from decoder: any Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      subject = try c.decode(String.self, forKey: .subject)
      observationHash = try c.decode(String.self, forKey: .observationHash)
      request = try c.decode(ArrivalPublishIndexRequest.self, forKey: .request)
      recipients = try c.decodeIfPresent([Recipient].self, forKey: .recipients) ?? []
    }
    func validate() throws {
      try CloudArrivalWire.uuid(subject); try CloudArrivalWire.uuid(request.requestId)
      guard request.scope == "account", request.projectId == nil, BackendCloudVersionKeeper.isSha(observationHash),
        Set(recipients.map(\.ownerId)).count == recipients.count else { throw ArrivalFailure.identityMismatch }
      for recipient in recipients { try recipient.validate() }
      try request.inventory.validate()
      _ = try CloudSecretsCrypto.decode(request.signature, count: 64)
    }
  }
  public struct Ports: Sendable {
    private(set) var readClassCut: (@Sendable () async throws -> ArrivalCatalogClassCut?)?
    public var e1Recover: (@Sendable (Pending) async throws -> ArrivalE1PublicationResolution)?
    public var e1Bootstrap: (@Sendable ([ArrivalEntry]) async throws -> [ArrivalEntry])?
    public var e1Inventory: (@Sendable ([ArrivalEntry], Set<String>, ArrivalInventory?) async throws -> ArrivalInventory)?
    public let current: @Sendable () async throws -> Bool
    public let read: @Sendable () async throws -> ArrivalVerifiedIndex?
    public let exhaustive: @Sendable () async throws -> Bool
    public let seal: @Sendable ([ArrivalEntry], ArrivalInventory, ArrivalCounter, ArrivalCounter) async throws -> Sealed
    public let sign: CloudSyncSigner
    public let publish: @Sendable (ArrivalPublishIndexRequest) async throws -> ArrivalIndexPublished
    public init(current: @escaping @Sendable () async throws -> Bool,
      read: @escaping @Sendable () async throws -> ArrivalVerifiedIndex?,
      exhaustive: @escaping @Sendable () async throws -> Bool,
      seal: @escaping @Sendable ([ArrivalEntry], ArrivalInventory, ArrivalCounter, ArrivalCounter) async throws -> Sealed,
      sign: @escaping CloudSyncSigner,
      publish: @escaping @Sendable (ArrivalPublishIndexRequest) async throws -> ArrivalIndexPublished) {
      self.readClassCut = nil
      self.e1Recover = nil; self.e1Bootstrap = nil; self.e1Inventory = nil
      self.current = current; self.read = read; self.exhaustive = exhaustive
      self.seal = seal; self.sign = sign; self.publish = publish
    }
  }
  public struct Journal: Sendable {
    public var accept: (@Sendable (Pending, ArrivalIndexPublished) async throws -> Void)?
    public var accepted: (@Sendable (String) async throws -> Accepted?)?
    public var findAccepted: (@Sendable (Recipient) async throws -> Accepted?)?
    public var acknowledge: (@Sendable (String, String) async throws -> Void)?
    public let load: @Sendable () async throws -> Pending?
    public let save: @Sendable (Pending) async throws -> Void
    public let clear: @Sendable (String) async throws -> Void
    public init(load: @escaping @Sendable () async throws -> Pending?,
      save: @escaping @Sendable (Pending) async throws -> Void,
      clear: @escaping @Sendable (String) async throws -> Void) {
      self.load = load; self.save = save; self.clear = clear
      self.accept = nil; self.accepted = nil; self.findAccepted = nil; self.acknowledge = nil
    }
  }
  private let subject: String
  private let deviceId: String
  private let expectedKinds: Set<String>
  private let ports: Ports
  private let journal: Journal
  private var busy = false
  private var stopped = false
  private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

  public init(subject: String, deviceId: String, expectedKinds: Set<String>, ports: Ports, journal: Journal) throws {
    try CloudArrivalWire.uuid(subject); try CloudArrivalWire.uuid(deviceId)
    self.subject = subject; self.deviceId = deviceId; self.expectedKinds = expectedKinds
    self.ports = ports; self.journal = journal
  }
  private func enter() async throws {
    try Task.checkCancellation()
    if !busy { busy = true; return }
    let id = UUID()
    try await withTaskCancellationHandler(operation: {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
        else { waiters.append((id, continuation)) }
      }
    }, onCancel: { Task { await self.cancelWaiter(id) } })
  }
  private func cancelWaiter(_ id: UUID) {
    guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
    waiters.remove(at: index).continuation.resume(throwing: CancellationError())
  }
  private func leave() {
    if waiters.isEmpty { busy = false } else { waiters.removeFirst().continuation.resume() }
  }
  private func check() async throws {
    try Task.checkCancellation()
    guard !stopped, try await ports.current() else { throw CancellationError() }
  }
  public func stop() {
    stopped = true
    let waiting = waiters; waiters.removeAll()
    for waiter in waiting { waiter.continuation.resume(throwing: CancellationError()) }
  }

  /// Missing catalogue reads do not prove zero. Parent zero is attempted only after the complete
  /// source owner has proved an exhaustive cut; the service CAS still protects an existing head.
  public func publish(_ observed: [ArrivalEntry], intent: ArrivalDeleteIntent? = nil) async throws -> ArrivalIndexPublished {
    try await enter(); defer { leave() }
    try await check()
    let observationHash = try CloudArrivalAccountCatalog.observationHash(observed)
    let recipients = Self.intendedRecipients.sorted { $0.ownerId < $1.ownerId }
    guard Set(recipients.map(\.ownerId)).count == recipients.count else { throw ArrivalFailure.identityMismatch }
    for recipient in recipients { try recipient.validate() }
    if !recipients.isEmpty {
      guard journal.accept != nil, journal.accepted != nil, let find = journal.findAccepted, journal.acknowledge != nil else {
        throw ArrivalFailure.unavailable
      }
      var found: [Accepted] = []
      for recipient in recipients { if let accepted = try await find(recipient) { found.append(accepted) } }
      if !found.isEmpty {
        guard found.count == recipients.count, let first = found.first,
          found.allSatisfy({ $0.receipt == first.receipt }),
          first.pending.request.deleteIntent == intent else { throw ArrivalFailure.identityMismatch }
        // A restarted group may now contain only the owners that have not finished their callback.
        // Each action digest still binds its exact original entries, even when the group is smaller.
        if try await journal.load() == first.pending { try await accepted(first.pending, result: first.receipt) }
        try await check()
        return first.receipt
      }
    }
    if var pending = try await journal.load() {
      guard pending.subject == subject else { throw ArrivalFailure.identityMismatch }
      if pending.recipients.isEmpty, !recipients.isEmpty, pending.observationHash == observationHash,
        pending.request.deleteIntent == intent {
        // An older binary may have left an unsatisfied send without recipient metadata. Register
        // only the caller's exact matching original action before replaying that same request.
        pending = .init(subject: subject, observationHash: observationHash, request: pending.request, recipients: recipients)
        try await journal.save(pending)
      }
      do {
        let result: ArrivalIndexPublished
        if let read = journal.accepted, let durable = try await read(pending.request.requestId) { result = durable.receipt }
        else { result = try await send(pending.request) }
        try await accepted(pending, result: result)
        if pending.observationHash == observationHash, pending.request.deleteIntent == intent, pending.recipients == recipients { return result }
      } catch let failure as ArrivalFailure {
        if case .remote(status: 404, detail: _) = failure, let recover = ports.e1Recover {
          let resolution = try await recover(pending)
          try await check()
          switch resolution {
          case .committed(let result):
            try ArrivalE1PublicationRecovery.validate(result, request: pending.request)
            try await accepted(pending, result: result)
            if pending.observationHash == observationHash, pending.request.deleteIntent == intent, pending.recipients == recipients { return result }
          case .uncommitted:
            let request = try await ArrivalE1PublicationRecovery.resign(pending.request, subject: subject, sign: ports.sign)
            try await check()
            try await journal.save(.init(subject: subject, observationHash: pending.observationHash, request: request, recipients: pending.recipients))
            do {
              let result = try await send(request)
              try await accepted(.init(subject: subject, observationHash: pending.observationHash, request: request, recipients: pending.recipients), result: result)
              if pending.observationHash == observationHash, request.deleteIntent == intent, pending.recipients == recipients { return result }
            } catch let failure as ArrivalFailure {
              guard case .remote(status: 409, detail: let detail) = failure, detail.code == "generation_changed" else { throw failure }
              try await journal.clear(request.requestId)
            }
          case .superseded:
            try await journal.clear(pending.request.requestId)
          }
        } else {
          guard case .remote(status: 409, detail: let detail) = failure, detail.code == "generation_changed" else { throw failure }
          try await journal.clear(pending.request.requestId)
        }
      }
    }
    while true {
      try await check()
      let classCut: ArrivalCatalogClassCut?
      let known: ArrivalVerifiedIndex?
      if let read = ports.readClassCut { classCut = try await read(); known = nil }
      else { classCut = nil; known = try await ports.read() }
      let knownInventory = classCut?.publication.inventory ?? known?.inventory
      let knownEntries = classCut.map { $0.ordinaryEntries + $0.protectedReferenceEntries } ?? known?.entries ?? []
      if let classCut {
        try validateClassCut(classCut, observed: observed)
      }
      try await check()
      if let known {
        guard known.projectId == nil, known.isForAccount(subject) else { throw ArrivalFailure.identityMismatch }
        guard known.scanComplete, known.inventory.complete else { throw ArrivalReceiveFailure.incompleteScan }
      } else if classCut == nil {
        guard try await ports.exhaustive() else { throw ArrivalReceiveFailure.incompleteScan }
      }
      let captured: [ArrivalEntry]
      if known == nil, classCut == nil, let bootstrap = ports.e1Bootstrap { captured = try await bootstrap(observed) }
      else { captured = observed }
      try await check()
      let entries = try CloudArrivalAccountCatalog.union(known: knownEntries, observed: captured, intent: intent, deviceId: deviceId)
      let kinds = expectedKinds.union(knownInventory?.kinds.map(\.kind) ?? [])
      let inventory: ArrivalInventory
      if let measure = ports.e1Inventory {
        inventory = try await Self.$currentClassCut.withValue(classCut) { try await measure(entries, kinds, knownInventory) }
      }
      else { inventory = try CloudArrivalAccountCatalog.inventory(entries, expectedKinds: kinds, complete: true) }
      try inventory.validate()
      guard inventory.complete else { throw ArrivalReceiveFailure.incompleteScan }
      if let classCut, !classCut.protectedReferenceEntries.isEmpty {
        // An opaque partition cannot be re-hashed from its reference envelope. Only the class-aware
        // inventory owner may merge ordinary changes with the original authenticated protected roots.
        guard ports.e1Inventory != nil, let leaves = inventory.leaves,
          classCut.protectedPartitions.allSatisfy({ leaves.contains($0) }) else { throw ArrivalFailure.unavailable }
      }
      let parent = classCut?.publication.generation ?? known?.generation ?? .zero
      guard parent.value < Int64.max else { throw ArrivalFailure.invalidWire }
      let generation = try ArrivalCounter(parent.value + 1)
      let sealed = try await Self.$currentClassCut.withValue(classCut) {
        try await ports.seal(entries, inventory, generation, parent)
      }
      if let classCut, !classCut.protectedVerified {
        // The sealer must preserve every signed opaque member while the protected root is locked.
        guard (classCut.publication.members ?? []).allSatisfy({ sealed.members.contains($0) }) else {
          throw ArrivalFailure.checksumMismatch
        }
      }
      try await check()
      let draft = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
        parentGeneration: parent, descriptorHash: sealed.descriptorHash, indexBundleIds: sealed.indexBundleIds,
        inventory: inventory, signature: "", members: sealed.members, deleteIntent: intent)
      let signature = try await ports.sign(CloudArrivalWire.indexSignatureMessage(subject: subject, request: draft))
      try await check()
      let request = ArrivalPublishIndexRequest(requestId: draft.requestId, scope: draft.scope, projectId: nil,
        parentGeneration: parent, descriptorHash: draft.descriptorHash, indexBundleIds: draft.indexBundleIds,
        inventory: inventory, signature: signature, members: draft.members, deleteIntent: intent)
      let pending = Pending(subject: subject, observationHash: observationHash, request: request, recipients: recipients)
      try await journal.save(pending)
      try await check()
      do {
        let result = try await send(request)
        try await accepted(pending, result: result)
        return result
      } catch let failure as ArrivalFailure {
        guard case .remote(status: 409, detail: let detail) = failure, detail.code == "generation_changed" else { throw failure }
        // The conflicted index was never published. Its new parent/header needs a new signed
        // request and fresh index nonce; payload parts remain the already-durable original bytes.
        try await journal.clear(request.requestId)
      }
    }
  }
  public func publish(_ observed: [ArrivalEntry], intent: ArrivalDeleteIntent? = nil,
    recipients: [Recipient]) async throws -> ArrivalIndexPublished {
    try await Self.$intendedRecipients.withValue(recipients) { try await self.publish(observed, intent: intent) }
  }

  private func validateClassCut(_ cut: ArrivalCatalogClassCut, observed: [ArrivalEntry]) throws {
    guard cut.publication.inventory.complete, cut.publication.generation.value > 0,
      let leaves = cut.publication.inventory.leaves,
      cut.protectedPartitions.allSatisfy({ leaves.contains($0) }) else { throw ArrivalReceiveFailure.incompleteScan }
    try cut.publication.inventory.validate()
    guard let author = cut.publication.publisherSignPublicJwk else { throw ArrivalFailure.invalidSignature }
    let answer = cut.publication
    let original = ArrivalPublishIndexRequest(requestId: answer.requestId, scope: "account", projectId: nil,
      parentGeneration: try .init(answer.generation.value - 1), descriptorHash: answer.descriptorHash,
      indexBundleIds: answer.indexBundleIds, inventory: answer.inventory, signature: answer.signature,
      members: answer.members, deleteIntent: answer.deleteIntent)
    try CloudSecretsCrypto.verify(answer.signature, bytes: CloudArrivalWire.indexSignatureMessage(subject: subject, request: original), key: author)
    if !cut.protectedVerified {
      // An ordinary caller cannot rewrite metadata for an unopened protected original.
      guard observed.allSatisfy({ entry in entry.storageClass != .secrets &&
        !cut.protectedPartitions.contains(where: { $0.kind == entry.kind && $0.projectId == entry.projectId }) }) else {
        throw ArrivalFailure.unavailable
      }
    }
  }

  private func accepted(_ pending: Pending, result: ArrivalIndexPublished) async throws {
    try ArrivalE1PublicationRecovery.validate(result, request: pending.request)
    if let accept = journal.accept { try await accept(pending, result) }
    else {
      guard pending.recipients.isEmpty else { throw ArrivalFailure.unavailable }
      try await journal.clear(pending.request.requestId)
    }
    try await check()
  }
  private func send(_ request: ArrivalPublishIndexRequest) async throws -> ArrivalIndexPublished {
    try await check()
    let result = try await ports.publish(request)
    // Persist a valid service reply before any awaited current-auth callback can throw. A revoked
    // journal fence still refuses mutation and leaves the original send intent for E1 recovery.
    try ArrivalE1PublicationRecovery.validate(result, request: request)
    return result
  }

  public func acceptedPublication(requestId: String) async throws -> ArrivalIndexPublished? {
    try await check()
    guard let read = journal.accepted else { throw ArrivalFailure.unavailable }
    let record = try await read(requestId)
    try await check()
    return record?.receipt
  }
  public func acceptedPublication(ownerId: String, actionId: String) async throws -> ArrivalIndexPublished? {
    try await check()
    guard let find = journal.findAccepted else { throw ArrivalFailure.unavailable }
    let record = try await find(.init(ownerId: ownerId, actionId: actionId))
    try await check()
    return record?.receipt
  }
  public func acknowledgePublication(requestId: String, ownerId: String) async throws {
    try await check()
    guard let acknowledge = journal.acknowledge else { throw ArrivalFailure.unavailable }
    try await acknowledge(requestId, ownerId)
    try await check()
  }
}

extension BackendArrivalCatalogPublisher.Ports {
  public func withClassCutReader(_ read: @escaping @Sendable () async throws -> ArrivalCatalogClassCut?) -> BackendArrivalCatalogPublisher.Ports {
    var result = self
    result.readClassCut = read
    return result
  }
}

/// Account-owned control metadata only. Ciphertext remains in the common send journal. An old
/// account cannot finish or erase this account's pending request after an identity change.
public actor BackendArrivalPublicationJournal {
  private struct State: Codable { let pending: BackendArrivalCatalogPublisher.Pending? }
  /// Completed delivery leaves only a binding tombstone so a stale action cannot publish again.
  /// Receipts are separate bounded records in THIS journal, not an account-wide array rewritten
  /// on every send. A slow/absent owner cannot impose an aggregate journal-size ceiling.
  private struct Delivery: Codable, Equatable {
    let pending: BackendArrivalCatalogPublisher.Pending
    var receipt: ArrivalIndexPublished?
    let receiptHash: String
    var acknowledgedOwners: Set<String>
  }
  private let file: URL
  private let deliveries: URL
  private let subject: String
  private let lifetime: CloudArrivalWriteLifetime
  private var lease: BackendAccountWriterLease?
  private static let recordBytes = CloudArrivalWire.maximumControlBytes * 3 + 65_536
  public init(directory: URL, subject: String, lifetime: CloudArrivalWriteLifetime) {
    file = directory.appendingPathComponent("catalog-publication.json")
    deliveries = directory.appendingPathComponent("catalog-publication-receipts", isDirectory: true)
    self.subject = subject; self.lifetime = lifetime
  }
  private func open() throws {
    if lease == nil { lease = try BackendAccountWriterLease(file: file) }
  }
  private func pending() throws -> BackendArrivalCatalogPublisher.Pending? {
    guard let bytes = try BackendAccountFiles.boundedRead(file, maximum: Self.recordBytes) else { return nil }
    let pending = try JSONDecoder().decode(State.self, from: bytes).pending
    if let pending { try pending.validate(); guard pending.subject == subject else { throw ArrivalFailure.identityMismatch } }
    return pending
  }
  private func deliveryFile(_ requestId: String) throws -> URL {
    try CloudArrivalWire.uuid(requestId)
    return deliveries.appendingPathComponent(requestId + ".json")
  }
  private func deliveryDirectoryExists() throws -> Bool {
    var info = stat()
    guard lstat(deliveries.path, &info) == 0 else {
      if errno == ENOENT { return false }
      throw ArrivalReceiveFailure.diskIO
    }
    guard (info.st_mode & S_IFMT) == S_IFDIR else { throw ArrivalReceiveFailure.diskIO }
    return true
  }
  private func readDelivery(_ requestId: String) throws -> Delivery? {
    let location = try deliveryFile(requestId)
    guard try deliveryDirectoryExists() else { return nil }
    guard let bytes = try BackendAccountFiles.boundedRead(location, maximum: Self.recordBytes) else { return nil }
    let value = try JSONDecoder().decode(Delivery.self, from: bytes)
    try value.pending.validate()
    guard value.pending.subject == subject, value.pending.request.requestId == requestId,
      value.acknowledgedOwners.isSubset(of: Set(value.pending.recipients.map(\.ownerId))),
      BackendCloudVersionKeeper.isSha(value.receiptHash) else { throw ArrivalFailure.identityMismatch }
    if let receipt = value.receipt {
      try ArrivalE1PublicationRecovery.validate(receipt, request: value.pending.request)
      guard try Self.hash(receipt) == value.receiptHash else { throw ArrivalFailure.checksumMismatch }
    } else {
      guard !value.pending.recipients.isEmpty,
        value.acknowledgedOwners == Set(value.pending.recipients.map(\.ownerId)) else { throw ArrivalFailure.checksumMismatch }
    }
    return value
  }
  private static func hash(_ receipt: ArrivalIndexPublished) throws -> String {
    CloudSyncBytes.hash(try CloudArrivalWire.encode(receipt))
  }
  private func write<T: Encodable>(_ value: T, to destination: URL) throws {
    let bytes = try CloudArrivalWire.encode(value, maximumBytes: Self.recordBytes)
    try BackendAccountFiles.writeAtomic(bytes, to: destination)
    // The shared helper predates this protocol and ignores a failed directory fsync. Acceptance
    // must not clear send intent unless both durability and independent reopen are confirmed.
    let fd = Darwin.open(destination.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw ArrivalReceiveFailure.diskIO }
    defer { Darwin.close(fd) }
    guard fsync(fd) == 0,
      try BackendAccountFiles.boundedRead(destination, maximum: Self.recordBytes) == bytes else { throw ArrivalReceiveFailure.diskIO }
  }
  public func load() throws -> BackendArrivalCatalogPublisher.Pending? {
    try lifetime.withMutation { try open(); return try pending() }
  }
  public func save(_ value: BackendArrivalCatalogPublisher.Pending) throws {
    try lifetime.withMutation {
      try open(); try value.validate()
      guard value.subject == subject, try readDelivery(value.request.requestId) == nil else { throw ArrivalFailure.identityMismatch }
      if let old = try pending(), old != value {
        // E1 may re-sign an authenticated uncommitted attempt after a changed login. Its sealed
        // objects, parent, action and delivery recipients cannot change with the new request ID.
        let a = old.request, b = value.request
        let registeringLegacy = old.recipients.isEmpty && a == b
        guard old.observationHash == value.observationHash, old.recipients == value.recipients || registeringLegacy,
          a.parentGeneration == b.parentGeneration, a.descriptorHash == b.descriptorHash,
          a.indexBundleIds == b.indexBundleIds, a.inventory == b.inventory, a.members == b.members,
          a.deleteIntent == b.deleteIntent, try readDelivery(a.requestId) == nil else { throw ArrivalFailure.identityMismatch }
      }
      try write(State(pending: value), to: file)
    }
  }
  public func clear(_ requestId: String) throws {
    try lifetime.withMutation {
      try open()
      guard try pending()?.request.requestId == requestId,
        try readDelivery(requestId) == nil else { throw ArrivalFailure.identityMismatch }
      try write(State(pending: nil), to: file)
    }
  }
  /// Acceptance and retirement share this journal's actual process writer and account fence.
  /// If the process dies between the writes, recovery sees BOTH records and repeats acceptance.
  public func accept(_ value: BackendArrivalCatalogPublisher.Pending, receipt: ArrivalIndexPublished) throws {
    try lifetime.withMutation {
      try open(); try value.validate()
      guard value.subject == subject else { throw ArrivalFailure.identityMismatch }
      try ArrivalE1PublicationRecovery.validate(receipt, request: value.request)
      let existing = try readDelivery(value.request.requestId)
      if let existing {
        guard existing.pending == value, existing.receiptHash == (try Self.hash(receipt)) else { throw ArrivalFailure.identityMismatch }
        try write(existing, to: deliveryFile(value.request.requestId))
      } else {
        guard try pending() == value else { throw ArrivalFailure.identityMismatch }
        try write(Delivery(pending: value, receipt: receipt, receiptHash: Self.hash(receipt), acknowledgedOwners: []),
          to: deliveryFile(value.request.requestId))
      }
      // Confirm the directory entry even when an earlier attempt's directory fsync failed.
      let fd = Darwin.open(file.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
      guard fd >= 0 else { throw ArrivalReceiveFailure.diskIO }
      defer { Darwin.close(fd) }
      guard fsync(fd) == 0 else { throw ArrivalReceiveFailure.diskIO }
      if let current = try pending() {
        guard current == value else { throw ArrivalFailure.identityMismatch }
        try write(State(pending: nil), to: file)
      }
    }
  }
  public func acceptedPublication(requestId: String) throws -> BackendArrivalCatalogPublisher.Accepted? {
    try lifetime.withMutation {
      try open()
      guard let value = try readDelivery(requestId), let receipt = value.receipt else { return nil }
      return .init(pending: value.pending, receipt: receipt, acknowledgedOwners: value.acknowledgedOwners)
    }
  }
  public func acceptedPublication(recipient: BackendArrivalCatalogPublisher.Recipient) throws -> BackendArrivalCatalogPublisher.Accepted? {
    let available = try lifetime.withMutation { try open(); try recipient.validate(); return try deliveryDirectoryExists() }
    guard available else { return nil }
    var scanFailure: (any Error)?
    guard let iterator = FileManager.default.enumerator(at: deliveries, includingPropertiesForKeys: nil,
      options: [.skipsSubdirectoryDescendants], errorHandler: { _, error in scanFailure = error; return false }) else {
      throw ArrivalReceiveFailure.diskIO
    }
    var found: BackendArrivalCatalogPublisher.Accepted?
    while let item = iterator.nextObject() {
      guard let url = item as? URL else { throw ArrivalReceiveFailure.diskIO }
      let name = url.lastPathComponent
      guard name.hasSuffix(".json") else { continue }
      let requestId = String(name.dropLast(5))
      // Bound memory to one control record and allow account revocation between records.
      let value = try lifetime.withMutation { try readDelivery(requestId) }
      guard let value, value.pending.recipients.contains(recipient) else { continue }
      guard let receipt = value.receipt else { throw ArrivalFailure.identityMismatch }
      guard found == nil else { throw ArrivalFailure.identityMismatch }
      found = .init(pending: value.pending, receipt: receipt, acknowledgedOwners: value.acknowledgedOwners)
    }
    if let scanFailure { throw scanFailure }
    try lifetime.check()
    return found
  }

  public func acknowledgePublication(requestId: String, ownerId: String) throws {
    let operation = {
      if let authority = BackendArrivalCatalogPublisher.acknowledgementAuthority {
        guard authority.account === self.lifetime else { throw ArrivalFailure.identityMismatch }
      }
      try self.open()
      guard var value = try self.readDelivery(requestId), value.pending.recipients.contains(where: { $0.ownerId == ownerId }) else {
        throw ArrivalFailure.identityMismatch
      }
      if let sending = try self.pending(), sending.request.requestId == requestId {
        guard sending == value.pending else { throw ArrivalFailure.identityMismatch }
        try self.write(State(pending: nil), to: self.file)
      }
      guard value.acknowledgedOwners.insert(ownerId).inserted else { return }
      if value.acknowledgedOwners == Set(value.pending.recipients.map(\.ownerId)) { value.receipt = nil }
      try self.write(value, to: self.deliveryFile(requestId))
    }
    if let authority = BackendArrivalCatalogPublisher.acknowledgementAuthority { try authority.withMutation(operation) }
    else { try lifetime.withMutation(operation) }
  }
  public func close() { lease = nil }
  public nonisolated func port() -> BackendArrivalCatalogPublisher.Journal {
    var result = BackendArrivalCatalogPublisher.Journal(load: { try await self.load() }, save: { try await self.save($0) }, clear: { try await self.clear($0) })
    result.accept = { try await self.accept($0, receipt: $1) }
    result.accepted = { try await self.acceptedPublication(requestId: $0) }
    result.findAccepted = { try await self.acceptedPublication(recipient: $0) }
    result.acknowledge = { try await self.acknowledgePublication(requestId: $0, ownerId: $1) }
    return result
  }
}
