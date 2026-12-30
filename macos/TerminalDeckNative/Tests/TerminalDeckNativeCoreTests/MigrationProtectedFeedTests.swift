import Foundation
import XCTest
@testable import TerminalDeckNativeCore

private actor MigrationProtectedKey: CloudSecretsLocalKeyPort {
  var key: CloudSecretsLocalKey?
  func set(_ value: CloudSecretsLocalKey) { key = value }
  func read() -> CloudSecretsLocalKey? { key }
  func saveVerified(_ value: CloudSecretsLocalKey) { key = value }
  func archive(_ value: CloudSecretsLocalKey) {}
  func archived(epoch: Int) -> CloudSecretsLocalKey? { nil }
  func seenCloudEpoch() -> Int? { nil }
  func saveSeenCloudEpoch(_ epoch: Int) {}
}

private actor MigrationProtectedOwner: CloudSecretsLogicalStore {
  enum Failure: CaseIterable, Sendable, Equatable { case validate, apply, verify, readBack, locked, cancelled }
  nonisolated let sourceId = "key-files"
  nonisolated let inventoryRow = "I25"
  nonisolated let domain = CloudSecretsDomain.app
  var failure: Failure?
  var rows: [String: CloudSecretRecord] = [:]
  init(_ failure: Failure) { self.failure = failure }
  func heal() { failure = nil }
  func ids() -> Set<String> { Set(rows.keys) }
  func capture() -> [CloudSecretRecord] { Array(rows.values) }
  func capture(recordIds: Set<String>) throws -> [CloudSecretRecord] {
    if failure == .readBack, recordIds.contains("bad") { throw CloudFailure.unavailable }
    return rows.values.filter { recordIds.contains($0.recordId) }
  }
  func validate(_ record: CloudSecretRecord) throws {
    if failure == .validate, record.recordId == "bad" { throw CloudFailure.invalidRequest }
  }
  func merge(_ record: CloudSecretRecord) throws -> CloudApplyStatus {
    if record.recordId == "bad" {
      if failure == .apply { throw CloudFailure.unavailable }
      if failure == .locked { throw CloudFailure.secretsLocked }
      if failure == .cancelled { throw CancellationError() }
    }
    let existing = rows[record.recordId] != nil
    rows[record.recordId] = record
    return existing ? .alreadyPresent : .applied
  }
  func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) -> Bool {
    !(record.recordId == "bad" && failure == .verify) && rows[record.recordId] == record
  }
}

private struct MigrationProtectedHarness {
  let engine: CloudSyncEngine
  let store: CloudSyncStore
  let server: CloudSyncFixtureServer
  let owner: MigrationProtectedOwner
  let adapter: CloudSecretsLogicalAdapter
  let content: CloudSecretsContent
  let policy: CloudSecretsPolicy
}

extension CloudSyncTests {
  private func migrationProtected(_ failure: MigrationProtectedOwner.Failure) async throws -> MigrationProtectedHarness {
    let now: Int64 = 1_800_000_000_000
    let policy = CloudSecretsPolicy(capabilities: { .init(features: ["cloud"], storageEntitled: true, aiSubscriptionsEnabled: false, expiresAt: now + 300_000) }, now: { now })
    let cloudSubject = CloudSubject(issuer: CloudWire.issuer, sub: subject)
    let recovery = try CloudRecoveryKeys(entropy: Data(repeating: 6, count: 32), sub: subject).publicKey
    let key = MigrationProtectedKey()
    await key.set(.init(subject: cloudSubject, deviceId: device, epoch: 1, version: .init(1),
      root: Data(repeating: 3, count: 32), recoveryPublicKey: recovery))
    let content = CloudSecretsContent(subject: cloudSubject, deviceId: device, local: key, policy: policy)
    let owner = MigrationProtectedOwner(failure)
    let adapter = CloudSecretsLogicalAdapter(store: owner, content: content, policy: policy, deviceId: device,
      keepConflicts: { _ in throw CloudFailure.unavailable }, retainIncomingConflict: { _ in })
    let server = try CloudSyncFixtureServer(root: scratch(), device: device)
    func put(_ ids: [String]) async throws {
      let records = ids.map { CloudSecretRecord(sourceId: "key-files", recordId: $0, domain: "app", payload: .init(.object([.init("value", .string("fixture-private-value"))]))) }
      let operations = try await adapter.snapshot(records: records, cut: .init(snapshotId: UUID().uuidString.lowercased(), at: 1, watermarks: [:])).operations
      let id = UUID().uuidString.lowercased()
      let envelope = try await content.seal(CloudSyncPack.encode(operations), blobId: id, storageClass: .secrets, purpose: .secret, epoch: 1, codec: .identity)
      let bytes = try CloudSyncCanonical.encode(envelope)
      _ = try await server.commit(.init(descriptor: .init(segmentId: id, requestId: UUID().uuidString.lowercased(), storageClass: .secrets,
        purpose: .secret, domains: ["app"], keyEpoch: 1, sha256: CloudSyncBytes.hash(bytes), bytes: Int64(bytes.count),
        opCount: operations.count, format: "td-ops-1", signature: CloudSyncBytes.base64(Data(repeating: 7, count: 64))), ciphertext: CloudSyncBytes.base64(bytes)))
    }
    // Seal before asking the refusing owner to validate on import.
    await owner.heal()
    try await put(["bad", "good"])
    try await put(["later"])
    await owner.fail(with: failure)
    _ = try await server.commit(reviewBrainSegment([op(entity: "memory-still-goes")]))
    let store = try makeStore(scratch())
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(), budget: CloudSyncBudget(store: store),
      subject: subject, deviceId: device, epoch: 1, brainDomains: ["memory"], secretsDomains: ["app"], secretsContent: content,
      signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) }, verifySignature: { _, _ in })
    try await engine.register(adapter: adapter)
    let memory = try CloudSyncFixtureAdapter(root: store.root.appendingPathComponent("memory"))
    try await engine.register(adapter: memory)
    return .init(engine: engine, store: store, server: server, owner: owner, adapter: adapter, content: content, policy: policy)
  }

  func testMigrationAnySecretOwnerParksOnlyBadRecordAndRetriesItAfterReopening() async throws {
    for failure in [MigrationProtectedOwner.Failure.validate, .apply, .verify, .readBack] {
      let h = try await migrationProtected(failure)
      _ = try await h.engine.pull()
      let position: CloudSequence? = try h.store.value("secretsSeq")
      XCTAssertEqual(position, .init(3))
      let ids = await h.owner.ids()
      XCTAssertTrue(ids.isSuperset(of: ["good", "later"]))
      let parked = try h.store.rows("SELECT reason,bytes FROM parked_ops")
      XCTAssertEqual(parked.count, 1)
      let reason = String(decoding: try XCTUnwrap(parked.first?[0]), as: UTF8.self)
      XCTAssertTrue(reason.contains("key files"))
      XCTAssertTrue(reason.contains("CloudFailure."))
      XCTAssertFalse(reason.contains("fixture-private-value"))
      XCTAssertFalse(try XCTUnwrap(parked.first?[1]).isEmpty, "the refused record's ciphertext is kept")
      print("migration protected owner \(failure): \(reason)")
      await h.owner.heal()
      let reopened = try CloudSyncEngine(store: h.store, transport: h.server, objects: h.server, content: makeContent(), budget: CloudSyncBudget(store: h.store),
        subject: subject, deviceId: device, epoch: 1, brainDomains: ["memory"], secretsDomains: ["app"], secretsContent: h.content,
        signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) }, verifySignature: { _, _ in })
      let adapter = CloudSecretsLogicalAdapter(store: h.owner, content: h.content, policy: h.policy, deviceId: device,
        keepConflicts: { _ in throw CloudFailure.unavailable }, retainIncomingConflict: { _ in })
      try await reopened.register(adapter: adapter)
      _ = try await reopened.pull()
      XCTAssertTrue(try h.store.rows("SELECT opId FROM parked_ops").isEmpty)
      let healed = await h.owner.ids()
      XCTAssertEqual(healed, ["bad", "good", "later"])
    }
  }

  func testMigrationProtectedSliceLetsMemoryAndCatchupTakeTheirNextTurn() async throws {
    let h = try await migrationProtected(.apply)
    await h.owner.heal()
    await h.engine.setProtectedSlice(60, packs: 1)
    for expected in 1...3 {
      _ = try await h.engine.pull()
      let position: CloudSequence? = try h.store.value("secretsSeq")
      XCTAssertEqual(position, .init(UInt64(expected)))
      let brain: CloudSequence? = try h.store.value("brainSeq")
      XCTAssertEqual(brain, .init(3), "memory gets through even while the protected cursor is sliced")
      if expected < 3 {
        let pending: Bool? = try h.store.value("secretsPending")
        XCTAssertEqual(pending, true)
        let requested = await h.engine.debugPullRequested
        XCTAssertTrue(requested)
      }
    }
    let pending: Bool? = try h.store.value("secretsPending")
    XCTAssertEqual(pending, false)
    await h.engine.debugClearPullRequested()
    _ = try await h.engine.pull()
    let requested = await h.engine.debugPullRequested
    XCTAssertFalse(requested, "reaching the protected head must not leave a busy loop")
  }

  /// 30 Dec: "the saved passwords have arrived" is their own position and their own waiting records, never the ordinary feed.
  func testSavedPasswordsHaveArrivedOnlyAtTheEndOfTheirOwnFeedWithNothingWaiting() async throws {
    let h = try await migrationProtected(.apply)
    XCTAssertFalse(try h.store.savedPasswordsArrived(source: "key-files", domain: "app"), "nothing read yet")
    await h.engine.setProtectedSlice(60, packs: 1)
    _ = try await h.engine.pull()
    let brain: CloudSequence? = try h.store.value("brainSeq"), head: CloudSequence? = try h.store.value("headSeq")
    XCTAssertEqual(brain, head, "the ordinary feed is level")
    XCTAssertFalse(try h.store.savedPasswordsArrived(source: "other", domain: "app"), "the saved passwords are behind")
    await h.engine.setProtectedSlice(60)
    _ = try await h.engine.pull()
    XCTAssertTrue(try h.store.savedPasswordsArrived(source: "other", domain: "app"))
    XCTAssertFalse(try h.store.savedPasswordsArrived(source: "key-files", domain: "app"), "its own record waits here")
    try h.store.execute("UPDATE parked_ops SET conflict=1")
    XCTAssertTrue(try h.store.savedPasswordsArrived(source: "key-files", domain: "app"), "a record that can never be placed holds nothing")
    try h.store.waitForKind(seq: .init(1), storageClass: .secrets, deviceId: device, domains: ["app", "server"])
    XCTAssertFalse(try h.store.savedPasswordsArrived(source: "other", domain: "app"))
    XCTAssertTrue(try h.store.savedPasswordsArrived(source: "other", domain: "ssh"))
    try h.store.execute("DELETE FROM kind_waiting_packs")
    try h.store.execute("INSERT INTO parked_packs(seq,reason,attempts,nextAt) VALUES (?,?,0,0)", [Data("1".utf8), Data("fixture".utf8)])
    XCTAssertFalse(try h.store.savedPasswordsArrived(source: "other", domain: "app"), "a pack that cannot be opened may hold it")
  }

  func testMigrationLockedKeyAndCancellationDoNotAdvanceOrParkTheProtectedFeed() async throws {
    for failure in [MigrationProtectedOwner.Failure.locked, .cancelled] {
      let h = try await migrationProtected(failure)
      do {
        _ = try await h.engine.pull()
        XCTAssertEqual(failure, .locked, "cancellation must escape the fetch")
      } catch {
        // The existing public fetch maps an owner's cancellation to unavailable; it must still stop the feed.
        XCTAssertEqual(error as? CloudFailure, .unavailable)
        XCTAssertEqual(failure, .cancelled)
      }
      let position: CloudSequence? = try h.store.value("secretsSeq")
      XCTAssertTrue(position == nil || position == .zero)
      XCTAssertTrue(try h.store.rows("SELECT opId FROM parked_ops").isEmpty)
      let ids = await h.owner.ids()
      XCTAssertFalse(ids.contains("good")); XCTAssertFalse(ids.contains("later"))
    }
  }
}

private extension MigrationProtectedOwner {
  func fail(with failure: Failure) { self.failure = failure }
}
