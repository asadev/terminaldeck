import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// 15 Dec 2026 (SYNC-WRITES.md, part 10): an owner reads the Cloud once before it sends anything of its own. Sync refused that read
/// whenever it was busy, and code backup, project folders, routines and dev processes stood still for days.
private final class FirstReadLines: @unchecked Sendable {
  private let lock = NSLock(); private var all: [String] = []
  func add(_ line: String) { lock.withLock { all.append(line) } }
  func count(_ text: String) -> Int { lock.withLock { all.filter { $0.contains(text) }.count } }
}

extension CloudSyncTests {
  private struct FirstReadMac {
    let engine: CloudSyncEngine, store: CloudSyncStore, server: CloudSyncFixtureServer, memory: CloudSyncFixtureAdapter
    let me: CloudSyncTestIdentity, other: CloudSyncTestIdentity, root: URL
  }
  private func firstReadMac() async throws -> FirstReadMac {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7), x = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let list = try CloudSyncFixtureTrust([mac, x]), root = try scratch(), store = try makeStore(root)
    try store.set("baseline", "feed")
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(), budget: CloudSyncBudget(store: store),
      subject: subject, deviceId: mac.deviceId, epoch: 1, brainDomains: ["memory", "tasks"],
      deviceSigner: { deviceId, payload in
        guard deviceId == mac.deviceId else { throw CloudFailure.unsafeConfiguration }
        return try mac.sign(payload)
      }, trust: list)
    let memory = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("domain"))
    try await engine.register(adapter: memory)
    return .init(engine: engine, store: store, server: server, memory: memory, me: mac, other: x, root: root)
  }
  private func firstReadTask(_ index: Int, origin: String) throws -> CloudOperation {
    let base = try op(entity: "task-\(index)", origin: origin)
    return .init(v: base.v, opId: base.opId, originDevice: base.originDevice, domain: "tasks", entityId: base.entityId, revision: base.revision,
      parents: base.parents, kind: base.kind, projectId: base.projectId, rootId: base.rootId, source: base.source, createdAt: base.createdAt,
      payload: base.payload, payloadHash: base.payloadHash)
  }
  private func eventually(_ done: () async throws -> Bool) async throws {
    for _ in 0..<500 { if try await done() { return }; try await Task.sleep(for: .milliseconds(10)) }
  }

  /// Asked while a step runs: it is not refused, it waits, this Mac's own records go up meanwhile, and what the Cloud held
  /// is here when it returns. The plain fetch is still refused then, as before.
  func testAFirstReadWaitsItsTurnAndSendsGoOn() async throws {
    let m = try await firstReadMac()
    _ = try await commit([try op(entity: "first", origin: m.other.deviceId)], as: m.other, on: m.server, then: m.me)
    _ = try await commit([try op(entity: "second", origin: m.other.deviceId)], as: m.other, on: m.server, then: m.me)
    // The first pack takes its owner half a second: sync is busy with it when the first read is asked for.
    await m.memory.afterNextValidation { try? await Task.sleep(for: .milliseconds(500)) }
    await m.engine.startEvents()
    try await eventually { await !m.memory.validated().isEmpty }
    do { _ = try await m.engine.pull(); XCTFail("the plain fetch is refused while sync is busy") } catch {}
    _ = try await m.engine.enqueue([try op(entity: "mine")])
    try await m.engine.firstRead(owner: "project folders", domains: ["memory"])
    let here = await m.memory.appliedOrder()
    XCTAssertEqual(here.count, 2, "both packs of the other device are applied")
    let position = try m.store.value("brainSeq") as CloudSequence?
    XCTAssertGreaterThanOrEqual(position ?? .zero, CloudSequence(2))
    try await eventually { try m.store.queuedCount() == 0 }
    XCTAssertEqual(try m.store.queuedCount(), 0, "this Mac's own record went up")
    await m.engine.stop()
  }

  /// Packs that waited for this kind come in before its owner may send: a new Mac never sends an empty folder over an old copy.
  func testAFirstReadIsNotOverWhileOlderPacksOfItsKindWait() async throws {
    let m = try await firstReadMac()
    for index in 0..<4 { _ = try await commit([try firstReadTask(index, origin: m.other.deviceId)], as: m.other, on: m.server, then: m.me) }
    _ = try await m.engine.pull()
    XCTAssertEqual(try m.store.kindWaitingRows().count, 4)
    let tasks = try CloudSyncFixtureAdapter(root: m.root.appendingPathComponent("tasks"), domain: "tasks")
    try await m.engine.register(adapter: tasks)
    await m.engine.startEvents()
    try await m.engine.firstRead(owner: "tasks", domains: ["tasks"])
    XCTAssertEqual(try m.store.kindWaitingRows().count, 0)
    let here = await tasks.appliedOrder()
    XCTAssertEqual(here.count, 4)
    await m.engine.stop()
  }

  func testWhenAFirstReadIsThrough() {
    func through(_ target: UInt64?, at: UInt64, taken: Int = 0, rounds: Int = 0, waiting: Bool = false) -> Bool {
      CloudSyncFirstReads.isThrough(target: target.map { CloudSequence($0) }, position: CloudSequence(at), takenSince: taken,
        roundsSince: rounds, perPull: 1_024) { waiting }
    }
    XCTAssertFalse(through(nil, at: 9), "no fetch began after it asked")
    XCTAssertFalse(through(10, at: 9), "the Cloud is not read to where it ended then")
    XCTAssertTrue(through(10, at: 10))
    XCTAssertFalse(through(10, at: 12, taken: 1_023, rounds: 1, waiting: true))
    XCTAssertTrue(through(10, at: 12, taken: 1_024, waiting: true), "as many as the old read took in one go")
    XCTAssertTrue(through(10, at: 12, rounds: 2, waiting: true), "packs that cannot be opened do not hold it for ever")
    XCTAssertFalse(through(10, at: 9, taken: 5_000, rounds: 9), "never before the feed is read")
  }

  /// Sync that does not fetch at all (paused): one line when the wait is long, then "unavailable", so the owner asks again.
  func testAFirstReadHasALimitAndSaysWhenItWaitsLong() async throws {
    let m = try await firstReadMac(), lines = FirstReadLines()
    CloudSyncDiagnostics.shared.setSink { lines.add($0) }
    defer { CloudSyncDiagnostics.shared.setSink(nil) }
    await m.engine.startEvents()
    try await m.engine.setPaused(true)
    await m.engine.setFirstReadTimes(long: 50, limit: 250)
    do { try await m.engine.firstRead(owner: "routines", domains: ["memory"]); XCTFail("nothing was read") }
    catch { XCTAssertEqual(error as? CloudFailure, .unavailable) }
    XCTAssertEqual(lines.count("first read: routines has waited"), 1)
    XCTAssertEqual(lines.count("first read: routines did not get its turn in time"), 1)
    // The pause ends: the next ask gets through, and says so.
    await m.engine.setFirstReadTimes(long: CloudSyncEngine.firstReadLong, limit: CloudSyncEngine.firstReadLimit)
    try await m.engine.setPaused(false)
    try await m.engine.firstRead(owner: "routines", domains: ["memory"])
    XCTAssertEqual(lines.count("first read: routines is through"), 1)
    await m.engine.stop()
  }

  func testAStopAndACancelEndAFirstRead() async throws {
    let m = try await firstReadMac()
    await m.engine.startEvents()
    try await m.engine.setPaused(true)
    let engine = m.engine
    let cancelled = Task { try await engine.firstRead(owner: "a", domains: ["memory"]) }
    let stopped = Task { try await engine.firstRead(owner: "b", domains: ["memory"]) }
    try await Task.sleep(for: .milliseconds(50))
    cancelled.cancel()
    do { try await cancelled.value; XCTFail("cancelled") } catch { XCTAssertTrue(error is CancellationError) }
    await engine.stop()
    do { try await stopped.value; XCTFail("stopped") } catch { XCTAssertTrue(error is CancellationError) }
  }

  /// An owner that stopped is taken off: a record of its kind waits for the kind, and the fetch goes on. Before, the stopped
  /// owner answered with a cancellation and the feed stood still at that record.
  func testAWithdrawnKindWaitsInsteadOfStoppingTheFeed() async throws {
    let m = try await firstReadMac()
    let tasks = try CloudSyncFixtureAdapter(root: m.root.appendingPathComponent("tasks"), domain: "tasks")
    try await m.engine.register(adapter: tasks)
    await m.engine.withdraw(domains: ["tasks"])
    _ = try await commit([try firstReadTask(1, origin: m.other.deviceId)], as: m.other, on: m.server, then: m.me)
    _ = try await commit([try op(entity: "after", origin: m.other.deviceId)], as: m.other, on: m.server, then: m.me)
    _ = try await m.engine.pull()
    XCTAssertEqual(try m.store.kindWaitingRows().count, 1)
    let first = await tasks.appliedOrder(), other = await m.memory.appliedOrder()
    XCTAssertEqual(first.count, 0)
    XCTAssertEqual(other.count, 1, "what comes after it is applied")
    // Its owner is back: the record is taken now.
    try await m.engine.register(adapter: tasks)
    _ = try await m.engine.pull()
    let now = await tasks.appliedOrder()
    XCTAssertEqual(now.count, 1)
    XCTAssertEqual(try m.store.kindWaitingRows().count, 0)
  }

  /// Part 11: a held kind takes nothing, everything else goes on, and what waited comes when it is taken again.
  func testAHeldKindStaysInTheCloudUntilItIsTakenAgain() async throws {
    let m = try await firstReadMac()
    let tasks = try CloudSyncFixtureAdapter(root: m.root.appendingPathComponent("tasks"), domain: "tasks")
    await m.engine.hold(domains: ["tasks"])
    try await m.engine.register(adapter: tasks)
    _ = try await commit([try firstReadTask(1, origin: m.other.deviceId)], as: m.other, on: m.server, then: m.me)
    _ = try await commit([try op(entity: "after", origin: m.other.deviceId)], as: m.other, on: m.server, then: m.me)
    _ = try await m.engine.pull()
    _ = try await m.engine.pull()
    let held = await tasks.appliedOrder(), other = await m.memory.appliedOrder()
    XCTAssertEqual(held.count, 0)
    XCTAssertEqual(other.count, 1)
    XCTAssertEqual(try m.store.kindWaitingRows().count, 1, "kept, not dropped")
    await m.engine.takeAgain(domains: ["tasks"])
    _ = try await m.engine.pull()
    let now = await tasks.appliedOrder()
    XCTAssertEqual(now.count, 1)
    XCTAssertEqual(try m.store.kindWaitingRows().count, 0)
  }

  func testHoldingAKindEndsItsFirstRead() async throws {
    let m = try await firstReadMac(), engine = m.engine
    await engine.startEvents()
    try await engine.setPaused(true)
    let read = Task { try await engine.firstRead(owner: "project folders", domains: ["memory"]) }
    try await Task.sleep(for: .milliseconds(50))
    await engine.hold(domains: ["memory"])
    do { try await read.value; XCTFail("held") } catch { XCTAssertEqual(error as? CloudFailure, .unavailable) }
    await engine.stop()
  }

  /// Review of part 11 (M1): a record parked before the hold is not handed to its owner while the kind is held.
  func testAParkedRecordOfAHeldKindStaysParked() async throws {
    let m = try await firstReadMac(), record = try firstReadTask(1, origin: m.other.deviceId)
    let tasks = try CloudSyncFixtureAdapter(root: m.root.appendingPathComponent("tasks"), domain: "tasks")
    try await m.engine.register(adapter: tasks)
    await tasks.refuseWithIdReused([record.entityId])
    _ = try await commit([record], as: m.other, on: m.server, then: m.me)
    _ = try await m.engine.pull()
    func parked() throws -> String { String(decoding: try m.store.rows("SELECT count(*) FROM parked_ops")[0][0], as: UTF8.self) }
    XCTAssertEqual(try parked(), "1")
    // The cause is gone and its time has come, but the kind is on hold.
    await tasks.refuseWithIdReused([])
    try m.store.execute("UPDATE parked_ops SET nextAt=0")
    await m.engine.hold(domains: ["tasks"])
    let before = await tasks.validated().count
    _ = try await m.engine.pull()
    let after = await tasks.validated().count, none = await tasks.appliedOrder()
    XCTAssertEqual(after, before, "its owner was not asked")
    XCTAssertEqual(none.count, 0)
    XCTAssertEqual(try parked(), "1")
    await m.engine.takeAgain(domains: ["tasks"])
    _ = try await m.engine.pull()
    let here = await tasks.appliedOrder()
    XCTAssertEqual(here.count, 1)
    XCTAssertEqual(try parked(), "0")
  }
}
