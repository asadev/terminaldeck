import Foundation
import Synchronization
import XCTest
@testable import TerminalDeckNativeCore

/// d24 (24 Dec 2026, his Mac mini): project files went up one pack per 3.8 s, and 13,000 packs of another Mac waited while
/// about 10 a minute were taken, because the release of that Mac's history was moved back at every fetch.

private actor D24Trust: CloudDeviceTrustPort {
  let current: CloudSyncFixtureTrust
  var history: [String: CloudHistoricalDeviceKey] = [:]
  init(_ current: CloudSyncFixtureTrust) { self.current = current }
  func remember(_ id: String, key: CloudHistoricalDeviceKey) { history[id] = key }
  func trustedSigningKey(deviceId: String) async -> CloudPublicJWK? { await current.trustedSigningKey(deviceId: deviceId) }
  func historicalSigningKey(deviceId: String) -> CloudHistoricalDeviceKey? { history[deviceId] }
}

/// Takes every record after `delay` and keeps the order.
private actor D24Owner: CloudDomainAdapter {
  nonisolated let inventoryRows: [String]
  let domain: String
  var ids: [String] = []
  var delay: Duration = .zero
  init(domain: String, row: String) { self.domain = domain; inventoryRows = [row] }
  func slowDown(_ delay: Duration) { self.delay = delay }
  func order() -> [String] { ids }
  func count() -> Int { ids.count }
  func sourceInventory() -> [CloudSourceInventory] {
    [.init(sourceId: "d24-" + domain, inventoryRow: inventoryRows[0], domain: domain, items: ids.count, bytes: 0, complete: true, blockedReasons: [])]
  }
  func snapshot(cut: CloudSnapshotCut) -> CloudDomainSnapshot { .init(cut: cut, operations: [], files: [], coverage: []) }
  func changes(after: String?) -> AsyncThrowingStream<CloudOperation, Error> { AsyncThrowingStream { $0.finish() } }
  func validateIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) throws -> CloudPreparedImport {
    try CloudSyncPack.validate(operations)
    return .init(preparationId: UUID().uuidString.lowercased(), operations: operations, files: files)
  }
  func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) async throws -> CloudImportReceipt {
    if delay > .zero { try await Task.sleep(for: delay) }
    ids += prepared.operations.map(\.opId)
    return .init(preparationId: prepared.preparationId, inventoryRow: inventoryRows[0],
      results: prepared.operations.map { .init(entityId: $0.entityId, status: .applied) },
      counts: .init(domains: 1, records: prepared.operations.count, files: 0, bytes: 0, blocked: 0))
  }
  func verify(_ receipt: CloudImportReceipt) -> CloudVerification { .init(verified: true, counts: receipt.counts, reasons: []) }
}

/// Stops the app at the n-th commit: the Cloud took that pack and this Mac never saw it through.
private final class D24CrashAfterCommit: @unchecked Sendable {
  private let lock = NSLock()
  private var left: Int
  init(_ commits: Int) { left = commits }
  func check(_ point: CloudSyncKillPoint) throws {
    try lock.withLock {
      guard point == .afterCommit, left > 0 else { return }
      left -= 1
      if left == 0 { throw CancellationError() }
    }
  }
}

extension CloudSyncTests {
  private var d24Mac: CloudSyncTestIdentity { CloudSyncTestIdentity(deviceId: device, seed: 7) }
  private var d24Peer: CloudSyncTestIdentity { CloudSyncTestIdentity(deviceId: secondMac, seed: 8) }

  /// A record of `domain` holding `bytes` of data that does not compress.
  private func d24Part(_ index: Int, domain: String = "project-folders", bytes: Int, origin: String? = nil) throws -> CloudOperation {
    var chunk = Data(count: bytes)
    for offset in 0..<chunk.count { chunk[offset] = UInt8.random(in: 0...255) }
    let payload = CloudValue(.object([.init("part", .string(String(index))), .init("data", .string(chunk.base64EncodedString()))]))
    let id = UUID().uuidString.lowercased()
    return .init(v: 1, opId: id, originDevice: origin ?? device, domain: domain, entityId: domain + "/part/\(index)", revision: id,
      parents: [], kind: .put, projectId: "fixture-project", source: .init(sourceId: "d24-" + domain, recordId: "part/\(index)"),
      createdAt: 1000, payload: payload, payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(payload)))
  }
  private func d24Engine(_ root: URL, server: CloudSyncFixtureServer, trust: D24Trust, owners: [D24Owner],
                         fault: @escaping CloudSyncFault = { _ in }) async throws -> (CloudSyncEngine, CloudSyncStore) {
    let store = try makeStore(root), mac = d24Mac
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1, brainDomains: Set(owners.map(\.domain)),
      deviceSigner: { _, bytes in try mac.sign(bytes) }, trust: trust, fault: fault)
    for owner in owners { try await engine.register(adapter: owner) }
    // These tests are about read-backs beside ONE upload; two uploads: CloudSyncS31UploadTests.
    await engine.setUploadsUnderWay(1)
    await engine.setPacksInFlight(3)
    return (engine, store)
  }
  private func d24Enqueue(_ operations: [CloudOperation], _ engine: CloudSyncEngine, by size: Int = 16) async throws {
    for start in stride(from: 0, to: operations.count, by: size) {
      _ = try await engine.enqueue(Array(operations[start..<min(operations.count, start + size)]))
    }
  }

  /// U1: while more than 512 project-file parts wait, no pack of another one-time backlog goes; his memory goes first, a
  /// backlog of his chats keeps its turn, and the Code backup goes after the last project file.
  func testD24ProjectFilePartsGoBeforeEveryOtherBacklogWhileManyWait() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device)
    let trust = D24Trust(try CloudSyncFixtureTrust([d24Mac]))
    let kinds = [("brain/memory/i02", "I02"), ("brain/files/i20", "I20"), ("project", "I01"), ("project-folders", "I26"), ("backup", "I23")]
    let (engine, store) = try await d24Engine(scratch(), server: server, trust: trust, owners: kinds.map { D24Owner(domain: $0.0, row: $0.1) })
    try await d24Enqueue([d24Part(0, domain: "backup", bytes: 30)], engine)
    try await d24Enqueue((0..<600).map { try d24Part($0, domain: "project", bytes: 30) }, engine, by: 128)
    try await d24Enqueue((0..<600).map { try d24Part($0, domain: "brain/files/i20", bytes: 30) }, engine, by: 128)
    try await d24Enqueue((0..<1_100).map { try d24Part($0, bytes: 30) }, engine, by: 128)
    try await d24Enqueue((0..<3).map { try d24Part($0, domain: "brain/memory/i02", bytes: 30) }, engine)
    var order: [String] = [], partsWhenOthersWent: [Int] = []
    while order.count < 40 {
      let next = try await engine.nextPending(Set(kinds.map(\.0)))
      guard let domain = next.first?.domain else { break }
      let parts = try store.queuedCounts()["project-folders"] ?? 0
      if domain == "project" { partsWhenOthersWent.append(parts) }
      if domain == "backup" { XCTAssertEqual(parts, 0, "the Code backup waits for every project file") }
      order.append(domain)
      try store.transaction {
        for operation in next where operation.domain == domain {
          try store.execute("UPDATE outbox SET state='acknowledged' WHERE opId=?", [Data(operation.opId.utf8)])
        }
      }
    }
    XCTAssertEqual(try store.queuedCount(), 0)
    XCTAssertEqual(order.first, "brain/memory/i02", "his memory is still ahead: \(order)")
    XCTAssertTrue(order.dropFirst().prefix(3).contains("project-folders"), "\(order)")
    XCTAssertTrue(order.dropFirst().prefix(3).contains("brain/files/i20"), "a backlog of his chats keeps its turn: \(order)")
    XCTAssertFalse(partsWhenOthersWent.isEmpty)
    XCTAssertTrue(partsWhenOthersWent.allSatisfy { $0 <= CloudSyncEngine.bulkQueuedRows }, "\(partsWhenOthersWent)")
    XCTAssertEqual(order.last, "backup", "\(order)")
  }

  /// 25 Dec: five full-size file pieces (32 KB each) fit one pack; every pack held four, a fifth of each upload unused.
  func testD25AFullPackHoldsFiveFilePieces() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device)
    let (engine, store) = try await d24Engine(scratch(), server: server, trust: D24Trust(try CloudSyncFixtureTrust([d24Mac])),
      owners: [D24Owner(domain: "project-folders", row: "I26")])
    let parts = try (0..<20).map { try d24Part($0, bytes: 32_768) }
    try await d24Enqueue(parts, engine)
    _ = try await engine.flush()
    XCTAssertEqual(try store.queuedCount(), 0)
    let packs = await server.disk.segments.values.map(\.descriptor)
    XCTAssertEqual(packs.map(\.opCount).sorted(), [5, 5, 5, 5])
    XCTAssertTrue(packs.allSatisfy { $0.bytes <= 250_000 }, "\(packs.map(\.bytes))")
  }

  /// U2: 200 small parts over a road of 300 ms per answer go up in under 60 % of the one-at-a-time time. Every pack is
  /// read back before it counts as sent, at most two are on their way, and they are acknowledged in commit order.
  /// U7: where a read-back takes several commits, as on the real service, three on the way are faster than two, with the
  /// same order and the same full read-back of every pack.
  func testD24PacksOnTheWayAreFasterAndEachIsReadBackInOrder() async throws {
    // Proves that packs overlap and are each read back in order. Packing speed is not its subject: an unoptimised build packs real-size parts too slowly for that.
    let all = try (0..<200).map { try d24Part($0, bytes: 512) }
    func send(_ packsInFlight: Int, _ parts: [CloudOperation], download: Duration? = nil) async throws -> TimeInterval {
      let server = try CloudSyncFixtureServer(root: scratch(), device: device)
      let (engine, store) = try await d24Engine(scratch(), server: server, trust: D24Trust(try CloudSyncFixtureTrust([d24Mac])),
        owners: [D24Owner(domain: "project-folders", row: "I26")])
      await engine.setPacksInFlight(packsInFlight)
      await engine.setBrainPackPlainCap(5_600)  // four small parts per pack, as many packs as with real-size parts
      await engine.setSendSlice(15 * 60_000)    // all parts in one step: one at a time takes longer than the app's minute
      try await d24Enqueue(parts, engine)
      await server.answerAfter(.milliseconds(300), download: download)
      let began = Date()
      let receipts = try await engine.flush()
      let took = Date().timeIntervalSince(began)
      XCTAssertEqual(try store.queuedCount(), 0)
      let log = await server.packLog
      var onTheirWay = Set<String>(), most = 0
      for line in log {
        if line.hasPrefix("commit:") { onTheirWay.insert(String(line.dropFirst(7))); most = max(most, onTheirWay.count) }
        else { onTheirWay.remove(String(line.dropFirst(5))) }
      }
      XCTAssertTrue(onTheirWay.isEmpty, "every pack was read back")
      XCTAssertLessThanOrEqual(most, packsInFlight, "at most \(packsInFlight) packs on their way")
      XCTAssertEqual(most, packsInFlight, "the next packs go while earlier ones are read back")
      let committed = log.filter { $0.hasPrefix("commit:") }.map { String($0.dropFirst(7)) }
      XCTAssertEqual(receipts.map(\.segmentId), committed, "acknowledged in the order they were committed")
      XCTAssertEqual(receipts.map(\.seq), receipts.map(\.seq).sorted())
      let sealed = try store.rows("SELECT segmentId FROM segments ORDER BY rowid").map { String(decoding: $0[0], as: UTF8.self) }
      XCTAssertEqual(sealed, committed, "and in the order they were made")
      let ops = await server.disk.segments.values.reduce(0) { $0 + $1.descriptor.opCount }
      XCTAssertEqual(ops, parts.count, "every part once")
      return took
    }
    let one = try await send(1, all), two = try await send(2, all)
    XCTAssertLessThan(two, one * 0.6, "one at a time \(one) s, two on the way \(two) s")
    XCTAssertGreaterThanOrEqual(CloudSyncEngine.packsInFlightDefault, 3)
    let some = Array(all.prefix(75)), slow = Duration.milliseconds(900)
    let pair = try await send(2, some, download: slow), three = try await send(3, some, download: slow)
    XCTAssertLessThan(three, pair * 0.85, "two on the way \(pair) s, three \(three) s")
  }

  /// U2: the app stops just after the Cloud took pack N+1 (U7: and N+2), while pack N was still being read back. None counts
  /// as sent; the next start sends them again under their own ids, and the Cloud holds every part once.
  func testD24ACrashAfterTheSecondCommitSendsNothingTwice() async throws { try await d24Crash(afterCommits: 2) }
  func testD24ACrashAfterTheThirdCommitSendsNothingTwice() async throws { try await d24Crash(afterCommits: 3) }
  private func d24Crash(afterCommits commits: Int) async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device), root = try scratch()
    let trust = D24Trust(try CloudSyncFixtureTrust([d24Mac]))
    let parts = try (0..<20).map { try d24Part($0, bytes: 32 * 1024) }
    let crash = D24CrashAfterCommit(commits)
    let (first, before) = try await d24Engine(root, server: server, trust: trust, owners: [D24Owner(domain: "project-folders", row: "I26")],
      fault: { try crash.check($0) })
    try await d24Enqueue(parts, first)
    await server.answerAfter(.milliseconds(200))
    do { _ = try await first.flush(); XCTFail("the send was stopped") } catch {}
    let taken = await server.segmentCount()
    XCTAssertEqual(taken, commits, "the Cloud has every pack sent so far")
    XCTAssertEqual(try before.queuedCount(), parts.count, "none was confirmed, so none counts as sent")
    await first.stop()
    await server.answerAfter(nil)

    let owner = D24Owner(domain: "project-folders", row: "I26")
    let (again, store) = try await d24Engine(root, server: server, trust: trust, owners: [owner])
    _ = try await again.flush()
    XCTAssertEqual(try store.queuedCount(), 0)
    let segments = await server.disk.segments.values.map(\.descriptor)
    XCTAssertEqual(segments.reduce(0) { $0 + $1.opCount }, parts.count, "every part once")
    XCTAssertEqual(segments.count, try store.rows("SELECT segmentId FROM segments").count, "no pack was made again")
    let applied = await owner.order()
    XCTAssertEqual(applied, [], "its own parts are never handed back to this Mac")
  }

  /// The app stops after the third commit; `first` is over and a new start reads the feed before it sends anything.
  private func d24RestartAfterThree(_ domain: String, parts: [CloudOperation]) async throws
    -> (engine: CloudSyncEngine, store: CloudSyncStore, owner: D24Owner, server: CloudSyncFixtureServer) {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device), root = try scratch()
    let trust = D24Trust(try CloudSyncFixtureTrust([d24Mac])), crash = D24CrashAfterCommit(3)
    let (first, _) = try await d24Engine(root, server: server, trust: trust, owners: [D24Owner(domain: domain, row: "I26")],
      fault: { try crash.check($0) })
    try await d24Enqueue(parts, first, by: 128)
    await server.answerAfter(.milliseconds(200))
    do { _ = try await first.flush(); XCTFail("the send was stopped") } catch {}
    await first.stop()
    let taken = await server.segmentCount()
    XCTAssertEqual(taken, 3, domain)
    await server.answerAfter(nil)
    let owner = D24Owner(domain: domain, row: "I26")
    let (engine, store) = try await d24Engine(root, server: server, trust: trust, owners: [owner])
    _ = try await engine.pull()
    let applied = await owner.order()
    XCTAssertEqual(applied, [], "\(domain): packs of this Mac wait for their acknowledgement, not for its adapter")
    XCTAssertEqual(try store.kindWaitingCount(), 3, domain)
    return (engine, store, owner, server)
  }
  private func d24Notes(_ store: CloudSyncStore) throws -> [String] {
    try store.rows("SELECT key FROM metadata").map { String(decoding: $0[0], as: UTF8.self) }
      .filter { $0.hasPrefix("sent-once:") || $0.hasPrefix("sent-overlapping:") || $0.hasPrefix("pending-own-feed:") }
  }

  /// U9: three packs went up and the app stopped before any was read back. The next start meets them in the feed before and
  /// beside its send: none reaches the adapter, each is acknowledged once, and no waiting row and no note is left. Also for
  /// a one-time backlog of another kind, which the new start does not know as a backlog yet.
  func testD24ThreeSentPacksMetInTheFeedAfterARestartWaitForTheirAcknowledgement() async throws {
    let files = try (0..<20).map { try d24Part($0, bytes: 32 * 1024) }
    let backlog = try (0..<600).map { try d24Part($0, domain: "project", bytes: 30) }
    for (domain, parts) in [("project-folders", files), ("project", backlog)] {
      let (engine, store, owner, server) = try await d24RestartAfterThree(domain, parts: parts)
      await server.answerAfter(.milliseconds(100))
      try await engine.setPaused(false)                            // a fetch is asked for beside the send
      let receipts = try await engine.flush()
      _ = try await engine.pull()
      let applied = await owner.order()
      XCTAssertEqual(applied, [], "\(domain): nothing of this Mac's own is handed back to it")
      XCTAssertEqual(Set(receipts.map(\.segmentId)).count, receipts.count, "\(domain): each acknowledged once")
      XCTAssertEqual(receipts.count, try store.rows("SELECT segmentId FROM segments WHERE receipt IS NOT NULL").count, domain)
      XCTAssertEqual(try store.queuedCount(), 0, domain)
      XCTAssertEqual(try store.kindWaitingCount(), 0, domain)
      XCTAssertEqual(try d24Notes(store), [], domain)
      let sent = await server.disk.segments.values.reduce(0) { $0 + $1.descriptor.opCount }
      XCTAssertEqual(sent, parts.count, "\(domain): every part once")
      await engine.stop()
    }
  }

  /// U9: one of the three will never be sent again (retired). Its feed entry stops waiting and takes the ordinary path; the
  /// two others still wait for their own acknowledgement.
  func testD24ARetiredSentPackDoesNotWaitInTheFeedForEver() async throws {
    let parts = try (0..<20).map { try d24Part($0, bytes: 32 * 1024) }
    let (engine, store, owner, server) = try await d24RestartAfterThree("project-folders", parts: parts)
    let packs = try store.rows("SELECT segmentId,operationIds FROM segments ORDER BY rowid")
    _ = try await engine.pull()                                  // a quiet look first: nothing to take while all three wait
    try await engine.retirePack(String(decoding: packs[1][0], as: UTF8.self))
    _ = try await engine.pull()
    let applied = await owner.order()
    XCTAssertEqual(applied, try JSONDecoder().decode([String].self, from: packs[1][1]), "only the retired pack")
    XCTAssertEqual(try store.kindWaitingCount(), 2)
    _ = try await engine.flush()
    XCTAssertEqual(try store.queuedCount(), 0)
    XCTAssertEqual(try store.kindWaitingCount(), 0)
    let sent = await server.disk.segments.values.reduce(0) { $0 + $1.descriptor.opCount }
    XCTAssertEqual(sent, parts.count, "every part once")
    await engine.stop()
  }

  /// U2: a pack whose bytes come back different is never acknowledged, and neither is the pack after it.
  func testD24APackThatReadsBackWrongIsNotAcknowledged() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device)
    let (engine, store) = try await d24Engine(scratch(), server: server, trust: D24Trust(try CloudSyncFixtureTrust([d24Mac])),
      owners: [D24Owner(domain: "project-folders", row: "I26")])
    let parts = try (0..<20).map { try d24Part($0, bytes: 32 * 1024) }
    try await d24Enqueue(parts, engine)
    await server.setCorruption(Data([1, 2, 3]))
    do { _ = try await engine.flush(); XCTFail("wrong bytes end the send") } catch {}
    XCTAssertEqual(try store.queuedCount(), parts.count)
    XCTAssertTrue(try store.rows("SELECT segmentId FROM segments WHERE receipt IS NOT NULL").isEmpty)
    await server.setCorruption(nil)
    _ = try await engine.flush()
    XCTAssertEqual(try store.queuedCount(), 0)
    let ops = await server.disk.segments.values.reduce(0) { $0 + $1.descriptor.opCount }
    XCTAssertEqual(ops, parts.count, "every part once")
  }

  /// `count` packs of a peer stand on the waiting list and this Mac read the feed past them (as after a first arrival).
  private func d24Wait(_ count: Int, as identity: CloudSyncTestIdentity, server: CloudSyncFixtureServer, store: CloudSyncStore) async throws -> [String] {
    var ids: [String] = []
    for index in 0..<count {
      let operation = try d24Part(index, bytes: 30, origin: identity.deviceId)
      ids.append(operation.opId)
      _ = try await commit([operation], as: identity, on: server, then: d24Mac)
      try store.waitForKind(seq: CloudSequence(UInt64(index + 1)), storageClass: .brain, deviceId: identity.deviceId, domains: ["project-folders"])
    }
    try store.set("brainSeq", CloudSequence(UInt64(count)))
    try store.set("headSeq", CloudSequence(UInt64(count)))
    return ids
  }

  /// U3, the fault of 24 Dec: packs of one Mac stood on the waiting list AND in that Mac's release. The release never took
  /// them off the list, the catch-up handed an applied one back, and the release moved back to it at every fetch.
  func testD24AReleaseNeverMovesBackAndClearsTheWaitingList() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device)
    let trust = D24Trust(try CloudSyncFixtureTrust([d24Mac]))
    await trust.remember(d24Peer.deviceId, key: .init(key: try d24Peer.jwk(), registeredAt: 1, stoppedAt: 2_000))
    let owner = D24Owner(domain: "project-folders", row: "I26")
    let (engine, store) = try await d24Engine(scratch(), server: server, trust: trust, owners: [owner])
    let history = try await d24Wait(30, as: d24Peer, server: server, store: store)
    try store.hold(deviceId: d24Peer.deviceId, seq: CloudSequence(1), storageClass: .brain, domains: ["project-folders"], operations: 1)
    var position: UInt64 = 0, pulls = 0
    while try !store.heldRows().isEmpty || store.kindWaitingCount() > 0, pulls < 60 {
      _ = try await engine.debugPull(slice: 0)
      pulls += 1
      // An earlier build left the row of a pack it had already applied.
      if pulls == 5 {
        try store.waitForKind(seq: CloudSequence(1), storageClass: .brain, deviceId: d24Peer.deviceId, domains: ["project-folders"])
      }
      if let first = try store.heldRow(d24Peer.deviceId)?.firstSeq, let now = UInt64(first.rawValue) {
        XCTAssertGreaterThanOrEqual(now, position, "the release never moves back (pull \(pulls))")
        position = now
        // Every pack the release passed is off the list (but the row put back above, until the next fetch).
        if pulls != 5 { XCTAssertEqual(try store.kindWaitingCount(), 30 - Int(now) + 1, "pull \(pulls)") }
      }
    }
    let applied = await owner.order()
    XCTAssertEqual(applied, history, "every pack once, in feed order")
    XCTAssertEqual(try store.kindWaitingCount(), 0)
    XCTAssertTrue(try store.heldRows().isEmpty)
    XCTAssertLessThanOrEqual(pulls, 32, "each fetch took at least one new pack")
  }

  /// U3: rows an earlier build left for packs it had applied go at the first fetch, without a request for them.
  func testD24WaitingRowsOfAppliedPacksAreCleared() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device)
    let owner = D24Owner(domain: "project-folders", row: "I26")
    let (engine, store) = try await d24Engine(scratch(), server: server, trust: D24Trust(try CloudSyncFixtureTrust([d24Mac, d24Peer])), owners: [owner])
    let history = try await d24Wait(6, as: d24Peer, server: server, store: store)
    let segments = await server.disk.receipts.values
    for receipt in segments where receipt.seq <= CloudSequence(4) {
      try store.execute("INSERT INTO applied(segmentId,seq,digest) VALUES (?,?,?)",
        [Data(receipt.segmentId.utf8), Data(receipt.seq.rawValue.utf8), Data(receipt.receipt.sha256.utf8)])
    }
    _ = try await engine.pull()
    XCTAssertEqual(try store.kindWaitingCount(), 0)
    let applied = await owner.order(), downloads = await server.segmentDownloads
    XCTAssertEqual(applied, Array(history.suffix(2)), "only the two that were never applied")
    XCTAssertEqual(downloads, 2)
  }

  /// U3: 500 waiting packs whose applies take time, beside a send of 50 packs. A turn costs the send its
  /// share and the pack it is on, a whole gap of sending follows each turn, and at least 3x more waiting packs are taken than
  /// by the rule before (one per turn). One fifth of real time (a 2-s gap, a 0.8-s share).
  /// 26 Dec: it was "within 1.5x its time alone". A turn's cost is fixed, so that ratio rises when sending itself gets
  /// faster: 4 turns beside a send of 6.9 s are 1.46x by the shares alone (measured 1.51x, 0.89 s per turn).
  func testD24WaitingPacksGetABiggerShareBesideASend() async throws {
    let gap: TimeInterval = 2, share: TimeInterval = 0.8
    func run(waiting: Int, over: Int) async throws -> (took: TimeInterval, applied: Int, turns: Int) {
      let server = try CloudSyncFixtureServer(root: scratch(), device: device)
      let owner = D24Owner(domain: "project-folders", row: "I26")
      let (engine, store) = try await d24Engine(scratch(), server: server, trust: D24Trust(try CloudSyncFixtureTrust([d24Mac, d24Peer])), owners: [owner])
      if waiting > 0 { _ = try await d24Wait(waiting, as: d24Peer, server: server, store: store) }
      await owner.slowDown(.milliseconds(50))
      await engine.setScheduledSlice(gap)
      await engine.setBacklogShare(over: over, seconds: share)
      await engine.setBrainPackPlainCap(60_000)                    // one real-size part per pack: 50 packs
      try await d24Enqueue((0..<50).map { try d24Part(1_000 + $0, bytes: 32 * 1024) }, engine)
      await server.answerAfter(.milliseconds(100))
      try await engine.setPaused(false)                            // a fetch is asked for as well
      let began = Date()
      let sending = Task { try await engine.flush() }
      while try store.queuedCount() > 0, Date().timeIntervalSince(began) < 90 { try await Task.sleep(for: .milliseconds(5)) }
      let took = Date().timeIntervalSince(began), applied = await owner.count()
      let turns = await engine.debugIncomingTurnsBesideSend
      XCTAssertEqual(try store.queuedCount(), 0)
      _ = try await sending.value
      return (took, applied, turns)
    }
    let alone = try await run(waiting: 0, over: 100)
    let before = try await run(waiting: 500, over: .max)
    let now = try await run(waiting: 500, over: 100)
    print("d24 share: alone \(alone), before \(before), now \(now)")
    XCTAssertGreaterThan(before.applied, 0)
    XCTAssertGreaterThanOrEqual(now.applied, 3 * before.applied, "taken beside the send: \(now.applied), before \(before.applied)")
    XCTAssertLessThanOrEqual(now.turns, Int(now.took / (gap + share)) + 1, "a whole gap of sending follows each turn: \(now)")
    XCTAssertLessThan(now.took - alone.took, Double(now.turns) * (share + 0.5),
      "\(now.turns) turns; the send alone \(alone.took) s, with the waiting packs \(now.took) s")
  }

  /// U4: the three routes that put the sealed lists pass, exactly as named; removing the account's list does not.
  func testD24TheSealedListRoutesPassAndNothingElseDoes() {
    for path in ["/shelf/sealed/missing", "/shelf/sealed/pieces", "/shelf/sealed/index", "/shelf", "/shelf/list?kind=chats"] {
      XCTAssertTrue(CloudSyncTransport.isShelfPath(path), path)
    }
    for path in ["/shelf/sealed/clear", "/shelf/sealed/other", "/shelf/sealed", "/shelf/sealed/", "/shelf/sealed/index/", "/shelf/sealed/index?kind=x",
                 "/shelf/sealed/../list", "/shelf/sealed/pieces#x"] {
      XCTAssertFalse(CloudSyncTransport.isShelfPath(path), path)
    }
  }
  /// The whole sealed list is one call: the service takes 6 MiB for it, and only for it.
  func testD24TheSealedListMayBeAsLargeAsTheServiceTakes() async throws {
    XCTAssertEqual(CloudSyncTransport.shelfBodyLimit("/shelf/sealed/index"), 6 * 1024 * 1024)
    XCTAssertEqual(CloudSyncTransport.shelfBodyLimit("/shelf/files"), 1_500_000)
    for path in ["/shelf/sealed/pieces", "/shelf/sealed/missing", "/shelf", "/shelf/list", "/shelf/texts", "/shelf/sealed/index?kind=x"] {
      XCTAssertEqual(CloudSyncTransport.shelfBodyLimit(path), 1024 * 1024, path)
    }
    let store = try CloudSyncStore(root: scratch(), subject: .init(issuer: "https://identity.test", sub: "11111111-1111-4111-8111-111111111111"))
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [D24ShelfHTTP.self]
    let endpoint = try CloudSyncEndpoint(base: URL(string: "https://shelf.test/v1")!, environment: .test, objectHosts: ["shelf.test"])
    let transport = try CloudSyncTransport(fixtureEndpoint: endpoint, auth: CloudSyncFixtureAuth(), signer: { _ in "" },
      store: store, budget: CloudSyncBudget(store: store), fixtureSession: URLSession(configuration: config))
    let list = Data(count: 1_500_000)
    let answered = try await transport.shelf(method: "POST", path: "/shelf/sealed/index", body: list)
    XCTAssertEqual(answered.status, 200)
    do { _ = try await transport.shelf(method: "POST", path: "/shelf/sealed/pieces", body: list); XCTFail("over its own bound") }
    catch { XCTAssertEqual(error as? CloudFailure, .invalidRequest) }
    do { _ = try await transport.shelf(method: "POST", path: "/shelf/sealed/index", body: Data(count: 6 * 1024 * 1024 + 1)); XCTFail("over the service's bound") }
    catch { XCTAssertEqual(error as? CloudFailure, .invalidRequest) }
  }
  /// 31 Dec: the list and the chats' calls get time for their size, a small one and every other shelf call the ordinary limits.
  func testTheSealedListGetsTimeForItsSize() async throws {
    XCTAssertEqual(CloudSyncTransport.sizedTimeLimit("/shelf/sealed/index", bytes: 2_219_112), 271)
    XCTAssertEqual(CloudSyncTransport.sizedTimeLimit("/shelf/sealed/index", bytes: 6 * 1024 * 1024), 540)
    XCTAssertNil(CloudSyncTransport.sizedTimeLimit("/shelf/sealed/index", bytes: 400_000))
    XCTAssertNil(CloudSyncTransport.sizedTimeLimit("/shelf/sealed/pieces", bytes: 900_000))
    for path in ["/chats/tick", "/chats/piece", "/chats/snap"] { XCTAssertEqual(CloudSyncTransport.sizedTimeLimit(path, bytes: 4_000_000), 489, path) }
    XCTAssertNil(CloudSyncTransport.sizedTimeLimit("/chats/head", bytes: 4_000_000))
    let store = try CloudSyncStore(root: scratch(), subject: .init(issuer: "https://identity.test", sub: "11111111-1111-4111-8111-111111111111"))
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [D24ShelfHTTP.self]
    let endpoint = try CloudSyncEndpoint(base: URL(string: "https://shelf.test/v1")!, environment: .test, objectHosts: ["shelf.test"])
    let transport = try CloudSyncTransport(fixtureEndpoint: endpoint, auth: CloudSyncFixtureAuth(), signer: { _ in "" },
      store: store, budget: CloudSyncBudget(store: store), fixtureSession: URLSession(configuration: config))
    D24ShelfHTTP.limits.withLock { $0 = [] }
    _ = try await transport.shelf(method: "POST", path: "/shelf/sealed/index", body: Data(count: 2_219_112))
    _ = try await transport.shelf(method: "POST", path: "/shelf/sealed/index", body: Data(count: 1_000))
    // His chats: a large piece the same, the usual small tick the ordinary limit.
    _ = try await transport.chats(method: "POST", path: "/chats/piece", body: Data(count: 4_000_000))
    _ = try await transport.chats(method: "POST", path: "/chats/tick", body: Data(count: 2_000))
    XCTAssertEqual(D24ShelfHTTP.limits.withLock { $0 }, [271, 60, 489, 60])
  }
  /// The Code backup goes up last, so its files must not fill the staging bound: two parts are taken, the third waits without
  /// a word on the page, and a chat page's file and an arriving file still fit. With nothing staged any size is taken.
  /// Small files; the bound holds four of them and the backup leaves one and a half free (his Mac: 256 MB and 64 MB).
  func testD24TheCodeBackupLeavesRoomForChatsAndArrivingFiles() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device), chats = "brain/files/i20"
    func handover(_ domain: String) async throws -> (CloudOperation, CloudLocalBlob) {
      let (file, _) = try await sealedAttachment(root: scratch()), record = try referencing(file)
      return (.init(v: 1, opId: record.opId, originDevice: device, domain: domain, entityId: record.entityId, revision: record.revision,
        parents: [], kind: record.kind, source: record.source, createdAt: record.createdAt, payload: record.payload,
        payloadHash: record.payloadHash), file)
    }
    // Another computer of his sent a record with a file.
    let (publisher, _, _) = try await stagingEngine(scratch(), server: server, staging: .init(freeBytes: { _ in nil }))
    let arriving = try await handover("memory")
    _ = try await publisher.enqueue([arriving.0], files: [arriving.1])
    _ = try await publisher.flush()

    let size = arriving.1.bytes
    var staging = CloudSyncStaging(maximumStagedBytes: 4 * size + 64, freeBytes: { _ in nil })
    XCTAssertEqual(staging.backupHeadroomBytes, 64 * 1024 * 1024)
    staging.backupHeadroomBytes = size + size / 2
    let (client, store, adapter) = try await stagingEngine(scratch(), server: server, staging: staging, domains: ["memory", "backup", chats])
    for _ in 0..<2 {
      let part = try await handover("backup")
      _ = try await client.enqueue([part.0], files: [part.1])
    }
    let third = try await handover("backup")
    do { _ = try await client.enqueue([third.0], files: [third.1]); XCTFail("the third part waits") }
    catch { XCTAssertEqual(error as? CloudFailure, .unavailable) }
    XCTAssertEqual(try store.stagedBytes(), 2 * size)
    XCTAssertNil(try store.value("stagingPaused") as String?, "nothing of his waits, so the page says nothing")
    let page = try await handover(chats)
    _ = try await client.enqueue([page.0], files: [page.1])
    XCTAssertEqual(try store.stagedBytes(), 3 * size, "a chat page's file is still taken")
    _ = try await client.pull()
    let applied = await adapter.count()
    XCTAssertEqual(applied, 1, "an arriving file still has room")
    XCTAssertNil(try store.value("downloadPaused") as String?)

    // A first copy in one piece, larger than the bound less the room: taken while nothing is staged, the next one waits.
    staging.backupHeadroomBytes = 4 * size
    let (empty, _, _) = try await stagingEngine(scratch(), server: server, staging: staging, domains: ["memory", "backup"])
    let whole = try await handover("backup"), next = try await handover("backup")
    _ = try await empty.enqueue([whole.0], files: [whole.1])
    do { _ = try await empty.enqueue([next.0], files: [next.1]); XCTFail("the next copy waits") }
    catch { XCTAssertEqual(error as? CloudFailure, .unavailable) }
  }
}

/// Answers every request 200 with an empty object.
private final class D24ShelfHTTP: URLProtocol, @unchecked Sendable {
  static let limits = Mutex<[TimeInterval]>([])
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    Self.limits.withLock { $0.append(request.timeoutInterval) }
    guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil) else { return }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data("{}".utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}
