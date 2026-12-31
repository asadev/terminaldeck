import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// 31 Dec 2026 (idle load): the progress line asks "what is on this Mac" every few seconds for as long as anything waits to go
/// up. Half of the app's work at rest was that question. Now it looks again only at what changed.
@Suite("The progress line's question while nothing changes", .serialized)
struct IdleLoadProgressTests {
    typealias F = CloudBootFilesFixture
    typealias Mac = BootFilesFront1225Tests.Mac

    @Test func placedFilesAreCountedAgainOnlyInAFolderWithAChange() async throws {
        let f = try F(); defer { f.close() }
        for n in 0..<8 { try f.write("one/.claude/skills/s\(n)/SKILL.md", "skill \(n)\n") }
        try f.write("two/CLAUDE.md", "two\n"); try f.write("two/AGENTS.md", "more\n")
        let one = f.project("p1", "one"), two = f.project("p2", "two"), a = try await Mac(f, [one, two])
        try await a.calm()
        #expect(try await a.boot.releasedPlacementMeasurement().counts.arrivedItems.value == 10)
        _ = try await a.boot.releasedPlacementMeasurement()
        // Nothing changed: no folder is looked at.
        await a.boot.forgetFoldersCounted()
        for _ in 0..<5 { #expect(try await a.boot.releasedPlacementMeasurement().counts.arrivedItems.value == 10) }
        #expect(await a.boot.placedFoldersCounted == 0)
        // An edit, a removal: only that folder, and the answer is right.
        try f.write("two/CLAUDE.md", "two, edited\n")
        try await a.eventsArrive(two)
        #expect(try await a.boot.releasedPlacementMeasurement().counts.arrivedItems.value == 9)
        #expect(await a.boot.placedFoldersCounted == 1)
        try FileManager.default.removeItem(at: f.url("one/.claude/skills/s3"))
        try await a.eventsArrive(one)
        #expect(try await a.boot.releasedPlacementMeasurement().counts.arrivedItems.value == 8)
        // Put back with the same bytes: here again.
        _ = await a.boot.watch?.take(two.sourceId)
        try f.write("two/CLAUDE.md", "two\n")
        try await a.eventsArrive(two)
        #expect(try await a.boot.releasedPlacementMeasurement().counts.arrivedItems.value == 9)
        // The hourly net looks at every folder, whatever the events said.
        await a.boot.forgetFoldersCounted()
        a.clock.advance(BackendCloudBootFiles.netGap)
        _ = try await a.boot.releasedPlacementMeasurement()
        #expect(await a.boot.placedFoldersCounted == 2)
        await a.boot.stop()
    }

    @Test func memoryIsReadAgainOnlyAfterAChange() async throws {
        let f = try CloudBrainMemoryFixture()
        try await f.activate("I01")
        _ = try await f.store.cloudUseLeanProjectRule()
        for _ in 0..<3 { _ = try await f.store.cloudPlacementNumbers() }
        let reads = await f.store.cloudPlacementReads, first = try await f.store.cloudPlacementNumbers()
        for _ in 0..<10 { #expect(try await f.store.cloudPlacementNumbers() == first) }
        #expect(await f.store.cloudPlacementReads == reads)
        _ = try await f.store.addNote(.init(title: "A new note", body: "text", type: .decision, stamp: .hoot))
        #expect(try await f.store.cloudPlacementNumbers().here == first.here + 1)
        #expect(await f.store.cloudPlacementReads > reads)
        await f.close()
    }

    @Test func aSavedNoteIsLookedAtAndNotItsWholeFolder() async throws {
        let f = try CloudBrainMemoryFixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        try await f.seed()
        for number in 0..<40 { try f.write("hoot/notes/other-\(number).md", "# Another note\n") }
        try await f.activate("I01")
        let note = try await f.store.addNote(.init(title: "Load probe", body: "First", type: .decision, stamp: .hoot))
        #expect(await f.store.cloudFilesExamined == 1)
        _ = try await f.store.updateNote(id: note.id, title: nil, body: "Second", type: nil)
        #expect(await f.store.cloudFilesExamined == 1)
        _ = try await f.store.setShortTitle(noteID: note.id, short: "A short probe title", by: .helper)
        #expect(await f.store.cloudFilesExamined == 1)
        let path = note.path, keys = try await f.store.cloudFixtureJournalRows("I01")
        #expect(keys.filter { $0 == "file/" + path }.count == 3)
        // One that replaces another moves that one's file too: the seat's folder is looked at, as before.
        _ = try await f.store.addNote(.init(title: "Load probe two", body: "Third", type: .decision, stamp: .hoot, supersedes: note.id))
        #expect(await f.store.cloudFilesExamined > 1)
        await f.close()
    }

    /// The look after a save failed: the next save looks at its own file only, so the pass over the folder brings this one.
    @Test func aNoteWhoseLookFailedIsFoundByTheNextPass() async throws {
        let f = try CloudBrainMemoryFixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        try await f.seed()
        try await f.activate("I01")
        while try await f.store.cloudReconcileFiles() > 0 {}
        let note = try await f.store.addNote(.init(title: "Load probe", body: "First", type: .decision, stamp: .hoot))
        #expect(try await f.store.idleLoadFilesDirty() == false)
        let key = "file/" + note.path, before = try await f.store.cloudFixtureJournalRows("I01").filter { $0 == key }.count
        let file = await f.store.cloudRootURL().appendingPathComponent(note.path)
        try Data((String(contentsOf: file, encoding: .utf8) + "\nmore words\n").utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        await f.store.cloudCaptureAfterSave(.notes, .hoot, note.id, file: note.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try await f.store.idleLoadFilesDirty())
        while try await f.store.cloudReconcileFiles() > 0 {}
        #expect(try await f.store.cloudFixtureJournalRows("I01").filter { $0 == key }.count == before + 1)
        await f.close()
    }

    @Test func theSameNameIsJudgedOnce() {
        let answers = BackendCloudWordAnswers()
        for _ in 0..<5 { #expect(answers.answer("Meeting notes") { true }); #expect(!answers.answer("a1b2c3d4e5f6a7b8") { false }) }
        #expect(answers.judged == 2)
        for _ in 0..<2 {
            #expect(BackendCloudPageWords.isPlain("Notes of the team"))
            for bad in ["see /notes/plan/ now", "one record waits", "a file.name here", "12345678 again", "0f1e2d3c-1a2b-3c4d-aaaa"] { #expect(!BackendCloudPageWords.isPlain(bad), "\(bad)") }
            #expect(BackendCloudContentsWords.plain("Meeting notes") == "Meeting notes")
            #expect(BackendCloudContentsWords.plain("a1b2c3d4e5f6a7b8c9") == nil)
        }
    }

    @Test func eventsOfBuildsAreNotPathsToJudge() {
        typealias W = BackendCloudBootFilesWatch
        // The same answers wherever the project itself lies.
        for root in ["/p", "/Users/me/code/app", "/Users/me/build/dist/node_modules/app"] {
            func travels(_ inside: String...) -> Bool { CloudProjectFoldersRules.travels(anyOf: inside.map { root + "/" + $0 }, below: root) }
            #expect(CloudProjectFoldersRules.travels(anyOf: [], below: root))
            #expect(!travels("code/a/b.swift", "code/a/c.swift", "web/node_modules/x/y.js", "web/dist", "Build/x", "code"))
            #expect(travels("code/a/b.swift", "notes/a.md"))
            #expect(travels("notes/dist", "notes/plan.md"))
            #expect(travels("README.md"))
            // The folder itself, or a path that is not in it: not known, so it is looked at.
            #expect(CloudProjectFoldersRules.travels(anyOf: [root], below: root))
            #expect(CloudProjectFoldersRules.travels(anyOf: [root + "2/code/x"], below: root))
        }
        // Nothing that macOS is asked to leave out is something that travels.
        for kind in CloudBootFilesPlaceKind.allCases {
            #expect(W.busy(kind).count <= 8)
            for name in W.busy(kind) { #expect(W.counts("/r/" + name, base: "/r", kind: kind) == nil); #expect(W.counts("/r/" + name + "/x.md", base: "/r", kind: kind) == nil) }
        }
        #expect(CloudProjectFoldersRules.busyFolders.allSatisfy { CloudProjectFoldersRules.neverFolders.contains($0.lowercased()) })
        #expect(W.counts("/r/.CLAUDE/Skills/a/SKILL.md", base: "/r", kind: .project) == .now)
        #expect(W.counts("/r/.claude", base: "/r", kind: .project) == .now)
        #expect(W.counts("/r2/CLAUDE.md", base: "/r", kind: .project) == nil)
    }

    /// 31 Dec: many people keep their projects in ~/code. Its files are noticed at once; a build in the project still is not.
    @Test(arguments: ["plain", "code", "build/dist"]) func aProjectInsideAFolderNamedCodeIsNoticed(_ above: String) async throws {
        let base = URL(fileURLWithPath: "/private/tmp/td-idle-" + UUID().uuidString), root = base.appendingPathComponent(above + "/app")
        defer { try? FileManager.default.removeItem(at: base) }
        for name in ["code/deep", "web/dist", "notes"] { try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
        try await Task.sleep(for: .milliseconds(500))
        final class Count: @unchecked Sendable { let lock = NSLock(); var n = 0; func add() { lock.withLock { n += 1 } }; var all: Int { lock.withLock { n } } }
        let nudges = Count(), watcher = try #require(BackendCloudFolder.rootWatcher(root) { nudges.add() })
        try await Task.sleep(for: .milliseconds(1_000)); watcher.flush()
        let before = nudges.all
        for n in 0..<30 { for name in ["code/deep", "web/dist"] { try Data("x".utf8).write(to: root.appendingPathComponent(name + "/f\(n)")) } }
        try await Task.sleep(for: .milliseconds(1_000)); watcher.flush()
        #expect(nudges.all == before, "a build in the project asks for no look")
        try Data("x".utf8).write(to: root.appendingPathComponent("notes/a.md"))
        for _ in 0..<50 where nudges.all == before { try await Task.sleep(for: .milliseconds(100)); watcher.flush() }
        #expect(nudges.all > before, "his own file does")
        watcher.stop()
    }

    /// A folder macOS is asked to leave out reports nothing; everything beside it still does.
    @Test func aFolderLeftOutReportsNothing() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/td-idle-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        for name in ["code/deep", "notes"] { try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
        final class Seen: @unchecked Sendable { let lock = NSLock(); var paths: [String] = []; func add(_ p: [String]) { lock.withLock { paths += p } }; var all: [String] { lock.withLock { paths } } }
        let seen = Seen(), watcher = try #require(DeckMemoryWatcher(root: root.path, leaving: ["code", "node_modules"]) { paths, _ in seen.add(paths) })
        try await Task.sleep(for: .milliseconds(500))
        for n in 0..<50 { try Data("x".utf8).write(to: root.appendingPathComponent("code/deep/f\(n)")) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("node_modules/a"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("notes/a.md"))
        for _ in 0..<50 where !seen.all.contains(where: { $0.hasSuffix("notes/a.md") }) { try await Task.sleep(for: .milliseconds(100)); watcher.flush() }
        #expect(seen.all.contains { $0.hasSuffix("notes/a.md") })
        #expect(!seen.all.contains { $0.contains("/code/deep/") || $0.contains("/node_modules/") })
        watcher.stop()
    }
}

extension DeckMemoryStore {
    func idleLoadFilesDirty() throws -> Bool { try db.first("SELECT value FROM cloud_memory_control WHERE key='filesDirty'")?.string(0) == "1" }
}
