import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// fix9 stage B, lane "engine" (22 Dec 2026): the review of 0.23.7.8 found catch-up stamping every waiting pack after
/// one network blip (C03), catch-up holding his own edits for 120 s (C04), one 429 of any kind pinning bulk reads to
/// the old pace until restart (C05), and 256 MB of app-chat file parts holding his memory notes hours behind (C79/C91).
extension CloudSyncTests {
  private func fix9TaskOp(entity: String, origin: String) throws -> CloudOperation {
    let base = try op(entity: entity, origin: origin)
    return .init(v: base.v, opId: base.opId, originDevice: base.originDevice, domain: "tasks", entityId: base.entityId, revision: base.revision,
      parents: base.parents, kind: base.kind, projectId: base.projectId, rootId: base.rootId, source: base.source, createdAt: base.createdAt,
      payload: base.payload, payloadHash: base.payloadHash)
  }
  /// Five task packs of the other Mac set aside while the kind is not set up, then the kind's owner registered.
  private func fix9WaitingTasks() async throws -> (CloudSyncEngine, CloudSyncStore, CloudSyncFixtureServer, CloudSyncFixtureAdapter, [CloudOperation]) {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7), x = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let list = try CloudSyncFixtureTrust([mac, x])
    let root = try scratch()
    let store = try makeStore(root)
    let memory = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("domain"))
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(), budget: CloudSyncBudget(store: store),
      subject: subject, deviceId: mac.deviceId, epoch: 1, brainDomains: ["memory", "tasks"],
      deviceSigner: { deviceId, payload in
        guard deviceId == mac.deviceId else { throw CloudFailure.unsafeConfiguration }
        return try mac.sign(payload)
      }, trust: list)
    try await engine.register(adapter: memory)
    var tasks: [CloudOperation] = []
    for index in 0..<5 {
      let task = try fix9TaskOp(entity: "task-\(index)", origin: x.deviceId)
      tasks.append(task)
      try await commit([task], as: x, on: server, then: mac)
    }
    _ = try await engine.pull()
    XCTAssertEqual(try store.kindWaitingRows().count, 5)
    let adapter = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("tasks"), domain: "tasks")
    try await engine.register(adapter: adapter)
    return (engine, store, server, adapter, tasks)
  }

  /// C04: with the 120-s catch-up slice, his own waiting edit still goes after the 10-s slice (0.23.7's rule).
  func testFix9CatchupGivesWayToOwnWorkAtTheShortSliceDespiteItsLongerSlice() async throws {
    let (engine, store, _, adapter, tasks) = try await fix9WaitingTasks()
    _ = try await engine.enqueue([try op(entity: "mine")])
    await engine.debugClearPullRequested()
    _ = try await engine.debugPull(slice: 0, catchupSlice: 120)
    let applied = await adapter.appliedOrder()
    XCTAssertEqual(applied, [tasks[0].opId], "one pack, then this Mac's own work goes first")
    XCTAssertEqual(try store.kindWaitingRows().count, 4)
    let again = await engine.debugPullRequested
    XCTAssertTrue(again, "the rest is fetched right after the send")
  }

  /// C03: a network failure during catch-up is not any one pack's fault: no pack gets a back-off stamp, and the next
  /// fetch once the network is back takes every waiting pack (before, each stayed stamped 2 minutes or more).
  func testFix9AccountWideFailureStampsNoWaitingPack() async throws {
    let (engine, store, server, adapter, tasks) = try await fix9WaitingTasks()
    await server.setFailure(.unavailable)
    _ = try? await engine.pull()
    let stamps = await engine.debugKindWaitingStamps
    XCTAssertEqual(stamps, 0, "no waiting pack is stamped for the account's failure")
    XCTAssertEqual(try store.kindWaitingRows().count, 5, "nothing lost")
    await server.setFailure(nil)
    _ = try await engine.pull()
    let applied = await adapter.appliedOrder()
    XCTAssertEqual(applied, tasks.map(\.opId), "all five taken by the next fetch, in feed order")
    XCTAssertTrue(try store.kindWaitingRows().isEmpty)
  }

  /// C05: only the service's rate answer slows a pace, only for its own class, and the older pace ends after an hour.
  func testFix9OnlyARateAnswerSlowsThePaceAndThePinEnds() async throws {
    XCTAssertTrue(CloudSyncTransport.slowsPace(status: 429, code: "rate_limited"))
    XCTAssertTrue(CloudSyncTransport.slowsPace(status: 429, code: nil))
    for code in ["storage_full", "metadata_full", "transfer_slots_full", "upload_slots_full"] {
      XCTAssertFalse(CloudSyncTransport.slowsPace(status: 429, code: code), code)
    }
    XCTAssertFalse(CloudSyncTransport.slowsPace(status: 503, code: "rate_limited"))
    XCTAssertEqual(CloudSyncTransport.paceClass(method: "GET", path: "/v1/changes").bulk, true)
    XCTAssertEqual(CloudSyncTransport.paceClass(method: "POST", path: "/v1/project-heads/page").bulk, true)
    XCTAssertEqual(CloudSyncTransport.paceClass(method: "POST", path: "/v1/changes").send, true)
    let control = CloudSyncTransport.paceClass(method: "GET", path: "/v1/devices")
    XCTAssertFalse(control.bulk || control.send, "a control call's 429 slows neither bulk reads nor sends")

    final class Clock: @unchecked Sendable {
      let lock = NSLock(); var date = Date(timeIntervalSince1970: 1_000)
      func now() -> Date { lock.withLock { date } }
      func advance(_ seconds: TimeInterval) { lock.withLock { date = date.addingTimeInterval(seconds) } }
    }
    let clock = Clock()
    let pace = CloudSyncTransferPacer(perSecond: 48, throttledPerSecond: 8, now: { clock.now() }, sleep: { clock.advance($0) })
    await pace.slowDown()
    clock.advance(120)
    _ = try await pace.take()
    let pinned = try await pace.take()
    XCTAssertEqual(pinned, 0.125, accuracy: 0.0001, "the older safe pace holds for a while after the rate answer")
    clock.advance(CloudSyncServicePace.throttledSeconds)
    _ = try await pace.take()
    let fast = try await pace.take()
    XCTAssertEqual(fast, 1 / 48, accuracy: 0.0001, "and ends: no pin until the app restarts")
  }
}

extension CloudSync0236Tests {
  /// C79/C91 (22 Dec: 6,100 app-chat file parts, 256 MB, queued ahead of his memory notes): a memory note queued
  /// after 40 file parts goes up first; the file parts go before project-folder pieces.
  func testFix9MemoryNotesGoUpBeforeFileParts() async throws {
    let server = try CloudSyncFixtureServer(root: try scratch(), device: device)
    let store = try CloudSyncStore(root: try scratch(), subject: .init(issuer: "https://identity.test", sub: subject))
    try store.set("baseline", "feed")
    let chats = CloudBrainFilesFormat.domain("I20"), notes = "brain/memory/i02"
    let key = Data(0..<32)
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server,
      content: try CloudSyncContent(subject: subject, epoch: 1, keyProvider: { _ in key }), budget: CloudSyncBudget(store: store),
      subject: subject, deviceId: device, epoch: 1, brainDomains: [notes, chats, pieces],
      signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) }, verifySignature: { descriptor, _ in
        guard descriptor.signature == CloudSyncBytes.base64(Data(repeating: 7, count: 64)) else { throw CloudFailure.checksumMismatch }
      }, staging: CloudSyncStaging(freeBytes: { _ in 100 << 30 }))
    let piece = try op(domain: pieces)
    _ = try await engine.enqueue([piece])
    for _ in 0..<40 { _ = try await engine.enqueue([try op(domain: chats)]) }
    let note = try op(domain: notes, size: 2_000)
    _ = try await engine.enqueue([note])
    let kinds: Set<String> = [notes, chats, pieces]
    let first = try await engine.nextPending(kinds)
    XCTAssertEqual(first.map(\.opId), [note.opId], "his note first, although 40 file parts were queued before it")
    try store.execute("UPDATE outbox SET state='acknowledged' WHERE opId=?", [Data(note.opId.utf8)])
    let next = try await engine.nextPending(kinds)
    XCTAssertFalse(next.isEmpty)
    XCTAssertTrue(next.allSatisfy { $0.domain == chats }, "then the file parts, before the project-folder piece queued first")
  }
}
