import Foundation
import XCTest
@testable import TerminalDeckNativeCore

/// s64 (27 Dec 2026, his Mac mini): the clean-up of settled records walked 1,186,000 rows after every send and fetch, and
/// everybody who asked for the service's time waited for it. Which records leave their content may not change by one.
final class CloudSyncS64SettledWalkTests: XCTestCase, @unchecked Sendable {
  private var roots: [URL] = []
  private let day: Int64 = 24 * 60 * 60_000
  private let start: Int64 = 1_800_000_000_000
  override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; super.tearDown() }
  private func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudSync-s64-" + UUID().uuidString)
    roots.append(root)
    return root
  }
  private func open(_ root: URL, feed: Bool = true) throws -> CloudSyncStore {
    let store = try CloudSyncStore(root: root, subject: .init(issuer: "https://identity.test", sub: "11111111-1111-4111-8111-111111111111"))
    if feed { try store.set("baseline", "feed") }
    return store
  }
  private func op(_ id: String) throws -> CloudOperation {
    let payload = CloudValue(.object([.init("text", .string("content of " + id))]))
    return .init(v: 1, opId: id, originDevice: "device", domain: "memory", entityId: "entity-" + id, revision: id, parents: [], kind: .put,
      projectId: "p", source: .init(sourceId: "s", recordId: id), createdAt: 1000, payload: payload,
      payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(payload)))
  }
  /// A record as the store holds it; `state`: its outbox row, nil for another device's record.
  private func add(_ store: CloudSyncStore, _ id: String, verified: Bool = true, state: String? = nil, parkedOp: Bool = false) throws {
    try store.execute("INSERT INTO records(opId,bytes) VALUES (?,?)", [Data(id.utf8), try CloudSyncCanonical.encode(op(id))])
    if verified { try store.execute("INSERT INTO verified_ops(opId) VALUES (?)", [Data(id.utf8)]) }
    if let state {
      try store.execute("INSERT INTO outbox(opId,domain,entityId,parents,payloadRef,state) VALUES (?,'memory',?,x'5b5d',x'',CAST(? AS TEXT))",
        [Data(id.utf8), Data(id.utf8), Data(state.utf8)])
    }
    if parkedOp {
      try store.execute("INSERT INTO parked_ops(opId,domain,entityId,sourceId,projectId,bytes,origin,reason,conflict,attempts,nextAt,parkedAt) VALUES (?,'memory','e','s','p',x'00',x'00','r',0,0,0,0)", [Data(id.utf8)])
    }
  }
  private func full(_ store: CloudSyncStore) throws -> [String] {
    try store.rows("SELECT opId,bytes FROM records ORDER BY rowid").filter { row in
      let id = String(decoding: row[0], as: UTF8.self)
      if row[1] == (try CloudSyncCanonical.encode(op(id))) { return true }
      XCTAssertEqual(row[1], try CloudSyncCanonical.encode(CloudSyncStore.skeleton(op(id))), "either whole or its skeleton")
      return false
    }.map { String(decoding: $0[0], as: UTF8.self) }
  }
  private func marked(_ store: CloudSyncStore) throws -> [String] { try store.rows("SELECT opId FROM record_stubs ORDER BY opId").map { String(decoding: $0[0], as: UTF8.self) } }
  private func walk(_ store: CloudSyncStore) throws -> CloudSyncSettledWalk { try XCTUnwrap(try store.value(CloudSyncStore.settledWalkKey)) }

  /// Idle load (31 Dec): the confirmed records are counted whole once a run; the answer is always the table's own count.
  func testTheConfirmedRecordsAreCountedFromWhereTheLastCountStopped() throws {
    let root = try scratch(), store = try open(root)
    func whole() throws -> Int { Int(String(decoding: try store.rows("SELECT count(*) FROM verified_ops")[0][0], as: UTF8.self)) ?? -1 }
    XCTAssertEqual(try store.verifiedCount(), 0)
    for index in 0..<5 { try add(store, "a-\(index)") }
    XCTAssertEqual(try store.verifiedCount(), 5)
    XCTAssertEqual(try store.verifiedCount(), 5)
    // One that is there already is not counted twice; one taken back with its change is not counted at all.
    try store.execute("INSERT OR IGNORE INTO verified_ops(opId) VALUES (?)", [Data("a-1".utf8)])
    struct Stop: Error {}
    XCTAssertThrowsError(try store.transaction { try add(store, "b-1"); XCTAssertEqual(try store.verifiedCount(), 6); throw Stop() })
    XCTAssertEqual(try store.verifiedCount(), 5)
    for index in 0..<3 { try add(store, "c-\(index)") }
    XCTAssertEqual(try store.verifiedCount(), 8)
    XCTAssertEqual(try whole(), 8)
    XCTAssertEqual(try open(root).verifiedCount(), 8, "a new start counts whole")
  }

  func testAnOrdinaryStepLooksAtTheNewRowsOnly() throws {
    let store = try open(scratch())
    try store.transaction { for index in 0..<1_300 { try add(store, "old-\(index)") } }
    try store.stubSettledRecords(now: start)
    XCTAssertEqual(try full(store), [])
    XCTAssertEqual(try walk(store), .init(seen: 1_300, round: nil, roundStartedAt: start))
    // An old row is open again: a step that walked the store would find it.
    try store.execute("DELETE FROM record_stubs WHERE opId=?", [Data("old-3".utf8)])
    try store.execute("UPDATE records SET bytes=? WHERE opId=?", [try CloudSyncCanonical.encode(op("old-3")), Data("old-3".utf8)])
    try add(store, "new-1"); try add(store, "new-2", state: "acknowledged")
    try store.stubSettledRecords(now: start + 60_000)
    XCTAssertEqual(try full(store), ["old-3"], "both new ones, and nobody looked at the old rows")
    XCTAssertEqual(try walk(store), .init(seen: 1_302, round: nil, roundStartedAt: start))
    try store.stubSettledRecords(now: start + day)
    XCTAssertEqual(try full(store), [], "the next round reaches it")
    let plan = try store.rows("EXPLAIN QUERY PLAN " + CloudSyncStore.settledSliceQuery, [Data("0".utf8), Data("500".utf8)]).map { String(decoding: $0.last ?? Data(), as: UTF8.self) }
    XCTAssertTrue(plan.first?.contains("SEARCH v USING INTEGER PRIMARY KEY (rowid>? AND rowid<?)") == true, "\(plan)")
    XCTAssertFalse(plan.contains { $0.contains("SCAN") }, "\(plan)")
  }

  func testRecordsHeldWhenTheyWerePassedLeaveTheirContentLater() throws {
    let store = try open(scratch())
    try add(store, "queued", state: "queued"); try add(store, "parked", state: "parked"); try add(store, "retired", state: "retired")
    try add(store, "refused", parkedOp: true); try add(store, "not-read-back", verified: false, state: "acknowledged"); try add(store, "plain")
    for minute in 0..<3 { try store.stubSettledRecords(now: start + Int64(minute) * 60_000) }
    let held = ["queued", "parked", "retired", "refused", "not-read-back"]
    XCTAssertEqual(try full(store), held)
    XCTAssertEqual(try marked(store), ["plain"])
    // Still held a day later: still whole.
    try store.stubSettledRecords(now: start + day)
    XCTAssertEqual(try full(store), held)
    try store.execute("UPDATE outbox SET state='acknowledged'")
    try store.execute("DELETE FROM parked_ops")
    try store.stubSettledRecords(now: start + 2 * day)
    XCTAssertEqual(try full(store), ["not-read-back"])
    try store.execute("INSERT INTO verified_ops(opId) VALUES (?)", [Data("not-read-back".utf8)])
    try store.stubSettledRecords(now: start + 2 * day + 1)
    XCTAssertEqual(try full(store), [])
  }

  func testNothingLeavesDuringAnUnfinishedSetupOrWithoutABaseline() throws {
    let store = try open(scratch(), feed: false)
    try add(store, "a")
    try store.stubSettledRecords(now: start)
    XCTAssertEqual(try full(store), ["a"])
    try store.set("baseline", "feed"); try store.set("bootstrapInProgress", "cut")
    try store.stubSettledRecords(now: start)
    XCTAssertEqual(try full(store), ["a"])
    XCTAssertNil(try store.value(CloudSyncStore.settledWalkKey) as CloudSyncSettledWalk?, "no position is taken before it may run")
    try store.execute("DELETE FROM metadata WHERE key=?", [Data("bootstrapInProgress".utf8)])
    try store.stubSettledRecords(now: start)
    XCTAssertEqual(try full(store), [])
  }

  /// A store an earlier version walked: the position starts at its end and the round, in pieces and over restarts of the
  /// app, finds what that version left. Positions beyond the last row (a compaction renumbers) do no harm.
  func testTheRoundGoesOnAfterANewStartOfTheApp() throws {
    let root = try scratch()
    do {
      let store = try open(root)
      try store.transaction { for index in 0..<2_600 { try add(store, "r-\(index)") } }
      try store.execute("INSERT INTO record_stubs(opId) SELECT opId FROM verified_ops WHERE rowid NOT IN (7,1200,2599)")
      let left = try store.rows("SELECT opId FROM verified_ops WHERE rowid IN (7,1200,2599) ORDER BY rowid").count
      XCTAssertEqual(left, 3)
    }
    for (step, open) in [2, 2, 1, 1, 1, 0].enumerated() {
      let store = try self.open(root)
      store.settledSlicesPerStep = 1
      try store.stubSettledRecords(now: start + Int64(step))
      XCTAssertEqual(try store.rows("SELECT v.opId FROM verified_ops v WHERE v.opId NOT IN (SELECT opId FROM record_stubs)").count, open, "step \(step)")
      XCTAssertEqual(try walk(store).seen, 2_600)
    }
    let store = try open(root)
    try store.stubSettledRecords(now: start + 10)
    XCTAssertNil(try walk(store).round)
    try store.set(CloudSyncStore.settledWalkKey, CloudSyncSettledWalk(seen: 9_000_000, round: 9_000_000, roundStartedAt: start))
    try add(store, "after-a-compaction")
    try store.stubSettledRecords(now: start + 20)
    try store.stubSettledRecords(now: start + day)
    XCTAssertFalse(try full(store).contains("after-a-compaction"))
  }

  /// Every mix of the condition's inputs, 6 times over: the same rows are marked and emptied as by the walk of 0.23.7.33.
  func testTheSameRecordsAsTheOldWalk() throws {
    let states: [String?] = [nil, "queued", "parked", "retired", "acknowledged", "superseded", "left-out"]
    func build(_ store: CloudSyncStore) throws {
      try store.transaction {
        var index = 0
        for _ in 0..<6 { for state in states { for verified in [true, false] { for parked in [true, false] { for mark in [true, false] {
          let id = "m-\(index)"; index += 1
          try add(store, id, verified: verified, state: state, parkedOp: parked)
          if mark { try store.execute("INSERT INTO record_stubs(opId) VALUES (?)", [Data(id.utf8)]) }
          if index % 17 == 0 { try store.execute("UPDATE records SET bytes=x'' WHERE opId=?", [Data(id.utf8)]) }
        } } } } }
      }
    }
    let old = try open(scratch()), new = try open(scratch())
    try build(old); try build(new)
    // 31 Dec (row 27): a left-out record leaves its content too, read back or not; the old walk took only read-back ones.
    try old.execute("INSERT OR IGNORE INTO verified_ops(opId) SELECT opId FROM outbox WHERE state='left-out'")
    try oldWalk(old)
    try new.stubSettledRecords(now: start)
    let content = "SELECT opId,bytes FROM records ORDER BY opId"
    XCTAssertEqual(try new.rows(content), try old.rows(content))
    XCTAssertEqual(try marked(new), try marked(old))
    XCTAssertGreaterThan(try marked(new).count, 6 * 28)
    // The way back: the old version's walk finds nothing left on this store, and leaves it as it is.
    try oldWalk(new)
    XCTAssertEqual(try new.rows(content), try old.rows(content))
  }
  /// `stubSettledRecords` of 0.23.7.33, word for word.
  private func oldWalk(_ store: CloudSyncStore) throws {
    var cursor: Int64 = 0
    while true {
      let page = try store.rows("""
        SELECT r.rowid,r.opId,r.bytes FROM records r JOIN verified_ops v ON v.opId=r.opId
        WHERE r.rowid>CAST(? AS INTEGER) AND length(r.bytes)>0
          AND NOT EXISTS (SELECT 1 FROM record_stubs m WHERE m.opId=r.opId)
          AND NOT EXISTS (SELECT 1 FROM parked_ops p WHERE p.opId=r.opId)
          AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.opId=r.opId AND o.state IN ('queued','parked','retired'))
        ORDER BY r.rowid LIMIT 256
        """, [Data(String(cursor).utf8)])
      if page.isEmpty { return }
      try store.transaction {
        for row in page {
          let op = try JSONDecoder().decode(CloudOperation.self, from: row[2])
          let stub = try CloudSyncCanonical.encode(CloudSyncStore.skeleton(op))
          if stub != row[2] { try store.execute("UPDATE records SET bytes=? WHERE opId=?", [stub, row[1]]) }
          try store.execute("INSERT OR IGNORE INTO record_stubs(opId) VALUES (?)", [row[1]])
        }
      }
      guard let last = page.last, let next = Int64(String(decoding: last[0], as: UTF8.self)) else { return }
      cursor = next
    }
  }

  func testTheServiceTimeIsAnsweredWhileTheStoreIsHeld() throws {
    let root = try scratch(), store = try open(root)
    XCTAssertNil(CloudSyncServiceClock.serviceTime(store))
    try CloudSyncServiceClock.observe(store, serverTime: 10_000_000, sentAt: 9_000_000, receivedAt: 9_000_200)
    let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), ended = expectation(description: "the long work ended")
    DispatchQueue.global().async {
      try? store.transaction { held.signal(); _ = release.wait(timeout: .now() + 20) }
      ended.fulfill()
    }
    held.wait()
    let answered = expectation(description: "answered while the store is held")
    DispatchQueue.global().async {
      XCTAssertEqual(CloudSyncServiceClock.serviceTime(store, now: 9_000_100), 10_000_000)
      answered.fulfill()
    }
    wait(for: [answered], timeout: 5)
    release.signal()
    wait(for: [ended], timeout: 20)
    // Another store of this process on the same file learns: both answer the same, as when both read the file.
    let door = try open(root)
    XCTAssertEqual(CloudSyncServiceClock.serviceTime(door, now: 0), 999_900)
    try CloudSyncServiceClock.observe(door, serverTime: 10_000_500, sentAt: 9_000_000, receivedAt: 9_000_200)
    XCTAssertEqual(CloudSyncServiceClock.serviceTime(store, now: 0), 1_000_400)
    let saved: Int64? = try store.value("serviceClockOffset")
    XCTAssertEqual(saved, 1_000_400)
  }

  /// Not part of a run: the measurement on a big scratch store (TD_S64_STORE = its folder, made by a script).
  func testMeasureOnABigScratchStore() throws {
    guard let path = ProcessInfo.processInfo.environment["TD_S64_STORE"] else { throw XCTSkip("only for a measurement") }
    let clock = ContinuousClock()
    let store = try open(URL(fileURLWithPath: path))
    final class Probe: @unchecked Sendable { let lock = NSLock(); var stop = false, longest = Duration.zero }
    func measured(_ name: String, _ body: () throws -> Void) throws {
      let probe = Probe(), done = DispatchSemaphore(value: 0)
      Thread.detachNewThread {
        while !probe.lock.withLock({ probe.stop }) {
          let wait = clock.measure { _ = try? store.rows("SELECT 1") }
          probe.lock.withLock { probe.longest = max(probe.longest, wait) }
          usleep(200)
        }
        done.signal()
      }
      let time = try clock.measure(body)
      probe.lock.withLock { probe.stop = true }; done.wait()
      print("S64 \(name): \(time), longest wait for the lock \(probe.longest)")
    }
    if ProcessInfo.processInfo.environment["TD_S64_OLD"] != nil { for _ in 0..<2 { try measured("old walk") { try oldWalk(store) } } }
    try measured("first step") { try store.stubSettledRecords(now: start) }
    var steps = 1
    while try walk(store).round != nil { try store.stubSettledRecords(now: start); steps += 1 }
    print("S64 the round took \(steps) steps")
    try measured("step with nothing new") { try store.stubSettledRecords(now: start) }
    try store.transaction { for index in 0..<64 { try add(store, "new-\(UUID().uuidString)-\(index)") } }
    try measured("step with 64 new records") { try store.stubSettledRecords(now: start) }
    try store.transaction { for index in 0..<2_000 { try add(store, "new-\(UUID().uuidString)-\(index)") } }
    try measured("step with 2,000 new records") { try store.stubSettledRecords(now: start) }
  }
}
