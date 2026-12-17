import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 15 Dec (MacBook, 0.23.6.12; notes/review-20261212/final2/SYNC-WRITES.md, part 12). The Mac mini's own loop of 24 Nov left
/// histories of up to 600 versions per AI file that alternate between two contents, each on top of the last. The kind-waiting
/// catch-up hands them to the MacBook a few at a time. Once one of them had the bytes of his file, every later one was taken
/// as "the next version" and written over his file, and the next flipped it back: A, B, A within a second, or hours apart.
@Suite("Cloud AI files: an old history from another Mac is written at most once, and only when it is newer")
struct CloudBootFilesSwapLoopTests {
    typealias F = CloudBootFilesFixture
    typealias T = CloudBootFilesBacklogTests

    /// His file "B", recorded here at `hisAt`. The other Mac: "B" at `from` (his bytes, so it becomes the current version
    /// here), then A, B, A one minute apart, each on top of the last, all in packs that waited for their kind.
    private func replay(hisAt: Int64, from: Int64) async throws -> (F, BackendCloudBootFiles, [String]) {
        let f = try F()
        try f.write("b/app/CLAUDE.md", "B\n", at: hisAt)
        let b = try await f.mac("b", device: f.deviceB, places: [f.project("p", "b/app")])
        try await b.refresh()
        try f.write("a/app/CLAUDE.md", "B\n", at: from)
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        var history = try await F.local(a), packs = [history.operations]
        for (n, text) in ["A\n", "B\n", "A\n"].enumerated() {
            try f.write("a/app/CLAUDE.md", text, at: from + Int64(n + 1) * 60_000)
            try await a.refresh()
            history = try await F.local(a, after: history.cursor)
            try #require(!history.operations.isEmpty, "the other Mac recorded version \(n + 1)")
            packs.append(history.operations)
        }
        let waiting = T.Waiting(1...4)
        await b.setBacklogWaits { seq in waiting.answer(seq) }
        var seen: [String] = []
        for (n, pack) in packs.enumerated() {
            let seq = UInt64(n + 1)
            try await T.apply(b, pack, device: f.deviceA, seq: seq)
            waiting.release(seq)
            seen.append(f.text("b/app/CLAUDE.md") ?? "-")
        }
        try await b.refresh(); try await b.refresh()
        seen.append(f.text("b/app/CLAUDE.md") ?? "-")
        return (f, b, seen)
    }
    private func writes(_ b: BackendCloudBootFiles) async throws -> [BackendCloudBootFilesChange] {
        try await b.changedFromOtherDevices().filter { $0.how == "newer" || $0.how == "updated" }
    }

    @Test func aHistoryOlderThanHisFileIsNeverWrittenAndHisFileGoesOutAsTheNewest() async throws {
        let (f, b, seen) = try await replay(hisAt: F.past + 9_000_000, from: F.past)
        defer { f.close() }
        #expect(seen.allSatisfy { $0 == "B\n" }, "\(seen)")
        #expect(try await writes(b).isEmpty)
        // The other Mac's versions are kept 30 days.
        let kept = try await b.keptVersions(place: .project, identity: "p", relative: "CLAUDE.md")
        #expect(kept.contains { $0.hash == T.hash("A\n") })
    }

    @Test func aHistoryNewerThanHisFileIsWrittenOnceTheNewestAndNeverFlipsBack() async throws {
        let (f, b, seen) = try await replay(hisAt: F.past, from: F.past + 1_000)
        defer { f.close() }
        // Nothing while the backlog waits; then the newest, once.
        #expect(Array(seen.prefix(3)) == ["B\n", "B\n", "B\n"], "\(seen)")
        #expect(seen.last == "A\n")
        let written = try await writes(b)
        #expect(written.count == 1, "\(written.map(\.how))")
        // His file is kept 30 days, and it carries the version's own time, not the time of the write.
        let kept = try await b.keptVersions(place: .project, identity: "p", relative: "CLAUDE.md")
        #expect(kept.contains { $0.hash == T.hash("B\n") })
        #expect(BackendCloudBootFiles.modifiedTime(root: f.url("b/app"), relative: "CLAUDE.md") == F.past + 1_000 + 180_000)
    }

    /// Review M1: this Mac is off; the other Mac edits on Monday and on Tuesday; both arrive in two packs. Tuesday's is the
    /// one in use, with Tuesday's time, and nothing goes back.
    @Test func twoNextVersionsInTwoPacksAreBothWrittenAndTheLaterOneStays() async throws {
        let f = try F(); defer { f.close() }
        let day: Int64 = 86_400_000
        try f.write("a/app/CLAUDE.md", "Sunday\n", at: F.past)
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        try f.folder("b/app")
        let b = try await f.mac("b", device: f.deviceB, places: [f.project("p", "b/app")])
        var history = try await F.local(a)
        try await T.apply(b, history.operations, device: f.deviceA, seq: 1)
        try await b.refresh()
        #expect(f.text("b/app/CLAUDE.md") == "Sunday\n")
        let sentBefore = try await F.local(b).cursor
        var packs: [[CloudOperation]] = []
        for (n, text) in ["Monday\n", "Tuesday\n"].enumerated() {
            try f.write("a/app/CLAUDE.md", text, at: F.past + Int64(n + 1) * day)
            try await a.refresh()
            history = try await F.local(a, after: history.cursor)
            try #require(!history.operations.isEmpty)
            packs.append(history.operations)
        }
        try await T.apply(b, packs[0], device: f.deviceA, seq: 2)
        #expect(f.text("b/app/CLAUDE.md") == "Monday\n")
        #expect(BackendCloudBootFiles.modifiedTime(root: f.url("b/app"), relative: "CLAUDE.md") == F.past + day)
        try await T.apply(b, packs[1], device: f.deviceA, seq: 3)
        try await b.refresh()
        #expect(f.text("b/app/CLAUDE.md") == "Tuesday\n")
        #expect(BackendCloudBootFiles.modifiedTime(root: f.url("b/app"), relative: "CLAUDE.md") == F.past + 2 * day)
        #expect(try await F.local(b, after: sentBefore).operations.isEmpty, "nothing of this file goes back")
    }

    /// Review M2: a file waits at most a day from its FIRST held version; a newer held one does not start the day again.
    @Test func theWaitOfAHeldFileCountsFromItsFirstHeldVersion() async throws {
        let f = try F(); defer { f.close() }
        try f.write("b/app/CLAUDE.md", "his\n", at: F.past + 9_000_000)
        let b = try await f.mac("b", device: f.deviceB, places: [f.project("p", "b/app")])
        try await b.refresh()
        try f.write("a/app/CLAUDE.md", "one\n", at: F.past)
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        let first = try await F.local(a)
        try f.write("a/app/CLAUDE.md", "two\n", at: F.past + 60_000)
        try await a.refresh()
        let second = try await F.local(a, after: first.cursor)
        let waiting = T.Waiting(1...3)
        await b.setBacklogWaits { seq in waiting.answer(seq) }
        try await T.apply(b, first.operations, device: f.deviceA, seq: 1); waiting.release(1)
        let heldFirst = try await b.heldSinceForTests("CLAUDE.md")
        try await Task.sleep(nanoseconds: 20_000_000)
        try await T.apply(b, second.operations, device: f.deviceA, seq: 2); waiting.release(2)
        let heldNow = try await b.heldSinceForTests("CLAUDE.md")
        #expect(heldFirst != nil && heldNow == heldFirst)
        #expect(f.text("b/app/CLAUDE.md") == "his\n")
    }
}

private extension BackendCloudBootFiles {
    func heldSinceForTests(_ relative: String) throws -> Int64? {
        try state().first("SELECT held_at FROM boot_backlog WHERE path=?", [.text(relative)])?.int(0)
    }
}

