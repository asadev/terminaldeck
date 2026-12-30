import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// fix9 stage B, lane folders: one test per scenario of the review findings C07-C12 and D00.
@Suite("Project folders: fix9", .serialized)
struct ProjectFolderFix9Tests {
    typealias Two = ProjectFoldersTravelTests.Two
    final class Waiting: @unchecked Sendable { var backlog = true }

    func setTime(_ t: Two, _ mac: String, _ path: String, _ at: Int64) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(at) / 1000)],
            ofItemAtPath: t.project(mac).appendingPathComponent(path).path)
    }

    // C07: the MacBook's successor replaces the agreed file on the mini, also after a stash and pop gave it a newer time,
    // and an ordinary round trip writes no clash line and no kept copy of his.
    @Test(arguments: [false, true]) func anArrivingSuccessorReplacesTheAgreedFileWhateverItsTime(touched: Bool) async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        try t.write("a", "notes/plan.md", Data("v1 made on the mini".utf8))
        let a = try await t.owner("a", device: f.deviceA), b = try await t.owner("b", device: f.deviceB)
        try await f.settle(a)
        var toB: String?, toA: String?
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &toB)
        #expect(t.data("b", "notes/plan.md") == Data("v1 made on the mini".utf8))
        f.clock.advance(60_000)
        try t.write("b", "notes/plan.md", Data("v2 made on the MacBook".utf8))
        try await f.settle(b)
        f.clock.advance(60_000)
        if touched { try setTime(t, "a", "notes/plan.md", f.clock.ms) }
        _ = try await f.send(b, device: f.deviceB, to: a, cursor: &toA)
        #expect(t.data("a", "notes/plan.md") == Data("v2 made on the MacBook".utf8))
        #expect(try await a.rowsForFixture("folder_lines") == 0)
        // Nothing of the mini's goes back over the MacBook's version.
        try await f.settle(a)
        #expect(try await CloudFolderFixture.journal(a).count == 1)
    }

    // D00: a place he had here, removed by a checkout or stash and written back later with earlier Cloud bytes and a
    // fresh time, takes the newest Cloud version (J-7); the old bytes are never sent over the other Mac's newer edit.
    @Test func earlierBytesBackAtAMarkedPlaceNeverRollBackANewerEditWhateverTheirTime() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        try t.write("a", "notes/plan.md", Data("v1 on branch a".utf8))
        try t.write("a", "notes/keep.md", Data("stays".utf8))
        let a = try await t.owner("a", device: f.deviceA), b = try await t.owner("b", device: f.deviceB)
        try await f.settle(a)
        var cursor: String?
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        try FileManager.default.removeItem(at: t.project("b").appendingPathComponent("notes/plan.md"))
        try await f.settle(b)
        #expect(try await b.notHere().first?.mark == .notOnThisMac)
        f.clock.advance(60_000)
        try t.write("a", "notes/plan.md", Data("v3 newer edit on the other Mac".utf8))
        try await f.settle(a)
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(t.data("b", "notes/plan.md") == nil)
        f.clock.advance(60_000)
        try t.write("b", "notes/plan.md", Data("v1 on branch a".utf8))
        try await f.settle(b)
        #expect(t.data("b", "notes/plan.md") == Data("v3 newer edit on the other Mac".utf8))
        #expect(try await CloudFolderFixture.journal(b).isEmpty)
        #expect(try await b.notHere().isEmpty)
    }

    // C08: history finished early (an earlier package failed once); the retried older put never brings back the file
    // whose removal was already applied.
    @Test func aRetriedOlderPutAfterTheHistoryFinishedNeverBringsARemovedFileBack() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        let relative = t.key + "/notes/q.md"
        try t.write("a", "notes/q.md", Data("november bytes".utf8))
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        let put = try await CloudFolderFixture.journal(a)
        f.clock.advance(60_000)
        _ = try await a.deleteItems([.init(id: relative, kind: CloudFileKind.projectFolders.keeperKind, name: "q.md", place: nil)],
            scope: .everywhere, by: .init(by: .person, mac: f.deviceA, macName: "Source Mac", at: f.clock.ms,
                group: UUID().uuidString.lowercased()))
        let removal = Array(try await CloudFolderFixture.journal(a).dropFirst(put.count))
        let b = try await t.owner("b", device: f.deviceB)
        await b.setProjectBacklogWaits { _ in false }
        _ = try await b.applyPrepared(try await b.validateIncoming(removal, files: []), origin: .init(deviceId: f.deviceA, sequence: .init(1200)))
        _ = try await b.applyPrepared(try await b.validateIncoming(put, files: []), origin: .init(deviceId: f.deviceA, sequence: .init(5)))
        #expect(t.data("b", "notes/q.md") == nil)
        #expect(try await b.rowsForFixture("folder_arrived") == 0)
    }

    // C08: a held put at a place marked "Only on this Mac" is placed like a live arrival and never waits for ever.
    @Test func aHistoryPutAtAnOnlyOnThisMacPlaceIsPlacedAndNeverStuck() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        try t.write("a", "notes/plan.md", Data("v1".utf8))
        let a = try await t.owner("a", device: f.deviceA), b = try await t.owner("b", device: f.deviceB)
        try await f.settle(a)
        var cursor: String?
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        try await b.markOnlyOnThisMacForFixture(t.key + "/notes/plan.md", at: f.clock.ms)
        f.clock.advance(60_000)
        try t.write("a", "notes/plan.md", Data("v2 put back in the Cloud".utf8))
        try await f.settle(a)
        await b.setProjectBacklogWaits { _ in false }
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(try await b.rowsForFixture("folder_arrived") == 0)
        #expect(t.data("b", "notes/plan.md") == Data("v2 put back in the Cloud".utf8))
    }

    // C09: an Everywhere delete made on the other Mac while this Mac still catches up is applied at the finish: the file
    // is not placed (or, hand-copied here, it goes to the Bin), never brought back.
    @Test(arguments: [false, true]) func aLiveEverywhereDeleteDuringCatchUpIsAppliedAtTheFinish(handCopy: Bool) async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        let relative = t.key + "/notes/p.md"
        try t.write("a", "notes/p.md", Data("same bytes".utf8))
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        let put = try await CloudFolderFixture.journal(a)
        if handCopy {
            try t.write("b", "notes/p.md", Data("same bytes".utf8))
            try setTime(t, "b", "notes/p.md", f.clock.ms - 3_600_000)
        }
        let b = try await t.owner("b", device: f.deviceB)
        let waiting = Waiting()
        await b.setProjectBacklogWaits { sequence in
            guard let sequence else { return waiting.backlog }
            return sequence.rawValue == "1" ? true : nil
        }
        _ = try await b.applyPrepared(try await b.validateIncoming(put, files: []), origin: .init(deviceId: f.deviceA, sequence: .init(1)))
        f.clock.advance(60_000)
        _ = try await a.deleteItems([.init(id: relative, kind: CloudFileKind.projectFolders.keeperKind, name: "p.md", place: nil)],
            scope: .everywhere, by: .init(by: .person, mac: f.deviceA, macName: "Source Mac", at: f.clock.ms,
                group: UUID().uuidString.lowercased()))
        let removal = Array(try await CloudFolderFixture.journal(a).dropFirst(put.count))
        _ = try await b.applyPrepared(try await b.validateIncoming(removal, files: []), origin: .init(deviceId: f.deviceA, sequence: .init(2)))
        waiting.backlog = false
        f.clock.advance(4_000)
        try await b.look()
        #expect(t.data("b", "notes/p.md") == nil)
        #expect(try await b.bin().count == 1)
        #expect(try await CloudFolderFixture.journal(b).isEmpty)
    }

    // C10: after a fresh start, held history from before it lists a file he deleted by hand as "Not on this Mac".
    @Test func historyFromBeforeAFreshStartNeverWritesBackAFileHeDeletedByHand() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        try t.write("a", "notes/gone.md", Data("deleted by hand on b".utf8))
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        let operations = try await CloudFolderFixture.journal(a)
        let committed = f.clock.ms
        f.clock.advance(60_000)
        let state = f.base.appendingPathComponent("b/data/project-folders")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try Data(String(f.clock.ms).utf8).write(to: state.appendingPathComponent(".recovery-boundary-ms"))
        let b = try await t.owner("b", device: f.deviceB)
        await b.setProjectBacklogWaits { _ in false }
        _ = try await b.applyPrepared(try await b.validateIncoming(operations, files: []),
            origin: .init(deviceId: f.deviceA, sequence: .init(1), committedAt: committed))
        #expect(t.data("b", "notes/gone.md") == nil)
        #expect(try await b.notHere().first?.mark == .notOnThisMac)
    }

    // C11: finishing history sends nothing for identical files, and records a newer file of his on top of the arrived
    // version (a successor every build accepts), never as a parentless first copy.
    @Test func finishingHistoryResendsNothingIdenticalAndRecordsANewerFileOnTopOfTheArrivedVersion() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        try t.write("a", "notes/same.md", Data("identical".utf8))
        try t.write("a", "notes/edited.md", Data("cloud version".utf8))
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        let incoming = try #require(try await a.core().currentVersion(sourceId: "projects", relative: t.key + "/notes/edited.md"))
        f.clock.advance(60_000)
        try t.write("b", "notes/same.md", Data("identical".utf8))
        try t.write("b", "notes/edited.md", Data("newer edit on this Mac".utf8))
        let b = try await t.owner("b", device: f.deviceB)
        await b.setProjectBacklogWaits { _ in false }
        var cursor: String?
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(t.data("b", "notes/same.md") == Data("identical".utf8))
        #expect(t.data("b", "notes/edited.md") == Data("newer edit on this Mac".utf8))
        #expect(try await CloudFolderFixture.journal(b).count == 1, "Only his newer edit is sent")
        let mine = try await b.core().currentVersion(sourceId: "projects", relative: t.key + "/notes/edited.md")
        #expect(mine?.parents == [incoming.version])
        #expect(try await b.rowsForFixture("folder_history") == 0)
    }

    // C12: a Mac that read the Cloud under an earlier build (no boundary saved) applies an Everywhere delete made while
    // it was closed: into the Bin, never kept as "Only on this Mac".
    @Test func anEverywhereDeleteMadeBeforeThisBuildsFirstRunStillApplies() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        let relative = t.key + "/notes/plan.md"
        try t.write("a", "notes/plan.md", Data("agreed".utf8))
        let a = try await t.owner("a", device: f.deviceA), b = try await t.owner("b", device: f.deviceB)
        try await b.setControl("projectHistoryBoundary", nil)
        try await f.settle(a)
        var cursor: String?
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(t.data("b", "notes/plan.md") == Data("agreed".utf8))
        f.clock.advance(60_000)
        _ = try await a.deleteItems([.init(id: relative, kind: CloudFileKind.projectFolders.keeperKind, name: "plan.md", place: nil)],
            scope: .everywhere, by: .init(by: .ai, mac: f.deviceA, macName: "Source Mac", at: f.clock.ms,
                group: UUID().uuidString.lowercased()))
        f.clock.advance(60_000)
        let reopened = try await t.owner("b", device: f.deviceB)
        _ = try await f.send(a, device: f.deviceA, to: reopened, cursor: &cursor)
        #expect(t.data("b", "notes/plan.md") == nil)
        #expect(try await reopened.bin().count == 1)
        #expect(try await reopened.notHere().isEmpty)
    }

    // fix11 D13: a look over more files than one batch (200) keeps every bookkeeping row (seen, sent at, versions of the
    // day), now written together per batch instead of one fully synced commit per file and row.
    @Test func aLookOverManyFilesKeepsEveryRowAcrossBatches() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        for index in 0..<450 { try t.write("a", "notes/batch/file-\(index).md", Data("file \(index)".utf8)) }
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        #expect(try await a.rowsForFixture("folder_base") == 450)
        #expect(try await a.rowsForFixture("folder_day") == 450, "one version of the day per file")
        #expect(try await a.rowsForFixture("folder_seen WHERE sent_at>0 AND streak=1") == 450, "seen, then sent once")
    }
}

extension BackendCloudFolder {
    func rowsForFixture(_ table: String) throws -> Int64 {
        try state().first("SELECT COUNT(*) FROM " + table)?.int(0) ?? -1
    }
    func markOnlyOnThisMacForFixture(_ path: String, at: Int64) throws {
        try deleteState().putMark(.init(place: path, mark: .onlyOnThisMac, at: at))
    }
}
