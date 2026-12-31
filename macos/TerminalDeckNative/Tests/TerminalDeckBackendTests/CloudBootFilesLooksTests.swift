import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 15 Dec (SYNC-CPU.md): on the MacBook every look read, hashed and checked all 26,860 AI files again, and wrote one row to
/// the disk for each. Now an unchanged file keeps its answer, also over a restart; a new or changed file is always read
/// and checked; another set of rules reads everything once; and a folder in step settles nothing.
@Suite("Cloud AI files: an unchanged file is not read or checked again")
struct CloudBootFilesLooksTests {
    typealias F = CloudBootFilesFixture
    typealias Looks = BackendCloudBootFilesLooks
    /// A made-up value in the shape of a key (never a real one).
    static let key = "sk-" + "ant-" + String(repeating: "a", count: 24)

    private func database(_ f: F) throws -> BackendCloudBrainFilesDatabase {
        try f.folder("state")
        return try .init(path: f.url("state/boot.db").path, engineTables: false)
    }
    private func looks(_ database: BackendCloudBrainFilesDatabase, rules: String = "one", settle: Int64 = 0) throws -> Looks {
        let made = try Looks(database: database, rules: rules)
        made.settleNanoseconds = settle
        return made
    }
    private func walk(_ f: F, _ looks: Looks?) -> BackendCloudBootFilesDisk.Walk {
        BackendCloudBootFilesDisk.walk(root: f.url("app"), kind: .project, looks: looks)
    }
    private func hash(_ walk: BackendCloudBootFilesDisk.Walk, _ relative: String) -> String? { walk.files.first { $0.relative == relative }?.hash }
    /// Marks the kept answer, so a walk that uses it (and does not read the file) can be told from one that reads.
    private func mark(_ database: BackendCloudBrainFilesDatabase, _ relative: String) throws {
        try database.run("UPDATE boot_looks SET hash='kept' WHERE path=?", [.text(relative)])
    }

    @Test func anUnchangedFileKeepsItsAnswerOverARestartAndAChangedOneIsRead() throws {
        let f = try F(); defer { f.close() }
        try f.write("app/CLAUDE.md", "rules one\n")
        try f.write("app/.claude/skills/s/SKILL.md", "skill\n")
        let db = try database(f), plain = walk(f, nil)
        let first = walk(f, try looks(db))
        #expect(first.files == plain.files && first.excluded == plain.excluded && first.present == plain.present)
        try mark(db, "CLAUDE.md")
        // A new object = the app started again: the answer comes from the table, the file is not read.
        let again = try looks(db), second = walk(f, again)
        #expect(hash(second, "CLAUDE.md") == "kept")
        #expect(second.files.map(\.relative) == plain.files.map(\.relative) && second.bytes == plain.bytes)
        // The same size and the modified time put back: the disk's own change time still tells.
        let when = try FileManager.default.attributesOfItem(atPath: f.url("app/CLAUDE.md").path)[.modificationDate]
        try f.write("app/CLAUDE.md", "rules two\n")
        try FileManager.default.setAttributes([.modificationDate: try #require(when)], ofItemAtPath: f.url("app/CLAUDE.md").path)
        let third = walk(f, again)
        #expect(hash(third, "CLAUDE.md") == BackendCloudBrainMemoryHash.bytes(Data("rules two\n".utf8)))
        // Gone, then a link under its name: neither is answered from before.
        try FileManager.default.removeItem(at: f.url("app/CLAUDE.md"))
        #expect(hash(walk(f, again), "CLAUDE.md") == nil)
        try FileManager.default.createSymbolicLink(at: f.url("app/CLAUDE.md"), withDestinationURL: f.url("app/.claude/skills/s/SKILL.md"))
        let linked = walk(f, again)
        #expect(hash(linked, "CLAUDE.md") == nil && linked.excluded["link"] == 1)
    }

    @Test func aNewOrChangedFileIsAlwaysCheckedForPasswordsAndOtherRulesCheckEverythingOnce() throws {
        let f = try F(); defer { f.close() }
        let guardFile = ".claude/hooks/guard.sh"
        try f.write("app/" + guardFile, "#!/bin/sh\necho " + String(repeating: "b", count: Self.key.count) + "\n")
        let db = try database(f), kept = try looks(db)
        #expect(hash(walk(f, kept), guardFile) != nil)
        // The same size, now with a key in it: it stays on this Mac, and stays so at every later look.
        try f.write("app/" + guardFile, "#!/bin/sh\necho " + Self.key + "\n")
        for look in [kept, kept, try looks(db)] {
            let found = walk(f, look)
            #expect(hash(found, guardFile) == nil && found.excluded["secret"] == 1 && found.present.contains(guardFile))
        }
        #expect(try db.first("SELECT hash FROM boot_looks WHERE path=?", [.text(guardFile)])?.text(0) == "", "no fingerprint of a file that stays here")
        // An answer made with other rules is not used: a file wrongly taken as clean before is checked once more.
        try db.run("UPDATE boot_looks SET secret=0,hash='kept' WHERE path=?", [.text(guardFile)])
        let newRules = walk(f, try looks(db, rules: "two"))
        #expect(hash(newRules, guardFile) == nil && newRules.excluded["secret"] == 1)
        // A path that was never checked has no "no": it is read when it has to be checked.
        try db.run("UPDATE boot_looks SET accepted=1,secret=NULL,hash='kept' WHERE path=?", [.text(guardFile)])
        #expect(hash(walk(f, try looks(db, rules: "two")), guardFile) == nil)
    }

    /// Idle load (31 Dec): the name of a place is made for every file; the quick way gives the same names as before.
    @Test func thePlaceTokenIsTheSameAsBefore() {
        for value in ["", "a", "/Users/a/.claude", "caf\u{e9}", String(repeating: "x", count: 40), String(repeating: "x", count: 41), String(repeating: "\u{e9}", count: 21)] {
            let hex = Data(value.utf8).map { String(format: "%02x", $0) }.joined()
            let before = hex.count <= 80 ? hex : "h" + String(BackendCloudBrainMemoryHash.bytes(Data(value.utf8)).prefix(40))
            #expect(BackendCloudBrainFilesNames.token(value) == before)
        }
    }

    @Test func aFileThatJustChangedIsNotRememberedYet() throws {
        let f = try F(); defer { f.close() }
        try f.write("app/CLAUDE.md", "rules\n")
        let db = try database(f)
        #expect(hash(walk(f, try looks(db, settle: 2_000_000_000)), "CLAUDE.md") != nil)
        #expect(try db.rows("SELECT path FROM boot_looks").isEmpty)
    }

    @Test func aFolderInStepSettlesNothingAndOneEditSettlesOneFile() async throws {
        let f = try F(); defer { f.close() }
        for n in 0..<12 { try f.write("a/app/.claude/skills/s\(n)/SKILL.md", "skill \(n)\n") }
        try f.write("a/app/CLAUDE.md", "rules\n")
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        await a.setLookSettling(0)
        try await a.refresh()
        let cursor = try await F.local(a).cursor, before = await a.settledFiles
        for _ in 0..<3 { try await a.refresh() }
        _ = try await a.coverage()
        #expect(await a.settledFiles == before, "nothing changed, nothing is settled")
        #expect(try await F.local(a, after: cursor).operations.isEmpty)
        #expect(try await a.releasedPlacementMeasurement().counts.arrivedItems.value == 13)
        try f.write("a/app/CLAUDE.md", "other rules\n")
        try await a.refresh()
        #expect(await a.settledFiles == before + 1)
        let edit = try await F.local(a, after: cursor).operations
        #expect(try edit.map { try F.body($0) } == ["other rules\n"])
        // A changed file does not count as "here" until it is looked at again: the count reads it.
        try f.write("a/app/CLAUDE.md", "newest rules\n")
        #expect(try await a.releasedPlacementMeasurement().counts.arrivedItems.value == 12)
        // A placed file that is gone from the disk is not "here" either (31 Dec: seen without listing its folders).
        try FileManager.default.removeItem(at: f.url("a/app/.claude/skills/s3"))
        #expect(try await a.releasedPlacementMeasurement().counts.arrivedItems.value == 11)
    }

    @Test func aRemovedFileIsSeenByTheSecondLookAtItsFolderOnly() async throws {
        let f = try BootDeleteFixture(); defer { f.close() }
        try f.files.write("a/app/CLAUDE.md", "rules")
        try f.files.write("a/app/.claude/skills/s/SKILL.md", "skill")
        let a = try await f.mac("a", device: f.files.deviceA)
        _ = await f.witness(.notAI, on: a)
        // Nothing is missing: the second look does nothing at all.
        let before = await a.settledFiles
        try await a.lookAgainAtMissing()
        #expect(await a.settledFiles == before)
        try FileManager.default.removeItem(at: f.files.url("a/app/CLAUDE.md"))
        try await a.refresh()
        #expect(try await a.notHere().isEmpty, "one look is not enough")
        f.clock.advance(3_000)
        try await a.lookAgainAtMissing()
        #expect(try await a.notHere().first?.mark == .notOnThisMac)
    }

    @Test func theKeyFileWalkListsEachFolderOnce() throws {
        final class Count: @unchecked Sendable { let lock = NSLock(); var listed: [String: Int] = [:]
            func add(_ path: String) { lock.withLock { listed[path, default: 0] += 1 } } }
        let count = Count()
        let names = ["/p": ["one"], "/p/one": (0..<50).map { "f\($0)" }]
        let plain = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: "/p")],
            inspect: { $0.hasSuffix("link") ? .symbolicLink : .ordinary }, entries: { count.add($0); return names[$0] ?? [] })
        let walking = try plain.forOneWalk()
        for n in 0..<50 {
            let path = try PortablePath(anchor: .home, segments: ["one", "f\(n)"])
            #expect(try walking.project(path) == plain.project(path))
        }
        // 50 files: the plain mapping listed both folders for each, the walk once each.
        #expect(count.listed == ["/p": 51, "/p/one": 51])
        // It refuses what the plain one refuses: a link, and a name that differs only in capitals.
        for segments in [["one", "link"], ["one", "F1"]] {
            let path = try PortablePath(anchor: .home, segments: segments)
            #expect(throws: (any Error).self) { try plain.project(path) }
            #expect(throws: (any Error).self) { try walking.project(path) }
        }
    }
}
