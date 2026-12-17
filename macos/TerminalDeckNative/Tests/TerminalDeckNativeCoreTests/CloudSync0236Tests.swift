import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// Mac 0.23.6 (Asad, 23 Nov: "why its not syncing properly from this mac"): his other data goes up before the 201,528
/// project-folder pieces 0.23.3 queued, a send step ends after a slice so the fetch runs, and the progress read no
/// longer walks the whole queue once per source (notes/release-20261121/MAC-0236-SYNC.md).
final class CloudSync0236Tests: XCTestCase, @unchecked Sendable {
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
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudSync-0236-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    roots.append(root)
    return root
  }
  func op(domain: String, size: Int = 30_000) throws -> CloudOperation {
    let id = UUID().uuidString.lowercased()
    var generator = SystemRandomNumberGenerator()
    let data = Data((0..<(size * 3 / 4)).map { _ in UInt8.random(in: 0...255, using: &generator) }).base64EncodedString()
    let payload = CloudValue(.object([.init("data", .string(data))]))
    return .init(v: 1, opId: id, originDevice: device, domain: domain, entityId: id, revision: id, parents: [], kind: .put, projectId: nil,
      source: .init(sourceId: "files/I26/projects", recordId: id), createdAt: 1000, payload: payload,
      payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(payload)))
  }
  func engine(root: URL, server: CloudSyncFixtureServer) async throws -> (CloudSyncEngine, CloudSyncStore) {
    let store = try CloudSyncStore(root: root, subject: .init(issuer: "https://identity.test", sub: subject))
    try store.set("baseline", "feed")
    let adapter = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("domain"))
    let key = Data(0..<32)
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: try CloudSyncContent(subject: subject, epoch: 1, keyProvider: { _ in key }),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1, brainDomains: ["memory", "notes", pieces],
      signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) }, verifySignature: { descriptor, _ in
        guard descriptor.signature == CloudSyncBytes.base64(Data(repeating: 7, count: 64)) else { throw CloudFailure.checksumMismatch }
      }, staging: CloudSyncStaging(freeBytes: { _ in 100 << 30 }))
    try await engine.register(adapter: adapter)
    return (engine, store)
  }
  func count(_ store: CloudSyncStore, _ sql: String) throws -> Int {
    Int(String(decoding: try store.rows(sql)[0][0], as: UTF8.self)) ?? -1
  }

  /// His memory note queued AFTER 40 project-folder pieces goes up in the first pack; the pieces follow, read 16 at a
  /// time while they are large and 256 at a time when they are small.
  func testHisOtherDataGoesUpBeforeProjectFolderPieces() async throws {
    let server = try CloudSyncFixtureServer(root: try scratch(), device: device)
    let (engine, store) = try await engine(root: try scratch(), server: server)
    for _ in 0..<40 { _ = try await engine.enqueue([try op(domain: pieces)]) }
    let note = try op(domain: "memory", size: 2_000)
    _ = try await engine.enqueue([note])
    let kinds: Set<String> = ["memory", "notes", pieces]
    let next = try await engine.nextPending(kinds)
    XCTAssertEqual(next.map(\.opId), [note.opId], "the note first, although 40 pieces were queued before it")
    _ = try await engine.flush()
    let packs = try store.rows("SELECT bytes FROM segments ORDER BY rowid").map { try JSONDecoder().decode(CloudSegment.self, from: $0[0]).descriptor.domains }
    XCTAssertEqual(packs.first, ["memory"], "the first pack sent is his note: \(packs)")
    XCTAssertEqual(try count(store, "SELECT count(*) FROM outbox WHERE state='queued'"), 0)

    // Large pieces only (~41 KB each on the Mac mini; a sealed pack holds about 5): 16 read for a pack, not 256.
    for _ in 0..<20 { _ = try await engine.enqueue([try op(domain: pieces, size: 40_000)]) }
    let large = try await engine.nextPending(kinds)
    XCTAssertEqual(large.count, CloudSyncEngine.sentLastFirstRead)
    // Small pieces (small files): read on, so a pack is filled as before.
    _ = try await engine.flush()
    for _ in 0..<20 { _ = try await engine.enqueue([try op(domain: pieces, size: 1_000)]) }
    let small = try await engine.nextPending(kinds)
    XCTAssertEqual(small.count, 20)
  }

  /// A send step ends after its slice while more waits, and asks for itself again (after a fetch); nothing is lost.
  func testASendStepEndsAfterItsSliceAndTheNextGoesOn() async throws {
    let server = try CloudSyncFixtureServer(root: try scratch(), device: device)
    let (engine, store) = try await engine(root: try scratch(), server: server)
    for _ in 0..<12 { _ = try await engine.enqueue([try op(domain: pieces)]) }
    await engine.setSendSlice(0)
    _ = try await engine.flush()
    let afterOne = try count(store, "SELECT count(*) FROM outbox WHERE state='acknowledged'")
    XCTAssertGreaterThan(afterOne, 0)
    XCTAssertLessThan(afterOne, 12, "one pack, then the step ends")
    var steps = 1
    while try count(store, "SELECT count(*) FROM outbox WHERE state='queued'") > 0, steps < 20 { _ = try await engine.flush(); steps += 1 }
    XCTAssertEqual(try count(store, "SELECT count(*) FROM outbox WHERE state='acknowledged'"), 12)
    XCTAssertGreaterThan(steps, 1)
  }

  /// The progress read's held-for-files check starts from the file links (none on the Mac mini), not from every waiting
  /// row's record; the same answer otherwise.
  func testTheHeldForFilesCheckStartsFromTheFileLinks() throws {
    let store = try CloudSyncStore(root: try scratch(), subject: .init(issuer: "https://identity.test", sub: subject))
    for _ in 0..<3 { _ = try store.enqueue([try op(domain: pieces, size: 1_000)]) }
    let plan = try store.rows("EXPLAIN QUERY PLAN " + CloudSyncEngine.heldForFilesQuery).map { String(decoding: $0.last ?? Data(), as: UTF8.self) }
    XCTAssertTrue(plan.first?.hasPrefix("SCAN f") == true, plan.joined(separator: " | "))
    XCTAssertFalse(plan.contains { $0.hasPrefix("SCAN outbox") || $0.hasPrefix("SCAN r") }, plan.joined(separator: " | "))
    XCTAssertTrue(try store.rows(CloudSyncEngine.heldForFilesQuery).isEmpty)
  }

  /// 26 Nov (cause B): one kind failing at app start does not stop the kinds after it, its line names the step,
  /// and the retry never gives up (the pause stops growing at ten minutes).
  func testSyncCatchupSetupStepsGoOnPastAFailureAndRetryForEver() async throws {
    final class Seen: @unchecked Sendable { let lock = NSLock(); var ran: [String] = [], reported: [String] = []
      func add(_ s: String) { lock.withLock { ran.append(s) } }; func report(_ s: String) { lock.withLock { reported.append(s) } } }
    let seen = Seen()
    let failed = try await CloudSetupSteps.run([
      ("memory", { seen.add("memory") }),
      ("projects and agents", { seen.add("projects and agents"); throw CloudFailure.unavailable }),
      ("AI instruction files", { seen.add("AI instruction files") }),
      ("project folders", { seen.add("project folders") }),
    ], report: { step, _ in seen.report(step) })
    XCTAssertEqual(seen.ran, ["memory", "projects and agents", "AI instruction files", "project folders"])
    XCTAssertEqual(seen.reported, ["projects and agents"])
    XCTAssertEqual(failed as? CloudFailure, .unavailable)
    XCTAssertEqual((0..<9).map { CloudSetupSteps.retryDelay(attempt: $0) }, [10, 30, 60, 120, 300, 600, 600, 600, 600])
    do {
      _ = try await CloudSetupSteps.run([("stop", { throw CancellationError() }), ("after", { seen.add("after") })], report: { _, _ in })
      XCTFail("a stop is passed up")
    } catch is CancellationError {}
    XCTAssertFalse(seen.ran.contains("after"), "a stop wins over the remaining steps")
  }

  /// 26 Nov (cause D): a pack this Mac sent itself is never applied again when the feed brings it back, and own packs
  /// left in the refused or set-aside lists clear by themselves, locally (no download).
  func testSyncCatchupOwnSentPacksAreSettledNotAppliedAndLeaveTheLists() async throws {
    let server = try CloudSyncFixtureServer(root: try scratch(), device: device)
    let root = try scratch()
    let store = try CloudSyncStore(root: root, subject: .init(issuer: "https://identity.test", sub: subject))
    try store.set("baseline", "feed")
    let adapter = try CloudSyncFixtureAdapter(root: root.appendingPathComponent("domain"))
    let key = Data(0..<32)
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: try CloudSyncContent(subject: subject, epoch: 1, keyProvider: { _ in key }),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1, brainDomains: ["memory", "notes", pieces],
      signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) }, verifySignature: { descriptor, _ in
        guard descriptor.signature == CloudSyncBytes.base64(Data(repeating: 7, count: 64)) else { throw CloudFailure.checksumMismatch }
      }, staging: CloudSyncStaging(freeBytes: { _ in 100 << 30 }))
    try await engine.register(adapter: adapter)
    for _ in 0..<3 { _ = try await engine.enqueue([try op(domain: "memory", size: 2_000)]); _ = try await engine.flush() }
    XCTAssertEqual(try count(store, "SELECT count(*) FROM outbox WHERE state='acknowledged'"), 3)
    // The feed is read from the start again (as 0.23.6 did on the Mac mini): this Mac's own packs come back.
    try store.set("brainSeq", CloudSequence.zero)
    try store.execute("DELETE FROM applied")
    _ = try await engine.pull()
    let applied = await adapter.appliedOrder()
    XCTAssertEqual(applied, [], "nothing of this Mac's own is handed back to the adapter")
    XCTAssertEqual(try count(store, "SELECT count(*) FROM applied"), 3, "each own pack is settled at its position")

    // Own packs listed earlier (refused, or set aside for a kind) leave the lists by themselves.
    try store.execute("DELETE FROM applied")
    try store.recordRefused(seq: CloudSequence(1), storageClass: .brain, deviceId: device, reason: "This Mac could not apply this pack (checksumMismatch).")
    try store.waitForKind(seq: CloudSequence(2), storageClass: .brain, deviceId: device, domains: ["memory"])
    try store.recordRefused(seq: CloudSequence(3), storageClass: .brain, deviceId: "44444444-4444-4444-8444-444444444444", reason: "another Mac's")
    var unsettled: Set<String> = []
    XCTAssertEqual(try store.settleOwnListedPacks(deviceId: device, limit: 16, unsettled: &unsettled), 2)
    XCTAssertEqual(try count(store, "SELECT count(*) FROM refused_packs"), 1, "another Mac's refused pack stays listed")
    XCTAssertEqual(try store.kindWaitingCount(), 0)
  }

  /// Review M1: an own listed pack whose kept copy cannot be read (its receipt is not valid JSON) is passed over; the
  /// fetch goes on and the feed is still read.
  func testSyncCatchupAnUnreadableOwnListedPackNeverStopsTheFetch() async throws {
    let server = try CloudSyncFixtureServer(root: try scratch(), device: device)
    let (engine, store) = try await engine(root: try scratch(), server: server)
    _ = try await engine.enqueue([try op(domain: "memory", size: 2_000)]); _ = try await engine.flush()
    _ = try await engine.enqueue([try op(domain: "memory", size: 2_000)]); _ = try await engine.flush()
    _ = try await engine.pull()                                    // level with the feed at position 2
    try store.execute("UPDATE segments SET receipt=? WHERE rowid=(SELECT min(rowid) FROM segments)", [Data("not json".utf8)])
    try store.recordRefused(seq: CloudSequence(1), storageClass: .brain, deviceId: device, reason: "listed earlier")
    try store.recordRefused(seq: CloudSequence(2), storageClass: .brain, deviceId: device, reason: "listed earlier")
    var unsettled: Set<String> = []
    XCTAssertEqual(try store.settleOwnListedPacks(deviceId: device, limit: 16, unsettled: &unsettled), 1, "the readable one settles, the other is passed over")
    XCTAssertEqual(unsettled, ["1"], "remembered for this run")
    XCTAssertEqual(try store.settleOwnListedPacks(deviceId: device, limit: 16, unsettled: &unsettled), 0, "left out on the next call: no second scan, nothing blocked")
    try store.recordRefused(seq: CloudSequence(1), storageClass: .brain, deviceId: device, reason: "listed earlier")
    unsettled = []                                                 // a fresh run: the unreadable one is tried again
    // Something new in the feed: the fetch must read it, past the unreadable own listed pack.
    _ = try await engine.enqueue([try op(domain: "memory", size: 2_000)]); _ = try await engine.flush()
    let before = await server.requestedCursors.count
    _ = try await engine.pull()
    let after = await server.requestedCursors.count
    XCTAssertGreaterThan(after, before, "the feed is still read")
    let position: CloudSequence? = try store.value("brainSeq")
    XCTAssertEqual(position, CloudSequence(3), "the feed was read on past the tidy-up")
    XCTAssertEqual(try count(store, "SELECT count(*) FROM refused_packs"), 1, "the unreadable one stays listed, nothing else changed")
  }
}
