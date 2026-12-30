import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// 26 Dec 2026: a new Mac got files back that were deleted before it signed in. Its first read places the current files
/// from the list another Mac published; the older delete is read after that. The rule "older than the join: his file
/// stays" is for files that were in the folder before, never for one this read placed itself.
@Suite("Project folders: a deleted file never comes back on a new Mac", .serialized)
struct ProjectFolderDeletedBackTests {
    typealias Two = ProjectFoldersTravelTests.Two
    struct Stop: Error {}

    /// Mac A with its files, and Mac B that joins later. `list`: what A has sent so far is read as the list of current files.
    final class Story {
        let f: CloudFolderFixture, t: Two, a: BackendCloudFolder
        private var cursor: String?, sequence: UInt64 = 0
        init() async throws {
            f = try CloudFolderFixture(); t = Two(f: f)
            a = try await t.owner("a", device: f.deviceA)
            await a.setDeleteRuleGate { true }
            await a.setDeleteRuleAnnounced { _ in true }
        }
        func path(_ name: String) -> String { t.key + "/notes/" + name }
        func write(_ mac: String, _ name: String, _ text: String) throws { try t.write(mac, "notes/" + name, Data(text.utf8)) }
        func text(_ mac: String, _ name: String) -> String? { t.data(mac, "notes/" + name).map { String(decoding: $0, as: UTF8.self) } }
        func edit(_ name: String, _ text: String) async throws { f.clock.advance(120_000); try write("a", name, text); try await f.settle(a) }
        func delete(_ name: String, scope: CloudDeleteScope = .everywhere) async throws {
            f.clock.advance(120_000)
            _ = try await a.deleteItems([.init(id: path(name), kind: CloudFileKind.projectFolders.keeperKind, name: name, place: nil)],
                scope: scope, by: .init(by: .person, mac: f.deviceA, macName: "Source Mac", at: f.clock.ms, group: UUID().uuidString.lowercased()))
        }
        /// What A recorded since the last call, as it travels.
        func sent() async throws -> [CloudOperation] {
            let engine = try await a.core()
            var operations: [CloudOperation] = []
            while let change = try await engine.localChange(after: cursor) { operations.append(change.operation); cursor = change.cursor }
            return try await a.travelOperations(operations)
        }
        /// B as an app that has just signed in: nothing read yet. The same state folder again is the same sign-in.
        func join() async throws -> BackendCloudFolder {
            f.clock.advance(120_000)
            return try await open()
        }
        func open() async throws -> BackendCloudFolder {
            try FileManager.default.createDirectory(at: t.project("b"), withIntermediateDirectories: true)
            let clock = f.clock
            let made = try BackendCloudFolder(deviceId: f.deviceB, folder: f.base.appendingPathComponent("b/data/root"),
                stateRoot: f.base.appendingPathComponent("b/data/project-folders"), kind: .projectFolders,
                roots: CloudFolderRoots(many: [t.key: t.project("b")]), everyMacUnderstands: { true }, freeDisk: { 500_000_000_000 }, now: { clock.ms })
            await made.setDeleteRuleAnnounced { _ in true }
            return made
        }
        func list(_ operations: [CloudOperation], to b: BackendCloudFolder, from device: String? = nil) async throws {
            sequence += 1
            _ = try await b.applyPrepared(try await b.validateIncoming(operations, files: []),
                origin: .init(deviceId: device ?? f.deviceA, sequence: .init(sequence)), currentProjectHeads: true)
        }
        /// `held`: the packs were waiting for this kind, so their history is held until the last one.
        func feed(_ operations: [CloudOperation], to b: BackendCloudFolder, held: Bool = true) async throws {
            sequence += 1
            await b.setProjectBacklogWaits { asked in held || asked == nil ? false : nil }
            _ = try await b.applyPrepared(try await b.validateIncoming(operations, files: []),
                origin: .init(deviceId: f.deviceA, sequence: .init(sequence)))
        }
        /// The first read is over: two looks, and nothing of B's own may go up.
        func finish(_ b: BackendCloudFolder) async throws {
            try await b.markCloudRead()
            f.clock.advance(4_000); try await f.settle(b)
        }
        /// The file is in use on B exactly as before: no Bin entry, no mark, nothing of B's own to send.
        func inUse(_ b: BackendCloudFolder, _ name: String, _ words: String, version: String) async throws {
            #expect(text("b", name) == words)
            #expect(try await bin(b, name) == nil)
            #expect(try await b.localMark(path: path(name)) == nil)
            #expect(try await b.notHere().isEmpty)
            #expect(try await b.core().currentVersion(sourceId: CloudFileKind.projectFolders.sourceId, relative: path(name))?.version == version)
            #expect(try await CloudFolderFixture.journal(b).isEmpty)
        }
        func bin(_ b: BackendCloudFolder, _ name: String) async throws -> String? {
            try await b.binnedTextForFixture(path(name))
        }
    }

    @Test(arguments: [true, false]) func aFileThisReadPlacedGoesToTheBinWithTheOlderDelete(held: Bool) async throws {
        let s = try await Story(); defer { s.f.close() }
        try await s.edit("old.md", "deleted long ago"); try await s.edit("now.md", "in use")
        let files = try await s.sent()
        try await s.delete("old.md")
        let removal = try await s.sent()
        let b = try await s.join()
        try await s.list(files, to: b)
        #expect(s.text("b", "old.md") == "deleted long ago")
        try await s.feed(removal, to: b, held: held)
        try await s.finish(b)
        #expect(s.text("b", "old.md") == nil)
        #expect(s.text("b", "now.md") == "in use")
        #expect(try await s.bin(b, "old.md") == "deleted long ago")
        #expect(try await b.notHere().isEmpty)
        #expect(try await CloudFolderFixture.journal(b).isEmpty)
        // The way back.
        #expect(try await b.putBack(path: s.path("old.md")))
        #expect(s.text("b", "old.md") == "deleted long ago")
    }

    @Test func withoutTheListAFilePlacedByAnEarlierPackGoesToo() async throws {
        let s = try await Story(); defer { s.f.close() }
        try await s.edit("old.md", "deleted long ago")
        let files = try await s.sent()
        try await s.delete("old.md")
        let removal = try await s.sent()
        let b = try await s.join()
        try await s.feed(files, to: b, held: false)
        #expect(s.text("b", "old.md") == "deleted long ago")
        try await s.feed(removal, to: b, held: false)
        try await s.finish(b)
        #expect(s.text("b", "old.md") == nil)
        #expect(try await s.bin(b, "old.md") == "deleted long ago")
    }

    /// The list is older still: the file was edited after it, then deleted. The Bin holds the last content.
    @Test(arguments: [1, 3]) func aFileEditedAfterTheListAndThenDeletedGoesWithItsLastContentInTheBin(edits: Int) async throws {
        let s = try await Story(); defer { s.f.close() }
        try await s.edit("old.md", "version 0")
        let files = try await s.sent()
        for n in 1...edits { try await s.edit("old.md", "version \(n)") }
        try await s.delete("old.md")
        let later = try await s.sent()
        let b = try await s.join()
        try await s.list(files, to: b)
        #expect(s.text("b", "old.md") == "version 0")
        try await s.feed(later, to: b)
        try await s.finish(b)
        #expect(s.text("b", "old.md") == nil)
        #expect(try await s.bin(b, "old.md") == "version \(edits)")
        #expect(try await b.notHere().isEmpty)
        #expect(try await CloudFolderFixture.journal(b).isEmpty)
    }

    @Test(arguments: [true, false]) func aNewerVersionAfterTheDeleteIsTheFileInUse(held: Bool) async throws {
        let s = try await Story(); defer { s.f.close() }
        try await s.edit("plan.md", "first")
        let files = try await s.sent()
        try await s.delete("plan.md")
        let removal = try await s.sent()
        try await s.edit("plan.md", "made again")
        let again = try await s.sent()
        let b = try await s.join()
        try await s.list(files, to: b)
        if held { try await s.feed(removal + again, to: b) }
        else { try await s.feed(removal, to: b, held: false); try await s.feed(again, to: b, held: false) }
        try await s.finish(b)
        #expect(s.text("b", "plan.md") == "made again")
        #expect(try await b.notHere().isEmpty)
        #expect(try await CloudFolderFixture.journal(b).isEmpty)
    }

    /// His own files, there before this Mac joined: the same bytes as the deleted version, other bytes, and one the Cloud never had.
    @Test(arguments: [true, false]) func filesThatWereHereBeforeTheJoinStay(held: Bool) async throws {
        let s = try await Story(); defer { s.f.close() }
        try s.write("b", "same.md", "same bytes"); try s.write("b", "other.md", "his own words"); try s.write("b", "mine.md", "only here")
        try await s.edit("same.md", "same bytes"); try await s.edit("other.md", "from the other Mac"); try await s.edit("placed.md", "new to b")
        let files = try await s.sent()
        for name in ["same.md", "other.md", "placed.md"] { try await s.delete(name) }
        let removals = try await s.sent()
        let b = try await s.join()
        try await s.list(files, to: b)
        try await s.feed(removals, to: b, held: held)
        try await s.finish(b)
        #expect(s.text("b", "same.md") == "same bytes")
        #expect(try await b.localMark(path: s.path("same.md")) == .onlyOnThisMac)
        #expect(s.text("b", "mine.md") == "only here")
        #expect(s.text("b", "placed.md") == nil)
        // The one rule decided "other.md" when it arrived; his words are in the folder or one of its kept versions, never gone.
        var kept = [s.text("b", "other.md")]
        for version in try await b.versions(path: s.path("other.md")) {
            if let url = try await b.openable(path: s.path("other.md"), sha256: version.sha256) { kept.append(try String(contentsOf: url, encoding: .utf8)) }
        }
        #expect(kept.contains("his own words"))
        #expect(s.text("b", "other.md") != nil)
    }

    enum Change: String, CaseIterable { case edited, touched, editedAndBack }
    @Test(arguments: Change.allCases) func aFileHeChangedAfterItWasPlacedStays(change: Change) async throws {
        let s = try await Story(); defer { s.f.close() }
        try await s.edit("old.md", "from the Cloud")
        let files = try await s.sent()
        try await s.delete("old.md")
        let removal = try await s.sent()
        let b = try await s.join()
        try await s.list(files, to: b)
        try await b.markCloudRead()
        s.f.clock.advance(60_000)
        try s.write("b", "old.md", change == .touched ? "from the Cloud" : "his edit")
        if change == .editedAndBack {
            try await s.f.settle(b)
            s.f.clock.advance(60_000)
            try s.write("b", "old.md", "from the Cloud")
        }
        try await s.feed(removal, to: b)
        try await s.finish(b)
        #expect(s.text("b", "old.md") == (change == .edited ? "his edit" : "from the Cloud"))
    }

    @Test func aDeleteByHandStaysOnItsOwnMac() async throws {
        let s = try await Story(); defer { s.f.close() }
        try await s.edit("hand.md", "in the Cloud"); try await s.edit("old.md", "deleted long ago"); try await s.edit("now.md", "in use")
        let files = try await s.sent()
        try FileManager.default.removeItem(at: s.t.project("a").appendingPathComponent("notes/hand.md"))
        s.f.clock.advance(60_000); try await s.f.settle(s.a)
        #expect(try await s.sent().isEmpty, "A delete by hand is never sent")
        try await s.delete("old.md")
        let removal = try await s.sent()
        let b = try await s.join()
        try await s.list(files, to: b)
        // B's own by-hand delete of a placed file, before the older delete is read.
        try await b.markCloudRead()
        try FileManager.default.removeItem(at: s.t.project("b").appendingPathComponent("notes/now.md"))
        s.f.clock.advance(4_000); try await s.f.settle(b)
        try await s.feed(removal, to: b)
        try await s.finish(b)
        #expect(s.text("b", "hand.md") == "in the Cloud")
        #expect(s.text("b", "now.md") == nil)
        #expect(try await b.localMark(path: s.path("now.md")) == .notOnThisMac)
        #expect(s.text("b", "old.md") == nil)
        #expect(try await CloudFolderFixture.journal(b).isEmpty)
    }

    /// "Cloud" never takes a file from a device, also not one that was just placed: it stays and says so.
    @Test func aCloudDeleteLeavesTheDevicesFile() async throws {
        let s = try await Story(); defer { s.f.close() }
        try await s.edit("old.md", "only the Cloud copy goes")
        let files = try await s.sent()
        try await s.delete("old.md", scope: .cloud)
        let removal = try await s.sent()
        let b = try await s.join()
        try await s.list(files, to: b)
        try await s.feed(removal, to: b)
        try await s.finish(b)
        #expect(s.text("b", "old.md") == "only the Cloud copy goes")
        #expect(try await b.localMark(path: s.path("old.md")) == .onlyOnThisMac)
        #expect(try await CloudFolderFixture.journal(b).isEmpty)
    }

    /// The app stops after the file was placed, or half-way through the delete; the next start goes on with the same state.
    @Test(arguments: ["placed", "arrival:beforeLocalRemoval", "arrival:beforeCopy", "arrival:afterCopy"])
    func aStopBetweenPlacingAndTheDeleteChangesNothing(at point: String) async throws {
        let s = try await Story(); defer { s.f.close() }
        try await s.edit("old.md", "deleted long ago"); try await s.edit("now.md", "in use")
        let files = try await s.sent()
        try await s.delete("old.md")
        let removal = try await s.sent()
        var b = try await s.join()
        try await s.list(files, to: b)
        if point != "placed" {
            await b.setCrashPointForTests { if $0 == point { throw Stop() } }
            try await s.feed(removal, to: b)
        }
        s.f.clock.advance(3_600_000)
        b = try await s.open()
        if point == "placed" { try await s.feed(removal, to: b) }
        try await s.finish(b)
        #expect(s.text("b", "old.md") == nil)
        #expect(s.text("b", "now.md") == "in use")
        #expect(try await s.bin(b, "old.md") == "deleted long ago")
        #expect(try await b.notHere().isEmpty)
        #expect(try await CloudFolderFixture.journal(b).isEmpty)
    }

    /// Signed in a second time. With the state kept it goes on as before; with a new state every file here was here before.
    @Test(arguments: [true, false]) func aSecondSignInOnTheSameMac(stateKept: Bool) async throws {
        let s = try await Story(); defer { s.f.close() }
        try await s.edit("old.md", "deleted long ago")
        let files = try await s.sent()
        try await s.delete("old.md")
        let removal = try await s.sent()
        var b = try await s.join()
        try await s.list(files, to: b)
        await b.stop()
        if !stateKept { try FileManager.default.removeItem(at: s.f.base.appendingPathComponent("b/data/project-folders")) }
        b = try await s.join()
        if !stateKept { try await s.list(files, to: b) }
        try await s.feed(removal, to: b)
        try await s.finish(b)
        #expect(s.text("b", "old.md") == (stateKept ? nil : "deleted long ago"))
        #expect(try await b.localMark(path: s.path("old.md")) == (stateKept ? nil : .onlyOnThisMac))
    }

    /// The file came back after its delete with its old file date (mv back, cp -p, unzip): its new version carries exactly
    /// the delete's time. The list names that version; the older version and the delete are read after it.
    @Test func aFileThatCameBackAfterItsDeleteWithItsOldDateStays() async throws {
        let s = try await Story(); defer { s.f.close() }
        let oldDate = Date(timeIntervalSince1970: Double(s.f.clock.ms) / 1000)
        try await s.edit("a.md", "same bytes")
        let first = try await s.sent()
        try await s.delete("a.md")
        let removal = try await s.sent()
        s.f.clock.advance(120_000)
        try s.write("a", "a.md", "same bytes")
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: s.t.project("a").appendingPathComponent("notes/a.md").path)
        try await s.f.settle(s.a)
        let again = try await s.sent()
        let archive = try #require(removal.first { $0.kind == .archive }), back = try #require(again.first)
        let removed = try BackendCloudFolder.describe(archive, kind: .projectFolders), returned = try BackendCloudFolder.describe(back, kind: .projectFolders)
        try #require(back.createdAt == archive.createdAt && returned.parents == [removed.version])
        let b = try await s.join()
        try await s.list(again, to: b)
        #expect(s.text("b", "a.md") == "same bytes")
        try await s.feed(first + removal, to: b)
        try await s.finish(b)
        try await s.inUse(b, "a.md", "same bytes", version: returned.version)
    }

    /// The list placed the current version from a pack of its own (its record is emptied then), and he works on the file while
    /// older packs still arrive. The older version comes last: nothing hangs, and only what he did goes up, on top of it.
    @Test(arguments: [true, false]) func hisOwnChangeDuringTheFirstReadLeavesNothingWaiting(edited: Bool) async throws {
        let s = try await Story(); defer { s.f.close() }
        try await s.edit("plan.md", "first")
        let first = try await s.sent()
        try await s.edit("plan.md", "second")
        let second = try await s.sent()
        let version = try BackendCloudFolder.describe(try #require(second.first), kind: .projectFolders).version
        let b = try await s.join()
        await b.setDeleteRuleGate { true }
        await b.setProjectBacklogWaits { _ in true }
        try await s.list(second, to: b)
        #expect(s.text("b", "plan.md") == "second")
        try await b.markCloudRead()
        s.f.clock.advance(120_000)
        if edited { try s.write("b", "plan.md", "his edit"); try await s.f.settle(b) }
        else {
            _ = try await b.deleteItems([.init(id: s.path("plan.md"), kind: CloudFileKind.projectFolders.keeperKind, name: "plan.md", place: nil)],
                scope: .everywhere, by: .init(by: .person, mac: s.f.deviceB, macName: "New Mac", at: s.f.clock.ms, group: UUID().uuidString.lowercased()))
        }
        try #require(try await CloudFolderFixture.journal(b).count == 1)
        try await s.feed(first, to: b)
        try await s.finish(b)
        #expect(try await b.coverage().first?.blockedReasons == [])
        #expect(s.text("b", "plan.md") == (edited ? "his edit" : nil))
        let sent = try await CloudFolderFixture.journal(b)
        #expect(sent.count == 1)
        let mine = try BackendCloudFolder.describe(try #require(sent.first), kind: .projectFolders)
        #expect(mine.parents == [version] && mine.archive == !edited)
    }

    /// Another computer edited the removed version before it heard of the delete, and an older version is no longer in the
    /// Cloud, so the chain of versions cannot be read to its end. The edit wins over the delete, as everywhere.
    @Test func anEditMadeElsewhereOnTheRemovedVersionStaysWhenAnOlderVersionIsMissing() async throws {
        let s = try await Story(); defer { s.f.close() }
        try await s.edit("a.md", "first")
        _ = try await s.sent()
        try await s.edit("a.md", "second")
        let second = try await s.sent()
        let device = UUID().uuidString.lowercased(), c = try await s.t.owner("c", device: device)
        var cursor: String?
        try await s.f.send(s.a, device: s.f.deviceA, to: c, cursor: &cursor)
        try await s.f.settle(c)
        try #require(s.text("c", "a.md") == "second")
        s.f.clock.advance(120_000)
        try s.write("c", "a.md", "edited elsewhere")
        try await s.f.settle(c)
        let edit = try await c.travelOperations(try await CloudFolderFixture.journal(c))
        try await s.delete("a.md")
        let removal = try await s.sent()
        let archive = try #require(removal.first { $0.kind == .archive }), put = try #require(edit.first)
        let removed = try BackendCloudFolder.describe(archive, kind: .projectFolders), edited = try BackendCloudFolder.describe(put, kind: .projectFolders)
        try #require(put.createdAt < archive.createdAt && !edited.parents.isEmpty && edited.parents == removed.parents)
        let b = try await s.join()
        try await s.list(edit, to: b, from: device)
        #expect(s.text("b", "a.md") == "edited elsewhere")
        try await s.feed(second + removal, to: b)
        try await s.finish(b)
        try await s.inUse(b, "a.md", "edited elsewhere", version: edited.version)
    }

    /// He points the project at another folder of his own: what sync placed in the first one says nothing about this one.
    @Test func aFileInAnotherFolderOfHisStaysWhenTheProjectIsPointedThere() async throws {
        let s = try await Story(); defer { s.f.close() }
        let oldDate = Date(timeIntervalSince1970: Double(s.f.clock.ms) / 1000)
        try await s.edit("a.md", "same bytes")
        let files = try await s.sent()
        try await s.delete("a.md")
        let removal = try await s.sent()
        let b = try await s.join()
        try await s.list(files, to: b)
        let other = s.f.base.appendingPathComponent("b/home/Other", isDirectory: true), his = other.appendingPathComponent("notes/a.md")
        try FileManager.default.createDirectory(at: his.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("same bytes".utf8).write(to: his)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: his.path)
        await b.setRoots([s.t.key: other])
        try await s.feed(removal, to: b)
        try await s.finish(b)
        #expect((try? Data(contentsOf: his)) == Data("same bytes".utf8))
        #expect(try await b.localMark(path: s.path("a.md")) == .onlyOnThisMac)
    }

    /// A state made by an earlier build does not know what it placed: such a file stays, as it did there.
    @Test func aFilePlacedByAnEarlierBuildStays() async throws {
        let s = try await Story(); defer { s.f.close() }
        try await s.edit("old.md", "placed by 0.23.7.28")
        let files = try await s.sent()
        try await s.delete("old.md")
        let removal = try await s.sent()
        let b = try await s.join()
        try await s.list(files, to: b)
        try await b.forgetPlacedForFixture()
        try await s.feed(removal, to: b)
        try await s.finish(b)
        #expect(s.text("b", "old.md") == "placed by 0.23.7.28")
        #expect(try await b.localMark(path: s.path("old.md")) == .onlyOnThisMac)
    }

    /// 30 Dec: one folder that cannot be read held back every "Not on this Mac" of every project. Now it holds back only what
    /// is inside it: a file there is never taken for a removed one.
    @Test func oneUnreadableFolderInAProjectHoldsBackNoRemovalOfAnother() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f), other = CloudProjectFoldersRules.key(projectId: "project-other")
        let second = f.base.appendingPathComponent("a/home/Other", isDirectory: true)
        try FileManager.default.createDirectory(at: second.appendingPathComponent("notes"), withIntermediateDirectories: true)
        try t.write("a", "notes/closed/inside.md", Data("still here".utf8)); try t.write("a", "notes/open.md", Data("open".utf8))
        for name in ["gone.md", "stays.md"] { try Data(name.utf8).write(to: second.appendingPathComponent("notes/" + name)) }
        let a = try await t.owner("a", device: f.deviceA, roots: [t.key: t.project("a"), other: second])
        await a.setDeleteWitness(CloudDeleteWitnessSlot())
        f.clock.advance(120_000); try await f.settle(a)
        let closed = t.project("a").appendingPathComponent("notes/closed").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: closed)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: closed) }
        #expect(CloudFolderWalk.run(CloudFolderRoots(many: [t.key: t.project("a"), other: second]), kind: .projectFolders).reliable == false)
        try FileManager.default.removeItem(at: second.appendingPathComponent("notes/gone.md"))
        f.clock.advance(60_000); try await a.look()
        #expect(try await a.notHere().isEmpty, "one look marks nothing")
        f.clock.advance(60_000); try await a.look()
        #expect(try await a.notHere().count == 1)
        #expect(try await a.localMark(path: other + "/notes/gone.md") == .notOnThisMac)
        #expect(try await a.localMark(path: t.key + "/notes/closed/inside.md") == nil)
        // Readable again: nothing of it was marked, and it is still in use.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: closed)
        f.clock.advance(60_000); try await f.settle(a)
        #expect(try await a.notHere().count == 1)
    }
}

extension BackendCloudFolder {
    func binnedTextForFixture(_ path: String) throws -> String? {
        guard let kept = try bin().first(where: { $0.path == path }) else { return nil }
        return keeper().content(kind: profile.keeperKind, sha256: kept.sha256).map { String(decoding: $0, as: UTF8.self) }
    }
    func forgetPlacedForFixture() throws { try state().run("DROP TABLE IF EXISTS folder_placed"); try state().exec(Self.schema) }
}
