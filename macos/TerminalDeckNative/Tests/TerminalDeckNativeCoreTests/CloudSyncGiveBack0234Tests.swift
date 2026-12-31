import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// Mac 0.23.4 hotfix: project folders filled `sync.sqlite` on the Mac mini (faults 2 and 4 of
/// notes/release-20261120/DISK-CLOUD-FOLDER.md).
final class CloudSyncGiveBack0234Tests: XCTestCase, @unchecked Sendable {
  let device = "33333333-3333-4333-8333-333333333333"
  let subject = "11111111-1111-4111-8111-111111111111"
  let pieces = "project-folders"
  var roots: [URL] = []
  override func tearDown() {
    for root in roots { try? FileManager.default.removeItem(at: root) }
    roots = []
    super.tearDown()
  }
  func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudSync-0234-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    roots.append(root)
    return root
  }
  /// A piece-like record: `size` characters of data (incompressible enough to fill pages).
  func op(domain: String, size: Int = 30_000) throws -> CloudOperation {
    let id = UUID().uuidString.lowercased()
    var generator = SystemRandomNumberGenerator()
    let data = Data((0..<(size * 3 / 4)).map { _ in UInt8.random(in: 0...255, using: &generator) }).base64EncodedString()
    let payload = CloudValue(.object([.init("data", .string(data))]))
    return .init(v: 1, opId: id, originDevice: device, domain: domain, entityId: id, revision: id, parents: [], kind: .put, projectId: nil,
      source: .init(sourceId: "files/I26/projects", recordId: id), createdAt: 1000, payload: payload,
      payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(payload)))
  }
  func makeStore(_ root: URL) throws -> CloudSyncStore { try .init(root: root, subject: .init(issuer: "https://identity.test", sub: subject)) }
  func engine(root: URL, server: CloudSyncFixtureServer, freeDisk: Int64 = 100 << 30,
              reallyFreeDisk: (@Sendable (URL) -> Int64?)? = nil, more: Set<String> = [],
              fault: @escaping CloudSyncFault = { _ in }) async throws -> (CloudSyncEngine, CloudSyncStore) {
    let store = try makeStore(root)
    try store.set("baseline", "feed")
    let adapter = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("domain"))
    let key = Data(0..<32)
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: try CloudSyncContent(subject: subject, epoch: 1, keyProvider: { _ in key }),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1, brainDomains: Set(["memory", "notes", pieces]).union(more),
      signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) }, verifySignature: { descriptor, _ in
        guard descriptor.signature == CloudSyncBytes.base64(Data(repeating: 7, count: 64)) else { throw CloudFailure.checksumMismatch }
      }, staging: CloudSyncStaging(freeBytes: { _ in freeDisk }, reallyFreeBytes: reallyFreeDisk ?? { _ in freeDisk }), fault: fault)
    try await engine.register(adapter: adapter)
    return (engine, store)
  }
  func count(_ store: CloudSyncStore, _ sql: String, _ args: [String] = []) throws -> Int {
    Int(String(decoding: try store.rows(sql, args.map { Data($0.utf8) })[0][0], as: UTF8.self)) ?? -1
  }

  /// Fault 2: a handover's receipt no longer sums the whole queue; fault 1: the queue is measured by kind, bounded.
  func testHandoverCountsOnlyItsOwnBytesAndTheQueueIsMeasuredByKind() throws {
    let store = try makeStore(try scratch())
    let first = try op(domain: pieces), second = try op(domain: pieces), memory = try op(domain: "memory", size: 2_000)
    _ = try store.enqueue([first])
    let receipt = try store.enqueue([second])
    let secondBytes = Int64(try CloudSyncCanonical.encode(second).count)
    XCTAssertEqual(receipt.bytes, secondBytes, "only this call's record, not the whole queue")
    XCTAssertEqual(receipt.queued, 2)
    _ = try store.enqueue([memory])
    let both = Int64(try CloudSyncCanonical.encode(first).count) + secondBytes
    XCTAssertEqual(try store.queuedBytes(domain: pieces, stopAfter: .max), both)
    XCTAssertEqual(try store.queuedBytes(domain: "memory", stopAfter: .max), Int64(try CloudSyncCanonical.encode(memory).count))
    XCTAssertEqual(try store.queuedBytes(domain: nil, stopAfter: .max), both + Int64(try CloudSyncCanonical.encode(memory).count))
    // The waiting rows have their own index, used by the measure.
    let plan = try store.rows("EXPLAIN QUERY PLAN SELECT o.rowid,length(r.bytes) FROM outbox o JOIN records r ON r.opId=o.opId WHERE o.state='queued' AND o.domain=? AND o.rowid>0 ORDER BY o.rowid LIMIT 512", [Data(pieces.utf8)])
    XCTAssertTrue(plan.contains { String(decoding: $0.last ?? Data(), as: UTF8.self).contains("outbox_queued_domain") })
  }

  /// 0.23.4 CPU (23 Nov): the send loop's queue read gives rows in queue order and stops at its limit; its parked and
  /// pack checks are index lookups. Before, the waiting-rows index made SQLite take, check and sort every waiting record
  /// (with its content) for each pack: about 35-50 minutes of CPU per pack on the Mac mini. s30 (25 Dec): one kind at a
  /// time through that index, so records already sent are not passed and nothing is sorted.
  func testTheSendLoopReadsTheQueueInRowOrderWithIndexedChecks() throws {
    let store = try makeStore(try scratch())
    let first = try op(domain: pieces, size: 2_000), second = try op(domain: pieces, size: 2_000), third = try op(domain: "memory", size: 2_000)
    _ = try store.enqueue([first]); _ = try store.enqueue([second]); _ = try store.enqueue([third])
    try store.execute("UPDATE outbox SET state='acknowledged' WHERE opId=?", [Data(first.opId.utf8)])
    let query = store.pendingQuery(limit: 256, domain: pieces, deviceId: device, sendable: true)
    let plan = try store.rows("EXPLAIN QUERY PLAN " + query.sql, query.args).map { String(decoding: $0.last ?? Data(), as: UTF8.self) }
    XCTAssertTrue(plan.contains { $0.hasPrefix("SEARCH outbox USING") && $0.contains("outbox_queued_domain (domain=? AND rowid<?)") }, plan.joined(separator: " | "))
    XCTAssertFalse(plan.contains { $0.hasPrefix("SCAN outbox") }, plan.joined(separator: " | "))
    XCTAssertFalse(plan.contains { $0.contains("TEMP B-TREE") }, "no sort of every waiting record: " + plan.joined(separator: " | "))
    XCTAssertTrue(plan.contains { $0.contains("outbox_parked_entity") }, plan.joined(separator: " | "))
    XCTAssertTrue(plan.contains { $0.contains("segment_ops_op") }, plan.joined(separator: " | "))
    XCTAssertFalse(plan.contains { $0.hasPrefix("SCAN so") }, plan.joined(separator: " | "))
    // Same answer as before: waiting records in queue order, up to the limit.
    XCTAssertEqual(try store.pending(limit: 1, domains: [pieces, "memory"], deviceId: device, sendable: true).map(\.opId), [second.opId])
    XCTAssertEqual(try store.pending(limit: 256, domains: [pieces, "memory"], deviceId: device, sendable: true).map(\.opId), [second.opId, third.opId])
  }

  /// Fault 4a: acknowledged project-folder pieces and their sealed pack leave their content at once (other kinds keep
  /// their sealed copy), and the feed's read-back of an own pack settles without a download. Since 26 Nov (4efa5755b,
  /// cause D) that holds for an own pack of ANY kind, also one without an adapter here: this Mac made it, the Cloud gave its
  /// receipt and it was read back byte for byte, so it never waits for its kind. ANOTHER Mac's pack of a kind this Mac does
  /// not take still waits, untouched: testSecondPassAPackOfAKindThisMacDoesNotTakeWaitsAndStopsNothing.
  func testAcknowledgedPiecesReleaseAtOnceAndTheReadBackDownloadsNothing() async throws {
    let serverRoot = try scratch(), clientRoot = try scratch()
    let server = try CloudSyncFixtureServer(root: serverRoot, device: device)
    let (engine, store) = try await engine(root: clientRoot, server: server)
    // `notes` has no adapter on this Mac: its own pack is settled from what this Mac kept, never applied.
    let piece = try op(domain: pieces), memory = try op(domain: "notes", size: 2_000)
    _ = try await engine.enqueue([piece])
    _ = try await engine.enqueue([memory])
    _ = try await engine.flush()
    XCTAssertEqual(try count(store, "SELECT count(*) FROM outbox WHERE state='acknowledged'"), 2)
    let pieceBytes = try XCTUnwrap(store.rows("SELECT bytes FROM records WHERE opId=?", [Data(piece.opId.utf8)]).first?[0])
    XCTAssertEqual(pieceBytes, try CloudSyncCanonical.encode(CloudSyncStore.skeleton(piece)), "the piece keeps only its skeleton")
    let memoryBytes = try XCTUnwrap(store.rows("SELECT bytes FROM records WHERE opId=?", [Data(memory.opId.utf8)]).first?[0])
    // The step that sent it also read the feed: the own pack was settled there, and only a settled record leaves its content.
    XCTAssertEqual(try count(store, "SELECT count(*) FROM verified_ops WHERE opId=?", [memory.opId]), 1)
    XCTAssertEqual(try count(store, "SELECT count(*) FROM op_receipts WHERE opId=?", [memory.opId]), 1, "the Cloud's receipt is kept")
    XCTAssertEqual(memoryBytes, try CloudSyncCanonical.encode(CloudSyncStore.skeleton(memory)), "a settled own record keeps only its skeleton")
    let sealed = try store.rows("SELECT bytes FROM segments").map { try JSONDecoder().decode(CloudSegment.self, from: $0[0]) }
    XCTAssertEqual(sealed.filter { $0.descriptor.domains == [pieces] }.map(\.ciphertext), [""], "the piece's pack keeps no sealed copy")
    XCTAssertTrue(sealed.filter { $0.descriptor.domains == ["notes"] }.allSatisfy { !$0.ciphertext.isEmpty })
    _ = try await engine.pull()
    let pieceSegment = try XCTUnwrap(sealed.first { $0.descriptor.domains == [pieces] }).descriptor.segmentId
    XCTAssertEqual(try count(store, "SELECT count(*) FROM applied WHERE segmentId=?", [pieceSegment]), 1, "the own pack is settled")
    XCTAssertEqual(try count(store, "SELECT count(*) FROM verified_ops WHERE opId=?", [piece.opId]), 1)
    XCTAssertEqual(try count(store, "SELECT count(*) FROM kind_waiting_packs"), 0, "an own pack never waits for its kind")
    XCTAssertEqual(try count(store, "SELECT count(*) FROM applied"), sealed.count, "both own packs are settled at their position")
    // Each pack was read back once before its acknowledgement; the feed brought neither down again.
    let downloads = await server.segmentDownloads
    XCTAssertEqual(downloads, sealed.count)
    XCTAssertEqual(try store.rows("SELECT bytes FROM records WHERE opId=?", [Data(piece.opId.utf8)]).first?[0], pieceBytes, "not filled again")
  }

  /// Fault 4a (an earlier build's backlog) and 4c: once, acknowledged pieces left full are released, and at a quiet
  /// moment the file gives the empty pages back to the disk (not when the disk lacks twice the live data plus 5 GB).
  func testBacklogReleasesOnceAndTheFileShrinksOnlyWithRoomOnDisk() async throws {
    let serverRoot = try scratch(), clientRoot = try scratch()
    let server = try CloudSyncFixtureServer(root: serverRoot, device: device)
    var (engine, store) = try await engine(root: clientRoot, server: server, freeDisk: 1 << 30)
    for _ in 0..<60 { _ = try await engine.enqueue([try op(domain: pieces, size: 40_000)]) }
    // An earlier build: acknowledged, content kept (no release at acknowledgement then).
    try store.execute("UPDATE outbox SET state='acknowledged'")
    let before = try store.fileSpace()
    XCTAssertEqual(try store.releaseAcknowledgedBacklog(), 60)
    XCTAssertEqual(try count(store, "SELECT count(*) FROM record_stubs"), 60)
    XCTAssertEqual(try store.releaseAcknowledgedBacklog(), 0, "once")
    let freed = try store.fileSpace()
    XCTAssertGreaterThan(freed.free, before.free + 500_000)
    await engine.setCompactMinimumFreeBytes(100_000)
    let refused = await engine.compactIfDue()
    XCTAssertFalse(refused, "1 GB free is less than twice the live data plus 5 GB")
    XCTAssertEqual(try store.fileSpace().file, freed.file)
    (engine, store) = try await self.engine(root: clientRoot, server: server)
    await engine.setCompactMinimumFreeBytes(100_000)
    let compacted = await engine.compactIfDue()
    XCTAssertTrue(compacted)
    let after = try store.fileSpace()
    XCTAssertLessThan(after.file, freed.file / 2)
    XCTAssertLessThan(after.free, 100_000)
    XCTAssertEqual(try count(store, "SELECT count(*) FROM records"), 60, "nothing lost; the store's own connection still works")
    let again = await engine.compactIfDue()
    XCTAssertFalse(again, "not again within 7 days")
  }

  /// 15 Dec (part 15): his AI files are released when the Cloud acknowledges them, like project-folder pieces. A crash at any
  /// step of a send (the app stops there and starts again on the same store) loses no record and sends none twice.
  func testAIFilePiecesReleaseAtAcknowledgementAndACrashAtAnyStepLosesNothing() async throws {
    let ai = CloudBrainFilesFormat.domain("I09")
    XCTAssertTrue(CloudSyncStore.releasedOnAcknowledge.contains(ai))
    for point in [CloudSyncKillPoint.afterLocalWrite, .afterUpload, .afterFinalize, .afterCommit] {
      let serverRoot = try scratch(), clientRoot = try scratch()
      let server = try CloudSyncFixtureServer(root: serverRoot, device: device)
      let faults = CloudSyncTests.FaultBox()
      faults.add(point, CancellationError())
      let (first, _) = try await engine(root: clientRoot, server: server, more: [ai], fault: { try faults.take($0) })
      let piece = try op(domain: ai)
      do { _ = try await first.enqueue([piece]) } catch {}
      do { _ = try await first.flush() } catch {}
      await first.stop()
      // The app starts again on the same store.
      let (again, store) = try await engine(root: clientRoot, server: server, more: [ai])
      if point == .afterLocalWrite, try count(store, "SELECT count(*) FROM outbox WHERE opId=?", [piece.opId]) == 0 {
        _ = try await again.enqueue([piece])   // stopped before the record was kept: the owner hands it over again
      }
      _ = try await again.flush()
      XCTAssertEqual(try count(store, "SELECT count(*) FROM outbox WHERE opId=? AND state='acknowledged'", [piece.opId]), 1, "\(point): acknowledged")
      let segments = await server.segmentCount()
      XCTAssertEqual(segments, 1, "\(point): in the Cloud once")
      let kept = try XCTUnwrap(store.rows("SELECT bytes FROM records WHERE opId=?", [Data(piece.opId.utf8)]).first?[0])
      XCTAssertEqual(kept, try CloudSyncCanonical.encode(CloudSyncStore.skeleton(piece)), "\(point): only its skeleton is kept")
      let sealed = try store.rows("SELECT bytes FROM segments").map { try JSONDecoder().decode(CloudSegment.self, from: $0[0]) }
      XCTAssertEqual(sealed.filter { $0.descriptor.domains == [ai] }.map(\.ciphertext), [""], "\(point): its pack keeps no sealed copy")
      await again.stop()
    }
  }
}
