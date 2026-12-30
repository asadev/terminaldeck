import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// 15 Dec 2026 (CPU-SAMPLE-0.23.6.15): with nothing new, every fetch read and decoded the whole list of packs waiting for a
/// kind this Mac does not take (28,000 on his MacBook) and both lists for this Mac's own packs, and every send step with
/// nothing queued still read the packs table and the outbox. They are read again only when something can have changed.
extension CloudSyncTests {
  private func quietTask(_ index: Int, origin: String) throws -> CloudOperation {
    let base = try op(entity: "task-\(index)", origin: origin)
    return .init(v: base.v, opId: base.opId, originDevice: base.originDevice, domain: "tasks", entityId: base.entityId, revision: base.revision,
      parents: base.parents, kind: base.kind, projectId: base.projectId, rootId: base.rootId, source: base.source, createdAt: base.createdAt,
      payload: base.payload, payloadHash: base.payloadHash)
  }

  func testNothingNewIsNotReadAgain() async throws {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7), x = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let list = try CloudSyncFixtureTrust([mac, x]), root = try scratch(), store = try makeStore(root)
    try store.set("baseline", "feed")
    let memory = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("domain"))
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(), budget: CloudSyncBudget(store: store),
      subject: subject, deviceId: mac.deviceId, epoch: 1, brainDomains: ["memory", "tasks"],
      deviceSigner: { deviceId, payload in
        guard deviceId == mac.deviceId else { throw CloudFailure.unsafeConfiguration }
        return try mac.sign(payload)
      }, trust: list)
    try await engine.register(adapter: memory)                    // "tasks" is not taken on this Mac
    var old: [CloudOperation] = []
    for index in 0..<3 { let task = try quietTask(index, origin: x.deviceId); old.append(task); try await commit([task], as: x, on: server, then: mac) }
    _ = try await engine.pull()                                   // the three wait for their kind
    _ = try await engine.pull()                                   // the lists grew: read once more, nothing to take
    XCTAssertEqual(try store.kindWaitingRows().count, 3)
    let position: CloudSequence? = try store.value("brainSeq")

    // Nothing new: the next fetch reads neither list, and its result is the same.
    let before = await engine.quietReads
    _ = try await engine.pull()
    let quiet = await engine.quietReads
    XCTAssertEqual(quiet.kindWaiting, before.kindWaiting, "the waiting packs are not read again")
    XCTAssertEqual(quiet.ownListed, before.ownListed, "nor the lists of this Mac's own packs")
    XCTAssertEqual(try store.kindWaitingRows().count, 3)
    XCTAssertEqual(try store.value("brainSeq") as CloudSequence?, position)

    // Nothing queued: a send step reads no pack and no queued record, and requests no idle network turn.
    await engine.debugClearPullRequested()
    _ = try await engine.flush()
    let needsRead = await engine.debugPullRequested
    XCTAssertFalse(needsRead, "An empty flush must not add periodic Cloud requests")
    let empty = await engine.quietReads
    XCTAssertEqual(empty.queue, quiet.queue)
    // A record queued: it is read and goes up as before.
    _ = try await engine.enqueue([try op(entity: "mine")])
    _ = try await engine.flush()
    let sent = await engine.quietReads
    XCTAssertGreaterThan(sent.queue, empty.queue)
    XCTAssertEqual(try store.queuedCount(), 0)

    // The kind is taken now: the next fetch reads the list again and the old packs apply, in order.
    let tasks = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("tasks"), domain: "tasks")
    try await engine.register(adapter: tasks)
    _ = try await engine.pull()
    let taken = await engine.quietReads
    XCTAssertGreaterThan(taken.kindWaiting, sent.kindWaiting)
    let applied = await tasks.appliedOrder()
    XCTAssertEqual(applied, old.map(\.opId))
    XCTAssertTrue(try store.kindWaitingRows().isEmpty)
  }
}
