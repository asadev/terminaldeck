import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// 14 Dec (MacBook, 0.23.6.7): one fetch took up to 1,024 waiting packs with no time limit. With a slow owner (a full
/// look per pack, about 8 minutes each) that single step held every send for over an hour: 35,927 records queued and no
/// "sending started". The catch-up now yields like the feed pages: once its slice is over and this Mac has its own work
/// waiting, it stops, asks for the next fetch, and goes on from the next row after this Mac's sends.
extension CloudSyncTests {
  private func catchupTaskOp(entity: String, origin: String) throws -> CloudOperation {
    let base = try op(entity: entity, origin: origin)
    return .init(v: base.v, opId: base.opId, originDevice: base.originDevice, domain: "tasks", entityId: base.entityId, revision: base.revision,
      parents: base.parents, kind: base.kind, projectId: base.projectId, rootId: base.rootId, source: base.source, createdAt: base.createdAt,
      payload: base.payload, payloadHash: base.payloadHash)
  }

  func testSyncCatchupYieldsToThisMacsOwnSendsWhenItsSliceIsOver() async throws {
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
      let task = try catchupTaskOp(entity: "task-\(index)", origin: x.deviceId)
      tasks.append(task)
      try await commit([task], as: x, on: server, then: mac)
    }
    _ = try await engine.pull()
    XCTAssertEqual(try store.kindWaitingRows().count, 5, "all five set aside while the kind is not set up")

    let adapter = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("tasks"), domain: "tasks")
    try await engine.register(adapter: adapter)
    // This Mac's own record waits to go up (nothing sends by itself in this test: the engine is not started).
    _ = try await engine.enqueue([try op(entity: "mine")])
    await engine.debugClearPullRequested()
    // The scheduler's slice is already over: one pack is taken (progress is never zero), then the catch-up yields.
    _ = try await engine.debugPull(slice: 0)
    let afterSlice = await adapter.appliedOrder()
    XCTAssertEqual(afterSlice, [tasks[0].opId], "one pack, then this Mac's own work goes first")
    XCTAssertEqual(try store.kindWaitingRows().count, 4, "the rest still waits, none lost")
    let again = await engine.debugPullRequested
    XCTAssertTrue(again, "the next fetch is asked for at once, right after the sends")

    // A fetch with no slice (or no own work) goes on from the next row: every pack applied once, in feed order.
    var pulls = 0
    while try store.kindWaitingRows().count > 0, pulls < 10 { _ = try await engine.pull(); pulls += 1 }
    let applied = await adapter.appliedOrder()
    XCTAssertEqual(applied, tasks.map(\.opId))
    XCTAssertTrue(try store.kindWaitingRows().isEmpty)
  }
}
