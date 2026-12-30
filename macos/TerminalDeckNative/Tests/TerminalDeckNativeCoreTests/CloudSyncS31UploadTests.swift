import Foundation
import XCTest
@testable import TerminalDeckNativeCore

/// s31 (26 Dec 2026, his Mac mini: 2.9 s per pack, the service itself 1.9 s of it): the next pack waits at the service when
/// the one before it is done. Order per file, no pack twice, no gap, also after a crash: as before.
actor S31Owner: CloudDomainAdapter {
  nonisolated let inventoryRows = ["I26"]
  var ids: [String] = []
  func order() -> [String] { ids }
  func sourceInventory() -> [CloudSourceInventory] { [.init(sourceId: "s31", inventoryRow: "I26", domain: "project-folders", items: 0, bytes: 0, complete: true, blockedReasons: [])] }
  func snapshot(cut: CloudSnapshotCut) -> CloudDomainSnapshot { .init(cut: cut, operations: [], files: [], coverage: []) }
  func changes(after: String?) -> AsyncThrowingStream<CloudOperation, Error> { AsyncThrowingStream { $0.finish() } }
  func validateIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) throws -> CloudPreparedImport { .init(preparationId: UUID().uuidString.lowercased(), operations: operations, files: files) }
  func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) async throws -> CloudImportReceipt {
    ids += prepared.operations.map(\.opId)
    return .init(preparationId: prepared.preparationId, inventoryRow: "I26", results: prepared.operations.map { .init(entityId: $0.entityId, status: .applied) },
      counts: .init(domains: 1, records: prepared.operations.count, files: 0, bytes: 0, blocked: 0))
  }
  func verify(_ receipt: CloudImportReceipt) -> CloudVerification { .init(verified: true, counts: receipt.counts, reasons: []) }
}
private final class S31Crash: @unchecked Sendable {
  private let lock = NSLock()
  private var left: Int
  init(_ commits: Int) { left = commits }
  func check(_ point: CloudSyncKillPoint) throws {
    try lock.withLock { guard point == .afterCommit, left > 0 else { return }; left -= 1; if left == 0 { throw CancellationError() } }
  }
}

extension CloudSyncTests {
  var s31Mac: CloudSyncTestIdentity { CloudSyncTestIdentity(deviceId: device, seed: 7) }
  /// One piece of `file`; `version` is what the piece belongs to. `kind: .archive`: the file was removed.
  func s31Piece(_ file: String, _ index: Int, version: String, kind: CloudOperationKind = .put, bytes: Int = 600) throws -> CloudOperation {
    let payload = CloudValue(.object([.init("data", .string(Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()))]))
    let id = UUID().uuidString.lowercased()
    return .init(v: 1, opId: id, originDevice: device, domain: "project-folders", entityId: file + (kind == .put ? "/\(index)" : "/archive"), revision: id,
      parents: [], kind: kind, projectId: "fixture-project",
      source: .init(sourceId: "files", recordId: file, offset: Int64(index), rawHash: CloudSyncBytes.hash(Data(version.utf8))), createdAt: 1000,
      payload: payload, payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(payload)))
  }
  func s31Engine(_ root: URL, _ server: CloudSyncFixtureServer, _ owner: S31Owner = .init(), uploads: Int? = nil, fault: @escaping CloudSyncFault = { _ in }) async throws -> (CloudSyncEngine, CloudSyncStore) {
    let store = try makeStore(root), mac = s31Mac
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(), budget: CloudSyncBudget(store: store), subject: subject,
      deviceId: device, epoch: 1, brainDomains: ["project-folders"], deviceSigner: { _, bytes in try mac.sign(bytes) }, trust: try CloudSyncFixtureTrust([mac]), fault: fault)
    try await engine.register(adapter: owner)
    await engine.setBrainPackPlainCap(6_000) // a few small pieces per pack
    if let uploads { await engine.setUploadsUnderWay(uploads) }
    return (engine, store)
  }
  private func s31Feed(_ server: CloudSyncFixtureServer) async throws -> [CloudOperation] {
    let disk = await server.disk
    var feed: [CloudOperation] = []
    for receipt in disk.receipts.values.sorted(by: { $0.seq < $1.seq }) {
      let segment = disk.segments[receipt.segmentId]!
      let envelope = try JSONDecoder().decode(CloudContentEnvelope.self, from: CloudSyncBytes.unbase64(segment.ciphertext))
      let plain = try await makeContent().open(envelope)
      feed += try CloudSyncPack.decode(plain)
    }
    return feed
  }

  func testS31TheNextPackWaitsAtTheServiceAndOneQuestionReadsSeveralBack() async throws {
    let pieces = try (0..<200).map { try s31Piece("file-\($0)", 0, version: "1") }
    func send(_ uploads: Int) async throws -> (TimeInterval, Int) {
      let server = try CloudSyncFixtureServer(root: scratch(), device: device)
      let (engine, store) = try await s31Engine(scratch(), server)
      await engine.setUploadsUnderWay(uploads)
      if uploads == 1 { await engine.setPacksInFlight(3) }
      _ = try await engine.enqueue(pieces)
      await server.answerAfter(.milliseconds(60)); await server.oneAtATime(.milliseconds(60))
      let began = Date(), receipts = try await engine.flush(), took = Date().timeIntervalSince(began)
      XCTAssertEqual(try store.queuedCount(), 0)
      let most = await server.mostUploadsWaiting
      XCTAssertEqual(most, uploads)
      let committed = await server.packLog.filter { $0.hasPrefix("commit:") }.map { String($0.dropFirst(7)) }
      XCTAssertEqual(receipts.map(\.segmentId), committed, "acknowledged in the order they went up")
      let read = await server.packLog.filter { $0.hasPrefix("read:") }.map { String($0.dropFirst(5)) }
      XCTAssertEqual(Set(read), Set(committed), "every pack was read back")
      let feed = try await s31Feed(server)
      XCTAssertEqual(feed.map(\.opId), pieces.map(\.opId), "every piece once, in order")
      return (took, await server.changesCalls())
    }
    let (one, _) = try await send(1), (two, questions) = try await send(2), (four, _) = try await send(4)
    XCTAssertEqual(CloudSyncUploadCount.start, 2)
    XCTAssertLessThan(four, two * 1.15, "a service that takes one at a time: two uploads \(two) s, four \(four) s")
    XCTAssertLessThan(two, one * 0.75, "one upload \(one) s, two \(two) s")
    let packs = 200 / 4
    XCTAssertLessThan(questions, packs * 3 / 4, "\(questions) questions for about \(packs) packs")
  }

  /// The second of two uploads reaches the service first, again and again. Every file's pieces, versions and removal are in the
  /// feed as they were made; only packs that have nothing in common may change places.
  func testS31AnUploadThatOvertakesNeverChangesTheOrderOfAFile() async throws {
    for uploads in [2, 4] { try await s31Overtaking(uploads) }
  }
  private func s31Overtaking(_ uploads: Int) async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device)
    let (engine, store) = try await s31Engine(scratch(), server, uploads: uploads)
    var pieces: [CloudOperation] = []
    for round in 0..<6 {
      pieces += try (0..<5).map { try s31Piece("big", $0, version: "\(round)") }
      pieces += try (0..<9).map { try s31Piece("other-\(round)-\($0)", 0, version: "1") }
      if round % 2 == 1 { pieces.append(try s31Piece("big", 0, version: "\(round)", kind: .archive)) }
    }
    for start in stride(from: 0, to: pieces.count, by: 16) { _ = try await engine.enqueue(Array(pieces[start..<min(pieces.count, start + 16)])) }
    await server.roads((0..<80).map { $0 % uploads == 0 ? .milliseconds(60) : .milliseconds(5) })
    _ = try await engine.flush()
    XCTAssertEqual(try store.queuedCount(), 0)
    let feed = try await s31Feed(server)
    XCTAssertEqual(Set(feed.map(\.opId)), Set(pieces.map(\.opId)))
    XCTAssertEqual(feed.count, pieces.count, "every piece once")
    XCTAssertNotEqual(feed.map(\.opId), pieces.map(\.opId), "packs did overtake each other")
    // Per file: a version's pieces, the next version's, the removal, in the order they were made.
    func versions(_ list: [CloudOperation]) -> [String] {
      var out: [String] = []
      for op in list where op.source.recordId == "big" {
        let name = (op.kind == .put ? "" : "removed ") + (op.source.rawHash ?? "")
        if out.last != name { out.append(name) }
      }
      return out
    }
    XCTAssertEqual(versions(feed), versions(pieces))
    for entity in Set(pieces.map(\.entityId)) { XCTAssertEqual(feed.filter { $0.entityId == entity }.map(\.opId), pieces.filter { $0.entityId == entity }.map(\.opId), entity) }
  }

  func testS31ACrashOrALostAnswerBesideAnotherUploadSendsNothingTwice() async throws {
    for uploads in [2, 4] { for commits in 1...4 {
      let server = try CloudSyncFixtureServer(root: scratch(), device: device), root = try scratch()
      let pieces = try (0..<60).map { try s31Piece("file-\($0)", 0, version: "1") }
      let crash = S31Crash(commits)
      let (first, before) = try await s31Engine(root, server, uploads: uploads, fault: { try crash.check($0) })
      _ = try await first.enqueue(pieces)
      await server.oneAtATime(.milliseconds(30))
      if commits == 4 { await server.setLostACK() }
      do { _ = try await first.flush(); XCTFail("the send was stopped") } catch {}
      let taken = await server.segmentCount(), acknowledged = pieces.count - (try before.queuedCount())
      XCTAssertGreaterThanOrEqual(taken * 4 + 4, acknowledged)
      await first.stop()
      let owner = S31Owner()
      let (again, store) = try await s31Engine(root, server, owner, uploads: uploads)
      _ = try await again.pull()                                   // the new start meets its own packs in the feed first
      _ = try await again.flush()
      _ = try await again.pull()
      XCTAssertEqual(try store.queuedCount(), 0)
      XCTAssertEqual(try store.kindWaitingCount(), 0)
      let feed = try await s31Feed(server)
      XCTAssertEqual(feed.map(\.opId).sorted(), pieces.map(\.opId).sorted(), "every piece once")
      let applied = await owner.order()
      XCTAssertEqual(applied, [], "its own pieces are never handed back")
      await again.stop()
    } }
  }

  func testS31WhatMayGoBesideAnotherUpload() throws {
    typealias Touches = CloudSyncEngine.PackTouches
    let a = try s31Piece("a", 0, version: "1"), a1 = try s31Piece("a", 1, version: "1"), a2 = try s31Piece("a", 1, version: "2")
    let gone = try s31Piece("a", 0, version: "1", kind: .archive), b = try s31Piece("b", 0, version: "1")
    XCTAssertTrue(Touches([a]).apart(from: Touches([b])))
    XCTAssertTrue(Touches([a]).apart(from: Touches([a1, b])), "two pieces of one version")
    XCTAssertFalse(Touches([a]).apart(from: Touches([a2])), "another version of the file")
    XCTAssertFalse(Touches([a]).apart(from: Touches([a])), "the same record")
    XCTAssertFalse(Touches([gone]).apart(from: Touches([a1])), "a removal waits for the file's pieces")
    XCTAssertFalse(Touches([a1]).apart(from: Touches([gone, b])))
    XCTAssertFalse(Touches([a, a2]).apart(from: Touches([a1])), "two versions in one pack")
    XCTAssertFalse(Touches([]).apart(from: Touches([b])))
  }

  /// One pack is refused for good beside a good one: only its records are parked; the rest goes up and nothing is lost.
  func testS31ARefusedPackBesideAnotherParksOnlyItself() async throws { for uploads in [2, 4] {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device)
    let (engine, store) = try await s31Engine(scratch(), server, uploads: uploads)
    await server.oneAtATime(.milliseconds(20))
    let pieces = try (0..<24).map { try s31Piece("file-\($0)", 0, version: "1") }
    _ = try await engine.enqueue(pieces)
    await server.refuse(records: 1)
    let receipts = try await engine.flush()
    XCTAssertEqual(try store.queuedCount(), 0)
    let parked = Int(String(decoding: try store.rows("SELECT count(*) FROM outbox WHERE state='parked'")[0][0], as: UTF8.self))!
    XCTAssertEqual(parked, 0, "sent again one by one, the service took them")
    let feed = try await s31Feed(server)
    XCTAssertEqual(feed.map(\.opId).sorted(), pieces.map(\.opId).sorted(), "every piece once")
    XCTAssertEqual(Set(receipts.map(\.segmentId)).count, receipts.count)
  } }

  /// The owner of a full queue asks every 10 s how much waits: the number is carried on, not counted again, and is right.
  func testS31TheWaitingBytesAreCarriedOn() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device)
    let (engine, store) = try await s31Engine(scratch(), server)
    func counted() throws -> Int64 {
      Int64(String(decoding: try store.rows("SELECT coalesce(sum(length(r.bytes)),0) FROM outbox o JOIN records r ON r.opId=o.opId WHERE o.state='queued' AND o.domain=CAST('project-folders' AS BLOB)")[0][0], as: UTF8.self))!
    }
    let pieces = try (0..<120).map { try s31Piece("file-\($0)", 0, version: "1") }
    _ = try await engine.enqueue(Array(pieces[0..<60]))
    XCTAssertEqual(try store.queuedBytes(domain: "project-folders", stopAfter: 1 << 20), try counted())
    _ = try await engine.enqueue(Array(pieces[60..<120]))
    _ = try await engine.enqueue(Array(pieces[60..<70]))           // handed over twice: counted once
    XCTAssertEqual(try store.queuedBytes(domain: "project-folders", stopAfter: 1 << 20), try counted())
    XCTAssertThrowsError(try store.transaction { _ = try store.enqueue([try s31Piece("late", 0, version: "1")]); throw CloudFailure.unavailable })
    XCTAssertEqual(try store.queuedBytes(domain: "project-folders", stopAfter: 1 << 20), try counted())
    _ = try store.leaveOut(domain: "project-folders") { $0 == "file-3" }
    XCTAssertEqual(try store.queuedBytes(domain: "project-folders", stopAfter: 1 << 20), try counted())
    await engine.setSendSlice(1)                                    // stops after a pack or two
    _ = try await engine.flush()
    XCTAssertGreaterThan(try counted(), 0)
    XCTAssertEqual(try store.queuedBytes(domain: "project-folders", stopAfter: 1 << 20), try counted())
    await engine.setSendSlice(60_000)
    _ = try await engine.flush()
    XCTAssertEqual(try store.queuedBytes(domain: "project-folders", stopAfter: 1 << 20), 0)
  }
  /// The join of 26 Dec: what is parked, queued again, taken from the feed or rewritten on the disk leaves the carried number right.
  func testS31TheCarriedNumberSurvivesParkingRetryAndTheRewriteOfTheFile() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device), root = try scratch()
    let (engine, store) = try await s31Engine(root, server)
    func right(_ what: String) throws {
      let counted = Int64(String(decoding: try store.rows("SELECT coalesce(sum(length(r.bytes)),0) FROM outbox o JOIN records r ON r.opId=o.opId WHERE o.state='queued' AND o.domain=CAST('project-folders' AS BLOB)")[0][0], as: UTF8.self))!
      XCTAssertEqual(try store.queuedBytes(domain: "project-folders", stopAfter: 1 << 20), counted, what)
    }
    _ = try await engine.enqueue(try (0..<40).map { try s31Piece("file-\($0)", 0, version: "1") })
    try right("queued")
    try CloudSyncStore.compact(root: root)
    try right("rewritten")
    _ = try await engine.enqueue([try s31Piece("after", 0, version: "1")])
    try right("queued after the rewrite")
    await server.refusePacks(of: ["project-folders"])
    do { _ = try await engine.flush() } catch {}
    let parked = try store.rows("SELECT 1 FROM outbox WHERE state='parked'").count
    try right("\(parked) parked, the rest waits")
    await server.refusePacks(of: [])
    for key in ["sendStoppedUntil", "sendStopped"] { try store.execute("DELETE FROM metadata WHERE key=?", [Data(key.utf8)]) }
    try store.execute("UPDATE parked_sends SET nextAt=0")
    _ = try await engine.flush()
    XCTAssertEqual(try store.rows("SELECT 1 FROM outbox WHERE state<>'acknowledged'").count, 0)
    try right("all of it sent")
  }

  /// The rewrite of `sync.sqlite` waits for every upload under way, not only for the first one.
  func testS31TheFileIsNotRewrittenWhileTwoUploadsAreUnderWay() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device)
    let (engine, store) = try await s31Engine(scratch(), server)
    _ = try await engine.enqueue(try (0..<40).map { try s31Piece("file-\($0)", 0, version: "1") })
    await engine.setCompactMinimumFreeBytes(1)
    try store.set("insideMeasuredAt", CloudSyncBytes.now()); try store.set("insideEmptyBytes", Int64(1) << 30)
    await server.oneAtATime(.milliseconds(80))
    let sending = Task { try await engine.flush() }
    var looks = 0
    while await server.packLog.filter({ $0.hasPrefix("commit:") }).count < 8 {
      if await server.uploadsWaiting == 2 { looks += 1; let given = await engine.compactIfDue(); XCTAssertFalse(given) }
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertGreaterThan(looks, 0)
    _ = try await sending.value
    XCTAssertNil(try store.value("compactedAt") as Int64?)
    let given = await engine.compactIfDue()
    XCTAssertTrue(given, "nothing is under way any more")
    XCTAssertEqual(try store.queuedCount(), 0)
  }

  func testS31ASettingsRuleIsTheSameTheSecondTime() {
    for source in CloudBrainSettings.Source.allCases {
      for key in ["theme", "remote.port", "p1/theme", "p1/tokenPath", "hoot.home", "sidebar.pagePins.v1", "something.new", "lastSeenAt"] {
        for _ in 0..<2 { XCTAssertEqual(CloudBrainSettings.rule(source, key)?.shape, CloudBrainSettings.decidedRule(source, key)?.shape, "\(source) \(key)") }
      }
    }
  }
}
