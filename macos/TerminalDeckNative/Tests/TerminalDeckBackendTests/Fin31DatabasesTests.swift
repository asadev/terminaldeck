import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Lane cloud, 31 Dec 2026 (row 21): a record file the system closed is opened again without a restart of the app, and a data
/// folder that is reached through a link is no reason to refuse it (or to put a sound file aside as damaged).
@Suite("fin31: the Cloud's record files")
struct Fin31DatabasesTests {
    private func folder() throws -> URL {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("scratch-fin31-db-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aSecondNameOnAnOpenFileStopsNothingForGood() throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let db = try BackendCloudBrainFilesDatabase(path: root.appendingPathComponent("state.db").path)
        try db.run("INSERT INTO control(key,value) VALUES ('before','1')")
        try FileManager.default.linkItem(at: root.appendingPathComponent("state.db"), to: root.appendingPathComponent("second"))
        // The use that meets the closed file may fail; the ones after it work.
        try? db.run("INSERT OR REPLACE INTO control(key,value) VALUES ('after','1')")
        try db.run("INSERT OR REPLACE INTO control(key,value) VALUES ('after','2')")
        #expect(try db.first("SELECT count(*) FROM control WHERE key IN ('before','after')")?.int(0) == 2)
    }

    /// A COMMIT that fails (here a deferred rule that is broken) leaves the file usable, nested writes too.
    @Test func aFailedCommitLeavesTheNextTransactionWhole() throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let db = try BackendCloudBrainFilesDatabase(path: root.appendingPathComponent("state.db").path)
        try db.exec("PRAGMA foreign_keys=ON; CREATE TABLE one(id INTEGER PRIMARY KEY); CREATE TABLE two(one INTEGER REFERENCES one(id) DEFERRABLE INITIALLY DEFERRED)")
        #expect(throws: (any Error).self) { try db.transaction { _ = try db.run("INSERT INTO two(one) VALUES (7)") } }
        #expect(!db.insideTransaction)
        try db.transaction { try db.transaction { _ = try db.run("INSERT INTO one(id) VALUES (1)") } }
        #expect(try db.first("SELECT count(*) FROM one")?.int(0) == 1)
        #expect(try db.first("SELECT count(*) FROM two")?.int(0) == 0)
    }

    @Test func aFolderBehindALinkIsNamedAsTheDiskNamesIt() throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("disk"), link = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let there = ArrivalNativeSystemPath.throughLinks(folder: real.path)
        #expect(ArrivalNativeSystemPath.throughLinks(folder: link.path) == there)
        #expect(ArrivalNativeSystemPath.database(link.path + "/a.sqlite") == there + "/a.sqlite")
        #expect(ArrivalNativeSystemPath.throughLinks(folder: root.path + "/not-there") == root.path + "/not-there")
        // The last name is never resolved: a link in the file's own place stays one, and is refused where it is opened.
        try FileManager.default.createSymbolicLink(at: real.appendingPathComponent("b.sqlite"), withDestinationURL: root.appendingPathComponent("x"))
        #expect(ArrivalNativeSystemPath.database(link.path + "/b.sqlite") == there + "/b.sqlite")
    }
}
