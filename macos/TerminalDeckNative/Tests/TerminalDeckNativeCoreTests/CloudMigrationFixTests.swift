import XCTest
import Foundation
@testable import TerminalDeckNativeCore

private actor MigrationHistoryTrust: CloudDeviceTrustPort {
  let current: CloudSyncFixtureTrust
  var history: [String: CloudHistoricalDeviceKey] = [:]
  init(_ current: CloudSyncFixtureTrust) { self.current = current }
  func remember(_ id: String, key: CloudHistoricalDeviceKey) { history[id] = key }
  func trustedSigningKey(deviceId: String) async -> CloudPublicJWK? { await current.trustedSigningKey(deviceId: deviceId) }
  func historicalSigningKey(deviceId: String) -> CloudHistoricalDeviceKey? { history[deviceId] }
}

extension CloudSyncTests {
  func testMigrationReleasesRealRetiredSignatureAndKeepsUnknownSignatureHeld() async throws {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7)
    let old = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let unknown = CloudSyncTestIdentity(deviceId: thirdMac, seed: 9)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let trust = MigrationHistoryTrust(try CloudSyncFixtureTrust([mac]))
    let root = try scratch(), store = try makeStore(root)
    let adapter = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("domain"))
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1, brainDomains: ["memory"],
      deviceSigner: { _, bytes in try mac.sign(bytes) }, trust: trust)
    try await engine.register(adapter: adapter)
    let genuine = try op(entity: "old-note", origin: old.deviceId)
    let forged = try op(entity: "unknown-note", origin: old.deviceId)
    let goodPack = try await commit([genuine], as: old, on: server, then: mac)
    let badPack = try await commit([forged], as: old, signedBy: unknown, on: server, then: mac)
    _ = try await engine.pull()
    XCTAssertEqual(try store.heldRows().first?.packs, 2)
    // This key was registered to the account before the service retired it. It never becomes an active key.
    await trust.remember(old.deviceId, key: .init(key: try old.jwk(), registeredAt: 1, stoppedAt: 2_000))
    _ = try await engine.pull()
    let applied = await adapter.appliedOrder(), downloads = await server.segmentDownloadLog
    XCTAssertEqual(applied, [genuine.opId])
    XCTAssertEqual(try store.heldRows().first?.packs, 1)
    XCTAssertTrue(downloads.contains(goodPack.descriptor.segmentId))
    XCTAssertFalse(downloads.contains(badPack.descriptor.segmentId))
    let key = await trust.trustedSigningKey(deviceId: old.deviceId)
    XCTAssertNil(key)
  }

  func testMigrationRetiredKeyCannotReleasePackAtOrAfterRetirement() async throws {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7), old = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let trust = MigrationHistoryTrust(try CloudSyncFixtureTrust([mac]))
    await trust.remember(old.deviceId, key: .init(key: try old.jwk(), registeredAt: 1, stoppedAt: 1_000))
    let root = try scratch(), store = try makeStore(root)
    let adapter = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("domain"))
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1, brainDomains: ["memory"],
      deviceSigner: { _, bytes in try mac.sign(bytes) }, trust: trust)
    try await engine.register(adapter: adapter)
    try await commit([op(entity: "too-late", origin: old.deviceId)], as: old, on: server, then: mac)
    _ = try await engine.pull()
    let count = await adapter.count(), downloads = await server.segmentDownloadLog
    XCTAssertEqual(count, 0)
    XCTAssertTrue(downloads.isEmpty)
    XCTAssertEqual(try store.heldRows().first?.packs, 1)
  }

  func testMigrationCatchupUsesLongerBatchKeepsCapAndReusesPageAcrossPasses() async throws {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7), other = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let trust = try CloudSyncFixtureTrust([mac, other]), root = try scratch(), store = try makeStore(root)
    let memory = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("memory"))
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1, brainDomains: ["memory", "tasks"],
      deviceSigner: { _, bytes in try mac.sign(bytes) }, trust: trust)
    try await engine.register(adapter: memory)
    var operations: [CloudOperation] = []
    for index in 0..<3 {
      let base = try op(entity: "task-\(index)", origin: other.deviceId)
      let task = CloudOperation(v: base.v, opId: base.opId, originDevice: base.originDevice, domain: "tasks", entityId: base.entityId,
        revision: base.revision, parents: base.parents, kind: base.kind, source: base.source, createdAt: base.createdAt,
        payload: base.payload, payloadHash: base.payloadHash)
      operations.append(task)
      try await commit([task], as: other, on: server, then: mac)
    }
    _ = try await engine.pull()
    let tasks = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("tasks"), domain: "tasks")
    try await engine.register(adapter: tasks)
    await engine.setKindWaitingPerPull(2)
    _ = try await engine.enqueue([op(entity: "own-waiting-work")])
    let before = await server.cursors().filter { $0 == .zero }.count
    let inventoriesBefore = await tasks.inventoryCalls
    _ = try await engine.debugPull(slice: 0, catchupSlice: 120)
    let first = await tasks.appliedOrder(), inventoriesAfter = await tasks.inventoryCalls
    // fix9 C04 (review, 23 Dec): with this Mac's own work waiting, catch-up gives way at the 10-s slice again (as in
    // 0.23.7) instead of holding the engine for its 120-s slice; before, this line expected both records in this pass.
    XCTAssertEqual(first, [operations[0].opId], "catch-up gives way to his waiting work after the slice")
    XCTAssertEqual(try store.kindWaitingRows().count, 2)
    XCTAssertEqual(inventoriesAfter - inventoriesBefore, 1, "one inventory after the batch")
    _ = try await engine.pull()
    let all = await tasks.appliedOrder(), after = await server.cursors().filter { $0 == .zero }.count
    XCTAssertEqual(all, operations.map(\.opId))
    XCTAssertEqual(after - before, 1, "the second pass reuses the fetched descriptor page")
    XCTAssertTrue(try store.kindWaitingRows().isEmpty)
  }
}
