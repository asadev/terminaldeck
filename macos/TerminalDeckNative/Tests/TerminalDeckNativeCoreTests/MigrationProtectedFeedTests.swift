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

  /// 31 Dec, L7: the lists are read in one look. A pack that moves from one waiting list to another at that moment is
  /// always seen in one of them.
  func testSavedPasswordsHaveArrivedIsOneLookWhileAPackMovesBetweenTheLists() async throws {
    let h = try await migrationProtected(.apply), store = h.store
    _ = try await h.engine.pull()
    XCTAssertTrue(try store.savedPasswordsArrived(source: "other", domain: "app"))
    try store.waitForKind(seq: .init(1), storageClass: .secrets, deviceId: device, domains: ["app"])
    let moving = Task.detached {
      for _ in 0..<300 {
        try store.transaction {
          try store.execute("INSERT INTO parked_packs(seq,reason,attempts,nextAt) VALUES (?,?,0,0)", [Data("1".utf8), Data("fixture".utf8)])
          try store.execute("DELETE FROM kind_waiting_packs")
        }
        try store.transaction {
          try store.waitForKind(seq: .init(1), storageClass: .secrets, deviceId: "fixture", domains: ["app"])
          try store.execute("DELETE FROM parked_packs")
        }
      }
    }
    var seen = 0
    for _ in 0..<300 { if try store.savedPasswordsArrived(source: "other", domain: "app") { seen += 1 } }
    try await moving.value
    XCTAssertEqual(seen, 0)
  }

  /// 31 Dec, row 102: a pack of saved passwords this Mac refused, or holds because its device is not trusted here, may have
  /// his settings in it. The feed is read to its end all the same, so only these lists say that something is missing.
  private func savedPasswordsPack(trusting key: CloudSyncTestIdentity?) async throws
    -> (reader: CloudSyncEngine, store: CloudSyncStore, adapter: CloudSyncFixtureAdapter, list: CloudSyncFixtureTrust, sender: CloudSyncTestIdentity) {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7), other = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let server = try CloudSyncFixtureServer(root: scratch(), device: other.deviceId), protected = CloudSyncProtectedFixtureContent()
    let (sender, _, _) = try await trustProtectedEngine(root: scratch(), server: server, identity: other, trust: CloudSyncFixtureTrust([other]), content: protected)
    _ = try await sender.enqueue([try await reviewProtectedOperation(protected)])
    _ = try await sender.flush()
    await server.switchDevice(mac.deviceId)
    let list = try CloudSyncFixtureTrust([mac])
    if let key { try await list.store(other.deviceId, key: key.jwk()) }
    let (reader, store, adapter) = try await trustProtectedEngine(root: scratch(), server: server, identity: mac, trust: list, content: protected)
    _ = try await reader.pull()
    return (reader, store, adapter, list, other)
  }
  func testARefusedPackOfSavedPasswordsMeansTheyHaveNotAllArrived() async throws {
    // The key stored here for that device is not its own: the signature does not check.
    let h = try await savedPasswordsPack(trusting: CloudSyncTestIdentity(deviceId: secondMac, seed: 9))
    XCTAssertEqual(try h.store.refusedRows().map(\.storageClass), [.secrets])
    XCTAssertEqual(try h.store.value("secretsSeq") as CloudSequence?, try h.store.value("headSeq") as CloudSequence?, "the feed is read to its end")
    XCTAssertFalse(try h.store.savedPasswordsArrived(source: "ai-settings", domain: "app"), "what is in the pack is not known")
    // Checked again under the right key it is taken, and nothing is missing any more.
    try await h.list.trust(h.sender)
    _ = try await h.reader.checkRefusedAgain(sequence: nil)
    let taken = await h.adapter.count()
    XCTAssertEqual(taken, 1)
    XCTAssertTrue(try h.store.savedPasswordsArrived(source: "ai-settings", domain: "app"))
    // Past the list only a count is kept; it says the same. A refused pack of ordinary work holds nothing here.
    try h.store.recordRefused(seq: .init(50), storageClass: .brain, deviceId: secondMac, reason: "fixture")
    XCTAssertTrue(try h.store.savedPasswordsArrived(source: "ai-settings", domain: "app"))
    h.store.refusedRowLimit = 1
    try h.store.recordRefused(seq: .init(51), storageClass: .secrets, deviceId: secondMac, reason: "fixture")
    XCTAssertEqual(try h.store.refusedRows().count, 1)
    XCTAssertFalse(try h.store.savedPasswordsArrived(source: "ai-settings", domain: "app"))
  }
  func testAHeldPackOfSavedPasswordsMeansTheyHaveNotAllArrived() async throws {
    let h = try await savedPasswordsPack(trusting: nil)
    XCTAssertEqual(try h.store.heldRows().first?.firstSecretsSeq, CloudSequence(1))
    XCTAssertEqual(try h.store.value("secretsSeq") as CloudSequence?, try h.store.value("headSeq") as CloudSequence?, "the feed is read to its end")
    XCTAssertFalse(try h.store.savedPasswordsArrived(source: "ai-settings", domain: "app"), "what is in the pack is not known")
    // The device is trusted: its pack is released, and nothing is missing any more.
    try await h.list.trust(h.sender)
    _ = try await h.reader.pull()
    let taken = await h.adapter.count()
    XCTAssertEqual(taken, 1)
    XCTAssertTrue(try h.store.savedPasswordsArrived(source: "ai-settings", domain: "app"))
    // Ordinary work that waits holds nothing here; a device past the list does.
    try h.store.hold(deviceId: thirdMac, seq: .init(50), storageClass: .brain, domains: ["memory"], operations: 1)
    XCTAssertTrue(try h.store.savedPasswordsArrived(source: "ai-settings", domain: "app"))
    h.store.heldRowLimit = 1
    XCTAssertFalse(try h.store.hold(deviceId: secondMac, seq: .init(51), storageClass: .secrets, domains: ["app"], operations: 1))
    XCTAssertFalse(try h.store.savedPasswordsArrived(source: "ai-settings", domain: "app"))
  }

  /// 31 Dec, L6: a pack whose key was replaced is known here, so "all has arrived" is not taken for "nothing is missing".
  func testAPackOfAReplacedKeyIsKnown() async throws {
    let store = try await migrationProtected(.apply).store
    XCTAssertFalse(store.savedPasswordsUnderReplacedKey())
    try store.execute("INSERT INTO superseded_packs(seq,keyEpoch,recordedAt) VALUES (?,1,0)", [Data("1".utf8)])
    XCTAssertTrue(store.savedPasswordsUnderReplacedKey())
  }

  /// 31 Dec: the service lists a pack of a replaced key as locked without saying which key it had, so six of them stayed
  /// parked on his Mac and "the saved passwords have arrived" was no for good. After the hour of waits they count like
  /// packs under a replaced key; they stay where they are, and one that can be read after all is taken as before.
  func testPacksNoKeyOpensCountAsUnderAReplacedKeyAfterAnHourOfTries() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device), protected = CloudSyncProtectedFixtureContent()
    var ids: [String] = []
    for _ in 0..<6 {
      let id = UUID().uuidString.lowercased()
      let envelope = try await protected.seal(CloudSyncPack.encode([try await reviewProtectedOperation(protected)]), blobId: id, storageClass: .secrets, purpose: .secret, epoch: 1, codec: .identity)
      let bytes = try CloudSyncCanonical.encode(envelope)
      _ = try await server.commit(.init(descriptor: .init(segmentId: id, requestId: UUID().uuidString.lowercased(), storageClass: .secrets,
        purpose: .secret, domains: ["api-key"], keyEpoch: 1, sha256: CloudSyncBytes.hash(bytes), bytes: Int64(bytes.count), opCount: 1,
        format: "td-ops-1", signature: CloudSyncBytes.base64(Data(repeating: 7, count: 64))), ciphertext: CloudSyncBytes.base64(bytes)))
      ids.append(id)
    }
    await server.lock(segments: Set(ids))
    let (reader, store, adapter) = try await reviewProtectedClient(try scratch(), server: server, content: protected)
    _ = try await reader.pull()
    func parked() throws -> Int { try store.rows("SELECT seq FROM parked_packs").count }
    func arrived() throws -> Bool { try store.savedPasswordsArrived(source: "ai-settings", domain: "app") }
    XCTAssertEqual(try store.value("secretsSeq") as CloudSequence?, CloudSequence(6), "the feed is read to its end")
    XCTAssertEqual(try parked(), 6)
    // Tries before their time (launches, a person's retry) are no waits, however many.
    try store.execute("UPDATE parked_packs SET nextAt=CAST(? AS INTEGER)", [Data(String(CloudSyncBytes.now() + 3_600_000).utf8)])
    for _ in 0..<8 { try await reader.retryParked(domains: ["api-key"]) }
    XCTAssertFalse(try arrived(), "locked a moment ago: this Mac may still be let in")
    XCTAssertFalse(store.savedPasswordsUnderReplacedKey())
    for wait in 1...6 {
      XCTAssertFalse(try arrived(), "before wait \(wait)")
      try store.execute("UPDATE parked_packs SET nextAt=0")
      try await reader.retryParked(domains: ["api-key"])
    }
    XCTAssertTrue(try arrived(), "nothing that can come is missing")
    XCTAssertTrue(store.savedPasswordsUnderReplacedKey(), "and what was in them is known to be missing")
    XCTAssertEqual(try parked(), 6, "they stay where they are")
    let counts = try store.parkedPackCounts()
    XCTAssertEqual(counts.waiting, 0); XCTAssertEqual(counts.noKeyOpens, 6)
    // What the Cloud status tool says about them: locked, kept and tried; only a pack whose key is known to be
    // replaced is one that no device can open.
    try store.set("coverage:secret-source", CloudCoverage(sourceId: "secret-source", inventoryRow: "I01", complete: true, items: 1, bytes: 0, blockedReasons: []))
    try store.set("coverage-domain:secret-source", "api-key")
    let said = try await reader.coverage(sourceId: "secret-source")
    XCTAssertTrue(said.complete)
    XCTAssertTrue(said.exclusions.contains { $0.hasPrefix("The Cloud keeps 6 saved-password packs locked for this Mac") && $0.hasSuffix("kept and tried again.") })
    XCTAssertFalse(said.exclusions.contains { $0.contains("no device can open") })
    try store.execute("INSERT INTO superseded_packs(seq,keyEpoch,recordedAt) VALUES (?,1,0)", [Data("40".utf8)])
    let both = try await reader.coverage(sourceId: "secret-source")
    XCTAssertTrue(both.exclusions.contains { $0.hasPrefix("1 saved-password packs were sealed with an older key") })
    try store.execute("DELETE FROM superseded_packs")
    // A refused pack beside them still means no.
    try store.recordRefused(seq: .init(50), storageClass: .secrets, deviceId: secondMac, reason: "fixture")
    XCTAssertFalse(try arrived())
    try store.dropRefused(seq: .init(50))
    XCTAssertTrue(try arrived())
    // One can be read after all: it is taken, the others go on as they were.
    await server.lock(segments: Set(ids.dropFirst()))
    try await reader.retryParked(domains: ["api-key"])
    let taken = await adapter.count()
    XCTAssertEqual(taken, 1)
    XCTAssertEqual(try parked(), 5)
    XCTAssertTrue(try arrived())
    // One that can be read but is not placed yet is waited for again, however often it was tried.
    try store.execute("UPDATE parked_packs SET reason=? WHERE seq=?", [Data(CloudSyncStore.readablePack.utf8), Data("6".utf8)])
    XCTAssertFalse(try arrived())
    await server.lock(segments: [])
    try await reader.retryParked(domains: ["api-key"])
    XCTAssertEqual(try parked(), 0)
    XCTAssertTrue(try arrived())
    XCTAssertFalse(store.savedPasswordsUnderReplacedKey())
  }

  /// 31 Dec, review note 4: up to 0.23.8.1 launches and presses counted as tries, so a pack parked minutes before the update
  /// came with a high count. Its hour begins at the first try here; one that is only briefly locked is waited for and taken.
  func testAHighCountOfAnOlderVersionIsNoHour() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device), protected = CloudSyncProtectedFixtureContent()
    let id = UUID().uuidString.lowercased()
    let envelope = try await protected.seal(CloudSyncPack.encode([try await reviewProtectedOperation(protected)]), blobId: id, storageClass: .secrets, purpose: .secret, epoch: 1, codec: .identity)
    let bytes = try CloudSyncCanonical.encode(envelope)
    _ = try await server.commit(.init(descriptor: .init(segmentId: id, requestId: UUID().uuidString.lowercased(), storageClass: .secrets,
      purpose: .secret, domains: ["api-key"], keyEpoch: 1, sha256: CloudSyncBytes.hash(bytes), bytes: Int64(bytes.count), opCount: 1,
      format: "td-ops-1", signature: CloudSyncBytes.base64(Data(repeating: 7, count: 64))), ciphertext: CloudSyncBytes.base64(bytes)))
    await server.lock(segments: [id])
    let (reader, store, adapter) = try await reviewProtectedClient(try scratch(), server: server, content: protected)
    _ = try await reader.pull()
    func arrived() throws -> Bool { try store.savedPasswordsArrived(source: "ai-settings", domain: "app") }
    // As the older version left it.
    try store.execute("UPDATE parked_packs SET reason=?,attempts=20,nextAt=0",
      [Data("This saved-password pack cannot be opened on this Mac (an older or unknown key).".utf8)])
    XCTAssertFalse(try arrived(), "before the first try here")
    try await reader.retryParked(domains: ["api-key"])
    XCTAssertFalse(try arrived()); XCTAssertFalse(store.savedPasswordsUnderReplacedKey())
    XCTAssertEqual(try store.rows("SELECT attempts FROM parked_packs").first?.first, Data("0".utf8), "the hour begins")
    for wait in 1...5 {
      try store.execute("UPDATE parked_packs SET nextAt=0")
      try await reader.retryParked(domains: ["api-key"])
      XCTAssertFalse(try arrived(), "wait \(wait)")
    }
    // The Mac is let in within the hour: the pack is taken.
    await server.lock(segments: [])
    try await reader.retryParked(domains: ["api-key"])
    let taken = await adapter.count()
    XCTAssertEqual(taken, 1)
    XCTAssertTrue(try store.rows("SELECT seq FROM parked_packs").isEmpty)
    XCTAssertTrue(try arrived()); XCTAssertFalse(store.savedPasswordsUnderReplacedKey())
  }

  /// 31 Dec, T8: Macs whose own clocks differ judge "the newer change" by the service's time, once it is known.
  func testTheTimeHisMacsAgreeOnIsTheServices() throws {
    let store = try makeStore(scratch())
    XCTAssertEqual(store.agreedNow(), CloudSyncBytes.now(), accuracy: 5_000)
    let now = CloudSyncBytes.now(), ahead: Int64 = 3_600_000
    try CloudSyncServiceClock.observe(store, serverTime: now + ahead, sentAt: now, receivedAt: now)
    XCTAssertEqual(store.agreedNow(), CloudSyncBytes.now() + ahead, accuracy: 5_000)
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
