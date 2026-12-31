import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

private actor MigrationArrivalOrder {
  var rows: [String] = []
  func add(_ values: [String]) { rows += values }
  func values() -> [String] { rows }
}

/// Memory is count-only here; instruction files use the real owner, history, receipts and disk.
private actor MigrationLiveMemory: CloudDomainAdapter {
  nonisolated let inventoryRows: [String]
  let domain: String
  let order: MigrationArrivalOrder
  init(_ row: String, order: MigrationArrivalOrder) {
    inventoryRows = [row]; domain = "brain/memory/" + row.lowercased(); self.order = order
  }
  func sourceInventory() -> [CloudSourceInventory] {
    [.init(sourceId: "migration-" + inventoryRows[0], inventoryRow: inventoryRows[0], domain: domain,
      items: 0, bytes: 0, complete: true, blockedReasons: [])]
  }
  func snapshot(cut: CloudSnapshotCut) -> CloudDomainSnapshot { .init(cut: cut, operations: [], files: [], coverage: []) }
  func changes(after: String?) -> AsyncThrowingStream<CloudOperation, Error> { .init { $0.finish() } }
  func validateIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) -> CloudPreparedImport {
    .init(preparationId: UUID().uuidString.lowercased(), operations: operations, files: files)
  }
  func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) async throws -> CloudImportReceipt {
    if prepared.operations.contains(where: { $0.entityId == "unavailable" }) { throw CloudFailure.unavailable }
    if prepared.operations.contains(where: { $0.entityId == "refused" }) { throw CloudRecordRefusal(reason: "Fixture owner refusal") }
    await order.add(prepared.operations.map { $0.entityId })
    return .init(preparationId: prepared.preparationId, inventoryRow: inventoryRows[0],
      results: prepared.operations.map { .init(entityId: $0.entityId, status: .applied) },
      counts: .init(domains: 1, records: prepared.operations.count, files: 0, bytes: 0, blocked: 0))
  }
  func verify(_ receipt: CloudImportReceipt) -> CloudVerification {
    .init(verified: !receipt.results.contains { $0.entityId == "verify-fails" }, counts: receipt.counts, reasons: [])
  }
}

@Suite("Migration: the live backlog shape", .serialized)
struct MigrationLiveShapeTests {
  let peer = "22222222-2222-4222-8222-222222222222"
  let local = "11111111-1111-4111-8111-111111111111"
  let subject = CloudUpgradeFromShip0220Tests.subject
  func content() throws -> CloudSyncContent {
    try .init(subject: subject.sub, epoch: 1, keyProvider: { _ in Data(0..<32) })
  }
  func segment(_ operations: [CloudOperation]) async throws -> CloudSegment {
    let id = UUID().uuidString.lowercased()
    let envelope = try await content().seal(CloudSyncPack.encode(operations), blobId: id,
      storageClass: .brain, purpose: .brain, epoch: 1, codec: .identity)
    let bytes = try CloudSyncCanonical.encode(envelope)
    return .init(descriptor: .init(segmentId: id, requestId: UUID().uuidString.lowercased(), storageClass: .brain,
      purpose: .brain, domains: Array(Set(operations.map(\.domain))).sorted(), keyEpoch: 1,
      sha256: CloudSyncBytes.hash(bytes), bytes: Int64(bytes.count), opCount: operations.count,
      format: "td-ops-1", signature: CloudSyncBytes.base64(Data(repeating: 7, count: 64))),
      ciphertext: CloudSyncBytes.base64(bytes))
  }
  func memory(_ row: String, entity: String) throws -> CloudOperation {
    let payload = CloudValue(.object([.init("text", .string("fixture"))])), id = UUID().uuidString.lowercased()
    return .init(v: 1, opId: id, originDevice: peer, domain: "brain/memory/" + row.lowercased(), entityId: entity,
      revision: id, parents: [], kind: .put, source: .init(sourceId: "migration-" + row, recordId: id),
      createdAt: 1000, payload: payload, payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(payload)))
  }
  func engine(_ store: CloudSyncStore, _ service: CloudUpgradeFixtureService, domains: Set<String>) throws -> CloudSyncEngine {
    try .init(store: store, transport: service, objects: service, content: content(), budget: .init(store: store),
      subject: subject.sub, deviceId: local, epoch: 1, brainDomains: domains,
      signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) }, verifySignature: { _, _ in })
  }
  func wait(_ packs: [[CloudOperation]], store: CloudSyncStore, service: CloudUpgradeFixtureService) async throws {
    await service.switchDevice(peer)
    for pack in packs { _ = try await service.commit(segment(pack)) }
    try store.transaction {
      for (index, pack) in packs.enumerated() {
        try store.waitForKind(seq: .init(UInt64(index + 1)), storageClass: .brain, deviceId: peer,
          domains: Array(Set(pack.map(\.domain))).sorted())
      }
      try store.set("brainSeq", CloudSequence(UInt64(packs.count)))
      try store.set("headSeq", CloudSequence(UInt64(packs.count)))
      try store.set("baseline", "feed")
    }
  }

  @Test func thousandsOfPacksWithRepeatedFileVersionsDrainAndMemoryArrivesFirst() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    try f.folder("receiver/app")
    let receiver = try await f.mac("receiver", device: local, places: [f.project("p", "receiver/app")])
    let store = try CloudSyncStore(root: f.url("sync"), subject: subject)
    let service = CloudUpgradeFixtureService(device: peer), order = MigrationArrivalOrder()
    let domains: Set<String> = ["brain/files/i09", "brain/memory/i01", "brain/memory/i06", "brain/memory/i02"]
    let sync = try engine(store, service, domains: domains)
    try await sync.register(adapter: receiver)
    for row in ["I01", "I06", "I02"] { try await sync.register(adapter: MigrationLiveMemory(row, order: order)) }
    await receiver.setBacklogWaits { seq in try? await sync.backlogWaits(after: seq, domain: "brain/files/i09") }
    let storeID = UUID().uuidString.lowercased(), key = CloudBootFilesFixture.prefix(project: "p") + "CLAUDE.md"
    let entity = BackendCloudBrainMemoryHash.uuid(storeID + "\n" + key + "\n0")
    var packs: [[CloudOperation]] = [], previous: String?, finalText = ""
    // 1,200 early packs, three versions of the SAME file per pack, from the SAME MacBook.
    // The previous scratch proof used one independent entity per pack, so it missed this refusal.
    for pack in 0..<1_200 {
      var operations: [CloudOperation] = []
      for part in 0..<3 {
        let version = UUID().uuidString.lowercased(), parents = previous.map { [$0] } ?? []
        finalText = "rules \(pack)-\(part)\n"
        let bytes = Data(finalText.utf8)
        let value = CloudBrainMemoryPart(storeId: storeID, inventoryRow: "I09", key: key, version: version,
          resourceHash: BackendCloudBrainMemoryHash.bytes(bytes), bytes: String(bytes.count), index: 0, count: 1,
          parents: parents, data: bytes.base64EncodedString())
        let payload = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(value))
        let id = BackendCloudBrainMemoryHash.operationId(version + "\n0")
        operations.append(.init(v: 1, opId: id, originDevice: peer, domain: "brain/files/i09", entityId: entity,
          revision: id, parents: parents.map { BackendCloudBrainMemoryHash.operationId($0 + "\n0") }, kind: .put,
          projectId: "p", source: .init(sourceId: "project/" + BackendCloudBrainFilesNames.token("p"), recordId: key),
          createdAt: CloudBootFilesFixture.past + Int64(pack * 3 + part), payload: payload,
          payloadHash: BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(payload))))
        previous = version
      }
      packs.append(operations)
    }
    // Deliberately behind the file history, and in the opposite order to the requested priority.
    for (row, count) in [("I02", 800), ("I06", 200), ("I01", 200)] {
      for n in 0..<count { packs.append([try memory(row, entity: row + "-" + String(n))]) }
    }
    try await wait(packs, store: store, service: service)
    let began = Date()
    _ = try await sync.debugPull(slice: 0, catchupSlice: 0)
    #expect(await order.values() == ["I01-0"])
    #expect(f.text("receiver/app/CLAUDE.md") == nil)
    for _ in 0..<20 {
      if try store.kindWaitingCount() == 0 { break }
      _ = try await sync.debugPull(slice: 60, catchupSlice: 60)
    }
    #expect(try store.kindWaitingCount() == 0)
    #expect(try store.rows("SELECT seq FROM parked_packs").isEmpty)
    #expect(try store.rows("SELECT opId FROM parked_ops").isEmpty)
    let expected = [("I01", 200), ("I02", 800), ("I06", 200)].flatMap { row, count in (0..<count).map { row + "-" + String($0) } }
    #expect(await order.values() == expected)
    #expect(f.text("receiver/app/CLAUDE.md") == finalText)
    let history = try await receiver.keptVersions(place: .project, identity: "p", relative: "CLAUDE.md")
    #expect(history.count >= 3_599)
    #expect(try store.rows("SELECT segmentId FROM prepare_journal").isEmpty)
    print("live-shape migration: 2400 waiting -> \(try store.kindWaitingCount()); 3600 versions of one file; history \(history.count); \(Date().timeIntervalSince(began)) seconds")
    await sync.stop()
  }

  @Test func unavailableRefusedAndFailedVerificationNeverBlockTheRowsBehindThem() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let store = try CloudSyncStore(root: f.url("sync"), subject: subject)
    let service = CloudUpgradeFixtureService(device: peer), order = MigrationArrivalOrder()
    let sync = try engine(store, service, domains: ["brain/memory/i01"])
    try await sync.register(adapter: MigrationLiveMemory("I01", order: order))
    let packs = try ["unavailable", "verify-fails", "refused", "later-good"].map { [try memory("I01", entity: $0)] }
    try await wait(packs, store: store, service: service)
    _ = try await sync.debugPull(slice: 60, catchupSlice: 60)
    #expect(try store.kindWaitingCount() == 2)
    #expect(try store.rows("SELECT opId FROM parked_ops").count == 1)
    #expect(await order.values().contains("later-good"))
    #expect(try store.rows("SELECT key FROM metadata WHERE CAST(key AS TEXT) LIKE 'kind-waiting-retry:%'").count == 2)
    let before = await order.values()
    _ = try await sync.debugPull(slice: 60, catchupSlice: 60)
    #expect(await order.values() == before, "failed waiting packs back off instead of spinning")
    await sync.stop()
  }

  @Test func historicalReceiptAcceptsARecordedSuccessorButStillRejectsChangedOrMissingBytes() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let source = try await f.mac("source", device: peer, places: [f.project("p", "source/app")])
    let target = try await f.mac("target", device: local, places: [f.project("p", "target/app")])
    try f.write("source/app/CLAUDE.md", "first\n", at: CloudBootFilesFixture.past)
    try await source.refresh()
    let one = try await CloudBootFilesFixture.local(source)
    try f.write("source/app/CLAUDE.md", "second\n", at: CloudBootFilesFixture.past + 60_000)
    try await source.refresh()
    let two = try await CloudBootFilesFixture.local(source, after: one.cursor)
    let prepared = try await target.validateIncoming(one.operations + two.operations, files: [])
    let receipt = try await target.applyPrepared(prepared, origin: .init(deviceId: peer, sequence: .init(1)))
    #expect(try await target.verify(receipt).verified)
    let core = try await target.core()
    let copy = await target.copy("project/" + BackendCloudBrainFilesNames.token("p")).appendingPathComponent("CLAUDE.md")
    try Data("tampered\n".utf8).write(to: copy)
    #expect(try await target.verify(receipt).verified == false)
    try Data("second\n".utf8).write(to: copy)
    let retained = await core.retainedURL(BackendCloudBrainMemoryHash.bytes(Data("first\n".utf8)))
    try FileManager.default.removeItem(at: retained)
    #expect(try await target.verify(receipt).verified == false)
  }

  @Test func keyFilesReadBackOnANewMacWithoutTheFolderAndIgnoreAnUnrelatedMissingSSHReference() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try f.folder("A"), b = try f.folder("B")
    try f.write("A/Home/.private_keys/service.key", data: Data("fixture-material\n".utf8))
    // Valid SSH syntax, but its referenced key does not exist on this new Mac.
    try f.write("B/Home/.ssh/config", data: Data("Host fixture\n IdentityFile ~/.private_keys/missing.key\n".utf8))
    let homeA = a.appendingPathComponent("Home"), homeB = b.appendingPathComponent("Home")
    let pathsA = try BackendArrivalPaths(anchors: [.init(identity: .init(anchor: .home, segments: []), localPath: homeA.path)])
    let pathsB = try BackendArrivalPaths(anchors: [.init(identity: .init(anchor: .home, segments: []), localPath: homeB.path)])
    let sender = BackendCloudLooseKeyFiles(stateRoot: a.appendingPathComponent("State"), paths: { pathsA },
      roots: { [homeA.appendingPathComponent(".private_keys").path] }, requireWriter: {})
    let receiver = BackendCloudLooseKeyFiles(stateRoot: b.appendingPathComponent("State"), paths: { pathsB },
      roots: { [homeB.appendingPathComponent(".ssh").path] }, requireWriter: {})
    let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)),
      local: SymmetricKey(data: Data(repeating: 9, count: 32)))
    await sender.use(keys: keys); await receiver.use(keys: keys)
    #expect(!FileManager.default.fileExists(atPath: homeB.appendingPathComponent(".private_keys").path))
    let incoming = try await sender.capture()
    #expect(incoming.count == 2)
    // Manifest first: it is kept safely until the part arrives, with no destination folder yet.
    for record in incoming {
      let outcome = try await receiver.merge(record)
      #expect(try await receiver.verify(record, outcome: outcome))
      _ = try await receiver.capture(recordIds: [record.recordId])
    }
    #expect(try Data(contentsOf: homeB.appendingPathComponent(".private_keys/service.key")) == Data("fixture-material\n".utf8))
    let id = try #require(incoming.first).recordId
    #expect(try await receiver.capture(recordIds: [id]).count == 1)
    #expect(await receiver.walks == 0, "targeted read-back never discovers the whole Mac")
    // 26 Dec: a settings line whose key is not on this Mac holds nothing back. The full inventory goes through, and the
    // settings travel with that line still in them (before, one such line kept every key file of this Mac out of the Cloud).
    let texts = try await receiver.capture().compactMap { $0.payload.raw["data"].string }
      .compactMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) }
    let settings = try #require(texts.first { $0.contains("Host fixture") })
    #expect(settings.contains("missing.key"))
  }
  @Test func locallyCapturedSuccessorAlsoFinishesHistoryButAnUnrecordedEditDoesNot() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    try f.write("source/app/CLAUDE.md", "arrived first\n", at: CloudBootFilesFixture.past)
    try f.folder("target/app")
    let source = try await f.mac("source", device: peer, places: [f.project("p", "source/app")])
    let target = try await f.mac("target", device: local, places: [f.project("p", "target/app")])
    let incoming = try await CloudBootFilesFixture.local(source)
    let prepared = try await target.validateIncoming(incoming.operations, files: [])
    let receipt = try await target.applyPrepared(prepared, origin: .init(deviceId: peer, sequence: .init(1)))
    #expect(try await target.verify(receipt).verified)
    try f.write("target/app/CLAUDE.md", "newer local edit\n", at: CloudBootFilesFixture.past + 60_000)
    try await target.refresh()
    let core = try await target.core(), sourceID = "project/" + BackendCloudBrainFilesNames.token("p")
    #expect(try await core.currentVersion(sourceId: sourceID, relative: "CLAUDE.md")?.originDevice == local)
    #expect(try await target.verify(receipt).verified, "the live remainder: a captured local successor has a journal, not an import receipt")
    let copy = await target.copy(sourceID).appendingPathComponent("CLAUDE.md")
    try Data("unrecorded edit\n".utf8).write(to: copy)
    #expect(try await target.verify(receipt).verified == false)
  }

}
