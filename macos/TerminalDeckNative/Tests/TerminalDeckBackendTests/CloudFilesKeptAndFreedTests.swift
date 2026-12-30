import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// fix9 stage B, lane files (22 Dec): instruction files travel again, arrivals never vanish silently, held history and
/// pictures do not stay several times over on disk, and a picture removed by hand stays a mark on that Mac.
@Suite("Cloud files: kept, freed and local-only", .serialized)
struct CloudFilesKeptAndFreedTests {
    typealias F = CloudBootFilesFixture
    static func hash(_ text: String) -> String { BackendCloudBrainMemoryHash.bytes(Data(text.utf8)) }

    /// C46: a guard file whose copy here holds a key stays as it is, and the version the other Mac sent is kept in its
    /// versions (listed), never dropped without a trace.
    @Test func anArrivalForAGuardFileHoldingAKeyHereIsKeptInItsVersions() async throws {
        let f = try F(); defer { f.close() }
        let guardFile = ".claude/hooks/call.sh"
        let mine = "#!/bin/sh\ncurl -H 'Authorization: Bearer abcdefghijklmnopqrstuv' x\n"
        try f.write("b/app/" + guardFile, mine)
        let b = try await f.mac("b", device: f.deviceB, places: [f.project("p", "b/app")])
        try await b.refresh()
        let theirs = "#!/bin/sh\necho the other Mac's guard\n"
        try f.write("a/app/" + guardFile, theirs)
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        let sent = try await F.local(a)
        #expect(sent.operations.contains { $0.source.recordId.hasSuffix(guardFile) })
        try await CloudBootFilesBacklogTests.apply(b, sent.operations, device: f.deviceA, seq: 1)
        #expect(f.text("b/app/" + guardFile) == mine, "his file holding the key stays as it is")
        let kept = try await b.keptVersions(place: .project, identity: "p", relative: guardFile)
        #expect(kept.contains { $0.hash == Self.hash(theirs) }, "the arrived version is listed in history")
        try await b.refresh()
        #expect(f.text("b/app/" + guardFile) == mine)
    }

    /// One answer per pack, whatever later reads say.
    final class OnceOnly: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: Set<String> = []
        let waiting: CloudBootFilesBacklogTests.Waiting
        init(_ waiting: CloudBootFilesBacklogTests.Waiting) { self.waiting = waiting }
        func answer(_ seq: CloudSequence?) -> Bool? {
            guard let seq else { return waiting.answer(nil) }
            let first = lock.withLock { asked.insert(seq.rawValue).inserted }
            return first ? waiting.answer(seq) : nil
        }
    }

    /// D03: the backlog answer is read once per arriving pack. A second read that came back empty (a store read fault)
    /// left a history-only version neither written nor held.
    @Test func aBacklogVersionIsHeldAndDecidedEvenWhenALaterReadOfTheBacklogFails() async throws {
        let f = try F(); defer { f.close() }
        try f.write("b/app/CLAUDE.md", "the MacBook's rules\n", at: F.past + 30_000)
        let b = try await f.mac("b", device: f.deviceB, places: [f.project("p", "b/app")])
        try await b.refresh()
        try f.write("a/app/CLAUDE.md", "v1\n", at: F.past)
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        let start = try await F.local(a)
        try await CloudBootFilesBacklogTests.apply(b, start.operations, device: f.deviceA, seq: 1)
        var packs: [[CloudOperation]] = [], cursor = start.cursor
        for (n, text) in ["older\n", "the newest\n"].enumerated() {
            try f.write("a/app/CLAUDE.md", text, at: F.past + Int64(n + 1) * 60_000)
            try await a.refresh()
            let edit = try await F.local(a, after: cursor)
            packs.append(edit.operations); cursor = edit.cursor
        }
        let waiting = CloudBootFilesBacklogTests.Waiting(2...3), once = OnceOnly(waiting)
        await b.setBacklogWaits { seq in once.answer(seq) }
        for (n, pack) in packs.enumerated() {
            let seq = UInt64(n + 2)
            try await CloudBootFilesBacklogTests.apply(b, pack, device: f.deviceA, seq: seq)
            waiting.release(seq)
        }
        #expect(f.text("b/app/CLAUDE.md") == "the newest\n")
        let kept = try await b.keptVersions(place: .project, identity: "p", relative: "CLAUDE.md")
        #expect(kept.contains { $0.hash == Self.hash("older\n") })
    }

    /// C48: a held project-file version keeps only its first operation while it waits; once placed, nothing.
    /// Its retained copy survives the daily sweep while it waits.
    @Test func heldProjectHistoryKeepsOnlyItsFirstOperationAndNothingOncePlaced() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f)
        let big = Data(repeating: 7, count: CloudBrainFilesFormat.partBytes * 2 + 5)
        try t.write("a", "notes/big.bin", big)
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        let operations = try await CloudFolderFixture.journal(a)
        let b = try await t.owner("b", device: f.deviceB)
        await b.setProjectBacklogWaits { _ in true }
        let prepared = try await b.validateIncoming(operations, files: [])
        _ = try await b.applyPrepared(prepared, origin: .init(deviceId: f.deviceA, sequence: .init(1)))
        #expect(t.data("b", "notes/big.bin") == nil, "held while older packs wait")
        let core = try await b.core()
        let held = try await core.storedPartBytes()
        #expect(held > 0 && held < Int64(CloudBrainFilesFormat.partBytes) * 2, "only the first operation stays (\(held) bytes)")
        _ = try await core.sweepRetained(); _ = try await core.sweepRetained()
        await b.setProjectBacklogWaits { _ in false }
        try await b.look()
        #expect(t.data("b", "notes/big.bin") == big)
        #expect(try await core.storedPartBytes() == 0)
    }

    static func pictures(_ f: CloudBrainFilesFixture, _ machine: String, device: String) throws -> BackendCloudBrainFiles {
        try BackendCloudBrainFiles(inventoryRow: "I08", deviceId: device, stateRoot: f.url(machine + "/state"), sources: [
            .init(sourceId: "browser-screenshots", root: f.url(machine + "/shots"), include: ["**"], exclude: BackendCloudBrainFilesNames.locks,
                  localOnlyRemovals: ["**"], leanParts: ["**"], projection: .createOnly(transform: nil)),
            .init(sourceId: "notes", root: f.url(machine + "/notes"), include: ["**"], exclude: BackendCloudBrainFilesNames.locks,
                  projection: .createOnly(transform: nil))
        ])
    }

    /// C49: a picture that arrived keeps no pieces once placed (in an engine that is not lean); a note keeps today's.
    /// It is still sent whole from here (made again from the retained copy).
    @Test func anArrivedPictureKeepsNoPiecesOncePlacedAndStillTravelsFromHere() async throws {
        let f = try CloudBrainFilesFixture(); defer { f.close() }
        let picture = Data((0..<(CloudBrainFilesFormat.partBytes + 77)).map { UInt8($0 % 251) })
        try f.write("a/shots/one.png", data: picture)
        try f.write("a/notes/n.md", "a note")
        let a = try Self.pictures(f, "a", device: f.deviceA), b = try Self.pictures(f, "b", device: f.deviceB)
        try await a.reconcile()
        let sent = try await CloudBrainFilesFixture.local(a)
        _ = try await CloudBrainFilesFixture.apply(b, sent.operations, device: f.deviceA)
        #expect(try f.read("b/shots/one.png") == picture)
        #expect(try f.read("b/notes/n.md") == Data("a note".utf8))
        let left = try await b.storedPartBytes()
        #expect(left > 0 && left < Int64(CloudBrainFilesFormat.partBytes), "only the note's pieces stay (\(left) bytes)")
        let again = try await CloudBrainFilesFixture.snapshot(b)
        let pieces = again.operations.filter { $0.source.recordId.hasSuffix("one.png") }
        #expect(pieces.count == 2)
        #expect(Set(pieces.map(\.opId)) == Set(sent.operations.filter { $0.source.recordId.hasSuffix("one.png") }.map(\.opId)))
    }

    /// C50: a picture removed by hand is a mark on this Mac only; no removal is sent.
    @Test func aPictureRemovedByHandSendsNoRemoval() async throws {
        let f = try CloudBrainFilesFixture(); defer { f.close() }
        try f.write("a/shots/one.png", data: Data([0, 0x89, 1, 2]))
        try f.write("a/notes/n.md", "a note")
        let a = try Self.pictures(f, "a", device: f.deviceA)
        try await a.reconcile()
        let first = try await CloudBrainFilesFixture.local(a)
        try FileManager.default.removeItem(at: f.url("a/shots/one.png"))
        try FileManager.default.removeItem(at: f.url("a/notes/n.md"))
        try await a.reconcile()
        let after = try await CloudBrainFilesFixture.local(a, after: first.cursor)
        #expect(!after.operations.contains { $0.source.recordId.hasSuffix("one.png") }, "a hand removal of a picture never travels")
        #expect(after.operations.contains { $0.source.recordId.hasSuffix("n.md") && $0.kind == .archive }, "other kinds unchanged")
    }
}
