import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// 15 Dec (SYNC-DRAIN.md, Part 1): with 28,000 old packs of the Mac mini waiting and a long queue, the MacBook read ONE new
/// pack per fetch and sent five, so it fell 797 positions behind, and changes of his other devices came later and later.
extension CloudSyncTests {
  private func levelTask(_ index: Int, origin: String) throws -> CloudOperation {
    let base = try op(entity: "task-\(index)", origin: origin)
    return .init(v: base.v, opId: base.opId, originDevice: base.originDevice, domain: "tasks", entityId: base.entityId, revision: base.revision,
      parents: base.parents, kind: base.kind, projectId: base.projectId, rootId: base.rootId, source: base.source, createdAt: base.createdAt,
      payload: base.payload, payloadHash: base.payloadHash)
  }

  func testTheFeedIsReadToItsEndWhileOldPacksStillWait() async throws {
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
    try await engine.register(adapter: memory)
    var old: [CloudOperation] = []
    for index in 0..<4 { let task = try levelTask(index, origin: x.deviceId); old.append(task); try await commit([task], as: x, on: server, then: mac) }
    _ = try await engine.pull()
    XCTAssertEqual(try store.kindWaitingRows().count, 4)

    // Sending never puts this Mac behind: each own pack is settled as it is confirmed, before any fetch.
    for index in 0..<6 {
      _ = try await engine.enqueue([try op(entity: "mine-\(index)")])
      _ = try await engine.flush()
    }
    let asked = await server.cursors().last
    XCTAssertEqual(asked, CloudSequence(10), "the fetch after the last send already starts at the end of the feed")
    XCTAssertEqual(try store.value("brainSeq") as CloudSequence?, CloudSequence(10))
    let handed = await memory.appliedOrder()
    XCTAssertEqual(handed, [], "an own pack is never handed back to its owner")

    // A Mac that is behind already (as his is): another device's change lies behind six own packs not read yet, the kind of
    // the old packs is taken now, and its owner is slower than the whole slice.
    let news = try op(entity: "news", origin: x.deviceId)
    try await commit([news], as: x, on: server, then: mac)
    try store.set("brainSeq", CloudSequence(4))
    let tasks = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("tasks"), domain: "tasks")
    try await engine.register(adapter: tasks)
    await tasks.afterNextValidation { try? await Task.sleep(for: .milliseconds(2_300)) }
    _ = try await engine.enqueue([try op(entity: "mine-waiting")])
    _ = try await engine.debugPull(slice: 2)
    let oldTaken = await tasks.appliedOrder()
    XCTAssertEqual(oldTaken, [old[0].opId], "the old packs had their turn")
    XCTAssertEqual(try store.kindWaitingRows().count, 3, "and the rest still waits, none lost")
    XCTAssertEqual(try store.value("brainSeq") as CloudSequence?, CloudSequence(11), "level with the Cloud all the same")
    let arrived = await memory.appliedOrder()
    XCTAssertEqual(arrived, [news.opId], "the other device's change is here")

    // The old packs go on in their own order.
    var pulls = 0
    while try store.kindWaitingRows().count > 0, pulls < 10 { _ = try await engine.pull(); pulls += 1 }
    let all = await tasks.appliedOrder()
    XCTAssertEqual(all, old.map(\.opId))
  }

  /// A position that was not read is never passed over: another device's pack in between leaves the own one to the fetch.
  func testAnOwnPackBehindAnUnreadOneIsLeftToTheFetch() async throws {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7), x = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let list = try CloudSyncFixtureTrust([mac, x]), root = try scratch(), store = try makeStore(root)
    try store.set("baseline", "feed")
    let memory = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("domain"))
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(), budget: CloudSyncBudget(store: store),
      subject: subject, deviceId: mac.deviceId, epoch: 1, brainDomains: ["memory"],
      deviceSigner: { deviceId, payload in
        guard deviceId == mac.deviceId else { throw CloudFailure.unsafeConfiguration }
        return try mac.sign(payload)
      }, trust: list)
    try await engine.register(adapter: memory)
    let first = try op(entity: "first", origin: x.deviceId), theirs = try op(entity: "theirs", origin: x.deviceId)
    try await commit([first], as: x, on: server, then: mac)    // 1
    _ = try await engine.pull()
    try await commit([theirs], as: x, on: server, then: mac)   // 2, not read yet
    _ = try await engine.enqueue([try op(entity: "mine")])
    _ = try await engine.flush()                               // 3, then the fetch that ends the step
    let applied = await memory.appliedOrder()
    XCTAssertEqual(applied, [first.opId, theirs.opId], "theirs was read and applied, not jumped")
    XCTAssertEqual(try store.value("brainSeq") as CloudSequence?, CloudSequence(3))
  }
}
