import Foundation
import XCTest
@testable import TerminalDeckNativeCore

/// s54 (26 Dec 2026, his Mac mini): the work of one step of a send grew with everything ever sent and with the whole queue.
/// These tests count what is read, never how long it takes.
extension CloudSyncTests {
  /// 74,286 packs, 3 of them with content left: only those three are asked for, and the answer is the one of before.
  func testS54OnlyPacksThatStillHoldTheirContentAreLookedUp() throws {
    let root = try scratch()
    do { let old = try makeStore(root); try old.execute("DROP INDEX segments_unstripped") } // a store of an earlier build
    let store = try makeStore(root)
    func pack(_ id: String, bytes: Int, receipt: Bool = true, applied: Bool = true) throws {
      let sealed = CloudSyncBytes.base64(Data(repeating: 1, count: bytes))
      let segment = CloudSegment(descriptor: .init(segmentId: id, requestId: id, storageClass: .brain, purpose: .brain, domains: ["memory"], keyEpoch: 1,
        sha256: String(repeating: "a", count: 64), bytes: Int64(bytes), opCount: 1, format: "td-ops-1", signature: "s"), ciphertext: sealed)
      try store.execute("INSERT INTO segments(segmentId,bytes,operationIds,receipt) VALUES (?,?,x'5b5d'," + (receipt ? "x'7b7d'" : "NULL") + ")",
        [Data(id.utf8), try CloudSyncCanonical.encode(segment)])
      if applied { try store.execute("INSERT INTO applied(segmentId,seq,digest) VALUES (?,?,x'00')", [Data(id.utf8), Data(id.utf8)]) }
    }
    try store.transaction {
      for index in 0..<2_000 { try pack("settled-\(index)", bytes: 10) }
      try pack("full-1", bytes: 9_000); try pack("full-2", bytes: 9_000)
      try pack("not-read-back", bytes: 9_000, applied: false)
      try pack("not-sent", bytes: 9_000, receipt: false)
    }
    let kept = "SELECT segmentId FROM segments INDEXED BY segments_unstripped WHERE receipt IS NOT NULL AND length(bytes)>4096 ORDER BY segmentId"
    func names(_ sql: String) throws -> [String] { try store.rows(sql).map { String(decoding: $0[0], as: UTF8.self) } }
    XCTAssertEqual(try names(kept), ["full-1", "full-2", "not-read-back"], "the index holds 3 of 2,004 packs")
    let plan = try store.rows("EXPLAIN QUERY PLAN " + CloudSyncStore.unstrippedSegmentsQuery).map { String(decoding: $0.last ?? Data(), as: UTF8.self) }
    XCTAssertTrue(plan.first?.contains("SCAN segments USING INDEX segments_unstripped") == true, "\(plan)")
    XCTAssertFalse(plan.contains { $0.contains("SCAN a") || $0.contains("SCAN applied") }, "\(plan)")
    XCTAssertEqual(try names(CloudSyncStore.unstrippedSegmentsQuery).sorted(),
      try names("SELECT segmentId,bytes FROM segments NOT INDEXED WHERE receipt IS NOT NULL AND length(bytes)>4096 AND segmentId IN (SELECT segmentId FROM applied)").sorted())
    try store.stripSettledSegments()
    XCTAssertEqual(try names(kept), ["not-read-back"])
    XCTAssertTrue(try names(CloudSyncStore.unstrippedSegmentsQuery).isEmpty)
    XCTAssertEqual(try names("SELECT segmentId FROM segments WHERE length(bytes)>4096 ORDER BY segmentId"), ["not-read-back", "not-sent"])
    // Its turn comes when it was read back.
    try store.execute("INSERT INTO applied(segmentId,seq,digest) VALUES (?,?,x'00')", [Data("not-read-back".utf8), Data("9".utf8)])
    try store.stripSettledSegments()
    XCTAssertEqual(try names("SELECT segmentId FROM segments WHERE length(bytes)>4096"), ["not-sent"])
  }
}
