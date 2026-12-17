import CryptoKit
import Foundation
import Synchronization
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite(.serialized)
struct ArrivalCatalogPublisherTests {
  private static let subject = "33333333-3333-4333-8333-333333333333"
  private static let device = "22222222-2222-4222-8222-222222222222"
  private static let root = Data(repeating: 11, count: 32)
  private final class Current: Sendable { let value = Mutex(true) }
  private struct Unlock: ArrivalUnlockPort {
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) -> Data { ArrivalCatalogPublisherTests.root }
  }
  private actor Parts: ArrivalReceivePartPort, ArrivalReceiveTrustPort {
    var saved: [String: (ArrivalDescriptorAnswer, Data)] = [:]
    func add(_ descriptor: ArrivalDescriptor, key: CloudPublicJWK, bytes: Data) throws {
      saved[descriptor.bundleId] = (try .init(requestId: UUID().uuidString.lowercased(),
        descriptorHash: CloudArrivalWire.descriptorHash(descriptor), descriptor: descriptor, authorSignPublicJwk: key), bytes)
    }
    func descriptor(bundleId: String) throws -> ArrivalDescriptorAnswer {
      guard let value = saved[bundleId] else { throw ArrivalFailure.unavailable }; return value.0
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) throws -> Data {
      guard let value = saved[descriptor.bundleId], partNumber == 1 else { throw ArrivalFailure.unavailable }; return value.1
    }
    func authorKey(deviceId: String) throws -> CloudPublicJWK { throw ArrivalFailure.invalidSignature }
  }
  private actor Sink { var bytes = Data(); func set(_ bytes: Data) { self.bytes = bytes } }
  private struct NoPlacement: ArrivalPlacementPort {
    func stage(entry: ArrivalEntry) throws { throw ArrivalFailure.unavailable }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) throws { throw ArrivalFailure.unavailable }
    func verifyAndCommit(entry: ArrivalEntry) throws -> ArrivalPlacementReceipt { throw ArrivalFailure.unavailable }
    func abandon(entry: ArrivalEntry) {}
  }
  private actor Journal {
    var pending: BackendArrivalCatalogPublisher.Pending?
    var saves = 0
    func save(_ value: BackendArrivalCatalogPublisher.Pending) { pending = value; saves += 1 }
    func clear(_ id: String) throws {
      guard pending?.request.requestId == id else { throw ArrivalFailure.identityMismatch }; pending = nil
    }
    nonisolated func port() -> BackendArrivalCatalogPublisher.Journal {
      .init(load: { await self.pending }, save: { await self.save($0) }, clear: { try await self.clear($0) })
    }
  }
  private actor Service {
    let signer = P256.Signing.PrivateKey()
    let parts = Parts()
    var head: ArrivalVerifiedIndex?
    var requests: [ArrivalPublishIndexRequest] = []
    var receipts: [String: (ArrivalPublishIndexRequest, ArrivalIndexPublished)] = [:]
    var seals = 0
    var exhaustive = true
    var loseNextAck = false
    var badNextAck = false
    var concurrent: [ArrivalEntry]?
    func sign(_ bytes: Data) throws -> String { CloudSecretsCrypto.encode(try signer.signature(for: bytes).rawRepresentation) }
    func setExhaustive(_ value: Bool) { exhaustive = value }
    func loseAck() { loseNextAck = true }
    func corruptAck() { badNextAck = true }
    func race(_ entries: [ArrivalEntry]) { concurrent = entries }
    func seal(_ entries: [ArrivalEntry], inventory: ArrivalInventory, generation: ArrivalCounter,
      parent: ArrivalCounter, subject: String = ArrivalCatalogPublisherTests.subject) async throws -> BackendArrivalCatalogPublisher.Sealed {
      seals += 1
      let key = signer, sink = Sink()
      let header = ArrivalIndexHeader(projectId: nil, generation: generation, parentGenerations: [parent], scanComplete: true,
        kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: inventory.bytes)
      var bytes = try CloudArrivalWire.encode(header) + Data([10])
      for entry in CloudArrivalAccountCatalog.ordered(entries) { bytes += try CloudArrivalWire.encode(entry) + Data([10]) }
      let data = bytes
      let descriptor = try await CloudArrivalBundle(context: .init(subject: subject, projectId: nil, kind: "catalog",
        storageClass: .brain, keyEpoch: 1, createdBy: ArrivalCatalogPublisherTests.device, createdAt: 1,
        format: CloudArrivalWire.indexFormat)).sealIndex(rootKey: ArrivalCatalogPublisherTests.root,
          signer: { CloudSecretsCrypto.encode(try key.signature(for: $0).rawRepresentation) },
          read: { offset, maximum in
            guard offset < data.count else { return Data() }
            return data.subdata(in: Int(offset)..<min(data.count, Int(offset) + maximum))
          }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine, emit: { _, bytes in await sink.set(bytes) })
      try await parts.add(descriptor, key: CloudSecretsCrypto.publicJWK(signer.publicKey.x963Representation), bytes: sink.bytes)
      return try .init(descriptorHash: CloudArrivalWire.descriptorHash(descriptor), indexBundleIds: [descriptor.bundleId], members: [])
    }
    private func verified(_ request: ArrivalPublishIndexRequest, subject: String) async throws -> ArrivalVerifiedIndex {
      let answer = ArrivalIndexAnswer(requestId: request.requestId, generation: try .init(request.parentGeneration.value + 1),
        descriptorHash: request.descriptorHash, indexBundleIds: request.indexBundleIds, inventory: request.inventory,
        createdBy: ArrivalCatalogPublisherTests.device, signature: request.signature, members: request.members,
        deleteIntent: request.deleteIntent, publisherSignPublicJwk: try CloudSecretsCrypto.publicJWK(signer.publicKey.x963Representation))
      let receiver = CloudArrivalReceiver(subject: subject, parts: parts, trust: parts, unlock: Unlock(), placement: NoPlacement())
      return try await receiver.readAccountCatalog(answer)
    }
    func seed(_ entries: [ArrivalEntry], subject: String = ArrivalCatalogPublisherTests.subject) async throws {
      let parent = head?.generation ?? .zero, generation = try ArrivalCounter(parent.value + 1)
      let inventory = try CloudArrivalAccountCatalog.inventory(entries, expectedKinds: ["memory", "settings"], complete: true)
      let sealed = try await seal(entries, inventory: inventory, generation: generation, parent: parent, subject: subject)
      let draft = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
        parentGeneration: parent, descriptorHash: sealed.descriptorHash, indexBundleIds: sealed.indexBundleIds,
        inventory: inventory, signature: "", members: [])
      let signature = try sign(CloudArrivalWire.indexSignatureMessage(subject: subject, request: draft))
      let request = ArrivalPublishIndexRequest(requestId: draft.requestId, scope: draft.scope, projectId: nil,
        parentGeneration: parent, descriptorHash: draft.descriptorHash, indexBundleIds: draft.indexBundleIds,
        inventory: inventory, signature: signature, members: [])
      head = try await verified(request, subject: subject)
    }
    func publish(_ request: ArrivalPublishIndexRequest) async throws -> ArrivalIndexPublished {
      requests.append(request)
      try CloudSecretsCrypto.verify(request.signature,
        bytes: CloudArrivalWire.indexSignatureMessage(subject: ArrivalCatalogPublisherTests.subject, request: request),
        key: CloudSecretsCrypto.publicJWK(signer.publicKey.x963Representation))
      if let saved = receipts[request.requestId] {
        guard saved.0 == request else { throw ArrivalFailure.invalidWire }; return saved.1
      }
      if let concurrent { self.concurrent = nil; try await seed(concurrent) }
      guard request.parentGeneration == (head?.generation ?? .zero) else {
        throw ArrivalFailure.remote(status: 409, detail: .init(code: "generation_changed", retryable: false,
          requestId: request.requestId, currentGeneration: head?.generation))
      }
      head = try await verified(request, subject: ArrivalCatalogPublisherTests.subject)
      let result = ArrivalIndexPublished(requestId: request.requestId, generation: try .init(request.parentGeneration.value + 1),
        parentGeneration: request.parentGeneration, descriptorHash: request.descriptorHash, inventory: request.inventory,
        sequence: try .init(request.parentGeneration.value + 10), committedAt: 1000 + request.parentGeneration.value)
      receipts[request.requestId] = (request, result)
      if loseNextAck { loseNextAck = false; throw ArrivalFailure.unavailable }
      if badNextAck {
        badNextAck = false
        return .init(requestId: result.requestId, generation: result.generation, parentGeneration: result.parentGeneration,
          descriptorHash: String(repeating: "a", count: 64), inventory: result.inventory, sequence: result.sequence, committedAt: result.committedAt)
      }
      return result
    }
  }
  private func make(revokeAfterSeal: Bool = false) throws -> (BackendArrivalCatalogPublisher, Service, Journal, Current) {
    let service = Service(), journal = Journal(), current = Current()
    let publisher = try BackendArrivalCatalogPublisher(subject: Self.subject, deviceId: Self.device,
      expectedKinds: ["memory", "settings"], ports: .init(current: { current.value.withLock { $0 } }, read: { await service.head },
        exhaustive: { await service.exhaustive }, seal: { entries, inventory, generation, parent in
          let result = try await service.seal(entries, inventory: inventory, generation: generation, parent: parent)
          if revokeAfterSeal { current.value.withLock { $0 = false } }
          return result
        }, sign: { try await service.sign($0) }, publish: { try await service.publish($0) }), journal: journal.port())
    return (publisher, service, journal, current)
  }
  private func entry(_ id: String, kind: String = "memory", project: String? = nil, parents: [String] = [], removed: ArrivalRemoval? = nil) throws -> ArrivalEntry {
    let payload = CloudValue(.object([.init("value", .string(id))])), bytes = try CloudArrivalWire.encode(payload)
    return .init(kind: kind, recordId: id, projectId: project, rootId: nil, versionId: UUID().uuidString.lowercased(), parents: parents,
      originDeviceId: Self.device, modifiedAt: 1, storageClass: .brain, keyEpoch: 1, platforms: [.macos], payloadType: "record",
      payload: payload, rawBytes: try .init(Int64(bytes.count)), rawSha256: CloudSecretsCrypto.hash(bytes), slices: [], removed: removed)
  }
  private func intent() throws -> ArrivalDeleteIntent {
    .init(scope: "everywhere", by: "ai", mac: Self.device, session: "synthetic-session", agent: "synthetic-agent", at: 1,
      group: UUID().uuidString.lowercased(), removals: [.init(kind: "memory", projectId: nil, items: try .init(1))])
  }
  private func marker(_ id: String, intent: ArrivalDeleteIntent, parents: [String]) throws -> ArrivalEntry {
    try entry(id, parents: parents, removed: .init(intentId: intent.group, by: intent.by, at: intent.at,
      scope: intent.scope, mac: intent.mac, session: intent.session, agent: intent.agent, group: intent.group, place: CloudValue(.string("Synthetic memory"))))
  }

  @Test func unknownCatalogueRequiresTheExhaustiveProofBeforeAnySealOrPost() async throws {
    let (publisher, service, journal, _) = try make()
    await service.setExhaustive(false)
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await publisher.publish([self.entry("a")]) }
    #expect(await service.seals == 0)
    #expect(await journal.pending == nil)
  }
  @Test func publicationHasARealSignatureAndExplicitZeroCoverage() async throws {
    let (publisher, service, journal, _) = try make()
    let result = try await publisher.publish([entry("a")])
    #expect(result.generation.value == 1)
    #expect(result.inventory.kinds.first { $0.kind == "settings" }?.items == .zero)
    #expect(await service.head?.isForAccount(Self.subject) == true)
    #expect(await journal.pending == nil)
  }
  @Test func aShorterScanPreservesKnownAndUnknownKindRecords() async throws {
    let (publisher, service, _, _) = try make()
    let a = try entry("a"), future = try entry("future", kind: "future-kind")
    try await service.seed([a, future])
    _ = try await publisher.publish([a])
    #expect(await service.head?.entries.count == 2)
    #expect(await service.head?.entries.contains(future) == true)
  }
  @Test func aCASRaceReadsAndSignsTheConcurrentUnionWithAFreshRequest() async throws {
    let (publisher, service, _, _) = try make()
    await service.race([try entry("other")])
    let result = try await publisher.publish([entry("mine")])
    #expect(result.generation.value == 2 && result.inventory.items.value == 2)
    let requests = await service.requests
    #expect(requests.count == 2)
    #expect(requests[0].requestId != requests[1].requestId)
    #expect(requests.map { $0.parentGeneration.value } == [0, 1])
  }
  @Test func aLostAcknowledgementReplaysTheSameRequestAndNonce() async throws {
    let (publisher, service, journal, _) = try make()
    let entries = try [entry("a")]
    await service.loseAck()
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await publisher.publish(entries) }
    #expect(await journal.pending != nil)
    _ = try await publisher.publish(entries)
    let requests = await service.requests
    #expect(requests.count == 2 && requests[0] == requests[1])
    #expect(await service.seals == 1)
    #expect(await service.head?.generation.value == 1)
    #expect(await journal.pending == nil)
  }
  @Test func aBadAcknowledgementCannotEraseTheDurableIntent() async throws {
    let (publisher, service, journal, _) = try make()
    await service.corruptAck()
    await #expect(throws: ArrivalFailure.checksumMismatch) { _ = try await publisher.publish([self.entry("a")]) }
    #expect(await journal.pending != nil)
  }
  @Test func anAccountSwitchAfterSealingCannotPublishOrSaveTheWrongAccount() async throws {
    let (publisher, service, journal, _) = try make(revokeAfterSeal: true)
    await #expect(throws: CancellationError.self) { _ = try await publisher.publish([self.entry("a")]) }
    #expect(await service.requests.isEmpty)
    #expect(await journal.pending == nil)
  }
  @Test func aVerifiedForeignAccountHeadStillCannotBeUsed() async throws {
    let (publisher, service, _, _) = try make()
    try await service.seed([entry("foreign")], subject: "44444444-4444-4444-8444-444444444444")
    await #expect(throws: ArrivalFailure.identityMismatch) { _ = try await publisher.publish([self.entry("a")]) }
    #expect(await service.requests.isEmpty)
  }
  @Test func mixedAddAndDeleteUsesTheExplicitPartitionIntentNotANetCountBrake() async throws {
    let (publisher, service, _, _) = try make()
    let old = try entry("old"), intent = try intent()
    try await service.seed([old])
    let removed = try marker("old", intent: intent, parents: [old.versionId])
    let result = try await publisher.publish([removed, entry("new")], intent: intent)
    #expect(result.inventory.items.value == 1)
    #expect(await service.requests.last?.deleteIntent == intent)
    #expect(await service.head?.entries.contains { $0.removed?.group == intent.group } == true)
  }
  @Test func aMarkerWithoutExplicitIntentIsRefused() throws {
    let value = try intent(), removed = try marker("old", intent: value, parents: [])
    #expect(throws: ArrivalFailure.invalidWire) { _ = try CloudArrivalAccountCatalog.union(known: [], observed: [removed], intent: nil, deviceId: Self.device) }
  }
  @Test func aKeptLocalCopyDoesNotReuploadAfterCloudRemoval() throws {
    let value = try intent(), original = try entry("old"), removed = try marker("old", intent: value, parents: [original.versionId])
    #expect(try CloudArrivalAccountCatalog.union(known: [removed], observed: [original], intent: nil, deviceId: Self.device) == [removed])
  }
  @Test func anExplicitCausalPutBackSupersedesTheRemovalMarker() throws {
    let value = try intent(), removed = try marker("old", intent: value, parents: [])
    let restored = try entry("old", parents: [removed.versionId])
    #expect(try CloudArrivalAccountCatalog.union(known: [removed], observed: [restored], intent: nil, deviceId: Self.device) == [restored])
  }
  @Test func nullableProjectPartitionsAndDuplicateIdentitiesKeepTheirProofs() throws {
    let a = try entry("same", project: "a"), b = try entry("same", project: "b")
    let inventory = try CloudArrivalAccountCatalog.inventory([a, b], expectedKinds: ["memory", "settings"], complete: true)
    #expect(inventory.items.value == 2 && inventory.leaves?.count == 3)
    #expect(throws: (any Error).self) { _ = try CloudArrivalAccountCatalog.inventory([a, a], expectedKinds: [], complete: true) }
  }
  @Test func theRealControlJournalSurvivesReopeningAndRefusesARevokedWriter() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent(".arrival-publication-scratch/" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let (publisher, service, memory, _) = try make()
    await service.loseAck()
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await publisher.publish([self.entry("journal-only-synthetic-value")]) }
    let pending = try #require(await memory.pending)
    let lifetime = CloudArrivalWriteLifetime()
    let journal = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: lifetime)
    try await journal.save(pending)
    #expect(try await journal.load()?.request == pending.request)
    await journal.close()
    let reopened = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: lifetime)
    #expect(try await reopened.load()?.request == pending.request)
    let file = root.appendingPathComponent("catalog-publication.json")
    let before = try Data(contentsOf: file)
    #expect(!String(decoding: before, as: UTF8.self).contains("journal-only-synthetic-value"))
    lifetime.invalidate()
    await #expect(throws: CancellationError.self) { try await reopened.clear(pending.request.requestId) }
    #expect(try Data(contentsOf: file) == before)
    await reopened.close()
  }

  @Test func aPublishedConcurrentEditIsNeverDroppedByAnOrdinaryScan() throws {
    let value = try intent(), marker = try marker("item", intent: value, parents: [])
    let concurrent = try entry("item")
    let result = try CloudArrivalAccountCatalog.union(known: [marker, concurrent], observed: [], intent: nil, deviceId: Self.device)
    #expect(result.contains(concurrent))
    #expect(try CloudArrivalAccountCatalog.inventory(result, expectedKinds: ["memory"], complete: true).items.value == 1)
  }

}
