import CryptoKit
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite(.serialized)
final class ArrivalE1CatalogueTests: Sendable {
  private static let subject = "33333333-3333-4333-8333-333333333333"
  private static let device = "22222222-2222-4222-8222-222222222222"
  private static let root = Data(repeating: 7, count: 32)
  private static let slice = Int64(CloudArrivalBundle.maximumFileSliceBytes)
  private func entry(_ id: String = "item", kind: String = "memory", project: String? = nil,
    storage: CloudStorageClass = .brain, length: Int64? = nil, hash: String? = nil) throws -> ArrivalEntry {
    let payload = CloudValue(.object([.init("value", .string(id))]))
    let data = try CloudArrivalWire.encode(payload)
    return .init(kind: kind, recordId: id, projectId: project, rootId: nil, versionId: UUID().uuidString.lowercased(),
      parents: [], originDeviceId: Self.device, modifiedAt: 1, storageClass: storage, keyEpoch: 1,
      platforms: [.macos], payloadType: length == nil ? "record" : "file", payload: payload,
      rawBytes: try .init(length ?? Int64(data.count)), rawSha256: hash ?? CloudSecretsCrypto.hash(data), slices: [])
  }
  private func repeatedHash(length: Int64) -> String {
    var remaining = length, digest = SHA256()
    while remaining > 0 {
      let count = Int(min(remaining, Int64(CloudArrivalBundle.readBufferBytes)))
      digest.update(data: Data(repeating: 97, count: count)); remaining -= Int64(count)
    }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
  }
  private func largeEntry(hash: String? = nil) throws -> ArrivalEntry {
    let length = Self.slice * 2 + 17
    return try entry("large", kind: "project-folders", length: length, hash: hash ?? repeatedHash(length: length))
  }

  private actor FileIO {
    var cached: BackendArrivalBatcher.Packed?
    var staged: [String: ArrivalSealedBundle] = [:]
    var committed = Set<String>()
    var reads: [Int64] = []
    var saves: [BackendArrivalBatcher.Packed] = []
    var sends = 0, resumes = 0
    var failSendAt: Int?, failReadAt: Int64?
    var failSave = false, current = true
    func read(_ entry: ArrivalEntry, offset: ArrivalCounter, maximum: Int) throws -> Data {
      reads.append(offset.value)
      if let failReadAt, offset.value >= failReadAt { self.failReadAt = nil; throw ArrivalFailure.unavailable }
      return Data(repeating: 97, count: min(maximum, Int(entry.rawBytes.value - offset.value)))
    }
    func stage(_ bundle: ArrivalSealedBundle) { staged[bundle.descriptor.bundleId] = bundle }
    func save(_ value: BackendArrivalBatcher.Packed) throws {
      if failSave { failSave = false; throw ArrivalFailure.unavailable }
      cached = value; saves.append(value)
    }
    func send(_ bundle: ArrivalSealedBundle) throws {
      sends += 1
      if sends == failSendAt { throw ArrivalFailure.unavailable }
      committed.insert(bundle.descriptor.bundleId)
    }
    func resume(_ id: String) throws {
      guard staged[id] != nil else { throw ArrivalFailure.unavailable }
      resumes += 1; committed.insert(id)
    }
    func failSend(_ number: Int) { failSendAt = number }
    func failRead(_ offset: Int64) { failReadAt = offset }
    func failSaving() { failSave = true }
    func replace(_ packed: BackendArrivalBatcher.Packed) { cached = packed }
    func revoke() { current = false }
    func clearReads() { reads.removeAll() }
    nonisolated func ports(_ key: P256.Signing.PrivateKey) -> BackendArrivalBatcher.Ports {
      .init(check: { guard await self.current else { throw CancellationError() } }, key: { _, _ in ArrivalE1CatalogueTests.root },
        sign: { CloudSecretsCrypto.encode(try key.signature(for: $0).rawRepresentation) },
        read: { try await self.read($0, offset: $1, maximum: $2) },
        send: { bundle, _ in try await self.send(bundle) }, stage: { bundle, _ in await self.stage(bundle) },
        resume: { try await self.resume($0) }, cached: { _ in await self.cached }, save: { _, value in try await self.save(value) })
    }
  }
  private func packer(_ io: FileIO, _ key: P256.Signing.PrivateKey) -> BackendArrivalBatcher {
    .init(subject: Self.subject, deviceId: Self.device, ports: io.ports(key))
  }

  @Test func interruptedSecondSliceResumesAtItsBoundaryWithoutReadingTheProvenPrefix() async throws {
    let io = FileIO(), key = P256.Signing.PrivateKey(), value = try largeEntry()
    await io.failRead(Self.slice + Int64(CloudArrivalBundle.readBufferBytes))
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await self.packer(io, key).pack([value], known: []) }
    let prefix = try #require(await io.cached)
    #expect(prefix.slices.count == 1 && prefix.e1Checkpoint?.offset.value == Self.slice)
    await io.clearReads()
    let result = try await packer(io, key).pack([value], known: [])
    #expect(await io.reads.first == Self.slice)
    #expect(result[0].slices.first == prefix.slices.first)
    #expect(result[0].slices.count == 3)
    #expect(await io.committed.count == 3)
  }
  @Test func lostSliceAcknowledgementKeepsItsExactCiphertextAndOnlyOneReference() async throws {
    let io = FileIO(), key = P256.Signing.PrivateKey(), value = try largeEntry()
    await io.failSend(2)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await self.packer(io, key).pack([value], known: []) }
    let prefix = try #require(await io.cached), held = await io.staged
    #expect(prefix.slices.count == 2)
    await io.clearReads()
    let result = try await packer(io, key).pack([value], known: [])
    #expect(await io.reads.first == Self.slice * 2)
    #expect(Array(result[0].slices.prefix(2)) == prefix.slices)
    for (id, bundle) in held { #expect(await io.staged[id]?.ciphertext == bundle.ciphertext) }
    #expect(Set(result[0].slices.map(\.bundleId)).count == 3)
    #expect(await io.committed.count == 3)
  }
  @Test func finalSliceLostAckResumesAllSealedReferencesWithNoSourceRead() async throws {
    let io = FileIO(), key = P256.Signing.PrivateKey(), value = try largeEntry()
    await io.failSend(3)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await self.packer(io, key).pack([value], known: []) }
    let cached = try #require(await io.cached)
    #expect(cached.e1Checkpoint == nil && cached.slices.count == 3)
    await io.clearReads()
    let result = try await packer(io, key).pack([value], known: [])
    #expect(await io.reads.isEmpty)
    #expect(result[0].slices == cached.slices)
    #expect(await io.committed.count == 3)
  }
  @Test func checkpointFailureSendsNothingAndDoesNotCountAnUnprovenSlice() async throws {
    let io = FileIO(), key = P256.Signing.PrivateKey(), value = try largeEntry()
    await io.failSaving()
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await self.packer(io, key).pack([value], known: []) }
    #expect(await io.sends == 0)
    #expect(await io.cached == nil)
    #expect(await io.committed.isEmpty)
  }
  @Test func aCorruptedEncryptedDigestCannotResumeOrRecountThePrefix() async throws {
    let io = FileIO(), key = P256.Signing.PrivateKey(), value = try largeEntry()
    await io.failSend(1)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await self.packer(io, key).pack([value], known: []) }
    let saved = try #require(await io.cached), checkpoint = try #require(saved.e1Checkpoint)
    var corrupt = checkpoint.sealedDigest; corrupt[0] ^= 1
    await io.replace(.init(epoch: saved.epoch, slices: saved.slices,
      e1Checkpoint: .init(format: checkpoint.format, offset: checkpoint.offset, sealedDigest: corrupt)))
    await io.clearReads()
    await #expect(throws: (any Error).self) { _ = try await self.packer(io, key).pack([value], known: []) }
    #expect(await io.reads.isEmpty)
    #expect(await io.resumes == 0)
  }
  @Test func resumedWholeFileDigestStillRefusesAChangedLogicalFile() async throws {
    let io = FileIO(), key = P256.Signing.PrivateKey(), value = try largeEntry(hash: String(repeating: "f", count: 64))
    await io.failSend(1)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await self.packer(io, key).pack([value], known: []) }
    await io.clearReads()
    await #expect(throws: ArrivalFailure.checksumMismatch) { _ = try await self.packer(io, key).pack([value], known: []) }
    #expect(await io.reads.first == Self.slice)
    #expect(await io.cached?.e1Checkpoint != nil)
    #expect(await io.cached?.slices.count == 2)
  }
  @Test func revokedAccountCannotReadResumeOrAdvanceItsSourceCheckpoint() async throws {
    let io = FileIO(), key = P256.Signing.PrivateKey(), value = try largeEntry()
    await io.failSend(1)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await self.packer(io, key).pack([value], known: []) }
    let saved = try #require(await io.cached)
    await io.clearReads(); await io.revoke()
    await #expect(throws: CancellationError.self) { _ = try await self.packer(io, key).pack([value], known: []) }
    #expect(await io.reads.isEmpty)
    #expect(await io.cached?.slices == saved.slices)
    #expect(await io.resumes == 0)
  }

  private actor InventoryIO {
    var kinds = BackendArrivalCatalogRuntime.contentKinds
    var projects: [String]? = []
    var entries: [String: [ArrivalEntry]] = [:]
    var calls: [ArrivalE1CatalogueInventory.Partition] = []
    var incomplete: String?, fail: String?, lateFailure: String?
    var changedRegistry = false, current = true
    var disposition = ArrivalLocalDisposition.required
    func snapshot(_ kind: String, _ project: String?) -> ArrivalSourceSnapshot {
      calls.append(.init(kind: kind, projectId: project))
      let values = (entries[kind] ?? []).filter { $0.projectId == project }
      let shouldFail = fail == kind, late = lateFailure == kind
      return .init(scanComplete: incomplete != kind, entries: AsyncThrowingStream { continuation in
        if !shouldFail { for entry in values { continuation.yield(entry) } }
        if shouldFail || late { continuation.finish(throwing: ArrivalFailure.unavailable) } else { continuation.finish() }
      })
    }
    func setProjects(_ value: [String]?) { projects = value }
    func omit(_ kind: String) { kinds.remove(kind) }
    func set(_ value: ArrivalEntry) { entries[value.kind, default: []].append(value) }
    func setIncomplete(_ kind: String) { incomplete = kind }
    func failKind(_ kind: String, late: Bool = false) { if late { lateFailure = kind } else { fail = kind } }
    func changeRegistry() { changedRegistry = true }
    func registry() -> [String]? { changedRegistry && !calls.isEmpty ? ["new-project"] : projects }
    func setDisposition(_ value: ArrivalLocalDisposition) { disposition = value }
    func revoke() { current = false }
    nonisolated func owner() -> ArrivalE1CatalogueInventory {
      .init(ports: .init(check: { guard await self.current else { throw CancellationError() } },
        kinds: { await self.kinds }, projects: { await self.registry() },
        snapshot: { await self.snapshot($0, $1) }, disposition: { _ in await self.disposition }))
    }
  }
  @Test func allTwentyOneKindsHaveExplicitZeroCoverageOnAnActuallyEmptyAccount() async throws {
    let io = InventoryIO(), inventory = io.owner()
    #expect(try await inventory.scan())
    let cut = try await inventory.captured()
    #expect(cut.coverage.count == 21)
    #expect(cut.inventory.kinds.count == 21)
    #expect(cut.inventory.complete && cut.inventory.kinds.allSatisfy { $0.items == .zero && $0.bytes == .zero })
  }
  @Test func everyRegisteredProjectAndAccountPartitionIsEnumerated() async throws {
    let io = InventoryIO(), inventory = io.owner()
    await io.setProjects(["project-a", "project-b"])
    await io.set(try entry("project-file", kind: "project-folders", project: "project-b"))
    #expect(try await inventory.scan())
    let cut = try await inventory.captured()
    #expect(cut.coverage.count == 63 && cut.entries.count == 1)
    #expect(cut.inventory.leaves?.count == 63)
    #expect(cut.projects == ["project-a", "project-b"])
    #expect(await io.calls.count == 63)
  }
  @Test func missingKindRegistrationCannotBecomeAnEmptyKind() async throws {
    let io = InventoryIO(), inventory = io.owner()
    await io.omit("keys")
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await inventory.scan() }
    #expect(await io.calls.isEmpty)
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await inventory.captured() }
  }
  @Test func unavailableProjectRegistryIsDifferentFromAProvenEmptyRegistry() async throws {
    let io = InventoryIO(), inventory = io.owner()
    await io.setProjects(nil)
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await inventory.scan() }
    #expect(await io.calls.isEmpty)
  }
  @Test func incompleteEnumerationCannotAuthorizeParentZero() async throws {
    let io = InventoryIO(), inventory = io.owner()
    await io.setIncomplete("chats")
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await inventory.scan() }
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await inventory.captured() }
  }
  @Test func lateStreamFailureCannotKeepAPreviousSuccessfulAbsenceProof() async throws {
    let io = InventoryIO(), inventory = io.owner()
    #expect(try await inventory.scan())
    await io.failKind("tasks", late: true)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await inventory.scan() }
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await inventory.captured() }
  }
  @Test func aRootRegistryChangeInvalidatesTheWholeCut() async throws {
    let io = InventoryIO(), inventory = io.owner()
    await io.changeRegistry()
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await inventory.scan() }
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await inventory.captured() }
  }
  @Test func bootstrapContainsCapturedKindsBeyondTheSingleTriggeringEvent() async throws {
    let io = InventoryIO(), inventory = io.owner()
    let memory = try entry("memory-item"), task = try entry("task-item", kind: "tasks")
    await io.set(memory); await io.set(task)
    #expect(try await inventory.scan())
    let result = try await inventory.bootstrap([memory], deviceId: Self.device, pack: { $0 })
    #expect(Set(result.map(\.kind)) == ["memory", "tasks"])
    #expect(result.count == 2 && result.contains(task))
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await inventory.captured() }
  }
  @Test func unavailableProtectedSourceNeverBecomesZeroOrDeleteAuthority() async throws {
    let io = InventoryIO(), inventory = io.owner()
    await io.set(try entry("ordinary"))
    await io.failKind("keys")
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await inventory.scan() }
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await inventory.bootstrap([], deviceId: Self.device, pack: { $0 }) }
    let known = try entry("kept-key", kind: "keys", storage: .secrets)
    #expect(try CloudArrivalAccountCatalog.union(known: [known], observed: [], intent: nil, deviceId: Self.device) == [known])
  }

  private actor RecoveryIO {
    let signer = P256.Signing.PrivateKey()
    var answers: [Int64: ArrivalIndexAnswer] = [:]
    var head: ArrivalIndexAnswer?
    var pages: [Int64: ArrivalChangesAnswer] = [:]
    var reads: [Int64?] = []
    var changeReads: [Int64] = []
    var current = true
    func sign(_ data: Data) throws -> String { CloudSecretsCrypto.encode(try signer.signature(for: data).rawRepresentation) }
    func pending(parent: Int64 = 0) throws -> BackendArrivalCatalogPublisher.Pending {
      let inventory = try CloudArrivalAccountCatalog.inventory([], expectedKinds: BackendArrivalCatalogRuntime.contentKinds, complete: true)
      let draft = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
        parentGeneration: try .init(parent), descriptorHash: String(repeating: "a", count: 64),
        indexBundleIds: [UUID().uuidString.lowercased()], inventory: inventory, signature: "", members: [])
      let signature = try sign(CloudArrivalWire.indexSignatureMessage(subject: ArrivalE1CatalogueTests.subject, request: draft))
      let request = ArrivalPublishIndexRequest(requestId: draft.requestId, scope: draft.scope, projectId: nil,
        parentGeneration: draft.parentGeneration, descriptorHash: draft.descriptorHash, indexBundleIds: draft.indexBundleIds,
        inventory: draft.inventory, signature: signature, members: draft.members)
      return .init(subject: ArrivalE1CatalogueTests.subject,
        observationHash: try CloudArrivalAccountCatalog.observationHash([]), request: request)
    }
    func install(_ pending: BackendArrivalCatalogPublisher.Pending, corruptSignature: Bool = false) throws {
      let request = pending.request, generation = try ArrivalCounter(request.parentGeneration.value + 1)
      let answer = ArrivalIndexAnswer(requestId: request.requestId, generation: generation,
        descriptorHash: request.descriptorHash, indexBundleIds: request.indexBundleIds, inventory: request.inventory,
        createdBy: ArrivalE1CatalogueTests.device,
        signature: corruptSignature ? CloudSecretsCrypto.encode(Data(repeating: 0, count: 64)) : request.signature,
        members: request.members, deleteIntent: request.deleteIntent,
        publisherSignPublicJwk: try CloudSecretsCrypto.publicJWK(signer.publicKey.x963Representation), committedAt: 1234)
      answers[generation.value] = answer; head = answer
      pages[0] = .init(requestId: UUID().uuidString.lowercased(), events: [
        .init(sequence: try .init(19), type: "index", id: request.requestId,
          descriptorHash: request.descriptorHash, generation: generation)
      ], next: try .init(19), head: try .init(19), more: false)
    }
    func read(_ generation: ArrivalCounter?) -> ArrivalIndexAnswer? {
      reads.append(generation?.value)
      if let generation { return answers[generation.value] }
      return head
    }
    func changes(_ cursor: ArrivalCounter) throws -> ArrivalChangesAnswer {
      changeReads.append(cursor.value)
      guard let page = pages[cursor.value] else { throw ArrivalFailure.unavailable }; return page
    }
    func expire(_ generation: Int64) { answers[generation] = nil }
    func paginate() throws {
      guard let final = pages[0] else { throw ArrivalFailure.unavailable }
      pages[0] = .init(requestId: UUID().uuidString.lowercased(), events: [], next: try .init(10), head: final.head, more: true)
      pages[10] = final
    }
    func removeEvent() throws {
      pages[0] = .init(requestId: UUID().uuidString.lowercased(), events: [], next: try .init(19), head: try .init(19), more: false)
    }
    nonisolated func ports() -> ArrivalE1PublicationRecovery.Ports {
      .init(check: { guard await self.current else { throw CancellationError() } },
        read: { await self.read($0) }, changes: { try await self.changes($0) })
    }
  }
  private func resolve(_ pending: BackendArrivalCatalogPublisher.Pending, _ io: RecoveryIO) async throws -> ArrivalE1PublicationResolution {
    try await ArrivalE1PublicationRecovery.resolve(pending, subject: Self.subject, deviceId: Self.device, ports: io.ports())
  }
  @Test func aNewSessionResolvesTheOriginalSignedCommitAndActualFeedSequence() async throws {
    let io = RecoveryIO(), pending = try await io.pending()
    try await io.install(pending)
    let resolution = try await resolve(pending, io)
    guard case .committed(let receipt) = resolution else { Issue.record("Expected the original committed publication"); return }
    #expect(receipt.requestId == pending.request.requestId && receipt.generation.value == 1)
    #expect(receipt.sequence.value == 19 && receipt.committedAt == 1234)
    #expect(await io.reads == [1])
  }
  @Test func anUncommittedRequestIsDistinguishedFromMissingHistoricalData() async throws {
    let io = RecoveryIO(), pending = try await io.pending()
    guard case .uncommitted = try await resolve(pending, io) else { Issue.record("Expected a proven unused parent"); return }
    #expect(await io.reads == [1, nil])
  }
  @Test func aDifferentAuthenticatedPublicationAtTheTargetProvesSupersession() async throws {
    let io = RecoveryIO(), pending = try await io.pending(), other = try await io.pending()
    try await io.install(other)
    guard case .superseded = try await resolve(pending, io) else { Issue.record("Expected a CAS supersession"); return }
    #expect(await io.changeReads.isEmpty)
  }
  @Test func expiredHistoryCannotBeReinterpretedAsAnUncommittedDelete() async throws {
    let io = RecoveryIO(), pending = try await io.pending(), later = try await io.pending(parent: 1)
    try await io.install(pending); try await io.install(later); await io.expire(1)
    await #expect(throws: ArrivalReceiveFailure.unknownIndex) { _ = try await self.resolve(pending, io) }
  }
  @Test func historicalPublisherSignatureIsRequiredBeforeResolvingAReceipt() async throws {
    let io = RecoveryIO(), pending = try await io.pending()
    try await io.install(pending, corruptSignature: true)
    await #expect(throws: (any Error).self) { _ = try await self.resolve(pending, io) }
    #expect(await io.changeReads.isEmpty)
  }
  @Test func receiptRecoveryFollowsFeedPagesWithoutInventingASequence() async throws {
    let io = RecoveryIO(), pending = try await io.pending()
    try await io.install(pending); try await io.paginate()
    guard case .committed(let receipt) = try await resolve(pending, io) else { Issue.record("Expected a paged receipt"); return }
    #expect(receipt.sequence.value == 19)
    #expect(await io.changeReads == [0, 10])
    try await io.removeEvent()
    await #expect(throws: ArrivalReceiveFailure.unknownIndex) { _ = try await self.resolve(pending, io) }
  }
  @Test func resigningUncommittedWorkPreservesEverySealedObjectAndItsInventory() async throws {
    let io = RecoveryIO(), pending = try await io.pending()
    let request = try await ArrivalE1PublicationRecovery.resign(pending.request, subject: Self.subject, sign: { try await io.sign($0) })
    #expect(request.requestId != pending.request.requestId)
    #expect(request.indexBundleIds == pending.request.indexBundleIds && request.descriptorHash == pending.request.descriptorHash)
    #expect(request.members == pending.request.members && request.inventory == pending.request.inventory)
    #expect(request.parentGeneration == pending.request.parentGeneration && request.deleteIntent == pending.request.deleteIntent)
    #expect(request.signature != pending.request.signature)
  }

  private actor PublicationIO {
    var pending: BackendArrivalCatalogPublisher.Pending?
    var requests: [ArrivalPublishIndexRequest] = []
    var saves = 0, clears = 0, seals = 0
    var interrupt = true
    var sealedEntries: [ArrivalEntry] = []
    func acceptAll() { interrupt = false }
    func save(_ value: BackendArrivalCatalogPublisher.Pending) { pending = value; saves += 1 }
    func clear(_ id: String) throws {
      guard pending?.request.requestId == id else { throw ArrivalFailure.identityMismatch }
      pending = nil; clears += 1
    }
    func seal(_ entries: [ArrivalEntry] = []) -> BackendArrivalCatalogPublisher.Sealed {
      seals += 1; sealedEntries = entries
      return .init(descriptorHash: String(repeating: "a", count: 64), indexBundleIds: [UUID().uuidString.lowercased()], members: [])
    }
    func post(_ request: ArrivalPublishIndexRequest) throws -> ArrivalIndexPublished {
      requests.append(request)
      if interrupt && requests.count == 1 { throw ArrivalFailure.unavailable }
      if interrupt && requests.count == 2 {
        throw ArrivalFailure.remote(status: 404, detail: .init(code: "not_found", retryable: false, requestId: request.requestId))
      }
      guard pending?.request == request else { throw ArrivalFailure.invalidWire }
      return .init(requestId: request.requestId, generation: try .init(request.parentGeneration.value + 1),
        parentGeneration: request.parentGeneration, descriptorHash: request.descriptorHash, inventory: request.inventory,
        sequence: try .init(5), committedAt: 123)
    }
    nonisolated func journal() -> BackendArrivalCatalogPublisher.Journal {
      .init(load: { await self.pending }, save: { await self.save($0) }, clear: { try await self.clear($0) })
    }
  }
  @Test func publisherPersistsAFreshControlRequestBeforeSendingUncommittedOldSessionWork() async throws {
    let io = PublicationIO(), recovery = RecoveryIO()
    var ports = BackendArrivalCatalogPublisher.Ports(current: { true }, read: { nil }, exhaustive: { true },
      seal: { _, _, _, _ in await io.seal() }, sign: { try await recovery.sign($0) }, publish: { try await io.post($0) })
    ports.e1Recover = { try await self.resolve($0, recovery) }
    let publisher = try BackendArrivalCatalogPublisher(subject: Self.subject, deviceId: Self.device,
      expectedKinds: BackendArrivalCatalogRuntime.contentKinds, ports: ports, journal: io.journal())
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await publisher.publish([]) }
    let result = try await publisher.publish([]), requests = await io.requests
    #expect(requests.count == 3 && requests[0] == requests[1])
    #expect(requests[2].requestId != requests[1].requestId)
    #expect(requests[2].indexBundleIds == requests[0].indexBundleIds)
    #expect(result.requestId == requests[2].requestId)
    #expect(await io.seals == 1)
    #expect(await io.saves == 2)
    #expect(await io.clears == 1)
    #expect(await io.pending == nil)
  }
  @Test func partialSourceCheckpointSurvivesTheRealOpaqueMapReopening() async throws {
    let io = FileIO(), key = P256.Signing.PrivateKey(), value = try largeEntry()
    await io.failSend(1)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await self.packer(io, key).pack([value], known: []) }
    let packed = try #require(await io.cached), hash = try BackendArrivalBatcher.logicalHash(value)
    let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent(".arrival-e1-scratch/" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let lifetime = CloudArrivalWriteLifetime()
    let map = BackendArrivalPackedMap(directory: directory, lifetime: lifetime)
    try await map.save(hash, packed)
    let reopened = BackendArrivalPackedMap(directory: directory, lifetime: lifetime)
    let restored = try #require(try await reopened.read(hash))
    #expect(restored.slices == packed.slices && restored.e1Checkpoint == packed.e1Checkpoint)
    let bytes = try Data(contentsOf: directory.appendingPathComponent(hash + ".json"))
    #expect(!String(decoding: bytes, as: UTF8.self).contains(String(repeating: "a", count: 32)))
    await io.replace(restored); await io.clearReads()
    let result = try await packer(io, key).pack([value], known: [])
    #expect(await io.reads.first == Self.slice)
    #expect(result[0].slices.first == restored.slices.first)
    lifetime.invalidate()
    await #expect(throws: CancellationError.self) { _ = try await reopened.read(hash) }
  }
  @Test func intentionalLocalAbsenceNeverBecomesAnEmptyCloudBootstrap() async throws {
    let io = InventoryIO(), inventory = io.owner()
    await io.set(try entry())
    for disposition in [ArrivalLocalDisposition.notOnThisDevice, .syncOff, .onlyOnThisDevice] {
      await io.setDisposition(disposition)
      await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await inventory.scan() }
      await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await inventory.captured() }
    }
  }
  @Test func existingPublicationsPreserveOldPartitionsWithoutInventingZerosForNewRoots() async throws {
    let old = try entry("retained", kind: "future-kind", project: "old-project")
    let kinds = BackendArrivalCatalogRuntime.contentKinds.union(["future-kind"])
    let known = try ArrivalE1CatalogueInventory.inventory([old], expectedKinds: kinds, projects: ["old-project"], preserving: nil)
    let io = InventoryIO(), owner = io.owner()
    await io.setProjects(["new-project"])
    let inventory = try await owner.publicationInventory([], expectedKinds: kinds, preserving: known)
    #expect(inventory.leaves?.contains { $0.kind == "future-kind" && $0.projectId == "old-project" && $0.items == .zero } == true)
    #expect(inventory.leaves?.contains { $0.projectId == "new-project" } == false)
    #expect(inventory.complete && inventory.items == .zero)
    #expect(await io.calls.isEmpty)
  }
  @Test func firstPublicationPacksTheFullCutAndSignsAllTwentyOneKinds() async throws {
    let sources = InventoryIO(), inventory = sources.owner(), io = PublicationIO(), recovery = RecoveryIO()
    let memory = try entry("memory"), task = try entry("task", kind: "tasks")
    await sources.set(memory); await sources.set(task); await io.acceptAll()
    var ports = BackendArrivalCatalogPublisher.Ports(current: { true }, read: { nil }, exhaustive: { try await inventory.scan() },
      seal: { entries, _, _, _ in await io.seal(entries) }, sign: { try await recovery.sign($0) }, publish: { try await io.post($0) })
    ports.e1Bootstrap = { try await inventory.bootstrap($0, deviceId: Self.device, pack: { $0 }) }
    ports.e1Inventory = { entries, kinds, known in
      try await inventory.publicationInventory(entries, expectedKinds: kinds, preserving: known)
    }
    let publisher = try BackendArrivalCatalogPublisher(subject: Self.subject, deviceId: Self.device,
      expectedKinds: BackendArrivalCatalogRuntime.contentKinds, ports: ports, journal: io.journal())
    let result = try await publisher.publish([memory])
    #expect(result.generation.value == 1 && result.inventory.items.value == 2)
    #expect(result.inventory.kinds.count == 21 && result.inventory.leaves?.count == 21)
    #expect(await io.sealedEntries.contains(task))
    #expect(await io.requests.count == 1)
  }

}
