import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

private actor MigrationClockOwner: CloudDomainAdapter {
  nonisolated let inventoryRows: [String]
  let domain: String
  var arrivals: [String] = []
  var first: (@Sendable () async throws -> Void)?
  var sendProbe: (@Sendable () throws -> Bool)?
  var sentBeforeDrained = false
  let fail: Bool
  init(_ domain: String, row: String, fail: Bool = false) {
    self.domain = domain; inventoryRows = [row]; self.fail = fail
  }
  func observe(first: @escaping @Sendable () async throws -> Void, sent: @escaping @Sendable () throws -> Bool) {
    self.first = first; sendProbe = sent
  }
  func sourceInventory() -> [CloudSourceInventory] {
    [.init(sourceId: "clock-" + inventoryRows[0], inventoryRow: inventoryRows[0], domain: domain,
      items: arrivals.count, bytes: 0, complete: true, blockedReasons: [])]
  }
  func snapshot(cut: CloudSnapshotCut) -> CloudDomainSnapshot { .init(cut: cut, operations: [], files: [], coverage: []) }
  func changes(after: String?) -> AsyncThrowingStream<CloudOperation, Error> { .init { $0.finish() } }
  func validateIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) -> CloudPreparedImport {
    .init(preparationId: UUID().uuidString.lowercased(), operations: operations, files: files)
  }
  func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) async throws -> CloudImportReceipt {
    if fail {
      try await Task.sleep(for: .milliseconds(5))
      throw CloudFailure.unavailable
    }
    if arrivals.isEmpty, let first { try await first() }
    else if try sendProbe?() == true { sentBeforeDrained = true }
    arrivals += prepared.operations.map(\.entityId)
    return .init(preparationId: prepared.preparationId, inventoryRow: inventoryRows[0],
      results: prepared.operations.map { .init(entityId: $0.entityId, status: .applied) },
      counts: .init(domains: 1, records: prepared.operations.count, files: 0, bytes: 0, blocked: 0))
  }
  func verify(_ receipt: CloudImportReceipt) -> CloudVerification { .init(verified: true, counts: receipt.counts, reasons: []) }
  func order() -> [String] { arrivals }
  func sentDuringArrival() -> Bool { sentBeforeDrained }
}

@Suite("Migration: real scheduler clock", .serialized)
struct MigrationSchedulerClockTests {
  private func operation(domain: String, entity: String, device: String) throws -> CloudOperation {
    let id = UUID().uuidString.lowercased(), payload = CloudValue(.object([.init("text", .string("fixture"))]))
    return .init(v: 1, opId: id, originDevice: device, domain: domain, entityId: entity, revision: id,
      parents: [], kind: .put, source: .init(sourceId: "clock", recordId: entity), createdAt: 1000,
      payload: payload, payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(payload)))
  }
  private func waitUntil(_ seconds: Double, _ condition: () async throws -> Bool) async throws -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
      if try await condition() { return true }
      try await Task.sleep(for: .milliseconds(10))
    }
    return false
  }

  @Test func thousandsOfInstructionAndProjectFolderPacksContinueWithoutAnEventOrTimerAndSendsGetATurn() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let helper = MigrationLiveShapeTests(), service = CloudUpgradeFixtureService(device: helper.peer)
    let store = try CloudSyncStore(root: f.url("sync-clock"), subject: helper.subject)
    let domains = ["brain/files/i09", "project-folders"]
    let sync = try helper.engine(store, service, domains: Set(domains))
    let files = MigrationClockOwner(domains[0], row: "I09"), folders = MigrationClockOwner(domains[1], row: "I26")
    try await sync.register(adapter: files); try await sync.register(adapter: folders)
    let count = 2_400
    let packs = try (0..<count).map { n in
      [try operation(domain: domains[n % 2], entity: "incoming-\(n)", device: helper.peer)]
    }
    try await helper.wait(packs, store: store, service: service)
    await service.switchDevice(helper.local)
    // Force over 140 real scheduled turns, without changing the scheduler's clock or driving pulls.
    await sync.setKindWaitingPerPull(17)
    await sync.debugTrackCatchup()
    await sync.debugSetCatchupSeconds(0.025)
    let own = try operation(domain: domains[0], entity: "this-macs-edit", device: helper.local)
    await folders.observe(first: { _ = try await sync.enqueue([own]) }, sent: { try store.queuedCount() == 0 })
    let began = Date()
    await sync.startEvents() // fixture's event stream finishes immediately; no hello/changed can rescue a stall
    let drained = try await waitUntil(180) { try store.kindWaitingCount() == 0 && store.queuedCount() == 0 }
    #expect(drained)
    let quiet = try await waitUntil(10) { await sync.debugSyncInvariant().idle }
    #expect(quiet)
    let passes = await sync.debugCatchupPasses
    #expect(passes.count >= count / 17)
    #expect(passes.reduce(0) { $0 + $1.removed } == count)
    let gaps = zip(passes, passes.dropFirst()).map { $1.started.timeIntervalSince($0.finished) }
    let maxGap = gaps.max() ?? 0
    #expect(maxGap < 2, "Fixture batches have no work that justifies a timer-sized idle gap: \(maxGap)")
    #expect(await folders.order() == stride(from: 1, to: count, by: 2).map { "incoming-\($0)" })
    #expect(await files.order() == stride(from: 0, to: count, by: 2).map { "incoming-\($0)" })
    #expect(await folders.sentDuringArrival(), "the queued local edit sent while thousands still waited")
    let calls = await service.calls
    try await Task.sleep(for: .milliseconds(300))
    #expect(await service.calls == calls, "empty catch-up makes no requests and arms no polling loop")
    print("mig-fix8 scheduler: \(count) packs, \(passes.count) actual scheduled passes, max inter-pass gap \(maxGap) s, \(Date().timeIntervalSince(began)) s; local send before drain; idle requests 0")
    await sync.stop()
  }

  @Test func failedWaitingRowsStopRequestingTurnsUntilTheirRetryInsteadOfSpinning() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let helper = MigrationLiveShapeTests(), service = CloudUpgradeFixtureService(device: helper.peer)
    let store = try CloudSyncStore(root: f.url("sync-failed-clock"), subject: helper.subject)
    let domain = "project-folders", sync = try helper.engine(store, service, domains: [domain])
    try await sync.register(adapter: MigrationClockOwner(domain, row: "I26", fail: true))
    let packs = try (0..<1_100).map { [try operation(domain: domain, entity: "unavailable-\($0)", device: helper.peer)] }
    try await helper.wait(packs, store: store, service: service)
    await sync.setKindWaitingPerPull(17); await sync.debugTrackCatchup()
    await sync.debugSetCatchupSeconds(0.001)
    await sync.startEvents()
    #expect(try await waitUntil(10) {
      let passes = await sync.debugCatchupPasses.count
      let invariant = await sync.debugSyncInvariant()
      return passes == 1 && invariant.idle
    })
    let passes = await sync.debugCatchupPasses
    #expect(passes.first?.attempted == 1, "the real 1 ms slice expires during the failed owner call")
    #expect(passes.first?.removed == 0)
    #expect(try store.kindWaitingCount() == 1_100)
    let calls = await service.calls
    try await Task.sleep(for: .milliseconds(300))
    #expect(await service.calls == calls)
    #expect(await sync.debugCatchupPasses.count == 1)
    await sync.stop()
  }

  @Test func productiveCatchupDoesNotRequestEmptySendMaintenanceBetweenBatches() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let helper = MigrationLiveShapeTests(), service = CloudUpgradeFixtureService(device: helper.peer)
    let store = try CloudSyncStore(root: f.url("sync-no-empty-sends"), subject: helper.subject)
    let domain = "brain/files/i09", sync = try helper.engine(store, service, domains: [domain])
    try await sync.register(adapter: MigrationClockOwner(domain, row: "I09"))
    let packs = try (0..<100).map { [try operation(domain: domain, entity: "incoming-\($0)", device: helper.peer)] }
    try await helper.wait(packs, store: store, service: service)
    await sync.setKindWaitingPerPull(17)
    await sync.debugTrackCatchup()
    await sync.startEvents()
    #expect(try await waitUntil(20) {
      let idle = await sync.debugSyncInvariant().idle
      return try store.kindWaitingCount() == 0 && idle
    })
    let sends = await sync.debugScheduledSendTurns
    let passes = await sync.debugCatchupPasses.count
    #expect(passes == 6)
    #expect(sends == 1, "launch requests one send turn; productive catch-up must not add empty send turns")
    // Download cleanup still releases payloads after each pull. Counting stubs would count
    // that required cleanup too, and cannot tell whether an extra send turn was scheduled.
    print("mig-fix8 quiet send turns: 100 arrivals over \(passes) batches; \(sends) launch send turn; no added empty send turns")
    await sync.stop()
  }

  @Test func existingLargeFilePartStoreGainsAnIndexedResourceLookupOnReopen() throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let path = f.url("parts.db").path
    let db = try BackendCloudBrainFilesDatabase(path: path)
    try db.exec("DROP INDEX parts_resource_version")
    try db.exec("""
      WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<43205)
      INSERT INTO parts(op_id,op_hash,operation,kind,store_id,key,version,part,total,bytes,resource_hash,parents,origin_device,created_at,body)
      SELECT 'part-'||x,'hash',zeroblob(1024),'put','store','file/'||x,'version',0,1,0,'hash','[]','device',1,zeroblob(1024) FROM n
      """)
    let query = "SELECT part,total,bytes,resource_hash FROM parts WHERE store_id=? AND key=? AND version=? AND kind='put' ORDER BY part"
    let args: [DeckMemorySQL] = [.text("store"), .text("file/43205"), .text("version")]
    #expect(try db.rows("EXPLAIN QUERY PLAN " + query, args).contains { $0.text(3).contains("SCAN parts") })
    db.close()
    let reopened = try BackendCloudBrainFilesDatabase(path: path)
    let plan = try reopened.rows("EXPLAIN QUERY PLAN " + query, args).map { $0.text(3) }
    #expect(plan.contains { $0.contains("SEARCH parts USING INDEX parts_resource_version") })
    #expect(!plan.contains { $0.contains("TEMP B-TREE") })
    #expect(try reopened.rows(query, args).count == 1)
    print("mig-fix8 part lookup: 43205 existing rows; reopen adds resource index; indexed lookup returns one matching part")
  }
}
