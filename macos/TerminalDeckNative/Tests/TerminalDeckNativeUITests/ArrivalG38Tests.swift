import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// Synthetic retained cuts and real scratch memory actors/SQLite/files only. Write-only lane.
final class ArrivalG38Tests: XCTestCase, @unchecked Sendable {
  private let donor = "10000000-0000-4000-8000-000000000001"
  private let receiver = "10000000-0000-4000-8000-000000000002"
  private let storeID = "10000000-0000-4000-8000-000000000003"
  private let oldVersion = "10000000-0000-4000-8000-000000000004"
  private let group = "10000000-0000-4000-8000-000000000005"
  private let clock: Int64 = 1_800_000_000_000
  private let path = "hoot/notes/restoration.md"

  private struct Fixture: Sendable {
    let root: URL
    let state: URL
    let store: DeckMemoryStore
    let originals: [ArrivalEntry]
    let removals: [ArrivalEntry]
    let body: Data
    var file: URL { root.appendingPathComponent("Memory/hoot/notes/restoration.md") }
  }
  private func fixture(bytes: Data = Data("# Retained original\n".utf8), active: Bool = true) async throws -> Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g38-" + UUID().uuidString.lowercased())
    let state = root.appendingPathComponent("Data/cloud/" + String(repeating: "a", count: 64) + "/memory")
    let store = try await DeckMemoryStore.open(root: root.appendingPathComponent("Memory"),
      dataRoot: root.appendingPathComponent("Data"), embedder: nil, watch: false)
    addTeardownBlock { await store.close(); try FileManager.default.removeItem(at: root) }
    if active { try await store.cloudResumeCapture(stateRoot: state) }
    await store.cloudSetDevice(receiver)
    await store.cloudSetClock { 1_800_000_000_000 }
    let originals = try entries(store: store, state: state, bytes: bytes)
    let actor = CloudDeleteActor(by: .person, mac: donor, macName: "Fixture source", at: clock - 100,
      group: group)
    let removals = try BackendArrivalW8Delete.publication(originals, scope: .everywhere, actor: actor).entries
    return .init(root: root, state: state, store: store, originals: originals, removals: removals, body: bytes)
  }
  private func entries(store: DeckMemoryStore, state: URL, bytes: Data, path: String? = nil) throws -> [ArrivalEntry] {
    let key = "file/" + (path ?? self.path)
    let hash = CloudSyncBytes.hash(bytes), size = CloudBrainMemoryFormat.partBytes
    let count = max(1, (bytes.count + size - 1) / size)
    let source = try BackendArrivalRecords.memory(store: store, deviceId: donor, row: "I01",
      snapshotRoot: state.appendingPathComponent("snapshots"), keyEpoch: 1)
    var result: [ArrivalEntry] = []
    for index in 0..<count {
      let offset = index * size
      let part = CloudBrainMemoryPart(storeId: storeID, inventoryRow: "I01", key: key, version: oldVersion,
        resourceHash: hash, bytes: String(bytes.count), index: index, count: count,
        data: bytes.subdata(in: offset..<min(bytes.count, offset + size)).base64EncodedString())
      let value = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(part))
      let revision = DeckMemoryStore.cloudOperationId(version: oldVersion, index: index, device: donor)
      let original = CloudOperation(v: 1, opId: revision, originDevice: donor, domain: CloudBrainMemoryFormat.domain("I01"),
        entityId: BackendCloudBrainMemoryHash.uuid(storeID + "\n" + key + "\n" + String(index)),
        revision: revision, parents: [], kind: .put,
        source: .init(sourceId: "memory/I01", recordId: key, offset: Int64(offset), rawHash: hash),
        createdAt: clock - 200, payload: value, payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(value)))
      result.append(try source.entry(original))
    }
    return result
  }
  private func lease(allowed: @escaping @Sendable (ArrivalEntry) throws -> Bool = { _ in true }) -> BackendArrivalW8Delete.Lease {
    .init(account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime(), allowed: allowed)
  }
  private func restore(_ f: Fixture, current: [ArrivalEntry]? = nil,
    authority: BackendArrivalW8Delete.Lease? = nil) async throws -> [ArrivalEntry] {
    let answer = try await f.store.arrivalW8Perform(.restore(f.originals, current ?? f.removals, group), lease: authority ?? lease())
    guard case .entries(let result) = answer else { throw BackendArrivalW8Delete.Failure.unexpectedAnswer }
    return result
  }
  private func fails(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
    do { try await body(); XCTFail("Expected refusal", file: file, line: line) } catch { }
  }
  @discardableResult
  private func recoveredNote(_ fixture: Fixture, restored: [ArrivalEntry],
    file: StaticString = #filePath, line: UInt = #line) async throws -> Data {
    let entry = try XCTUnwrap(restored.first, file: file, line: line)
    let operation = try await fixture.store.g38Operation(entry.versionId)
    let part = try CloudWire.decode(CloudBrainMemoryPart.self, from: CloudWire.canonical(operation.payload))
    let raw = try await fixture.store.g38RawOriginal(entry.versionId, path: path)
    XCTAssertEqual(raw, fixture.body, file: file, line: line)
    XCTAssertEqual(CloudSyncBytes.hash(raw), part.resourceHash, file: file, line: line)
    XCTAssertEqual(String(raw.count), part.bytes, file: file, line: line)
    let projection = DeckMemoryFile(text: String(decoding: try Data(contentsOf: fixture.file), as: UTF8.self))
    XCTAssertEqual(projection.body, DeckMemoryFile(text: String(decoding: fixture.body, as: UTF8.self)).body,
      file: file, line: line)
    XCTAssertFalse((projection.value("id") ?? "").isEmpty, file: file, line: line)
    return raw
  }

  func testFreshOwnerRecoversOriginalBodyAndAuthorsReadBackEntry() async throws {
    let f = try await fixture()
    let before = try await f.store.g38StoredParts()
    XCTAssertEqual(before, 0)
    let restored = try await restore(f)
    let original = try XCTUnwrap(f.originals.first), entry = try XCTUnwrap(restored.first)
    XCTAssertNotEqual(entry.versionId, original.versionId)
    XCTAssertEqual(entry.parents, [original.versionId, try XCTUnwrap(f.removals.first).versionId])
    XCTAssertEqual(entry.originDeviceId, receiver)
    try await recoveredNote(f, restored: restored)
    XCTAssertTrue(entry.slices.isEmpty)
    XCTAssertEqual(entry.rawSha256, CloudSyncBytes.hash(try CloudWire.canonical(entry.payload)))
    let stored = try await f.store.g38Operation(entry.versionId)
    XCTAssertEqual(stored, try BackendArrivalB9KeeperTransactions.operation(entry))
  }

  func testMultipartRecoveryPreservesEveryPartAndBothCausalParents() async throws {
    let body = Data(repeating: 77, count: CloudBrainMemoryFormat.partBytes * 2 + 31)
    let f = try await fixture(bytes: body), restored = try await restore(f)
    XCTAssertEqual(restored.count, 3)
    for (original, entry) in zip(f.originals, restored) {
      XCTAssertTrue(entry.parents.contains(original.versionId))
      XCTAssertTrue(f.removals.contains { entry.parents.contains($0.versionId) && $0.recordId == entry.recordId })
    }
    try await recoveredNote(f, restored: restored)
    let versions = try restored.map { entry in
      try CloudWire.decode(CloudBrainMemoryPart.self,
        from: CloudWire.canonical(BackendArrivalB9KeeperTransactions.operation(entry).payload)).version
    }
    XCTAssertEqual(Set(versions).count, 1)
  }

  func testUnionPreservesInterveningMemoryAndRemovalParents() async throws {
    let f = try await fixture()
    let other = try entries(store: f.store, state: f.state, bytes: Data("Intervening edit".utf8), path: "hoot/notes/intervening.md")
    let fresh = f.removals + other, restored = try await restore(f, current: fresh)
    let merged = try BackendArrivalW8Delete.restoring(restored, into: fresh, group: group)
    XCTAssertTrue(other.allSatisfy(merged.contains))
    XCTAssertTrue(f.removals.allSatisfy(merged.contains))
    XCTAssertTrue(restored.allSatisfy(merged.contains))
    let raced = try CloudArrivalAccountCatalog.union(known: fresh, observed: restored, intent: nil, deviceId: receiver)
    XCTAssertTrue(other.allSatisfy(raced.contains))
    XCTAssertTrue(restored.allSatisfy(raced.contains))
  }

  func testSameIdentityNewLiveHeadRefusesBeforeRegisteringBody() async throws {
    let f = try await fixture()
    await fails { _ = try await self.restore(f, current: f.originals) }
    let count = try await f.store.g38StoredParts()
    XCTAssertEqual(count, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
  }

  func testDifferentRemovalGroupCannotBeOverwritten() async throws {
    let f = try await fixture()
    let actor = CloudDeleteActor(by: .person, mac: donor, macName: "Fixture", at: clock,
      group: "10000000-0000-4000-8000-000000000006")
    let newer = try BackendArrivalW8Delete.publication(f.originals, scope: .everywhere, actor: actor).entries
    await fails { _ = try await self.restore(f, current: newer) }
    let count = try await f.store.g38StoredParts()
    XCTAssertEqual(count, 0)
  }

  func testMissingPartIsNotReconstructedFromCurrentLocalText() async throws {
    let f = try await fixture(bytes: Data(repeating: 88, count: CloudBrainMemoryFormat.partBytes + 1))
    try FileManager.default.createDirectory(at: f.file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try f.body.write(to: f.file)
    let selected = Array(f.originals.dropLast())
    await fails { _ = try await f.store.arrivalW8Perform(.restore(selected, f.removals, self.group), lease: self.lease()) }
    let count = try await f.store.g38StoredParts()
    XCTAssertEqual(count, 0)
  }

  func testCorruptOriginalBodyNeverBecomesANewManifest() async throws {
    let f = try await fixture()
    let original = try XCTUnwrap(f.originals.first)
    let bad = try changing(original, path: ["payload", "legacyOperation", "payload", "data"], to: .string(Data("wrong".utf8).base64EncodedString()))
    await fails { _ = try await f.store.arrivalW8Perform(.restore([bad], f.removals, self.group), lease: self.lease()) }
    let count = try await f.store.g38StoredParts()
    XCTAssertEqual(count, 0)
  }

  func testMissingOriginalAuthorCannotBeFabricated() async throws {
    let f = try await fixture(), original = try XCTUnwrap(f.originals.first)
    let bad = try changing(original, path: ["payload", "legacyOperation", "originDevice"], to: .string(""))
    await fails { _ = try await f.store.arrivalW8Perform(.restore([bad], f.removals, self.group), lease: self.lease()) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
  }

  func testRecoveredInputEchoIsRejected() async throws {
    let f = try await fixture(), original = try XCTUnwrap(f.originals.first)
    await fails { _ = try await BackendArrivalMemoryRestoration.restore(original, lease: self.lease(), recover: { $0 }) }
  }

  func testDeniedOriginalCannotInvokeRecovery() async throws {
    let f = try await fixture(), original = try XCTUnwrap(f.originals.first), calls = Calls()
    await fails {
      _ = try await BackendArrivalMemoryRestoration.restore(original, lease: self.lease(allowed: { _ in false }), recover: {
        await calls.hit(); return $0
      })
    }
    let count = await calls.count
    XCTAssertEqual(count, 0)
  }

  func testAccountAndAttachmentCancellationAtActualCommit() async throws {
    for revokeAccount in [true, false] {
      let f = try await fixture(), account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      let authority = BackendArrivalW8Delete.Lease(account: account, attachment: attachment)
      let original = try XCTUnwrap(f.originals.first)
      await fails {
        _ = try await BackendArrivalMemoryRestoration.restore(original, lease: authority, recover: { value in
          if revokeAccount { account.invalidate() } else { attachment.invalidate() }
          return try await f.store.arrivalRecoverMemory(value, selected: f.originals, current: f.removals,
            group: self.group, attachment: f.state, lease: authority)
        })
      }
      let count = try await f.store.g38StoredParts()
      XCTAssertEqual(count, 0)
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
    }
  }

  func testWrongAccountAttachmentCannotReachOriginalMaterial() async throws {
    let f = try await fixture(), original = try XCTUnwrap(f.originals.first)
    let wrong = f.root.appendingPathComponent("Data/cloud/" + String(repeating: "b", count: 64) + "/memory")
    await fails { _ = try await f.store.arrivalRecoverMemory(original, selected: f.originals, current: f.removals,
      group: self.group, attachment: wrong, lease: self.lease()) }
    let count = try await f.store.g38StoredParts()
    XCTAssertEqual(count, 0)
  }

  func testOffAndClosedOwnersRemainUnavailable() async throws {
    for closed in [false, true] {
      let f = try await fixture(active: closed)
      if closed { await f.store.close() }
      await fails { _ = try await self.restore(f) }
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
    }
  }

  func testEmptyRestorationIsNotACompleteZeroAnswer() async throws {
    let f = try await fixture()
    await fails { _ = try await f.store.arrivalW8Perform(.restore([], [], self.group), lease: self.lease()) }
  }

  func testDurableReplayReusesExactAuthoredOperationsAfterReopen() async throws {
    let f = try await fixture(), first = try await restore(f)
    let projection = try Data(contentsOf: f.file)
    await f.store.close()
    let reopened = try await DeckMemoryStore.open(root: f.root.appendingPathComponent("Memory"),
      dataRoot: f.root.appendingPathComponent("Data"), embedder: nil, watch: false)
    addTeardownBlock { await reopened.close() }
    try await reopened.cloudResumeCapture(stateRoot: f.state)
    await reopened.cloudSetDevice(receiver)
    await reopened.cloudSetClock { 1_800_000_100_000 }
    let answer = try await reopened.arrivalW8Perform(.restore(f.originals, f.removals, group), lease: lease())
    guard case .entries(let replay) = answer else { return XCTFail("Missing authored replay") }
    XCTAssertEqual(replay, first)
    XCTAssertEqual(try Data(contentsOf: f.file), projection)
  }

  func testNotHereMarkSurvivesAndRestorationBytesStillHaveSourceReadback() async throws {
    let f = try await fixture()
    try await f.store.g38Mark(path, mark: .notOnThisMac)
    let restored = try await restore(f)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
    let mark = try await f.store.arrivalW8Mark(path: path, lease: lease())
    XCTAssertEqual(mark?.mark, .notOnThisMac)
    let operation = try await f.store.g38Operation(try XCTUnwrap(restored.first).versionId)
    XCTAssertEqual(try CloudWire.decode(CloudBrainMemoryPart.self, from: CloudWire.canonical(operation.payload)).resourceHash,
      CloudSyncBytes.hash(f.body))
  }

  func testCloudOnlyMarkClearsOnlyForExplicitRestoration() async throws {
    let f = try await fixture()
    try await f.store.g38Mark(path, mark: .onlyOnThisMac)
    let restored = try await restore(f)
    let mark = try await f.store.arrivalW8Mark(path: path, lease: lease())
    XCTAssertNil(mark)
    try await recoveredNote(f, restored: restored)
  }

  func testUnpublishedLocalEditStaysInUseAndIsNotReauthored() async throws {
    let f = try await fixture(), local = Data("My intervening original".utf8)
    try FileManager.default.createDirectory(at: f.file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try local.write(to: f.file)
    await fails { _ = try await self.restore(f) }
    XCTAssertEqual(try Data(contentsOf: f.file), local)
    let count = try await f.store.g38StoredParts()
    XCTAssertEqual(count, 0)
  }

  func testOriginalCollisionRefusesWithoutOverwritingTheHeldOperation() async throws {
    let f = try await fixture(), original = try XCTUnwrap(f.originals.first)
    try await f.store.g38PoisonOperation(original.versionId)
    await fails { _ = try await self.restore(f) }
    let bytes = try await f.store.g38StoredOperationBytes(original.versionId)
    XCTAssertEqual(bytes, Data("not the original operation".utf8))
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
  }

  func testTamperedRestoreReplayRefusesBeforePlacement() async throws {
    let f = try await fixture()
    _ = try await restore(f)
    try FileManager.default.removeItem(at: f.file)
    try await f.store.g38DamageReplay()
    await fails { _ = try await self.restore(f) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
  }

  func testWrongReceiptCannotAcknowledgeMemoryThatWasNeverPublished() async throws {
    let f = try await fixture()
    let pending = try BackendArrivalB9KeeperTransactions.pending(entries: f.originals,
      intent: CloudDeleteActor(by: .person, mac: donor, macName: "Fixture", at: clock, group: group).intent(place: path, scope: .everywhere))
    let inventory = try CloudArrivalAccountCatalog.inventory(f.removals, expectedKinds: ["memory"], complete: true)
    let receipt = ArrivalIndexPublished(requestId: UUID().uuidString.lowercased(), generation: try .init(2), parentGeneration: try .init(1),
      descriptorHash: String(repeating: "c", count: 64), inventory: inventory, sequence: try .init(1), committedAt: clock)
    await fails { _ = try await f.store.arrivalW8Perform(.recordPublication(pending, receipt), lease: self.lease()) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
  }

  func testNoBinCallerIsRefusedBeforeAnyHistoryOrOwnerRead() async throws {
    let calls = Calls(), coordinator = coordinator(calls)
    await fails { _ = try await coordinator.putBack(self.group, projectId: nil, allowBin: false) }
    await fails { _ = try await coordinator.open("memory:" + self.path, version: nil, allowBin: false) }
    await fails { _ = try await coordinator.contents(allowBin: false) }
    let count = await calls.count
    XCTAssertEqual(count, 0)
    await coordinator.stop()
  }

  func testStoppingOneAttachmentDoesNotRevokeTheSharedAccountOrReplacement() async throws {
    let calls = Calls(), account = CloudArrivalWriteLifetime()
    let first = coordinator(calls, account: account), second = coordinator(calls, account: account)
    let retired = await first.lease, replacement = await second.lease
    await first.stop()
    XCTAssertThrowsError(try retired.check())
    XCTAssertNoThrow(try replacement.check())
    XCTAssertNoThrow(try account.check())
    await second.stop()
  }

  func testFailedOwnerInventoryIsNotACompleteZeroSource() async throws {
    let f = try await fixture()
    let source = try BackendArrivalRecords.memory(store: f.store, deviceId: receiver, row: "I06",
      snapshotRoot: f.state.appendingPathComponent("snapshots"), keyEpoch: 1)
    let inventory = try await source.inventory()
    XCTAssertFalse(inventory.isEmpty)
    XCTAssertTrue(inventory.allSatisfy { $0.complete && $0.blockedReasons.isEmpty && $0.items == 0 && $0.bytes == 0 })
    await f.store.close()
    await fails { _ = try await source.inventory() }
  }

  func testSignedIndexSealsTheActualReadBackBodyForTheSameAccount() async throws {
    let f = try await fixture(), restored = try await restore(f)
    let merged = try BackendArrivalW8Delete.restoring(restored, into: f.removals, group: group)
    let inventory = try CloudArrivalAccountCatalog.inventory(merged, expectedKinds: ["memory"], complete: true)
    let header = ArrivalIndexHeader(projectId: nil, generation: try .init(2), parentGenerations: [try .init(1)], scanComplete: true,
      kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: inventory.bytes)
    var data = try CloudArrivalWire.encode(header) + Data([10])
    for entry in CloudArrivalAccountCatalog.ordered(merged) { data.append(try CloudArrivalWire.encode(entry)); data.append(10) }
    let body = data, sink = Ciphertext(), signing = P256.Signing.PrivateKey(), root = Data(repeating: 91, count: 32)
    let account = "10000000-0000-4000-8000-000000000007"
    let descriptor = try await CloudArrivalBundle(context: .init(subject: account, projectId: nil, kind: "catalog", storageClass: .brain,
      keyEpoch: 1, createdBy: receiver, createdAt: clock, format: CloudArrivalWire.indexFormat)).sealIndex(rootKey: root,
        signer: { CloudSecretsCrypto.encode(try signing.signature(for: $0).rawRepresentation) }, read: { offset, maximum in
          guard offset < body.count else { return Data() }
          return body.subdata(in: Int(offset)..<min(body.count, Int(offset) + maximum))
        }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine, emit: { part, bytes in await sink.save(part.n, bytes) })
    let key = try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)
    let held = await sink.part(1)
    let ciphertext = try XCTUnwrap(held)
    let opened = try CloudArrivalBundle.openPart(ciphertext, descriptor: descriptor, partNumber: 1,
      subject: account, rootKey: root, authorKey: key)
    XCTAssertEqual(opened, body)
    let lines = opened.split(separator: 10).dropFirst()
    let readback = try lines.map { try CloudArrivalWire.decode(ArrivalEntry.self, from: Data($0)) }
    XCTAssertTrue(restored.allSatisfy(readback.contains))
    XCTAssertThrowsError(try CloudArrivalBundle.openPart(ciphertext, descriptor: descriptor, partNumber: 1,
      subject: "10000000-0000-4000-8000-000000000008", rootKey: root, authorKey: key))
  }

  func testExistingCustodyNeverSubstitutesForHashingTheSuppliedOriginalParts() async throws {
    let f = try await fixture(), original = try XCTUnwrap(f.originals.first)
    try await f.store.g38SeedCustody(storeID, bytes: f.body)
    let old = try BackendArrivalB9KeeperTransactions.operation(original)
    let badValue = CloudValue(old.payload.raw.setting("data", .string(Data(repeating: 88, count: f.body.count).base64EncodedString())))
    let tainted = CloudOperation(v: old.v, opId: old.opId, originDevice: old.originDevice, domain: old.domain,
      entityId: old.entityId, revision: old.revision, parents: old.parents, kind: old.kind,
      projectId: old.projectId, rootId: old.rootId, source: old.source, createdAt: old.createdAt,
      payload: badValue, payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(badValue)))
    let source = try BackendArrivalRecords.memory(store: f.store, deviceId: receiver, row: "I01",
      snapshotRoot: f.state.appendingPathComponent("snapshots"), keyEpoch: 1)
    let bad = try source.entry(tainted)
    await fails { _ = try await f.store.arrivalW8Perform(.restore([bad], f.removals, self.group), lease: self.lease()) }
    let count = try await f.store.g38StoredParts()
    XCTAssertEqual(count, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
  }

  func testZeroLengthOriginalIsRecoveredAsAnOriginalRatherThanEmptyInventory() async throws {
    let f = try await fixture(bytes: Data()), restored = try await restore(f)
    XCTAssertEqual(restored.count, 1)
    let raw = try await recoveredNote(f, restored: restored)
    XCTAssertEqual(raw.count, 0)
    XCTAssertGreaterThan(try XCTUnwrap(restored.first).rawBytes.value, 0)
  }

  func testDisabledLegacyFreeAndAbsentOwnerDoNotActivateMemoryRecovery() async throws {
    for mode in [AdmissionMode.off, .legacy, .free, .absentOwner] {
      let f = try await fixture(active: false), calls = Calls(), http = AdmissionHTTP(mode: mode)
      let account = "10000000-0000-4000-8000-000000000007"
      let endpoint = try CloudSyncEndpoint(base: XCTUnwrap(URL(string: "https://memory-g38.test/v1")), environment: .test, objectHosts: ["memory-g38.test"])
      let transport = try CloudArrivalTransport(endpoint: endpoint, subject: .init(issuer: "https://issuer-g38.test", sub: account),
        auth: AdmissionAuth(subject: account, device: receiver), http: http,
        switches: .init(arrivalV2: mode != .off), clock: { 1_800_000_000_000 })
      let factory: BackendArrivalComposition.MakeEngine?
      if mode == .absentOwner { factory = nil }
      else {
        factory = { @Sendable _, _ in
          await calls.hit()
          _ = try await self.restore(f)
          throw CloudFailure.unavailable
        }
      }
      let composition = BackendArrivalComposition(transport: transport, current: { true }, makeEngine: factory)
      let state = try await composition.discover()
      if mode != .absentOwner { XCTAssertEqual(state, .legacy) }
      let count = await calls.count
      XCTAssertEqual(count, 0)
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
      await composition.stop()
      await transport.stop()
    }
  }

  func testCancelledRecoveryDrainsItsSuspendedSupplierBeforeReturning() async throws {
    let f = try await fixture(), gate = RecoveryGate(), authority = lease(), original = try XCTUnwrap(f.originals.first)
    let job = Task {
      try await BackendArrivalMemoryRestoration.restore(original, lease: authority, recover: { value in
        await gate.suspend()
        return try await f.store.arrivalRecoverMemory(value, selected: f.originals, current: f.removals,
          group: self.group, attachment: f.state, lease: authority)
      })
    }
    let completion = Task { _ = await job.result; await gate.finish() }
    await gate.waitUntilSuspended()
    let suspended = await gate.wasSuspended
    XCTAssertTrue(suspended)
    job.cancel()
    await gate.release()
    await fails { _ = try await job.value }
    await completion.value
    let waiting = await gate.isWaiting
    XCTAssertFalse(waiting)
    let count = try await f.store.g38StoredParts()
    XCTAssertEqual(count, 0)
    XCTAssertNoThrow(try authority.check())
  }

  func testAccountAttachmentChangesDuringRecoveryCannotWriteTheNewAccount() async throws {
    let f = try await fixture(), gate = RecoveryGate(), authority = lease(), original = try XCTUnwrap(f.originals.first)
    let job = Task {
      try await BackendArrivalMemoryRestoration.restore(original, lease: authority, recover: { value in
        await gate.suspend()
        return try await f.store.arrivalRecoverMemory(value, selected: f.originals, current: f.removals,
          group: self.group, attachment: f.state, lease: authority)
      })
    }
    let completion = Task { _ = await job.result; await gate.finish() }
    await gate.waitUntilSuspended()
    let suspended = await gate.wasSuspended
    XCTAssertTrue(suspended)
    do {
      try await f.store.cloudSuspendCapture()
      let next = f.root.appendingPathComponent("Data/cloud/" + String(repeating: "b", count: 64) + "/memory")
      try await f.store.cloudResumeCapture(stateRoot: next)
    } catch {
      job.cancel(); await gate.release()
      _ = await job.result
      await completion.value
      throw error
    }
    await gate.release()
    await fails { _ = try await job.value }
    await completion.value
    let count = try await f.store.g38StoredParts()
    XCTAssertEqual(count, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path))
  }

  private actor Ciphertext {
    var parts: [Int: Data] = [:]
    func save(_ n: Int, _ bytes: Data) { parts[n] = bytes }
    func part(_ n: Int) -> Data? { parts[n] }
  }
  private actor RecoveryGate {
    var continuation: CheckedContinuation<Void, Never>?
    var waiting: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { continuation != nil }
    var wasSuspended = false
    var finished = false
    func suspend() async {
      wasSuspended = true
      await withCheckedContinuation { continuation in
        self.continuation = continuation
        waiting?.resume(); waiting = nil
      }
    }
    func waitUntilSuspended() async {
      if continuation != nil || finished { return }
      await withCheckedContinuation { waiting = $0 }
    }
    func finish() { finished = true; waiting?.resume(); waiting = nil }
    func release() { continuation?.resume(); continuation = nil }
  }
  private enum AdmissionMode: Equatable, Sendable { case off, legacy, free, absentOwner }
  private struct AdmissionAuth: CloudAuthenticationPort {
    let subject: String
    let device: String
    func credentials() -> CloudAuthSession {
      .init(accessToken: "fixture-access", refreshToken: "fixture-refresh", expiresAt: 1_800_000_001_000,
        user: .init(id: subject, displayName: "Fixture"), capabilities: .closed)
    }
    func deviceRegistration() throws -> CloudDeviceRegistration {
      let key = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
      return .init(deviceId: device, label: "Fixture", platform: .macos, appVersion: "fixture", signPublicJwk: key, wrapPublicJwk: key)
    }
    func signRequest(method: String, pathAndQuery: String, body: Data, timestamp: Int64, requestId: String) -> CloudRequestProof {
      .init(deviceId: device, time: timestamp, requestId: requestId, signature: "fixture-proof")
    }
  }
  private struct AdmissionHTTP: ArrivalHTTPPort {
    let mode: AdmissionMode
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> ArrivalHTTPResponse {
      if mode == .legacy { return .init(status: 404, body: Data()) }
      let id = try XCTUnwrap(request.value(forHTTPHeaderField: "X-TD-Request"))
      let capabilities = ArrivalCapabilities(requestId: id, protocolName: CloudArrivalWire.protocolName,
        enabled: true, storageEntitled: mode != .free, formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
        maxPartBytes: try .init(Int64(CloudArrivalWire.maximumPartBytes)), maxParts: CloudArrivalWire.maximumParts,
        transfersPerDevice: 8, transfersPerAccount: 32, openUploadsPerDevice: 16, controlBodyBytes: CloudArrivalWire.maximumControlBytes,
        storageLimitBytes: try .init(1_000_000), storedBytes: .zero, reservedBytes: .zero,
        unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
      return .init(status: 200, body: try CloudArrivalWire.encode(capabilities))
    }
  }

  private actor Calls { var count = 0; func hit() { count += 1 } }
  private func coordinator(_ calls: Calls, account: CloudArrivalWriteLifetime = CloudArrivalWriteLifetime()) -> BackendArrivalW8Delete {
    .init(deviceId: receiver, lifetime: account, ports: .init(check: { await calls.hit() }, syncEnabled: { _ in await calls.hit(); return false },
      mark: { _, _ in await calls.hit(); throw CloudFailure.unavailable }, target: { _ in await calls.hit(); return nil },
      owners: { await calls.hit(); return [:] }, manuals: { await calls.hit(); return [] },
      history: { _, _ in await calls.hit(); throw CloudFailure.unavailable }, publish: { _, _ in await calls.hit(); throw CloudFailure.unavailable },
      sourceChanged: { _ in await calls.hit() }, macName: { $0 }))
  }
  private func changing(_ entry: ArrivalEntry, path: [String], to value: NativeRPCValue) throws -> ArrivalEntry {
    let raw = try NativeRPCValue.parseJSON(CloudWire.canonical(entry))
    func set(_ raw: NativeRPCValue, _ keys: ArraySlice<String>) -> NativeRPCValue {
      guard let first = keys.first else { return value }
      return raw.setting(first, set(raw[first], keys.dropFirst()))
    }
    return try JSONDecoder().decode(ArrivalEntry.self, from: CloudWire.canonical(CloudValue(set(raw, path[...]))))
  }
}

private extension DeckMemoryStore {
  func g38StoredParts() throws -> Int64 { try db.first("SELECT COUNT(*) FROM cloud_memory_parts")?.int(0) ?? 0 }
  func g38StoredOperationBytes(_ id: String) throws -> Data? { try db.first("SELECT operation FROM cloud_memory_parts WHERE op_id=?", [.text(id)])?.data(0) }
  func g38Operation(_ id: String) throws -> CloudOperation {
    guard let bytes = try g38StoredOperationBytes(id) else { throw CloudFailure.unavailable }
    return try JSONDecoder().decode(CloudOperation.self, from: bytes)
  }
  func g38RawOriginal(_ id: String, path: String) throws -> Data {
    let operation = try g38Operation(id)
    let part = try cloudValidatePart(operation, row: "I01")
    guard let bytes = try cloudHeadBytes(path: path, store: part.storeId, key: part.key,
      version: part.version, hash: part.resourceHash) else { throw CloudFailure.unavailable }
    return bytes
  }
  func g38Mark(_ path: String, mark: CloudLocalMark) throws {
    try CloudDeleteState(memory: db).putMark(.init(place: path, mark: mark, at: 1_800_000_000_000))
  }
  func g38PoisonOperation(_ id: String) throws {
    try db.run("""
      INSERT INTO cloud_memory_parts(op_id,op_hash,operation,entity_id,parents,store_id,inventory,resource_key,revision,content_hash,part,total,bytes,body)
      VALUES (?,'invalid',?,'bad',?,'bad','I01','bad','bad','bad',0,1,0,?)
      """, [.text(id), .blob(Data("not the original operation".utf8)), .blob(Data("[]".utf8)), .blob(Data())])
  }
  func g38SeedCustody(_ store: String, bytes: Data) throws {
    let folder = try cloudIncomingFolder().appendingPathComponent(store)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try bytes.write(to: folder.appendingPathComponent(CloudSyncBytes.hash(bytes)), options: .atomic)
  }
  func g38DamageReplay() throws {
    try db.run("UPDATE cloud_memory_control SET value='[]' WHERE key LIKE 'arrival:memory:restore:%'")
  }
}
