import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// 15 Dec (SYNC-CPU.md): after each minute of sending the MacBook held the sync core for two to three minutes, because the
/// fetch that followed asked every owner, the saved-password owners too, to read all they hold; and the line at the
/// bottom had every owner counted every two seconds.
final class CloudSyncCPUTests: XCTestCase, @unchecked Sendable {
  private final class Clock: @unchecked Sendable {
    private let lock = NSLock(); private var time: UInt64 = 1_000_000_000
    func now() -> UInt64 { lock.withLock { time } }
    func advance(_ seconds: Double) { lock.withLock { time += UInt64(seconds * 1_000_000_000) } }
  }
  private actor Reads { var count = 0; func add() -> Int { count += 1; return count } }

  func testAnOwnersCountIsReadAtItsOwnPace() async throws {
    let clock = Clock(), reads = Reads()
    let pace = CloudReleasedProgressPace({
      let n = await reads.add()
      clock.advance(n == 1 ? 0.1 : 4)  // what the read took
      return [try .init(kind: .rules, here: Int64(n))]
    }, clock: { clock.now() })
    func here() async throws -> Int64? { try await pace.rows().first?.counts.arrivedItems.value }
    for _ in 0..<5 { let value = try await here(); XCTAssertEqual(value, 1); clock.advance(1.9) }
    clock.advance(1)
    let second = try await here()
    XCTAssertEqual(second, 2, "read again after ten seconds")
    // That one took 4 s: the next read waits 80 s.
    clock.advance(79); let held = try await here(); XCTAssertEqual(held, 2)
    clock.advance(2); let third = try await here(); XCTAssertEqual(third, 3)
  }

  func testAFailedCountIsAskedAgainAtOnce() async throws {
    let reads = Reads()
    let pace = CloudReleasedProgressPace({
      if await reads.add() == 1 { throw CloudFailure.unavailable }
      return [try .init(kind: .memory, here: 7)]
    }, clock: { 5 })
    do { _ = try await pace.rows(); XCTFail("the failure is passed on") } catch {}
    let rows = try await pace.rows()
    XCTAssertEqual(rows.first?.counts.arrivedItems.value, 7)
  }
}

extension CloudSyncTests {
  /// The saved-password owners are asked after a fetch only when it brought saved passwords, when a retry was asked for,
  /// or once their time is over; every other owner after every fetch that brought something, as before.
  func testSavedPasswordOwnersAreNotAskedAfterEveryFetch() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device), protected = CloudSyncProtectedFixtureContent()
    let root = try scratch()
    // The password owner has its own row, as in the app: a receipt of the memory row is not one of its records.
    let (reader, _, passwords) = try await reviewProtectedClient(root, server: server, content: protected, row: "I13")
    let memory = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("memory"), domain: "memory")
    try await reader.register(adapter: memory)
    func fetch() async throws -> (memory: Int, passwords: Int) {
      _ = try await server.commit(reviewBrainSegment([op(entity: "note-" + UUID().uuidString.lowercased())]))
      let before = (await memory.inventoryCalls, await passwords.inventoryCalls)
      _ = try await reader.pull()
      return (await memory.inventoryCalls - before.0, await passwords.inventoryCalls - before.1)
    }
    _ = try await fetch()
    let second = try await fetch()
    XCTAssertGreaterThan(second.memory, 0)
    XCTAssertEqual(second.passwords, 0, "nothing of theirs came and they were just asked")
    let before = await passwords.inventoryCalls
    try await reader.retryParked(domains: [])
    let retried = await passwords.inventoryCalls
    XCTAssertGreaterThan(retried, before, "a retry asks everyone")
    await reader.setSecretsInventoryGap(0)
    let due = try await fetch()
    XCTAssertGreaterThan(due.passwords, 0, "their time is over")
  }

  /// d24 perf: while the next fetch already follows, an owner asked a moment ago is not asked again; the fetch that ends the
  /// backlog asks everyone, also when it brought nothing itself.
  func testOwnersAreNotAskedAfterEveryPackOfABacklogAndAreAskedAtItsEnd() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device), protected = CloudSyncProtectedFixtureContent()
    let root = try scratch()
    let (reader, _, _) = try await reviewProtectedClient(root, server: server, content: protected, row: "I13")
    let memory = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("memory"), domain: "memory")
    try await reader.register(adapter: memory)
    func fetch(bringing: Bool = true) async throws -> Int {
      if bringing { _ = try await server.commit(reviewBrainSegment([op(entity: "note-" + UUID().uuidString.lowercased())])) }
      let before = await memory.inventoryCalls
      _ = try await reader.pull()
      return await memory.inventoryCalls - before
    }
    _ = try await fetch()
    await reader.debugSetMoreFollows(true)
    for _ in 0..<3 { let asked = try await fetch(); XCTAssertEqual(asked, 0, "asked a moment ago, and more follows") }
    await reader.debugSetMoreFollows(false)
    let end = try await fetch(bringing: false)
    XCTAssertGreaterThan(end, 0, "the end of the backlog asks what is owed")
    let quiet = try await fetch(bringing: false)
    XCTAssertEqual(quiet, 0, "nothing came and nothing is owed")
    let ordinary = try await fetch()
    XCTAssertGreaterThan(ordinary, 0, "an ordinary fetch asks as before")
  }
}

private final class CloudSyncCPULines: @unchecked Sendable {
  private let lock = NSLock(); private var all: [String] = []
  func add(_ line: String) { lock.withLock { all.append(line) } }
  func holding(_ text: String) -> Int { lock.withLock { all.filter { $0.contains(text) }.count } }
}

extension CloudSyncTests {
  /// d24 (24 Dec): on his Mac an owner read for 929 s before it said what it holds; the fetch waited for it, and the send
  /// waited for the fetch.
  func testAnOwnerThatReadsForLongHoldsNeitherTheFetchNorTheSend() async throws {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7), x = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let list = try CloudSyncFixtureTrust([mac, x]), root = try scratch(), store = try makeStore(root)
    try store.set("baseline", "feed")
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(), budget: CloudSyncBudget(store: store),
      subject: subject, deviceId: mac.deviceId, epoch: 1, brainDomains: ["memory"],
      deviceSigner: { deviceId, payload in
        guard deviceId == mac.deviceId else { throw CloudFailure.unsafeConfiguration }
        return try mac.sign(payload)
      }, trust: list)
    let memory = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("domain"))
    try await engine.register(adapter: memory)
    await engine.setInventoryPatience(.milliseconds(200))
    func here() throws -> Int? { (try store.value("coverage-local:fixture-source") as CloudSourceInventory?)?.items }

    // It starts to read. The fetch that asked it ends, and the position is reported.
    await memory.holdInventory()
    _ = try await commit([try op(entity: "news-1", origin: x.deviceId)], as: x, on: server, then: mac)
    let first = try await engine.pull()
    XCTAssertEqual(first.count, 1)
    XCTAssertEqual(try store.value("reportedSeq") as CloudSequence?, CloudSequence(1))
    let asked = await memory.inventoryCalls

    // While it reads: 200 records go up, and a record of its own kind comes in.
    let mine = try (0..<200).map { try op(entity: "mine-\($0)", origin: mac.deviceId) }
    _ = try await engine.enqueue(mine, files: [])
    _ = try await engine.flush()
    XCTAssertEqual(try store.queuedCount(), 0, "nothing waited for the owner")
    let news = try op(entity: "news-2", origin: x.deviceId)
    _ = try await commit([news], as: x, on: server, then: mac)
    _ = try await engine.pull()
    let applied = await memory.appliedOrder()
    XCTAssertEqual(applied.last, news.opId, "its own kind arrives while it reads")
    let during = await memory.inventoryCalls
    XCTAssertEqual(during, asked, "one look at a time")

    // It answers: its word is written, and what came meanwhile is asked for by the next fetch.
    await memory.releaseInventory()
    let deadline = Date().addingTimeInterval(10)
    while try here() != 2, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(try here(), 2)
    _ = try await engine.pull()
    let after = await memory.inventoryCalls
    XCTAssertGreaterThan(after, during, "what came during the look is asked for")
  }

  /// d24 (24 Dec): one arriving pack of project files waited 72 s for the folders' own look, and the fetch and the send with
  /// it. Its packs now wait by position; everything else goes; they come in, in order, once that job has ended.
  func testAnOwnerInItsOwnLongJobHoldsNeitherTheFetchNorTheSend() async throws {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7), x = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let list = try CloudSyncFixtureTrust([mac, x]), root = try scratch(), store = try makeStore(root)
    try store.set("baseline", "feed")
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(), budget: CloudSyncBudget(store: store),
      subject: subject, deviceId: mac.deviceId, epoch: 1, brainDomains: ["memory"],
      deviceSigner: { _, payload in try mac.sign(payload) }, trust: list)
    let memory = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("domain"))
    try await engine.register(adapter: memory)
    await engine.setOwnerPatience(.milliseconds(100))
    let news = try (1...4).map { try op(entity: "news-\($0)", origin: x.deviceId) }

    memory.jobs.began()
    for one in news.prefix(2) { _ = try await commit([one], as: x, on: server, then: mac) }
    let first = try await engine.pull()
    XCTAssertEqual(first.count, 0)
    XCTAssertEqual(try store.kindWaitingCount(), 2, "both wait by position")
    XCTAssertEqual(try store.value("reportedSeq") as CloudSequence?, CloudSequence(2), "the fetch went on")
    let stamps = await engine.debugKindWaitingStamps
    XCTAssertEqual(stamps, 0, "no failed try is counted")
    let mine = try (0..<200).map { try op(entity: "mine-\($0)", origin: mac.deviceId) }
    _ = try await engine.enqueue(mine, files: [])
    _ = try await engine.flush()
    XCTAssertEqual(try store.queuedCount(), 0, "nothing waited for the owner")
    // Still in its job: a third one goes behind the two, and the catch-up leaves them where they are.
    _ = try await commit([news[2]], as: x, on: server, then: mac)
    _ = try await engine.pull()
    XCTAssertEqual(try store.kindWaitingCount(), 3)
    let during = await memory.appliedOrder()
    XCTAssertTrue(during.isEmpty)

    // The job ends: all of them come in, in order, a fourth from the feed after them, nothing twice.
    memory.jobs.ended()
    _ = try await commit([news[3]], as: x, on: server, then: mac)
    let deadline = Date().addingTimeInterval(10)
    while await memory.appliedOrder().count < 4, Date() < deadline { _ = try await engine.pull(); try await Task.sleep(for: .milliseconds(10)) }
    let order = await memory.appliedOrder()
    XCTAssertEqual(order, news.map(\.opId))
    XCTAssertEqual(try store.kindWaitingCount(), 0)
  }

  /// The gate itself: a job that ends within the moment is waited for; one that does not says once when it is free.
  func testTheOwnersGateWaitsAMomentAndSaysOnceWhenItIsFree() async throws {
    let gate = CloudOwnerJobGate(), said = CloudSyncCPULines()
    let open = await gate.turn(within: .seconds(5)) { said.add("free") }
    XCTAssertTrue(open)
    gate.began()
    let waits = Task { await gate.turn(within: .seconds(30)) { said.add("free") } }
    try await Task.sleep(for: .milliseconds(50))
    gate.ended()
    let soon = await waits.value
    XCTAssertTrue(soon)
    XCTAssertEqual(said.holding("free"), 0)
    gate.began()
    let late = await gate.turn(within: .milliseconds(20)) { said.add("free") }
    XCTAssertFalse(late)
    gate.ended(); gate.began(); gate.ended()
    XCTAssertEqual(said.holding("free"), 1)
  }

  /// A fetch that is stopped while an owner still reads ends at once; that look writes nothing any more.
  func testAStoppedFetchStopsTheLookItWaitsFor() async throws {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7), x = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let list = try CloudSyncFixtureTrust([mac, x]), root = try scratch(), store = try makeStore(root)
    try store.set("baseline", "feed")
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(), budget: CloudSyncBudget(store: store),
      subject: subject, deviceId: mac.deviceId, epoch: 1, brainDomains: ["memory"],
      deviceSigner: { _, payload in try mac.sign(payload) }, trust: list)
    let memory = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("domain"))
    try await engine.register(adapter: memory)
    await engine.setInventoryPatience(.seconds(60))
    let before = try store.value("coverage-local:fixture-source") as CloudSourceInventory?
    await memory.holdInventory()
    let asked = await memory.inventoryCalls
    _ = try await commit([try op(entity: "news-1", origin: x.deviceId)], as: x, on: server, then: mac)
    let fetch = Task { try await engine.pull() }
    while await memory.inventoryCalls == asked { try await Task.sleep(for: .milliseconds(5)) }
    fetch.cancel()
    do { _ = try await fetch.value; XCTFail("the fetch was stopped") } catch {}
    await memory.releaseInventory()
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(try store.value("coverage-local:fixture-source") as CloudSourceInventory?, before, "a stopped look writes nothing")
    // The next fetch works as always.
    _ = try await commit([try op(entity: "news-2", origin: x.deviceId)], as: x, on: server, then: mac)
    _ = try await engine.pull()
    XCTAssertEqual((try store.value("coverage-local:fixture-source") as CloudSourceInventory?)?.items, 2)
  }

  /// 15 Dec (SYNC-WRITES.md): the chats owner answers "what is here" with a cancellation while it is stopped. Every fetch that
  /// applied something then ended as a failed step, without a log line, and the next send waited up to a minute.
  func testAnOwnerThatCannotSayWhatItHoldsDoesNotFailTheFetch() async throws {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7), x = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let list = try CloudSyncFixtureTrust([mac, x]), root = try scratch(), store = try makeStore(root)
    try store.set("baseline", "feed")
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(), budget: CloudSyncBudget(store: store),
      subject: subject, deviceId: mac.deviceId, epoch: 1, brainDomains: ["memory", "conversations-claude"],
      deviceSigner: { deviceId, payload in
        guard deviceId == mac.deviceId else { throw CloudFailure.unsafeConfiguration }
        return try mac.sign(payload)
      }, trust: list)
    let memory = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("domain"))
    let chats = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("chats"), domain: "conversations-claude", row: "I17")
    try await engine.register(adapter: memory)
    try await engine.register(adapter: chats)
    // What the chats owner said before it was stopped.
    let said = CloudSourceInventory(sourceId: "conversation-1", inventoryRow: "I17", domain: "conversations-claude", items: 3, bytes: 0, complete: true, blockedReasons: [])
    try store.set("coverage-local:conversation-1", said)
    await chats.failInventory(CancellationError())
    let lines = CloudSyncCPULines()
    CloudSyncDiagnostics.shared.setSink { lines.add($0) }
    defer { CloudSyncDiagnostics.shared.setSink(nil) }

    for round in 1...2 {
      _ = try await commit([try op(entity: "news-\(round)", origin: x.deviceId)], as: x, on: server, then: mac)
      let asked = await memory.inventoryCalls
      let receipts = try await engine.pull()
      XCTAssertEqual(receipts.count, 1, "the fetch did its work")
      XCTAssertEqual(try store.value("blocked") as Bool?, false, "and counts as done: no back-off before the next send")
      XCTAssertEqual(try store.value("reportedSeq") as CloudSequence?, CloudSequence(UInt64(round)), "the service hears the position")
      let now = await memory.inventoryCalls
      XCTAssertGreaterThan(now, asked, "the owners that can answer are asked")
    }
    XCTAssertEqual(try store.value("coverage-local:conversation-1") as CloudSourceInventory?, said, "its last answer stays")
    XCTAssertEqual(lines.holding("conversations-claude did not answer"), 1, "said once, not at every fetch")

    // It answers again: its own word counts again (a source it no longer lists goes).
    await chats.failInventory(nil)
    _ = try await commit([try op(entity: "news-3", origin: x.deviceId)], as: x, on: server, then: mac)
    _ = try await engine.pull()
    XCTAssertNil(try store.value("coverage-local:conversation-1") as CloudSourceInventory?)
  }
}

extension CloudSync0236Tests {
  /// Large records: 32 are read for a pack, not 256; small ones are read on, so a pack is filled as before.
  func testLargeRecordsAreReadThirtyTwoAtATimeForAPack() async throws {
    let server = try CloudSyncFixtureServer(root: try scratch(), device: device)
    let (engine, _) = try await engine(root: try scratch(), server: server)
    for _ in 0..<40 { _ = try await engine.enqueue([try op(domain: "memory", size: 40_000)]) }
    let large = try await engine.nextPending(["memory", "notes", pieces])
    XCTAssertEqual(large.count, CloudSyncEngine.sentFirstRead)
    _ = try await engine.flush()
    for _ in 0..<40 { _ = try await engine.enqueue([try op(domain: "memory", size: 1_000)]) }
    let small = try await engine.nextPending(["memory", "notes", pieces])
    XCTAssertEqual(small.count, 40)
  }
}
