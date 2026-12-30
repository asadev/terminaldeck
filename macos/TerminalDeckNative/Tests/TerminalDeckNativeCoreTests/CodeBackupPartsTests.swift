import Foundation
import SQLite3
import XCTest
@testable import TerminalDeckNativeCore

/// d24 (24 Dec): the send queue takes 256 MB at most, a copy was handed over whole, so one of 1.8 GB was refused at every
/// look and each refused copy stayed on the disk: 47 of them, 85 GB. A large copy goes in parts, goes on after a
/// refusal, and nothing stays behind.
final class CodeBackupPartsTests: XCTestCase, @unchecked Sendable {
  /// Holds at most `bound` bytes until `sent()`, as the real queue does; keeps what it took, as the Cloud does.
  private actor Queue: CloudOutboxPort {
    let bound: Int64
    var held: Int64 = 0
    var bytes: [String: Data] = [:]
    var operations: [CloudOperation] = []
    init(bound: Int64) { self.bound = bound }
    func sent() { held = 0 }
    func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudLocalReceipt {
      let incoming = files.reduce(Int64(0)) { $0 + $1.bytes }
      guard held + incoming <= bound else { throw CloudFailure.unavailable }
      for file in files { bytes[file.blobId] = try Data(contentsOf: file.localURL) }
      held += incoming; self.operations += operations
      return .init(operationIds: operations.map(\.opId), queued: operations.count, bytes: incoming, savedAt: 1)
    }
    func read(_ ref: CloudBlobRef) throws -> Data { guard let data = bytes[ref.blobId] else { throw CloudFailure.unavailable }; return data }
    func coverage(sourceId: String) async throws -> CloudCoverage { throw CloudFailure.unsupportedFormat }
    func flush() async throws -> [CloudReceipt] { [] }
    func restoreProgress() async throws -> CloudRestoreProgress { throw CloudFailure.unsupportedFormat }
    func contextReady(projectId: String) async throws -> CloudContextReady { throw CloudFailure.unsupportedFormat }
    func register(adapter: any CloudDomainAdapter) async throws {}
    func bootstrap(_ snapshots: [CloudDomainSnapshot]) async throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
    func bootstrap(sources: [any CloudDomainAdapter], cut: CloudSnapshotCut) async throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
    func pull() async throws -> [CloudImportReceipt] { [] }
    func setPaused(_ paused: Bool) async throws {}
  }
  private func folders(_ state: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: state.path).filter { !$0.hasSuffix(".json") }
  }
  private func ref(_ operation: CloudOperation) throws -> CloudBlobRef {
    try CloudWire.decode(CloudBlobRef.self, from: CloudWire.canonical(operation.payload))
  }

  func testALargeCopyGoesUpInPartsGoesOnAfterARefusalAndLeavesNothingBehind() async throws {
    let f = try CloudBackupFixture(); defer { f.clean() }
    for index in 0..<8 { try f.write("part-\(index).bin", Data(repeating: UInt8(65 + index), count: 200_000)) }
    try f.write("small.txt", "small")
    let queue = Queue(bound: 1_000_000), state = f.base.appendingPathComponent("state")
    var ended: CloudBackupSnapshot?, looks = 0
    while ended == nil, looks < 10 {
      looks += 1
      let engine = CloudBackupEngine(stateDirectory: state, brain: f.brain, secrets: f.secrets, classify: CloudBackupFixture.classify, outbox: queue)
      do { ended = try await engine.snapshot(f.root(), eventCursor: "1", at: Int64(looks * 10), partBytes: 400_000) }
      catch is CloudBackupQueueFull { await queue.sent() }
      let left = try folders(state)
      XCTAssertEqual(left, [], "No sealed part stays on this Mac, whether the queue took it or not.")
    }
    let whole = try XCTUnwrap(ended)
    XCTAssertGreaterThan(looks, 1, "The queue was full at least once.")
    XCTAssertLessThan(looks, 10)
    let operations = await queue.operations
    XCTAssertGreaterThan(operations.count, 2)
    XCTAssertEqual(operations.last, whole.operation)
    // One chain, each part older than the whole copy, so the newest version is the whole one.
    for (earlier, later) in zip(operations, operations.dropFirst()) { XCTAssertEqual(later.parents, [earlier.opId]) }
    XCTAssertTrue(operations.dropLast().allSatisfy { $0.createdAt < whole.operation.createdAt })
    // A part says that it is not whole; the last one is whole and every byte of it is in the Cloud.
    let reader = CloudRestoreReader(fetch: { try await queue.read($0) }, brain: f.brain, secrets: f.secrets)
    for part in operations.dropLast() {
      let manifest = try await reader.manifest(ref(part))
      XCTAssertFalse(manifest.scanComplete)
      XCTAssertEqual(manifest.entries, [])
    }
    let manifest = try await reader.manifest(ref(whole.operation))
    XCTAssertTrue(manifest.scanComplete)
    XCTAssertEqual(manifest.entries.count, 9)
    var kept = Set<String>()
    for chunk in manifest.entries.flatMap(\.chunks) {
      _ = try await queue.read(chunk.blob)
      kept.insert(chunk.blob.blobId)
    }
    XCTAssertEqual(kept.count, 9, "What went before the refusal was used, not sealed again under a new name.")
    // Nothing changed: the next copy sends no file again.
    await queue.sent()
    let next = try await CloudBackupEngine(stateDirectory: state, brain: f.brain, secrets: f.secrets, classify: CloudBackupFixture.classify, outbox: queue)
      .snapshot(f.root(), eventCursor: "2", at: 1_000, partBytes: 400_000)
    XCTAssertEqual(next.queuedContentChunks, 0)
    XCTAssertEqual(next.operation.parents, [whole.operation.opId])
  }

  func testLeftoversGoOnlyWhenNothingNamesThem() throws {
    let f = try CloudBackupFixture(); defer { f.clean() }
    let snapshots = f.base.appendingPathComponent("snapshots"), index = f.base.appendingPathComponent("index.json")
    let queue = f.base.appendingPathComponent("sync.sqlite")
    func id() -> String { UUID().uuidString.lowercased() }
    let dead = id(), indexed = id(), catalogued = id(), queued = id(), partQueued = id(), waitingPart = id()
    for name in [dead, indexed, catalogued, queued, partQueued] {
      let folder = snapshots.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Data(repeating: 1, count: 10_000).write(to: folder.appendingPathComponent(name == partQueued ? waitingPart : id()))
    }
    try FileManager.default.createDirectory(at: snapshots.appendingPathComponent("not-a-copy"), withIntermediateDirectories: true)
    try Data(#"{"latest":{"snapshotId":"\#(catalogued)"}}"#.utf8).write(to: snapshots.appendingPathComponent("slot.json"))
    func clear() throws -> CloudBackupLeftovers.Cleared { try CloudBackupLeftovers.clear(snapshots: snapshots, ledgers: [index], queue: queue) }
    func present() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: snapshots.path)) }
    let all = try present()

    // No index, a broken one, or no queue to ask: nothing at all goes.
    XCTAssertThrowsError(try clear()); XCTAssertEqual(try present(), all)
    try Data(#"{"operations":{"#.utf8).write(to: index)
    XCTAssertThrowsError(try clear()); XCTAssertEqual(try present(), all)
    try Data(#"{"operations":{"\#(indexed)":{}}}"#.utf8).write(to: index)
    XCTAssertThrowsError(try clear()); XCTAssertEqual(try present(), all)

    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(queue.path, &db), SQLITE_OK)
    let hex = queued.utf8.map { String(format: "%02x", $0) }.joined()
    let sql = """
      CREATE TABLE outbox (opId TEXT PRIMARY KEY); CREATE TABLE records (opId TEXT PRIMARY KEY);
      CREATE TABLE outbox_files (opId TEXT, blobId TEXT); CREATE TABLE snapshot_files (snapshotId TEXT, blobId TEXT);
      CREATE TABLE retained_files (blobId TEXT, sourceId TEXT);
      INSERT INTO outbox VALUES (X'\(hex)'); INSERT INTO retained_files VALUES ('\(waitingPart)','s');
      """
    XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    sqlite3_close(db)
    let gone = try clear()
    XCTAssertEqual(gone.folders, 1)
    XCTAssertGreaterThanOrEqual(gone.bytes, 10_000)
    XCTAssertEqual(try present(), all.subtracting([dead]))
    XCTAssertEqual(try clear(), .init(folders: 0, bytes: 0))
  }
}
