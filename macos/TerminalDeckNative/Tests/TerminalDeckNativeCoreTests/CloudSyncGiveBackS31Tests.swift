import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// s31 (26 Dec): on the Mac mini half of `sync.sqlite` (1.9 of 3.8 GB) was empty inside pages in use, which the old rule
/// never saw, and the upload queue never ran dry, so the file never shrank.
final class CloudSyncGiveBackS31Tests: XCTestCase, @unchecked Sendable {
  private let base = CloudSyncGiveBack0234Tests()
  override func tearDown() { base.tearDown(); super.tearDown() }

  /// Sent pieces as a real send leaves them (a stub alone in its page), and as many bytes of others still waiting.
  private func filled(sent: Int, waiting: Int, freeDisk: Int64 = 100 << 30,
                      reallyFreeDisk: (@Sendable (URL) -> Int64?)? = nil) async throws -> (CloudSyncEngine, CloudSyncStore, URL) {
    let root = try base.scratch(), server = try CloudSyncFixtureServer(root: try base.scratch(), device: base.device)
    let (engine, store) = try await base.engine(root: root, server: server, freeDisk: freeDisk, reallyFreeDisk: reallyFreeDisk)
    // Eight at a time, as packs go: the space their content took whole is used again by the next ones; what stays is the
    // page each stub sits in.
    for _ in 0..<(sent / 8) {
      let pieces = try (0..<8).map { _ in try base.op(domain: base.pieces, size: Int.random(in: 14_000...18_000)) }, ids = pieces.map(\.opId)
      _ = try await engine.enqueue(pieces)
      for id in ids { try store.execute("UPDATE outbox SET state='acknowledged' WHERE opId=?", [Data(id.utf8)]) }
      try store.releaseAcknowledged(ids)
    }
    for _ in 0..<waiting { _ = try await engine.enqueue([try base.op(domain: base.pieces, size: 40_000)]) }
    await engine.setCompactMinimumFreeBytes(200_000)
    return (engine, store, root)
  }

  func testEmptySpaceInsidePagesIsFoundAndGivenBackWhileFilesStillWait() async throws {
    let (engine, store, root) = try await filled(sent: 800, waiting: 4)
    let before = try store.fileSpace(), inside = try XCTUnwrap(CloudSyncStore.emptyInsidePages(root: root))
    XCTAssertLessThan(before.free * 2, before.file, "the old rule sees too few whole empty pages")
    XCTAssertGreaterThan(inside * 3, before.file)
    let rows = try store.rows("SELECT rowid,opId,state FROM outbox ORDER BY rowid"), records = try store.rows("SELECT rowid,opId,bytes FROM records ORDER BY rowid")
    await engine.measureEmptyInsidePages()
    try store.set("insideMeasuredAt", CloudSyncBytes.now())
    let given = await engine.compactIfDue()
    XCTAssertTrue(given)
    XCTAssertLessThan(try store.fileSpace().file, before.file * 2 / 3)
    XCTAssertEqual(try store.rows("SELECT rowid,opId,state FROM outbox ORDER BY rowid"), rows, "queue order is by row number")
    XCTAssertEqual(try store.rows("SELECT rowid,opId,bytes FROM records ORDER BY rowid"), records)
    let again = await engine.compactIfDue()
    XCTAssertFalse(again, "once in 7 days")
  }

  /// A measurement of the file as it was before its rewrite is dropped.
  func testAMeasurementFromBeforeTheRewriteIsDropped() async throws {
    let (engine, store, _) = try await filled(sent: 8, waiting: 0)
    await engine.measureEmptyInsidePages { _ in 700 }
    XCTAssertEqual(try store.value("insideEmptyBytes") as Int64?, 700)
    await engine.measureEmptyInsidePages { _ in
      try? store.set("compactedAt", CloudSyncBytes.now()); try? store.set("insideEmptyBytes", Int64(0))
      return 900
    }
    XCTAssertEqual(try store.value("insideEmptyBytes") as Int64?, 0)
  }

  func testNothingIsRewrittenWithoutRoomOnDiskOrBeforeItWasMeasured() async throws {
    let (engine, store, _) = try await filled(sent: 800, waiting: 0, freeDisk: 5 << 30)
    let before = try store.fileSpace().file
    try store.set("insideMeasuredAt", CloudSyncBytes.now())
    let unknown = await engine.compactIfDue()
    XCTAssertFalse(unknown, "not measured: nothing is claimed")
    await engine.measureEmptyInsidePages()
    let refused = await engine.compactIfDue()
    XCTAssertFalse(refused, "the 5 GB floor stays")
    XCTAssertEqual(try store.fileSpace().file, before)
  }
}
