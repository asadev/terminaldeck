import Foundation
import XCTest
@testable import TerminalDeckNativeCore

/// s30 (25 Dec 2026, profile of 0.23.7.26): one pack read the whole packs table, the whole list of records already sent
/// and every receipt. The same answers now come from the waiting rows only.
extension CloudSyncTests {
  private func s30Op(_ index: Int, domain: String, bytes: Int, text: Bool = false, entity: String? = nil) throws -> CloudOperation {
    let id = UUID().uuidString.lowercased()
    let data = text ? String(repeating: "line \(index) of a plain text file\n", count: max(1, bytes / 32))
      : Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
    let payload = CloudValue(.object([.init("data", .string(data))]))
    return .init(v: 1, opId: id, originDevice: device, domain: domain, entityId: entity ?? domain + "/\(index)", revision: id, parents: [], kind: .put,
      projectId: "fixture-project", source: .init(sourceId: "s30", recordId: "part/\(index)"), createdAt: 1000, payload: payload,
      payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(payload)))
  }
  private func s30Plan(_ store: CloudSyncStore, _ sql: String, _ args: [Data] = []) throws -> String {
    try store.rows("EXPLAIN QUERY PLAN " + sql, args).map { String(decoding: $0.last ?? Data(), as: UTF8.self) }.joined(separator: " | ")
  }

  /// The merged read of the kinds gives the same records in the same order as the walk of the whole list it replaces,
  /// with sent, parked, held (file missing), left-out and already sealed records among them.
  func testS30TheQueueReadGivesTheSameRecordsInTheSameOrderAsTheWholeWalk() throws {
    let store = try makeStore(try scratch())
    let kinds = ["agents", "brain/memory/i02", "notes", "project-folders"]
    var all: [CloudOperation] = []
    for index in 0..<600 { all.append(try s30Op(index, domain: kinds[Int.random(in: 0..<4)], bytes: 8, entity: "e\(index % 90)")) }
    for start in stride(from: 0, to: 600, by: 50) { _ = try store.enqueue(Array(all[start..<start + 50])) }
    try store.transaction {
      for op in all {
        switch Int.random(in: 0..<10) {
        case 0...3: try store.execute("UPDATE outbox SET state='acknowledged' WHERE opId=?", [Data(op.opId.utf8)])
        case 4 where Bool.random(): try store.execute("UPDATE outbox SET state='parked' WHERE opId=?", [Data(op.opId.utf8)])
        case 5: try store.execute("INSERT INTO outbox_files(opId,blobId) VALUES (?,CAST('missing' AS BLOB))", [Data(op.opId.utf8)])
        case 6: try store.execute("INSERT INTO segment_ops(segmentId,opId) VALUES (CAST('on-its-way' AS BLOB),?)", [Data(op.opId.utf8)])
          try store.execute("INSERT OR IGNORE INTO segment_bindings(segmentId,deviceId) VALUES (CAST('on-its-way' AS BLOB),?)", [Data(device.utf8)])
        default: break
        }
      }
    }
    for wanted in [Set(kinds), ["notes"], ["notes", "project-folders"], ["nothing"]] as [Set<String>] {
      for limit in [1, 16, 32, 256] {
        let names = wanted.sorted()
        let walk = try store.rows("SELECT outbox.opId FROM outbox NOT INDEXED JOIN records r ON r.opId=outbox.opId WHERE outbox.state='queued' AND outbox.domain IN (" +
          names.map { _ in "?" }.joined(separator: ",") + ") AND NOT EXISTS (SELECT 1 FROM outbox_files f WHERE f.opId=outbox.opId AND NOT EXISTS (SELECT 1 FROM objects o WHERE o.blobId=f.blobId))" +
          " AND NOT EXISTS (SELECT 1 FROM outbox p WHERE p.state='parked' AND p.domain=outbox.domain AND p.entityId=outbox.entityId AND p.rowid<outbox.rowid)" +
          " AND NOT EXISTS (SELECT 1 FROM segment_ops sent WHERE sent.opId=outbox.opId) ORDER BY outbox.rowid LIMIT \(limit)", names.map { Data($0.utf8) })
          .map { String(decoding: $0[0], as: UTF8.self) }
        XCTAssertEqual(try store.pending(limit: limit, domains: wanted, deviceId: device, sendable: true, skippingSegments: ["on-its-way"]).map(\.opId), walk, "\(names) \(limit)")
        // Small records: the read of one pack goes on to the full 256.
        if limit == 256 {
          XCTAssertEqual(try store.pendingForPack(first: 16, enough: 500_000, most: 2_000_000, oneKind: true, domains: wanted, deviceId: device,
            skippingSegments: ["on-its-way"]).map(\.opId), walk)
        }
      }
    }
    let queued = try store.queuedCounts()
    XCTAssertEqual(try store.queuedDomains(), queued.keys.sorted())
    XCTAssertEqual(try store.queuedCounts(upTo: 10), queued.mapValues { min($0, 10) })
  }

  /// A store of an earlier build gains the indexes when it opens or first needs them, and the statements of a pack use them.
  func testS30EachStatementOfAPackReadsOnlyTheWaitingRows() throws {
    let root = try scratch()
    do { let old = try makeStore(root); try old.execute("DROP INDEX segments_unsent") }
    let store = try makeStore(root)
    let unsent = try s30Plan(store, "SELECT segmentId FROM segments WHERE receipt IS NULL ORDER BY rowid LIMIT 64 OFFSET 0")
    XCTAssertTrue(unsent.contains("segments_unsent"), unsent)
    XCTAssertFalse(unsent.contains("TEMP B-TREE"), unsent)
    XCTAssertTrue(try store.rows("SELECT 1 FROM sqlite_master WHERE name='op_receipts_seq'").isEmpty, "not made while the app starts")
    try store.execute("INSERT INTO kind_waiting_packs(seq,class,deviceId,domains,waitingSince) VALUES (?,CAST('brain' AS TEXT),?,x'5b5d',0)", [Data("7".utf8), Data(device.utf8)])
    var unsettled: Set<String> = []
    XCTAssertEqual(try store.settleOwnListedPacks(deviceId: device, limit: 256, unsettled: &unsettled), 0)
    XCTAssertEqual(unsettled, ["7"])
    let receipts = try s30Plan(store, "SELECT CAST(r.seq AS TEXT),so.segmentId FROM op_receipts r JOIN segment_ops so ON so.opId=r.opId WHERE r.seq IN (?)", [Data("7".utf8)])
    XCTAssertTrue(receipts.contains("op_receipts_seq"), receipts)
    XCTAssertFalse(receipts.contains("SCAN"), receipts)
  }

  /// Files that compress and files that do not, in turn: every record goes up once, in queue order, and no pack is over
  /// the service's limit or left half empty while more waited.
  func testS30PacksStayFullInOrderAndNothingIsSentTwice() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device)
    let (engine, store, _) = try await engine(root: scratch(), server: server)
    let parts = try (0..<180).map { index in
      (index / 45) % 2 == 0 ? try s30Op(index, domain: "memory", bytes: 32_768) : try s30Op(index, domain: "memory", bytes: 12_000, text: true)
    }
    for start in stride(from: 0, to: parts.count, by: 15) { _ = try store.enqueue(Array(parts[start..<start + 15])) }
    while try store.hasQueued() { _ = try await engine.flush() }
    let packs = try store.rows("SELECT s.bytes,s.operationIds FROM segments s ORDER BY s.rowid").map {
      (try JSONDecoder().decode(CloudSegment.self, from: $0[0]).descriptor, try JSONDecoder().decode([String].self, from: $0[1])) }
    XCTAssertEqual(packs.flatMap(\.1), parts.map(\.opId), "each record once, in queue order")
    XCTAssertTrue(packs.allSatisfy { $0.0.bytes <= 262_144 })
    XCTAssertEqual(packs[0].0.opCount, 5); XCTAssertEqual(packs[1].0.opCount, 5)
    XCTAssertGreaterThan(packs.map(\.0.opCount).max() ?? 0, 20, "text files still fill a pack: \(packs.map(\.0.opCount))")
    XCTAssertLessThanOrEqual(packs.count, 24, "\(packs.map(\.0.opCount))")
    let sent = await server.disk.segments.count
    XCTAssertEqual(sent, packs.count)
  }
}
