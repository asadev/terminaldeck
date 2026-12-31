import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 31 Dec 2026, "complete everything": the rare cases of the file sync that could lose or hide his data. Scratch folders only.
struct Fin31ProjectFilesTests {
    func item(_ path: String) -> CloudDeleteItem { .init(id: path, kind: BackendCloudFolder.kind, name: (path as NSString).lastPathComponent, place: path) }
    func actor(_ f: CloudFolderFixture) -> CloudDeleteActor {
        .init(by: .person, mac: f.deviceA, macName: "Mac mini", at: f.clock.ms, group: UUID().uuidString.lowercased())
    }

    // MARK: Row 28 - "Delete everywhere" that fails after the Bin step

    @Test func aFailedDeleteEverywhereNeverPutsBackAFileHeHadAlreadyRemovedHere() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let a = try await f.mac("a", device: f.deviceA)
        await a.setDeleteRuleGate { true }
        try f.write("a", "stay.md", "s"); try f.write("a", "note.md", "one"); try f.write("a", "here.md", "two"); try await f.settle(a)
        try f.remove("a", "note.md"); try await f.settle(a)
        #expect(try await a.notHere().map(\.item.id) == ["note.md"])
        for point in ["press:afterBin", "press:afterCopy"] {
            await a.setCrashPointForTests { at in if at == point { throw CloudFailure.unavailable } }
            for name in ["note.md", "here.md"] {
                await #expect(throws: (any Error).self) { _ = try await a.deleteItems([item(name)], scope: .everywhere, by: actor(f)) }
            }
            // What was gone here stays gone, with its mark; what was here is back.
            #expect(f.text("a", "note.md") == nil)
            #expect(f.text("a", "here.md") == "two")
            #expect(try await a.notHere().map(\.item.id) == ["note.md"])
        }
        // The next press does it.
        await a.setCrashPointForTests(nil)
        _ = try await a.deleteItems([item("note.md")], scope: .everywhere, by: actor(f))
        #expect(try await a.notHere().isEmpty)
        #expect(try await a.bin().map(\.path).contains("note.md"))
    }

    @Test func aFailedDeleteEverywhereNeverPutsBackAnInstructionFileHeHadAlreadyRemovedHere() async throws {
        let f = try BootDeleteFixture(); defer { f.close() }
        try f.files.write("a/app/CLAUDE.md", "rules"); try f.files.write("a/app/AGENTS.md", "more rules")
        let a = try await f.mac("a", device: f.files.deviceA)
        try await a.refresh()
        try FileManager.default.removeItem(at: f.files.url("a/app/CLAUDE.md"))
        try await f.absentLooks(a)
        #expect(try await a.notHere().map(\.item.name) == ["CLAUDE.md"])
        await a.setCrashPointForTests { at in if at == "press:afterCopy" { throw CloudFailure.unavailable } }
        for name in ["CLAUDE.md", "AGENTS.md"] {
            await #expect(throws: (any Error).self) { _ = try await a.deleteItems([f.item(name)], scope: .everywhere, by: f.actor()) }
        }
        #expect(f.files.text("a/app/CLAUDE.md") == nil)
        #expect(f.files.text("a/app/AGENTS.md") == "more rules")
        #expect(try await a.notHere().map(\.item.name) == ["CLAUDE.md"])
    }

    // MARK: Row 23 - faults that left no line

    @Test func aHeldFileWhoseContentIsNotHereIsNamedInTheLogOnceAndStaysHeld() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f), lines = ArriveRelLines()
        try t.write("a", "notes/one.txt", Data("held\n".utf8))
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        let operations = try await CloudFolderFixture.journal(a)
        let b = try await t.owner("b", device: f.deviceB)
        await b.setProjectBacklogWaits { _ in true }
        let prepared = try await b.validateIncoming(operations, files: [])
        _ = try await b.applyPrepared(prepared, origin: .init(deviceId: f.deviceA, sequence: .init(1)))
        // The content of the held version is not in this Mac's private store.
        let store = try await b.core().retainedURL(CloudSyncBytes.hash(Data("held\n".utf8)))
        try FileManager.default.removeItem(at: store)
        CloudSyncDiagnostics.shared.setSink { lines.add($0) }
        defer { CloudSyncDiagnostics.shared.setSink(nil) }
        await b.setProjectBacklogWaits { _ in false }
        try await b.look(); try await b.look()
        #expect(t.data("b", "notes/one.txt") == nil)
        #expect(lines.all.filter { $0.contains("1 files keep waiting, the content of their newest version is not in this Mac's store") }.count == 1)
    }

    // MARK: Row 24 - an edit that keeps the size and the file time

    @Test func anEditThatKeepsTheSizeAndTheTimeTravelsOnceAndIsTheNewerOne() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let a = try await f.mac("a", device: f.deviceA), b = try await f.mac("b", device: f.deviceB)
        await a.setSilentEditQuietForTests(-1); await b.setSilentEditQuietForTests(-1)
        let made = f.clock.ms
        try f.write("a", "note.md", "one", modified: made); try f.write("a", "other.md", "still"); try await f.settle(a)
        var cursor: String?
        try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(f.text("b", "note.md") == "one")
        try await f.settle(a)
        for text in ["two", "six"] {
            f.clock.advance(60_000)
            try f.write("a", "note.md", text, modified: made)
            try await f.settle(a)
            #expect(try await f.send(a, device: f.deviceA, to: b, cursor: &cursor).count == 1)
            #expect(f.text("b", "note.md") == text)
            #expect(f.text("a", "note.md") == text)
        }
        // His own file keeps its time, and nothing goes round afterwards.
        #expect(CloudFolderDisk.modified(f.folder("a"), "note.md") == made)
        try await f.settle(a); try await f.settle(b)
        #expect(try await f.send(a, device: f.deviceA, to: b, cursor: &cursor).isEmpty)
        #expect(try await CloudFolderFixture.journal(b).isEmpty)
    }

    /// Google Drive gives a file a second name: the change time moves, the bytes are right, nothing is sent.
    @Test func aSecondNameOfABackupProgramSendsNothing() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let a = try await f.mac("a", device: f.deviceA)
        await a.setSilentEditQuietForTests(-1)
        try f.write("a", "note.md", "one"); try await f.settle(a)
        let sent = try await CloudFolderFixture.journal(a).count
        try FileManager.default.linkItem(at: f.folder("a").appendingPathComponent("note.md"), to: f.base.appendingPathComponent("second"))
        try await f.settle(a)
        #expect(try await CloudFolderFixture.journal(a).count == sent)
    }

    // MARK: Row 22 - a stop midway, and a project pointed elsewhere while the app is closed

    /// The removed version stood in the private copy when the app stopped; the file in the folder was the one before it.
    @Test func aStopBetweenTheRemovedVersionAndTheFolderLeavesNoWrongMark() async throws {
        let s = try await ProjectFolderDeletedBackTests.Story(); defer { s.f.close() }
        try await s.edit("old.md", "version 0"); try await s.edit("now.md", "in use")
        let files = try await s.sent()
        try await s.edit("old.md", "version 1"); try await s.delete("old.md")
        let later = try await s.sent()
        var b = try await s.join()
        try await s.list(files, to: b)
        #expect(s.text("b", "old.md") == "version 0")
        await b.setCrashPointForTests { if $0 == "history:afterRemovedVersion" { throw ProjectFolderDeletedBackTests.Stop() } }
        try? await s.feed(later, to: b)
        s.f.clock.advance(3_600_000)
        b = try await s.open()
        await b.setProjectBacklogWaits { asked in asked == nil ? false : nil }   // as `start` gives it: nothing older waits
        try await s.finish(b)
        #expect(s.text("b", "old.md") == nil)
        #expect(s.text("b", "now.md") == "in use")
        #expect(try await s.bin(b, "old.md") == "version 1")
        #expect(try await b.notHere().isEmpty)
        #expect(try await CloudFolderFixture.journal(b).isEmpty)
    }

    /// The newest version stood in the private copy when the app stopped, not yet listed for the folder.
    @Test func aStopBeforeANewVersionWasListedStillBringsItToTheFolder() async throws {
        let s = try await ProjectFolderDeletedBackTests.Story(); defer { s.f.close() }
        try await s.edit("plan.md", "first")
        let first = try await s.sent()
        try await s.edit("plan.md", "second")
        let second = try await s.sent()
        var b = try await s.join()
        await b.setCrashPointForTests { if $0 == "history:afterProjection" { throw ProjectFolderDeletedBackTests.Stop() } }
        try? await s.feed(second + first, to: b)
        s.f.clock.advance(3_600_000)
        b = try await s.open()
        await b.setProjectBacklogWaits { asked in asked == nil ? false : nil }   // as `start` gives it: nothing older waits
        try await s.finish(b)
        #expect(s.text("b", "plan.md") == "second")
        #expect(try await b.notHere().isEmpty)
        #expect(try await CloudFolderFixture.journal(b).isEmpty)
    }

    @Test func aProjectPointedElsewhereWhileTheAppIsClosedForgetsWhatSyncPlacedInTheFormerFolder() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f), path = t.key + "/notes/a.md"
        let value = BackendCloudFolder.Base(hash: "made-up", bytes: 1, modified: 1)
        var b = try await t.owner("b", device: f.deviceB)
        try await b.setBase(path, value, placed: true)
        // The same folder at the next start: the note stands. A project that is not here says nothing.
        b = try await t.owner("b", device: f.deviceB)
        #expect(try await b.placedHere(path, hash: "made-up"))
        // Pointed at another folder while the app was closed.
        let other = f.base.appendingPathComponent("b/home/Elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        b = try await t.owner("b", device: f.deviceB, roots: [t.key: other])
        #expect(try await !b.placedHere(path, hash: "made-up"))
        // And while it is open, as before.
        try await b.setBase(path, value, placed: true)
        await b.setRoots([t.key: t.project("b")])
        #expect(try await !b.placedHere(path, hash: "made-up"))
    }
}
