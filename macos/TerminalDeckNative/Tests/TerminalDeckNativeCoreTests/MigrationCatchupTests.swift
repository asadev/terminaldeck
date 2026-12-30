import Foundation
import XCTest
@testable import TerminalDeckNativeCore

/// A count-only owner isolates scheduler/storage throughput from a fixture that rewrites its whole history per item.
private actor MigrationCountingOwner: CloudDomainAdapter {
  nonisolated let inventoryRows = ["I01"]
  var order: [String] = []
  func count() -> Int { order.count }
  func appliedOrder() -> [String] { order }
  func sourceInventory() -> [CloudSourceInventory] {
    [.init(sourceId: "fixture-source", inventoryRow: "I01", domain: "memory", items: order.count, bytes: 0, complete: true, blockedReasons: [])]
  }
  func snapshot(cut: CloudSnapshotCut) -> CloudDomainSnapshot { .init(cut: cut, operations: [], files: [], coverage: []) }
  func changes(after: String?) -> AsyncThrowingStream<CloudOperation, Error> { AsyncThrowingStream { $0.finish() } }
  func validateIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) throws -> CloudPreparedImport {
    try CloudSyncPack.validate(operations)
    return .init(preparationId: UUID().uuidString.lowercased(), operations: operations, files: files)
  }
  func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) -> CloudImportReceipt {
    order += prepared.operations.map(\.opId)
    return .init(preparationId: prepared.preparationId, inventoryRow: "I01",
      results: prepared.operations.map { .init(entityId: $0.entityId, status: .applied) },
      counts: .init(domains: 1, records: prepared.operations.count, files: 0, bytes: 0, blocked: 0))
  }
  func verify(_ receipt: CloudImportReceipt) -> CloudVerification { .init(verified: true, counts: receipt.counts, reasons: []) }
}

private extension CloudSyncFixtureServer {
  /// Populate a fixture feed once, avoiding the fixture server's O(n squared) JSON save during test setup.
  func seedMigrationFeed(_ segments: [CloudSegment], origin: String) {
    for segment in segments {
      disk.head += 1
      let d = segment.descriptor
      disk.segments[d.segmentId] = segment
      disk.segmentDevices[d.segmentId] = origin
      disk.receipts[d.segmentId] = .init(segmentId: d.segmentId, seq: .init(disk.head), headSeq: .init(disk.head),
        receipt: .init(requestId: d.requestId, sha256: d.sha256, committedAt: 1000))
    }
  }
}

extension CloudSyncTests {
  func testMigrationIdleSchedulerDrains10540WaitingPacksInOrderAndThenStopsAsking() async throws {
    let peer = "44444444-4444-4444-8444-444444444444"
    let server = try CloudSyncFixtureServer(root: scratch(), device: device)
    let store = try makeStore(scratch()), owner = MigrationCountingOwner()
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1, brainDomains: ["memory"],
      signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) }, verifySignature: { _, _ in })
    var operations: [CloudOperation] = [], segments: [CloudSegment] = []
    for index in 0..<10_540 {
      let operation = try op(entity: "migration-\(index)", origin: peer)
      operations.append(operation)
      segments.append(try await reviewBrainSegment([operation]))
    }
    await server.seedMigrationFeed(segments, origin: peer)
    try store.transaction {
      for index in 1...10_540 { try store.waitForKind(seq: .init(UInt64(index)), storageClass: .brain, deviceId: peer, domains: ["memory"]) }
      try store.set("brainSeq", CloudSequence(10_540)); try store.set("headSeq", CloudSequence(10_540))
      try store.set("baseline", "feed")
    }
    try await engine.register(adapter: owner)
    // Even without a queued send, an expired catch-up slice must yield after one pack and ask for another turn.
    _ = try await engine.debugPull(slice: 0, catchupSlice: 0)
    let firstCount = await owner.count()
    XCTAssertEqual(firstCount, 1)
    XCTAssertEqual(try store.kindWaitingCount(), 10_539)
    let requested = await engine.debugPullRequested
    XCTAssertTrue(requested)
    let start = Date()
    await engine.startEvents()
    for _ in 0..<3_600 {
      if await owner.count() == 10_540, await engine.debugSyncInvariant().idle { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    let seconds = Date().timeIntervalSince(start)
    let actual = await owner.appliedOrder()
    XCTAssertEqual(actual, operations.map(\.opId))
    XCTAssertEqual(try store.kindWaitingCount(), 0)
    XCTAssertLessThan(seconds, 3_600, "the local catch-up scheduler must clear this size within an hour")
    let before = await server.cursors().count
    let readsBefore = await engine.quietReads
    try await Task.sleep(for: .milliseconds(250))
    let after = await server.cursors().count, readsAfter = await engine.quietReads
    XCTAssertEqual(after, before, "an empty backlog must not spin or keep asking the feed")
    XCTAssertEqual(readsAfter, readsBefore)
    await engine.stop()
    print("migration catch-up: 10540 -> \(try store.kindWaitingCount()) waiting; \(seconds) s; \(10_539 / max(0.001, seconds) * 60) packs/min; quiet feed calls \(after - before)")
  }
}
