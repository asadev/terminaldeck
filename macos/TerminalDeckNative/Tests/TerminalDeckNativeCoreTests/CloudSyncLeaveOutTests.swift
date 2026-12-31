import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// AI apps' own bin and cache files leave the queue as 'left-out': never sent, not counted as waiting, nothing deleted (the
/// rows stay), no removal made. His own instruction files stay queued, in order, and a record already sealed into a
/// pack that waits for its receipt is not touched.
final class CloudSyncLeaveOutTests: XCTestCase, @unchecked Sendable {
  let device = "33333333-3333-4333-8333-333333333333"
  let subject = "11111111-1111-4111-8111-111111111111"
  var roots: [URL] = []
  override func tearDown() {
    for root in roots { try? FileManager.default.removeItem(at: root) }
    roots = []
    super.tearDown()
  }
  func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudSync-LeaveOut-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    roots.append(root)
    return root
  }
  func op(_ recordId: String, domain: String = CloudBootFilesFormat.domain) throws -> CloudOperation {
    let id = UUID().uuidString.lowercased()
    let payload = CloudValue(.object([.init("data", .string(Data(recordId.utf8).base64EncodedString()))]))
    return .init(v: 1, opId: id, originDevice: device, domain: domain, entityId: id, revision: id, parents: [], kind: .put, projectId: nil,
      source: .init(sourceId: "files/I09/home", recordId: recordId), createdAt: 1000, payload: payload,
      payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(payload)))
  }
  func count(_ store: CloudSyncStore, _ sql: String) throws -> Int {
    Int(String(decoding: try store.rows(sql)[0][0], as: UTF8.self)) ?? -1
  }

  /// fix12 leave-out: the key-file records of files named by the checkout rule (whole files and their parts) leave the
  /// queue; a real .pem of the same checkout stays queued and is sent; nothing is deleted.
  func testFix12CheckoutKeyFilesLeaveTheQueueAndARealPemIsStillSent() async throws {
    let root = try scratch()
    let server = try CloudSyncFixtureServer(root: try scratch(), device: device)
    let store = try CloudSyncStore(root: root, subject: .init(issuer: "https://identity.test", sub: subject))
    try store.set("baseline", "feed")
    let key = Data(0..<32)
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: try CloudSyncContent(subject: subject, epoch: 1, keyProvider: { _ in key }),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1, brainDomains: ["project"],
      signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) }, verifySignature: { descriptor, _ in
        guard descriptor.signature == CloudSyncBytes.base64(Data(repeating: 7, count: 64)) else { throw CloudFailure.checksumMismatch }
      }, staging: CloudSyncStaging(freeBytes: { _ in 100 << 30 }))
    try await engine.register(adapter: try CloudSyncFixtureAdapter(root: root.appendingPathComponent("domain"), domain: "project"))
    let source = String(repeating: "a", count: 64), pem = String(repeating: "b", count: 64)
    let ids = [source, source + "/part/0", source + "/part/1", pem, pem + "/part/0"]
    for id in ids { _ = try await engine.enqueue([try op(id, domain: "project")]) }
    let rowsBefore = try count(store, "SELECT count(*) FROM outbox"), recordsBefore = try count(store, "SELECT count(*) FROM records")
    let left = try await engine.leaveOutQueued(domain: "project", where: CloudSyncEngine.filesAndTheirParts([source]))
    XCTAssertEqual(left, 3, "the source file and its two parts")
    XCTAssertEqual(try store.queuedCount(), 2, "the real .pem and its part still wait to go up")
    XCTAssertEqual(try count(store, "SELECT count(*) FROM outbox"), rowsBefore, "nothing deleted")
    XCTAssertEqual(try count(store, "SELECT count(*) FROM records"), recordsBefore, "nothing deleted")
    _ = try await engine.flush()
    XCTAssertEqual(try store.queuedCount(), 0, "the .pem went up")
    XCTAssertEqual(try count(store, "SELECT count(*) FROM outbox WHERE state='left-out'"), 3, "the left-out ones never went")
    // 31 Dec (row 27): they keep no copy of their files here; one that waits to go up keeps its content.
    _ = try await engine.enqueue([try op(pem + "/part/1", domain: "project")])
    try store.stubSettledRecords(); try store.stubSettledRecords()
    let kept = "SELECT count(*) FROM records r JOIN outbox o ON o.opId=r.opId WHERE json_type(CAST(r.bytes AS TEXT),'$.payload')='object' AND o.state="
    XCTAssertEqual(try count(store, kept + "'left-out'"), 0)
    XCTAssertEqual(try count(store, kept + "'queued'"), 1)
    XCTAssertEqual(try count(store, "SELECT count(*) FROM records"), recordsBefore + 1, "the rows stay")
  }

  func testTheAppsOwnBinAndCacheCopiesLeaveTheQueueAndNothingIsDeleted() async throws {
    let root = try scratch()
    let server = try CloudSyncFixtureServer(root: try scratch(), device: device)
    let store = try CloudSyncStore(root: root, subject: .init(issuer: "https://identity.test", sub: subject))
    try store.set("baseline", "feed")
    let key = Data(0..<32)
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: try CloudSyncContent(subject: subject, epoch: 1, keyProvider: { _ in key }),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1, brainDomains: ["memory", CloudBootFilesFormat.domain],
      signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) }, verifySignature: { descriptor, _ in
        guard descriptor.signature == CloudSyncBytes.base64(Data(repeating: 7, count: 64)) else { throw CloudFailure.checksumMismatch }
      }, staging: CloudSyncStaging(freeBytes: { _ in 100 << 30 }))
    try await engine.register(adapter: try CloudSyncFixtureAdapter(root: root.appendingPathComponent("domain")))

    let claude = "file/home/claude/726f77616e6578616d706c6569642d6578616d706c652d636f6d/", codex = "file/home/codex/73797374656d3a636f646578/"
    let his = [claude + "skills/synced/x/SKILL.md", "file/project/1a2b3c/.claude/skills/check-drafts/SKILL.md", claude + "plugins/marketplaces/m/SKILL.md"]
    let apps = [claude + "skills/.trash/1796139583307-1492-a/SKILL.md", claude + "plugins/plugin-directory-cache-v2.json",
                codex + "plugins/cache/openai-bundled/browser/1/docs/a.md", claude + "plugins/.trash/p/1.0/SKILL.md"]
    var queued: [CloudOperation] = []
    for (index, id) in (apps + his).enumerated() {
      let made = try op(id)
      queued.append(made)
      _ = try await engine.enqueue([made])
      if index == 1 { _ = try await engine.enqueue([try op("note-1", domain: "memory")]) }
    }
    // One bin copy is already sealed into a pack that waits for its receipt: that pack goes as sealed.
    let sealed = queued[0]
    try store.execute("INSERT INTO segments(segmentId,bytes,operationIds) VALUES (?,?,?)", [Data("seg-waiting".utf8), Data("{}".utf8), Data("[]".utf8)])
    try store.execute("INSERT INTO segment_ops(segmentId,opId) VALUES (?,?)", [Data("seg-waiting".utf8), Data(sealed.opId.utf8)])
    let rowsBefore = try count(store, "SELECT count(*) FROM outbox"), recordsBefore = try count(store, "SELECT count(*) FROM records")

    let left = try await engine.leaveOutQueued(domain: CloudBootFilesFormat.domain) { CloudBootFilesRules.appsOwnRecord($0) }
    XCTAssertEqual(left, apps.count - 1, "every unsealed bin and cache copy, and nothing else")
    XCTAssertEqual(try count(store, "SELECT count(*) FROM outbox WHERE state='left-out'"), apps.count - 1)
    // Nothing deleted: every row and every record is still there.
    XCTAssertEqual(try count(store, "SELECT count(*) FROM outbox"), rowsBefore)
    XCTAssertEqual(try count(store, "SELECT count(*) FROM records"), recordsBefore)
    // His files, his note and the sealed copy still wait; the queue count no longer holds the left-out copies.
    XCTAssertEqual(try store.queuedCount(), his.count + 1 + 1)
    let stillQueued = Set(try store.rows("SELECT opId FROM outbox WHERE state='queued'").map { String(decoding: $0[0], as: UTF8.self) })
    XCTAssertTrue(stillQueued.isSuperset(of: queued.suffix(his.count).map(\.opId)))
    XCTAssertTrue(stillQueued.contains(sealed.opId), "a sealed pack is never broken up")
    // The send read never returns a left-out copy.
    let next = try await engine.nextPending(["memory", CloudBootFilesFormat.domain])
    let sendable = Set(next.map(\.source.recordId))
    XCTAssertTrue(sendable.isDisjoint(with: apps.dropFirst()), "\(sendable)")
    // fix9 C79 (23 Dec): his records (the note) go up before file parts, so his files come in the file read after it.
    let files = Set(try await engine.nextPending([CloudBootFilesFormat.domain]).map(\.source.recordId))
    XCTAssertTrue(files.isDisjoint(with: apps.dropFirst()), "\(files)")
    XCTAssertTrue(files.isSuperset(of: his))
    // A second run (every start) finds nothing more and changes nothing.
    let again = try await engine.leaveOutQueued(domain: CloudBootFilesFormat.domain) { CloudBootFilesRules.appsOwnRecord($0) }
    XCTAssertEqual(again, 0)
    // Nothing went to the Cloud: no pack was committed, no removal was made.
    let log = await server.requestLog
    XCTAssertFalse(log.contains { $0.hasPrefix("commit") })
    // M2 (REVIEW-DRAIN-HOOT.md): a left-out copy was never sent, so the Cloud contents list does not show it at all; his
    // own files and the sealed copy are still listed (waiting to be sent).
    let listed = try store.contents(thisDevice: device, held: [])
    let ids = Set(listed.items.map(\.key.recordId))
    XCTAssertTrue(ids.isDisjoint(with: apps.dropFirst()), "\(ids)")
    XCTAssertTrue(ids.isSuperset(of: his + [apps[0]]), "\(ids)")
  }
}
