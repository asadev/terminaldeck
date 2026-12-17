import CryptoKit
import Foundation
import Darwin
import TerminalDeckNativeCore

/// Optional capability of the retained task/file writer, never a second attachment store.
/// G37 alone cannot supply delivery evidence: a row containing a link is not a file receipt.
/// The store below supplies this only after its actual account writer has been activated.
public protocol BackendArrivalTaskLinkDeliveryProviding: Sendable {
  func arrivalLinkDelivery() async throws -> BackendArrivalTaskLinks.Delivery
}

public enum BackendArrivalTaskLinks {
  public struct Reference: Hashable, Sendable {
    public enum Kind: Hashable, Sendable { case attachment, runHistory }
    public let kind: Kind
    public let id: String
    public init(kind: Kind, id: String) { self.kind = kind; self.id = id }
  }

  /// Issued by the actual file/archive owner after its durable placement and receipt commit.
  /// read must reopen that exact owned original, not today's path or a downloaded staging handle.
  public struct Material: Sendable {
    public let taskId: String
    public let reference: Reference
    public let entry: ArrivalEntry
    public let receipt: ArrivalPlacementReceipt
    public let read: @Sendable (Int64, Int) async throws -> Data
    public init(taskId: String, reference: Reference, entry: ArrivalEntry,
      receipt: ArrivalPlacementReceipt, read: @escaping @Sendable (Int64, Int) async throws -> Data) {
      self.taskId = taskId; self.reference = reference; self.entry = entry
      self.receipt = receipt; self.read = read
    }
  }

  /// The provider resolves only the requested task/reference under its existing scope. A missing
  /// receipt throws unavailable; it must not enumerate the account or consult a manual/Bin route.
  /// check includes the owner's current account, attachment, sync choice and grant. The owner
  /// acquires its real writer reservation when issuing/reopening Material; lease is revocation,
  /// not a replacement for that reservation. No lock here crosses an await.
  public struct Delivery: Sendable {
    public let lease: BackendArrivalW8Delete.Lease
    public let check: @Sendable () async throws -> Void
    public let reopen: @Sendable (String, Reference) async throws -> Material
    public init(lease: BackendArrivalW8Delete.Lease,
      check: @escaping @Sendable () async throws -> Void,
      reopen: @escaping @Sendable (String, Reference) async throws -> Material) {
      self.lease = lease; self.check = check; self.reopen = reopen
    }
  }

  /// G38. No new source, transfer pump, receive stage, subscription or task execution is created.
  /// The supplied content adapter is the account Engine's one G73 instance.
  public static func make(owner: BackendTaskStore, content: BackendArrivalOriginalContent,
    lifetime: CloudArrivalWriteLifetime) async throws -> BackendArrivalE2Tasks.Links {
    let delivery = try await resolveDelivery(owner: owner, lifetime: lifetime)
    return try await assemble(owner: owner,
      content: .init(retain: { try await content.retain(entry: $0, read: $1) },
        read: { try await content.read($0, offset: $1, maximumBytes: $2) }),
      delivery: delivery, lifetime: lifetime)
  }

  static func resolveDelivery(owner: BackendTaskStore,
    lifetime: CloudArrivalWriteLifetime) async throws -> Delivery {
    try lifetime.check()
    let delivery = try await owner.arrivalLinkDelivery()
    guard delivery.lease.account === lifetime else { throw CloudFailure.unsafeConfiguration }
    try delivery.lease.check()
    try await delivery.check()
    try delivery.lease.check()
    return delivery
  }

  // Injection is internal for owner-bound fixtures. Production always uses G37 and G05 above.
  struct Owner: Sendable {
    let capture: @Sendable () async throws -> (@Sendable (CloudOperation) throws -> BackendArrivalRecords.TaskLinks)
    let readback: @Sendable (String) async throws -> BackendArrivalRecords.TaskLinks
  }
  struct Content: Sendable {
    let retain: @Sendable (ArrivalEntry, @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original
    let read: @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data
  }

  static func assemble(owner: BackendTaskStore, content: Content, delivery: Delivery,
    lifetime: CloudArrivalWriteLifetime) async throws -> BackendArrivalE2Tasks.Links {
    try await assemble(owner: .init(capture: { try await owner.arrivalLinkCapture() },
      readback: { try await owner.arrivalReadLinks(taskId: $0) }), content: content,
      delivery: delivery, lifetime: lifetime)
  }

  static func assemble(owner: Owner, content: Content, delivery: Delivery,
    lifetime: CloudArrivalWriteLifetime) async throws -> BackendArrivalE2Tasks.Links {
    guard delivery.lease.account === lifetime else { throw CloudFailure.unsafeConfiguration }
    let verifier = Verifier(owner: owner, content: content, delivery: delivery)
    try await verifier.check()
    let capture = try await owner.capture()
    try await verifier.check()
    return BackendArrivalE2Tasks.Links(check: { try await verifier.check() }, capture: { operation in
      try delivery.lease.check()
      guard operation.domain == "tasks", operation.kind != .archive,
        CloudSyncBytes.hash(try CloudWire.canonical(operation.payload)) == operation.payloadHash else {
        throw CloudFailure.invalidRequest
      }
      // Only G37 interprets the original revision. Never reassemble it from a visible task row.
      let links = try capture(operation)
      try BackendArrivalE2Tasks.validate(links)
      try delivery.lease.check()
      return links
    }, ready: { entity, links in
      _ = try await verifier.materials(entity, links)
      return true
    }, readback: { entity in
      try await verifier.check()
      try CloudArrivalWire.recordId(entity)
      let links = try await owner.readback(entity)
      _ = try await verifier.materials(entity, links)
      return links
    }).withDeliveryVerification { entity, expected in
      let first = try await verifier.materials(entity, expected)
      let actual = try await owner.readback(entity)
      guard try BackendArrivalE2Tasks.equal(actual, expected) else { return false }
      let second = try await verifier.materials(entity, actual)
      // Equal row links can still point at a replaced or incorrectly resolved file revision.
      guard first == second else { throw ArrivalReceiveFailure.ownerVerification }
      let reopened = try await owner.readback(entity)
      try await verifier.check()
      return try BackendArrivalE2Tasks.equal(reopened, expected)
    }
  }

  private struct VerifiedMaterial: Equatable, Sendable {
    let reference: Reference
    let entry: ArrivalEntry
    let original: ArrivalPinnedRangeStage.Original
    let receipt: ArrivalPlacementReceipt
  }

  private struct Verifier: Sendable {
    let owner: Owner
    let content: Content
    let delivery: Delivery

    func check() async throws {
      try BackendArrivalE2Tasks.additionalCheck?()
      try delivery.lease.check()
      try await delivery.check()
      try delivery.lease.check()
      try BackendArrivalE2Tasks.additionalCheck?()
    }

    func materials(_ entity: String, _ links: BackendArrivalRecords.TaskLinks) async throws -> [VerifiedMaterial] {
      try await check()
      try CloudArrivalWire.recordId(entity)
      try BackendArrivalE2Tasks.validate(links)
      let references = links.attachments.map { Reference(kind: .attachment, id: $0) }
        + links.runHistory.map { Reference(kind: .runHistory, id: $0) }
      var result: [VerifiedMaterial] = []
      for reference in references {
        try await check()
        let material = try await delivery.reopen(entity, reference)
        try await check()
        try material.entry.validate()
        guard material.taskId == entity, material.reference == reference,
          material.entry.recordId == reference.id, material.entry.removed == nil,
          material.receipt.recordId == material.entry.recordId,
          material.receipt.versionId == material.entry.versionId,
          material.receipt.rawSha256 == material.entry.rawSha256,
          material.receipt.normalizedSha256 == material.entry.normalizedSha256 else {
          throw ArrivalReceiveFailure.ownerVerification
        }
        try delivery.lease.withMutation { try delivery.lease.require([material.entry]) }
        let original = try await content.retain(material.entry, { offset, maximum in
          try await check()
          let bytes = try await material.read(offset, maximum)
          try await check()
          return bytes
        })
        try await check()
        guard original.rawBytes == material.entry.rawBytes.value,
          original.rawSha256 == material.entry.rawSha256,
          original.storageClass == material.entry.storageClass, original.keyEpoch == material.entry.keyEpoch,
          !original.sourceId.isEmpty, !original.originalId.isEmpty else {
          throw ArrivalReceiveFailure.ownerVerification
        }
        try await verifyBytes(original)
        try delivery.lease.withMutation { try delivery.lease.require([material.entry]) }
        result.append(.init(reference: reference, entry: material.entry, original: original, receipt: material.receipt))
      }
      try await check()
      // This is read-side evidence only. G37/G43 still hold the true task writer's lease for
      // fields plus links and revalidate the same originals at the final synchronous commit.
      try delivery.lease.withMutation { try delivery.lease.require(result.map(\.entry)) }
      return result
    }

    func verifyBytes(_ original: ArrivalPinnedRangeStage.Original) async throws {
      var hash = SHA256(), offset: Int64 = 0
      // A working-buffer bound, never a logical-file limit. G05 owns durable encrypted custody.
      while offset < original.rawBytes {
        let maximum = Int(min(Int64(64 * 1024), original.rawBytes - offset))
        try await check()
        let bytes = try await content.read(original, offset, maximum)
        try await check()
        guard !bytes.isEmpty, bytes.count <= maximum else { throw CloudFailure.checksumMismatch }
        hash.update(data: bytes)
        offset += Int64(bytes.count)
      }
      // Probe EOF as well: accepting a prefix of a grown file would prove the wrong original.
      let tail = try await content.read(original, offset, 1)
      try await check()
      guard tail.isEmpty, hash.finalize().map({ String(format: "%02x", $0) }).joined() == original.rawSha256 else {
        throw CloudFailure.checksumMismatch
      }
    }
  }
}


extension BackendTaskStore: BackendArrivalTaskLinkDeliveryProviding {
  /// This is the retained store's account and attachment, not the resolver's generation token.
  public func arrivalLinkDelivery() async throws -> BackendArrivalTaskLinks.Delivery {
    guard let account = arrivalLifetime, let attachment = arrivalAttachment else { throw CloudFailure.unavailable }
    try arrivalCheck()
    return .init(lease: .init(account: account, attachment: attachment),
      check: { try await self.arrivalCheckDelivery(account: account, attachment: attachment) },
      reopen: { try await self.arrivalReopenLink(taskId: $0, reference: $1, account: account, attachment: attachment) })
  }

  private func arrivalCheckDelivery(account: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime) throws {
    guard arrivalLifetime === account, arrivalAttachment === attachment else { throw CancellationError() }
    try arrivalCheck()
  }

  private func arrivalCheckDeliveryHoldingLedger(account: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime) throws {
    guard arrivalLifetime === account, arrivalAttachment === attachment else { throw CancellationError() }
    try arrivalCheckHoldingLedger()
  }

  public func arrivalLinkAttachment(account: CloudArrivalWriteLifetime) throws -> CloudArrivalWriteLifetime {
    try arrivalCheck()
    guard arrivalLifetime === account, let attachment = arrivalAttachment else { throw CloudFailure.unavailable }
    return attachment
  }

  private func arrivalReopenLink(taskId: String, reference: BackendArrivalTaskLinks.Reference,
    account expectedAccount: CloudArrivalWriteLifetime, attachment expectedAttachment: CloudArrivalWriteLifetime) async throws
    -> BackendArrivalTaskLinks.Material {
    try arrivalCheckDelivery(account: expectedAccount, attachment: expectedAttachment)
    guard let bound = arrivalAccount else { throw CloudFailure.unavailable }
    let subject = bound.subjectHash
    let delivery = try await arrivalLinkDelivery()
    if reference.kind == .runHistory {
      let entry = try recordDeletes.arrivalWithState(lease: delivery.lease) { state, _ -> ArrivalEntry in
        try arrivalCheckDeliveryHoldingLedger(account: expectedAccount, attachment: expectedAttachment)
        guard let saved = try recordDeletes.arrivalSavedUnlocked(BackendArrivalTaskLinks.runKey(subject, reference.id)) else { throw CloudFailure.unavailable }
        return try BackendArrivalTaskLinks.original(saved, state: state)
      }
      let record = try BackendArrivalHistory.record(entry)
      let id = BackendCloudKindsTasks.kind.id(of: taskId) ?? taskId
      guard record.category == .taskRun, record.recordId == reference.id,
        record.value.raw["task_id"].string == id else { throw CloudFailure.versionChanged }
      let authority = BackendArrivalW5Browser.Authority(lifetime: expectedAccount, attachment: expectedAttachment,
        current: { try await self.arrivalCheckDelivery(account: expectedAccount, attachment: expectedAttachment) })
      let history = BackendArrivalHistory(ports: .init(inventory: { throw CloudFailure.unavailable },
        authorize: { try await authority.check() }, disposition: { _ in .required }, isPublished: { _ in false },
        filesVerified: { record in
          for id in record.files {
            _ = try await self.arrivalReopenLink(taskId: taskId, reference: .init(kind: .attachment, id: id),
              account: expectedAccount, attachment: expectedAttachment)
          }
          return true
        }, mergeRetaining: { _ in throw CloudFailure.unavailable },
        verify: { try await self.arrivalHistoryVerify($0, authority: authority) }, removal: { _ in throw CloudFailure.unavailable }))
      guard try await history.verify(entry) else { throw ArrivalReceiveFailure.ownerVerification }
      try arrivalCheckDelivery(account: expectedAccount, attachment: expectedAttachment)
      let bytes = try CloudWire.canonical(entry.payload)
      return .init(taskId: taskId, reference: reference, entry: entry,
        receipt: BackendArrivalB9KeeperTransactions.receipt(entry), read: { offset, maximum in
          try await self.arrivalCheckDelivery(account: expectedAccount, attachment: expectedAttachment)
          return try BackendArrivalTaskLinks.range(bytes, offset: offset, maximum: maximum)
        })
    }
    let entry = try recordDeletes.arrivalWithState(lease: delivery.lease) { state, _ -> ArrivalEntry in
      try arrivalCheckDeliveryHoldingLedger(account: expectedAccount, attachment: expectedAttachment)
      guard let saved = try recordDeletes.arrivalSavedUnlocked(BackendArrivalTaskLinks.fileKey(subject, taskId, reference.id)) else {
        throw CloudFailure.unavailable
      }
      let entry = try BackendArrivalTaskLinks.original(saved, state: state)
      try delivery.lease.require([entry])
      guard try state.mark(at: "task:" + (BackendCloudKindsTasks.kind.id(of: taskId) ?? taskId)) == nil else {
        throw CloudFailure.versionChanged
      }
      return entry
    }
    let file = try BackendArrivalTaskLinks.file(entry)
    guard file.operation.entityId == taskId, entry.recordId == reference.id else { throw CloudFailure.versionChanged }
    try arrivalVerifyDeliveredFile(entry)
    return .init(taskId: taskId, reference: reference, entry: entry,
      receipt: BackendArrivalB9KeeperTransactions.receipt(entry), read: { offset, maximum in
        try await self.arrivalReadDeliveredFile(entry, offset: offset, maximum: maximum,
          account: expectedAccount, attachment: expectedAttachment)
      })
  }

  func arrivalVerifyDeliveredFile(_ entry: ArrivalEntry) throws {
    try arrivalCheck()
    try arrivalVerifyFileBytes(entry)
  }
  private func arrivalVerifyFileBytes(_ entry: ArrivalEntry) throws {
    let value = try BackendArrivalTaskLinks.file(entry)
    if value.linked {
      let bytes = try CloudWire.canonical(CloudValue(value.metadata))
      guard CloudSyncBytes.hash(bytes) == entry.rawSha256, bytes.count == entry.rawBytes.value else {
        throw CloudFailure.checksumMismatch
      }
    } else {
      let proof = try arrivalAttachmentProof(value.metadata)
      guard proof.hash == entry.rawSha256, proof.bytes == entry.rawBytes.value else { throw CloudFailure.checksumMismatch }
    }
  }
  func arrivalReadDeliveredFile(_ entry: ArrivalEntry, offset: Int64, maximum: Int,
    account: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime) throws -> Data {
    try arrivalCheckDelivery(account: account, attachment: attachment)
    try arrivalVerifyDeliveredFile(entry)
    let file = try BackendArrivalTaskLinks.file(entry)
    if file.linked { return try BackendArrivalTaskLinks.range(CloudWire.canonical(CloudValue(file.metadata)), offset: offset, maximum: maximum) }
    let descriptor = try arrivalOpenAttachment(file.metadata)
    defer { Darwin.close(descriptor) }
    guard offset >= 0, offset <= entry.rawBytes.value, maximum > 0 else { throw CloudFailure.invalidRequest }
    let size = Int(min(Int64(min(maximum, CloudArrivalBundle.readBufferBytes)), entry.rawBytes.value - offset))
    var bytes = Data(count: size)
    var count = 0
    while count < size {
      let read = bytes.withUnsafeMutableBytes { Darwin.pread(descriptor, $0.baseAddress!.advanced(by: count), size - count, off_t(offset + Int64(count))) }
      if read == -1, errno == EINTR { continue }
      guard read > 0 else { throw CloudFailure.unavailable }
      count += read
    }
    let after = try arrivalAttachmentProof(file.metadata, descriptor: descriptor)
    guard after.hash == entry.rawSha256, after.bytes == entry.rawBytes.value else { throw CloudFailure.versionChanged }
    return bytes
  }
}

extension BackendArrivalTaskLinks {
  static let filePayload = "td-arrival-task-file-1"
  static func runKey(_ subject: String, _ id: String) -> String { "task-link-run:" + subject + ":" + id }
  static func fileKey(_ subject: String, _ task: String, _ id: String) -> String { "task-link-file:" + subject + ":" + task + ":" + id }
  static func pointer(_ entry: ArrivalEntry) -> NativeRPCValue {
    .object([.init("kind", .string(entry.kind)), .init("projectId", entry.projectId.map(NativeRPCValue.string) ?? .null),
      .init("recordId", .string(entry.recordId)), .init("versionId", .string(entry.versionId))])
  }
  static func original(_ pointer: NativeRPCValue, state: CloudDeleteState) throws -> ArrivalEntry {
    guard let kind = pointer["kind"].string, let record = pointer["recordId"].string, let version = pointer["versionId"].string,
      pointer["projectId"].isNullish || pointer["projectId"].string != nil,
      let entry = try state.arrivalOriginal(kind: kind, projectId: pointer["projectId"].string, recordId: record, versionId: version) else {
      throw CloudFailure.unavailable
    }
    return entry
  }
  static func range(_ bytes: Data, offset: Int64, maximum: Int) throws -> Data {
    guard offset >= 0, offset <= bytes.count, maximum > 0 else { throw CloudFailure.invalidRequest }
    return bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + min(maximum, CloudArrivalBundle.readBufferBytes)))
  }
  struct FileOriginal: Sendable {
    let operation: CloudOperation
    let metadata: NativeRPCValue
    let linked: Bool
  }
  static func entry(operation: CloudOperation, metadata: NativeRPCValue, epoch: Int) throws -> ArrivalEntry {
    let links = try BackendTaskArrivalLinks.original(operation)
    guard let id = metadata["id"].string, links.attachments.contains(id) else { throw CloudFailure.invalidRequest }
    let detail = try CloudBrainMergeVersion(payload: operation.payload.raw).fields["detail"] ?? .null
    guard let held = detail["attachments"].elements?.first(where: { $0["id"].string == id }),
      try CloudWire.canonical(CloudValue(held)) == CloudWire.canonical(CloudValue(metadata)),
      let proof = detail[BackendTaskArrivalLinks.cutKey]["files"].elements?.first(where: { $0["id"].string == id }) else { throw CloudFailure.unavailable }
    let linked = proof["linked"].bool == true
    let bytes: Int64, digest: String
    if linked {
      guard !["upload", "document"].contains(metadata["kind"].string ?? "") else { throw CloudFailure.invalidRequest }
      let raw = try CloudWire.canonical(CloudValue(metadata)); bytes = Int64(raw.count); digest = CloudSyncBytes.hash(raw)
    } else {
      guard ["upload", "document"].contains(metadata["kind"].string ?? ""),
        let length = proof["bytes"].string, let size = Int64(length), size >= 0,
        let hash = proof["sha256"].string else { throw CloudFailure.unavailable }
      bytes = size; digest = hash
      _ = try relative(metadata)
    }
    let raw = try CloudWire.decode(CloudValue.self, from: CloudWire.canonical(operation))
    return try ArrivalEntry(kind: "tasks", recordId: id, projectId: operation.projectId, rootId: operation.rootId,
      versionId: operation.revision, parents: operation.parents, originDeviceId: operation.originDevice,
      modifiedAt: operation.createdAt, storageClass: .brain, keyEpoch: epoch, platforms: [.macos],
      payloadType: filePayload, payload: CloudValue(.object([.init("taskId", .string(operation.entityId)),
        .init("file", metadata), .init("linked", .bool(linked)), .init("legacyOperation", raw.raw)])),
      rawBytes: try .init(bytes), rawSha256: digest, slices: [])
  }
  static func file(_ entry: ArrivalEntry) throws -> FileOriginal {
    try entry.validate()
    guard entry.kind == "tasks", entry.payloadType == filePayload, entry.removed == nil else { throw CloudFailure.invalidRequest }
    let operation = try CloudWire.decode(CloudOperation.self,
      from: CloudWire.canonical(CloudValue(entry.payload.raw["legacyOperation"])))
    let metadata = entry.payload.raw["file"]
    let expected = try Self.entry(operation: operation, metadata: metadata, epoch: entry.keyEpoch)
    let wire = try CloudWire.decode(CloudValue.self, from: CloudWire.canonical(entry))
    let original = try CloudWire.decode(CloudValue.self, from: CloudWire.canonical(expected))
    guard try CloudWire.canonical(CloudValue(wire.raw.setting("slices", .array([])))) == CloudWire.canonical(original) else {
      throw CloudFailure.versionChanged
    }
    return .init(operation: operation, metadata: metadata, linked: entry.payload.raw["linked"].bool == true)
  }
  static func relative(_ metadata: NativeRPCValue) throws -> [String] {
    guard let path = metadata["file"].string, !path.hasPrefix("/"), !path.contains("\0") else { throw ArrivalReceiveFailure.unsafePath }
    let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 2, UUID(uuidString: parts[0]) != nil else { throw ArrivalReceiveFailure.unsafePath }
    let id: String
    if metadata["kind"].string == "document" {
      let document = (metadata["documentId"].string ?? "").split(separator: "/").map(String.init)
      guard document.count == 2, document[0] == "local:" + parts[0] else { throw ArrivalReceiveFailure.unsafePath }
      id = document[1]
    } else { id = metadata["id"].string ?? "" }
    guard UUID(uuidString: id) != nil, parts[1].hasPrefix(id + "-"), !parts[1].contains("\0") else { throw ArrivalReceiveFailure.unsafePath }
    return parts
  }
}


extension BackendTaskStore {
  private func arrivalTaskFileRoot() throws -> Int32 {
    try persistence.writable()
    guard persistence.ownership == .exclusive else { throw CloudFailure.unavailable }
    try BackendArrivalProjects.Disk.local.verifyRoot(persistence.directory)
    let root = Darwin.open(persistence.directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard root >= 0 else { throw CloudFailure.unavailable }
    return root
  }
  private func arrivalTemporary(_ entry: ArrivalEntry) throws -> String {
    ".arrival-task-" + CloudSyncBytes.hash(try CloudWire.canonical(entry))
  }
  func arrivalWriteTaskFile(_ entry: ArrivalEntry, offset: Int64, bytes: Data) throws {
    try arrivalCheck()
    _ = try BackendArrivalTaskLinks.file(entry)
    guard offset >= 0, offset <= entry.rawBytes.value, Int64(bytes.count) <= entry.rawBytes.value - offset else {
      throw CloudFailure.invalidRequest
    }
    let root = try arrivalTaskFileRoot(); defer { Darwin.close(root) }
    let descriptor = openat(root, try arrivalTemporary(entry), O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw ArrivalReceiveFailure.diskIO }
    defer { Darwin.close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
      throw ArrivalReceiveFailure.unsafePath
    }
    var count = 0
    while count < bytes.count {
      let written = bytes.withUnsafeBytes { Darwin.pwrite(descriptor, $0.baseAddress!.advanced(by: count), bytes.count - count, off_t(offset + Int64(count))) }
      if written == -1, errno == EINTR { continue }
      guard written > 0 else { throw ArrivalReceiveFailure.diskIO }
      count += written
    }
    guard fsync(descriptor) == 0 else { throw ArrivalReceiveFailure.diskIO }
  }
  func arrivalCommitTaskFile(_ entry: ArrivalEntry, publication: CloudArrivalWriteLifetime) async throws -> ArrivalPlacementReceipt {
    try arrivalCheck()
    let delivery = try await arrivalLinkDelivery()
    let file = try BackendArrivalTaskLinks.file(entry)
    guard let account = arrivalAccount else { throw CloudFailure.unavailable }
    return try recordDeletes.arrivalWithState(lease: delivery.lease) { state, _ in
      try publication.withMutation {
      try arrivalCheckHoldingLedger()
      try delivery.lease.require([entry])
      guard try state.mark(at: file.operation.entityId) == nil else { throw CloudFailure.unavailable }
      if !file.linked {
        let parts = try BackendArrivalTaskLinks.relative(file.metadata)
        let root = try arrivalTaskFileRoot(); defer { Darwin.close(root) }
        let temporary = try arrivalTemporary(entry)
        let descriptor = openat(root, temporary, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw ArrivalReceiveFailure.diskIO }
        defer { Darwin.close(descriptor) }
        let proof = try arrivalAttachmentProof(file.metadata, descriptor: descriptor)
        guard proof.hash == entry.rawSha256, proof.bytes == entry.rawBytes.value else { throw CloudFailure.checksumMismatch }
        if mkdirat(root, parts[0], 0o700) != 0, errno != EEXIST { throw ArrivalReceiveFailure.diskIO }
        let parent = openat(root, parts[0], O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw ArrivalReceiveFailure.unsafePath }
        defer { Darwin.close(parent) }
        // Arrival never replaces a private file with unknown bytes. Uploads share this no-clobber publication rule.
        if linkat(root, temporary, parent, parts[1], 0) != 0, errno != EEXIST { throw ArrivalReceiveFailure.diskIO }
        guard fsync(parent) == 0, fsync(root) == 0 else { throw ArrivalReceiveFailure.diskIO }
        try arrivalVerifyFileBytes(entry)
        guard unlinkat(root, temporary, 0) == 0 else { throw ArrivalReceiveFailure.diskIO }
        guard fsync(root) == 0 else { throw ArrivalReceiveFailure.diskIO }
      } else { try arrivalVerifyFileBytes(entry) }
      try arrivalCheckHoldingLedger()
      try state.arrivalRemember(entry)
      let pointer = BackendArrivalTaskLinks.pointer(entry)
      try recordDeletes.arrivalSaveUnlocked(BackendArrivalTaskLinks.fileKey(account.subjectHash, file.operation.entityId, entry.recordId), pointer, restoring: false)
      guard try recordDeletes.arrivalSavedUnlocked(BackendArrivalTaskLinks.fileKey(account.subjectHash, file.operation.entityId, entry.recordId)) == pointer else {
        throw ArrivalReceiveFailure.ownerVerification
      }
      return BackendArrivalB9KeeperTransactions.receipt(entry)
      }
    }
  }
}

extension BackendArrivalTaskLinks {
  /// The engine retains this adapter beside its row source. All bytes use its one range stage,
  /// content keeper and transfer pump; the task actor remains the private-file and receipt writer.
  public actor Files: ArrivalSourcePort, ArrivalPlacementPort {
    private let store: BackendTaskStore
    private let content: BackendArrivalOriginalContent
    private let stage: ArrivalPinnedRangeStage
    private let subject: String
    private let epoch: Int
    private var check: @Sendable () async throws -> Void
    private var originals: @Sendable () async throws -> [CloudOperation]
    private var active = CloudArrivalWriteLifetime()
    private var ownerAttachment: CloudArrivalWriteLifetime?
    private var catalogOrder: UInt64 = 0
    private var accepted: [String: (generation: ArrivalCounter, order: UInt64, entries: [ArrivalEntry])] = [:]
    private var publication = CloudArrivalWriteLifetime()
    private var stages: [String: (ArrivalEntry, String)] = [:]
    public init(store: BackendTaskStore, content: BackendArrivalOriginalContent, stage: ArrivalPinnedRangeStage,
      subject: String, epoch: Int, attachment: CloudArrivalWriteLifetime? = nil,
      check: @escaping @Sendable () async throws -> Void,
      originals: @escaping @Sendable () async throws -> [CloudOperation]) {
      self.store = store; self.content = content; self.stage = stage; self.subject = subject; self.epoch = epoch
      self.check = check; self.originals = originals; self.ownerAttachment = attachment
    }
    private func current() async throws {
      let generation = active
      try generation.check(); try await check(); try generation.check()
      let delivery = try await store.arrivalLinkDelivery()
      try await delivery.check(); try generation.check()
    }
    public func rebind(attachment: CloudArrivalWriteLifetime, check: @escaping @Sendable () async throws -> Void,
      originals: @escaping @Sendable () async throws -> [CloudOperation]) throws {
      try attachment.check()
      suspend()
      active = CloudArrivalWriteLifetime(); publication = CloudArrivalWriteLifetime()
      self.check = check; self.originals = originals; self.ownerAttachment = attachment
    }
    public func suspend(attachment: CloudArrivalWriteLifetime) {
      guard ownerAttachment === attachment else { return }
      suspend()
    }
    public func suspend() {
      active.invalidate(); publication.invalidate(); stages.removeAll(); accepted.removeAll()
    }
    public nonisolated func attachment() -> BackendArrivalComposition.Attachment {
      .init(id: "task-link-files", sourceKinds: ["tasks"], payloadTypes: [filePayload], source: self, placement: self,
        disposition: { entry in
          guard entry.payloadType == filePayload else { return nil }
          try await self.current()
          return try await self.store.arrivalTaskFileDisposition(entry)
        }, catalog: { index, _ in try await self.catalog(index) }, stop: { await self.stop() })
        .withArrivalEvidence { try await self.evidence() }
    }
    private func evidence() async throws -> [BackendArrivalDelegatedEvidence.Fact] {
      let cut = try await snapshot(projectId: nil, kind: "tasks")
      guard cut.scanComplete else { throw CloudFailure.unavailable }
      var entries: [ArrivalEntry] = []
      for try await entry in cut.entries { entries.append(entry) }
      let partitions = Dictionary(grouping: entries, by: { $0.projectId ?? "" })
      return try (partitions.isEmpty ? [""] : partitions.keys.sorted()).map { project in
        let proof = try ArrivalWholeSetProof.records(partitions[project] ?? [])
        return .init(sourceId: "task-link-files", kind: "tasks", projectId: project.isEmpty ? nil : project,
          coverage: .complete(items: proof.count, bytes: proof.bytes, root: proof.root))
      }
    }
    private func catalog(_ index: ArrivalVerifiedIndex) async throws {
      try await current()
      guard index.isForAccount(subject), index.scanComplete else { throw ArrivalReceiveFailure.invalidIndex }
      let key = index.projectId ?? "", entries = index.entries.filter { $0.payloadType == filePayload }
      if let prior = accepted[key] {
        guard index.generation >= prior.generation,
          index.generation != prior.generation || prior.entries == entries else { throw CloudFailure.versionChanged }
      }
      publication.invalidate(); publication = CloudArrivalWriteLifetime()
      catalogOrder += 1
      accepted[key] = (index.generation, catalogOrder, entries)
    }
    public func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
      try await current()
      guard kind == "tasks" else { throw CloudFailure.invalidRequest }
      var values: [String: ArrivalEntry] = [:]
      for operation in try await originals() where projectId == nil || operation.projectId == projectId {
        let links = try BackendTaskArrivalLinks.original(operation)
        let detail = try CloudBrainMergeVersion(payload: operation.payload.raw).fields["detail"] ?? .null
        for id in links.attachments {
          guard let metadata = detail["attachments"].elements?.first(where: { $0["id"].string == id }) else { throw CloudFailure.unavailable }
          let entry = try BackendArrivalTaskLinks.entry(operation: operation, metadata: metadata, epoch: epoch)
          if try await store.arrivalTaskFileDisposition(entry) == .required {
            let original = try await content.retain(entry: entry, read: { offset, maximum in
              if entry.payload.raw["linked"].bool == true {
                return try range(CloudWire.canonical(CloudValue(metadata)), offset: offset, maximum: maximum)
              }
              return try await self.store.arrivalReadAttachment(operation: operation, attachmentId: id, offset: offset, maximumBytes: maximum)
            })
            guard original.rawSha256 == entry.rawSha256 else { throw CloudFailure.checksumMismatch }
          }
          // A merged task may retain another task's file. Keep each authenticated task/reference edge.
          let key = operation.entityId + "\n" + id
          if let prior = values[key] {
            guard prior.rawSha256 == entry.rawSha256, prior.rawBytes == entry.rawBytes else { throw CloudFailure.versionChanged }
            if (prior.modifiedAt, prior.versionId) > (entry.modifiedAt, entry.versionId) { continue }
          }
          values[key] = entry
        }
      }
      try await current()
      let cursor = Cursor(values.values.sorted { ($0.recordId, $0.versionId) < ($1.recordId, $1.versionId) })
      return .init(scanComplete: true, entries: AsyncThrowingStream(unfolding: {
        try await self.current(); return await cursor.next()
      }))
    }
    public func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data {
      try await current()
      let file = try BackendArrivalTaskLinks.file(entry)
      guard try await store.arrivalTaskFileDisposition(entry) == .required else { throw CloudFailure.unavailable }
      let capture = try await store.arrivalLinkCapture()
      _ = try capture(file.operation)
      let bytes = try await content.read(Self.descriptor(entry), offset: offset.value, maximumBytes: maximumBytes)
      try await current()
      guard try await store.arrivalTaskFileDisposition(entry) == .required else { throw CloudFailure.unavailable }
      return bytes
    }
    private func requireAccepted(_ entry: ArrivalEntry) async throws {
      try await current()
      _ = try BackendArrivalTaskLinks.file(entry)
      let pages = accepted.filter { $0.key.isEmpty || $0.key == entry.projectId }
      guard pages.values.max(by: { $0.order < $1.order })?.entries.contains(entry) == true,
        try await store.arrivalTaskFileDisposition(entry) == .required else { throw CloudFailure.unavailable }
    }
    public func stage(entry: ArrivalEntry) async throws {
      try await requireAccepted(entry)
      let original = Self.descriptor(entry)
      let id = try await stage.begin(original)
      try await requireAccepted(entry)
      stages[entry.recordId + ":" + entry.versionId] = (entry, id)
    }
    public func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws {
      try await requireAccepted(entry)
      guard let held = stages[entry.recordId + ":" + entry.versionId], held.0 == entry else { throw CloudFailure.unavailable }
      try await stage.accept(stageId: held.1, offset: offset.value, bytes: bytes)
      try await requireAccepted(entry)
    }
    public func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
      try await requireAccepted(entry)
      let admitted = publication
      guard let held = stages[entry.recordId + ":" + entry.versionId], held.0 == entry,
        try await stage.finish(stageId: held.1) == Self.descriptor(entry) else { throw CloudFailure.unavailable }
      _ = try await content.retain(entry: entry, read: { try await self.stage.read(stageId: held.1, offset: $0, maximumBytes: $1) })
      if entry.payload.raw["linked"].bool != true {
        try await store.arrivalWriteTaskFile(entry, offset: 0, bytes: Data())
        var offset: Int64 = 0
        while offset < entry.rawBytes.value {
          try await requireAccepted(entry)
          let bytes = try await stage.read(stageId: held.1, offset: offset, maximumBytes: CloudArrivalBundle.readBufferBytes)
          guard !bytes.isEmpty else { throw CloudFailure.checksumMismatch }
          try await store.arrivalWriteTaskFile(entry, offset: offset, bytes: bytes)
          offset += Int64(bytes.count)
        }
      }
      try await requireAccepted(entry)
      let receipt = try await store.arrivalCommitTaskFile(entry, publication: admitted)
      try await requireAccepted(entry)
      return receipt
    }
    public func abandon(entry: ArrivalEntry) async throws {
      // Custody is shared with G05. A failed task placement cannot abandon another owner's immutable pin.
      stages[entry.recordId + ":" + entry.versionId] = nil
    }
    private func stop() { suspend() }
    private static func descriptor(_ entry: ArrivalEntry) -> ArrivalPinnedRangeStage.Original {
      .init(sourceId: entry.recordId, originalId: entry.versionId, rawBytes: entry.rawBytes.value,
        rawSha256: entry.rawSha256, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
    }
    private actor Cursor {
      let entries: [ArrivalEntry]
      var offset = 0
      init(_ entries: [ArrivalEntry]) { self.entries = entries }
      func next() -> ArrivalEntry? { guard offset < entries.count else { return nil }; defer { offset += 1 }; return entries[offset] }
    }
  }
}

extension BackendTaskStore {
  func arrivalTaskFileDisposition(_ entry: ArrivalEntry) async throws -> ArrivalLocalDisposition {
    try arrivalCheck()
    let file = try BackendArrivalTaskLinks.file(entry)
    let delivery = try await arrivalLinkDelivery()
    return try recordDeletes.arrivalWithState(lease: delivery.lease) { state, _ in
      BackendArrivalRecords.localDisposition(try state.mark(at: file.operation.entityId), syncEnabled: true)
    }
  }
}
