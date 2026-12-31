import Foundation
import XCTest
@testable import TerminalDeckNativeCore

/// Separate the capacity macOS could reclaim from the bytes free now. All files here are disposable fixtures.
final class CloudSyncRewriteGuardTests: XCTestCase, @unchecked Sendable {
  private let base = CloudSyncGiveBack0234Tests()
  private let database = URL(fileURLWithPath: "/rewrite-guard-fixture/sync.sqlite")
  override func tearDown() { base.tearDown(); super.tearDown() }

  private func admitted(file: Int64, empty: Int64, wal: Int64, clearable: Int64?, reallyFree: Int64?) -> Bool {
    let staging = CloudSyncStaging(freeBytes: { _ in clearable }, reallyFreeBytes: { _ in reallyFree })
    let needed = 2 * (file - empty) + staging.minimumFreeBytes
    guard let disk = staging.freeBytes(database), disk >= needed else { return false }
    return staging.rewriteFits(originalBytes: file, walBytes: wal, at: database)
  }

  func testHisMacStillAdmitsTheRewriteOnItsTightDisk() {
    XCTAssertTrue(admitted(file: 5_759_156_224, empty: 1_919_718_742, wal: 4_008_792,
      clearable: 20_650_000_000, reallyFree: 16_000_000_000))
  }
  func testEightGBReallyFreeRefusesDespiteSeventeenGBClearable() {
    let file: Int64 = 9_000_000_000, empty: Int64 = 3_240_000_000
    XCTAssertLessThanOrEqual(2 * (file - empty) + CloudSyncStaging().minimumFreeBytes, 17_000_000_000,
      "the old guard admitted this")
    XCTAssertFalse(admitted(file: file, empty: empty, wal: 4_000_000, clearable: 17_000_000_000, reallyFree: 8_000_000_000))
  }
  func testPlentyOfSpaceStillAdmits() {
    XCTAssertTrue(admitted(file: 9_000_000_000, empty: 3_240_000_000, wal: 4_000_000,
      clearable: 100_000_000_000, reallyFree: 100_000_000_000))
  }
  func testBoundaryIncludesThePresentWALWithoutAddingTheReserveAgain() {
    let need: Int64 = 18_004_000_000
    XCTAssertFalse(admitted(file: 9_000_000_000, empty: 3_240_000_000, wal: 4_000_000,
      clearable: 30_000_000_000, reallyFree: need - 1))
    XCTAssertTrue(admitted(file: 9_000_000_000, empty: 3_240_000_000, wal: 4_000_000,
      clearable: 30_000_000_000, reallyFree: need))
  }
  func testUnknownReallyFreeSpaceRefuses() {
    XCTAssertFalse(admitted(file: 9_000_000_000, empty: 3_240_000_000, wal: 0,
      clearable: 100_000_000_000, reallyFree: nil))
  }
  func testTheOriginalCapacityAndReserveCheckStillRefuses() {
    let need: Int64 = 2 * 5_760_000_000 + CloudSyncStaging().minimumFreeBytes
    for disk in [nil, need - 1] as [Int64?] {
      XCTAssertFalse(admitted(file: 9_000_000_000, empty: 3_240_000_000, wal: 0,
        clearable: disk, reallyFree: 100_000_000_000))
    }
    XCTAssertTrue(admitted(file: 9_000_000_000, empty: 3_240_000_000, wal: 0,
      clearable: need, reallyFree: 100_000_000_000))
  }
  func testFileSizeAndWALAreReadAndOnlyAnAbsentWALCountsAsZero() throws {
    let url = try base.scratch().appendingPathComponent("sync.sqlite"), wal = URL(fileURLWithPath: url.path + "-wal")
    try Data(repeating: 0, count: 4096).write(to: url)
    try Data(repeating: 0, count: 512).write(to: wal)
    XCTAssertFalse(CloudSyncStaging(reallyFreeBytes: { _ in 8703 }).rewriteFits(database: url, pageBytes: 100))
    XCTAssertTrue(CloudSyncStaging(reallyFreeBytes: { _ in 8704 }).rewriteFits(database: url, pageBytes: 100))
    XCTAssertFalse(CloudSyncStaging(reallyFreeBytes: { _ in 8704 }).rewriteFits(database: url, pageBytes: 8192),
      "pages still in the WAL must not reduce the original allowance")
    try FileManager.default.removeItem(at: wal)
    XCTAssertTrue(CloudSyncStaging(reallyFreeBytes: { _ in 8192 }).rewriteFits(database: url, pageBytes: 100))
  }
  func testUnknownFileSizeAndOverflowRefuse() throws {
    let staging = CloudSyncStaging(reallyFreeBytes: { _ in .max })
    XCTAssertFalse(staging.rewriteFits(database: try base.scratch().appendingPathComponent("absent"), pageBytes: 1))
    XCTAssertFalse(staging.rewriteFits(originalBytes: .max, walBytes: 0, at: database))
    XCTAssertFalse(staging.rewriteFits(originalBytes: .max / 2, walBytes: 2, at: database))
  }

  private final class Readings: @unchecked Sendable {
    private let lock = NSLock()
    private var free: Int64?
    private var lines: [String] = []
    var bytes: Int64? { get { lock.withLock { free } } set { lock.withLock { free = newValue } } }
    func add(_ line: String) { lock.withLock { lines.append(line) } }
    var logged: [String] { lock.withLock { lines } }
  }
  func testEngineRefusesThroughTheExistingLogThenAdmitsAtTheExactNeed() async throws {
    let readings = Readings(), root = try base.scratch()
    let server = try CloudSyncFixtureServer(root: base.scratch(), device: base.device)
    let (engine, store) = try await base.engine(root: root, server: server, reallyFreeDisk: { _ in readings.bytes })
    try store.execute("CREATE TABLE rewrite_guard_fixture(bytes BLOB)")
    for _ in 0..<8 { try store.execute("INSERT INTO rewrite_guard_fixture VALUES (zeroblob(400000))") }
    try store.execute("DELETE FROM rewrite_guard_fixture WHERE rowid<=6")
    await engine.setCompactMinimumFreeBytes(100_000)
    let before = try store.fileSpace(), url = root.appendingPathComponent("sync.sqlite")
    let original = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber).int64Value
    let wal = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path + "-wal")[.size] as? NSNumber).int64Value
    let need = 2 * max(original, before.file) + wal
    CloudSyncDiagnostics.shared.setSink { readings.add($0) }
    defer { CloudSyncDiagnostics.shared.setSink(nil) }
    for disk in [nil, need - 1] as [Int64?] {
      readings.bytes = disk
      let rewritten = await engine.compactIfDue()
      XCTAssertFalse(rewritten)
      XCTAssertEqual(try store.fileSpace().file, before.file)
      XCTAssertNil(try store.value("compactedAt") as Int64?)
    }
    XCTAssertEqual(readings.logged.filter { $0.contains("it is given back when the disk has") }.count, 1,
      "the existing compact:disk refusal is said once, unchanged")
    XCTAssertFalse(readings.logged.contains { $0.contains("space: giving ") || $0.contains(root.path) })
    readings.bytes = need
    let rewritten = await engine.compactIfDue()
    XCTAssertTrue(rewritten)
    XCTAssertLessThan(try store.fileSpace().file, before.file)
    XCTAssertEqual(try store.rows("SELECT count(*) FROM rewrite_guard_fixture")[0][0], Data("2".utf8))
    let again = await engine.compactIfDue()
    XCTAssertFalse(again, "the seven-day pause is unchanged")
  }
}
