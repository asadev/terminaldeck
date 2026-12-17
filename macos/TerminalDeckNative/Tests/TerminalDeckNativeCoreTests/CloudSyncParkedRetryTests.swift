import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// Parked memory (14 Nov, the owner's MacBook): two arriving records sat parked all day ("This Mac could not take this
/// record") with a growing back-off. The line said "Sync now tries again", he pressed it seven times, and nothing was
/// tried: only a launch or the back-off retried them. And after the morning the log said nothing about them.
extension CloudSyncTests {
  private final class ParkedLines: @unchecked Sendable {
    private let lock = NSLock(); private var all: [String] = []
    func add(_ line: String) { lock.withLock { all.append(line) } }
    func snapshot() -> [String] { lock.withLock { all } }
  }
  private func parkedCount(_ store: CloudSyncStore) throws -> Int {
    Int(String(decoding: try store.rows("SELECT count(*) FROM parked_ops")[0][0], as: UTF8.self)) ?? 0
  }

  func testParkedWakeIgnoresOverdueHeldUnregisteredAndConflictedRows() async throws {
    let root = try scratch()
    let server = try CloudSyncFixtureServer(root: scratch(), device: device)
    let (client, store) = try await round4TwoDomainClient(root, server: server)
    let now = CloudSyncBytes.now(), overdue = now - 30_000, future = now + 60_000
    // Legacy conflicts can already have a positive retry time. Zero denotes a row waiting behind another record.
    try store.execute("""
      INSERT INTO parked_ops VALUES
        ('held','memory','held','fixture-source','',x'',x'','refused',0,0,\(overdue),\(now)),
        ('future','notes','future','fixture-source','',x'',x'','refused',0,0,\(future),\(now)),
        ('conflict','notes','conflict','fixture-source','',x'',x'','conflict',1,0,\(overdue - 1),\(now)),
        ('waiting','notes','waiting','fixture-source','',x'',x'','waiting',0,0,0,\(now))
      """)
    let registered = try await client.nextParkedRetry()
    XCTAssertEqual(registered, overdue)
    await client.hold(domains: ["memory"])
    let held = try await client.nextParkedRetry()
    XCTAssertEqual(held, future)
    await client.takeAgain(domains: ["memory"])
    let resumed = try await client.nextParkedRetry()
    XCTAssertEqual(resumed, overdue)
    await client.withdraw(domains: ["memory"])
    let withdrawn = try await client.nextParkedRetry()
    XCTAssertEqual(withdrawn, future)
    await client.withdraw(domains: ["notes"])
    let noOwners = try await client.nextParkedRetry()
    XCTAssertNil(noOwners)
    let adapter = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("memory"))
    try await client.register(adapter: adapter)
    let reregistered = try await client.nextParkedRetry()
    XCTAssertEqual(reregistered, overdue)
  }

  func testSyncNowRetriesParkedArrivalsAtOnceAndAnArrivalParkedOverADayIsNamedInTheLog() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device)
    let (mini, miniStore, miniAdapter) = try await feedEngine(root: scratch(), server: server, deviceId: device)
    _ = try await mini.bootstrap([feedSetup([try incompressible("mini-0")])])

    // The other Mac sends one record that lands and two this Mac cannot take yet.
    await server.switchDevice(secondMac)
    let (book, _, _) = try await feedEngine(root: scratch(), server: server, deviceId: secondMac)
    let fine = try incompressible("book-fine", origin: secondMac)
    let refused = try (0..<2).map { try incompressible("book-refused-\($0)", origin: secondMac) }
    _ = try await book.bootstrap([feedSetup([fine])])
    _ = try await book.enqueue(refused)
    _ = try await book.flush()
    await book.stop()

    await server.switchDevice(device)
    await miniAdapter.refuseWithIdReused(Set(refused.map(\.entityId)))
    _ = try await mini.pull()
    XCTAssertEqual(try parkedCount(miniStore), 2, "the two are parked, the feed went on")
    let landed = await miniAdapter.rows
    XCTAssertNotNil(landed[fine.opId])

    // The cause is gone (a fixed build), but the back-off has not run out: an ordinary pass leaves them parked.
    await miniAdapter.refuseWithIdReused([])
    _ = try await mini.pull()
    XCTAssertEqual(try parkedCount(miniStore), 2, "an ordinary pass keeps the back-off")

    // Parked since two days: one plain line names the kind and the reason.
    try miniStore.execute("UPDATE parked_ops SET parkedAt=parkedAt-172800000")
    let lines = ParkedLines()
    CloudSyncDiagnostics.shared.setSink { lines.add($0) }
    defer { CloudSyncDiagnostics.shared.setSink(nil) }

    // His press: every parked arrival is tried at once, whatever its back-off.
    try await mini.syncNow()
    XCTAssertEqual(try parkedCount(miniStore), 0, "Sync now tried the parked arrivals at once")
    let rows = await miniAdapter.rows
    for record in refused { XCTAssertNotNil(rows[record.opId], record.entityId) }
    let said = lines.snapshot().filter { $0.contains("has waited on this Mac for more than a day") }
    XCTAssertEqual(said.count, 2, "\(lines.snapshot())")
    XCTAssertTrue(said.allSatisfy { $0.contains(refused[0].domain) }, "the line names the kind")
    await mini.stop()
  }
}
