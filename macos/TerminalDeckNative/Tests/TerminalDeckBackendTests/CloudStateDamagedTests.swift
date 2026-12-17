import XCTest
import Foundation
import SQLite3
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 13 Dec (MacBook): a Cloud kind's own database, damaged when the Mac went off, stopped that kind for weeks as
/// "unavailable". Now the owner sets its state folder aside (never deleted) and starts fresh once, and his files stay
/// where they are. Fixture-only folders under the agreed scratch root; no real data folder, account or network.
final class CloudStateDamagedTests: XCTestCase {
    private let subject = String(repeating: "f", count: 64)

    /// A real SQLite file whose first page is then spoiled: opening it answers "malformed" (11), as on the MacBook.
    private func spoiledDatabase(at url: URL) throws -> Data {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE t(x TEXT); INSERT INTO t VALUES ('kept');", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        var bytes = try Data(contentsOf: url)
        bytes.replaceSubrange(100..<200, with: Data(repeating: 0xFF, count: 100))
        try bytes.write(to: url)
        return bytes
    }
    private func aside(in folder: URL, named name: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(name + ".damaged-") }
    }

    func testDamagedInstructionFilesStateIsSetAsideAndStartsFresh() async throws {
        let f = try CloudBootFilesFixture(); defer { f.close() }
        let state = f.url("a/cloud/boot-files")
        let spoiled = try spoiledDatabase(at: state.appendingPathComponent("boot.db"))
        let boot = try BackendCloudBootFiles(deviceId: f.deviceA, stateRoot: state)
        let outbox = CloudBootFilesOutboxFixture()
        try await boot.start(outbox: outbox, subjectHash: subject)
        let joined = await outbox.adapters
        XCTAssertEqual(joined, 1, "the kind joins the sync core instead of failing as unavailable")
        let moved = try aside(in: f.url("a/cloud"), named: "boot-files")
        XCTAssertEqual(moved.count, 1)
        // Nothing deleted: the damaged file is kept, byte for byte, in the folder set aside.
        XCTAssertEqual(try Data(contentsOf: f.url("a/cloud/" + moved[0] + "/boot.db")), spoiled)
        // The fresh folder works: coverage reads its new database.
        _ = try await boot.coverage()
        await boot.stop()
    }

    func testDamagedFolderStateIsSetAsideAndHisFilesStay() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let folder = f.folder("a"), state = f.base.appendingPathComponent("a/state/project-folders", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("his plan\n".utf8).write(to: folder.appendingPathComponent("plan.md"))
        // Not a database at all (26), the other damaged answer.
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let junk = Data(repeating: 0x5A, count: 8192)
        try junk.write(to: state.appendingPathComponent("folder.db"))
        let owner = try BackendCloudFolder(deviceId: f.deviceA, folder: folder, stateRoot: state,
                                           everyMacUnderstands: { true }, freeDisk: { 500_000_000_000 }, now: { f.clock.ms })
        let outbox = CloudBootFilesOutboxFixture()
        try await owner.start(outbox: outbox, subjectHash: subject, watch: false)
        let joined = await outbox.adapters
        XCTAssertEqual(joined, 1)
        let moved = try aside(in: state.deletingLastPathComponent(), named: "project-folders")
        XCTAssertEqual(moved.count, 1)
        XCTAssertEqual(try Data(contentsOf: state.deletingLastPathComponent().appendingPathComponent(moved[0] + "/folder.db")), junk)
        // His folder is never moved or changed.
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("plan.md"), encoding: .utf8), "his plan\n")
        _ = try await owner.counts()
        await owner.stop()
    }
}
