import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 14 Dec. B (SYNC-UPLOADER.md): the MacBook replayed the Mac mini's 20-24 Nov history as the kind-waiting catch-up
/// released it, a small batch every 20-60 minutes, and wrote each old version over his file in turn; the mini's own
/// mirror had swapped two skills back and forth, so his files flipped all day. Now a version from that backlog goes to
/// history only, and the newest of each file is decided ONCE when nothing of the backlog waits any more.
/// M1 (REVIEW-DRAIN-HOOT.md): a record of an AI app's own bin or cache that arrives from a Mac on an older build is
/// taken as left out: nothing written, nothing parked, nothing listed, nothing sent back.
@Suite("Cloud AI files: the waiting backlog never flips his file; arriving bin and cache records are taken as left out")
struct CloudBootFilesBacklogTests {
    typealias F = CloudBootFilesFixture
    static func hash(_ text: String) -> String { BackendCloudBrainMemoryHash.bytes(Data(text.utf8)) }

    /// What the sync core does with the pack at position `seq`: check, apply, verify.
    @discardableResult
    static func apply(_ adapter: BackendCloudBootFiles, _ operations: [CloudOperation], device: String, seq: UInt64) async throws -> CloudImportReceipt {
        let prepared = try await adapter.validateIncoming(operations, files: [])
        let receipt = try await adapter.applyPrepared(prepared, origin: .init(deviceId: device, sequence: .init(seq)))
        let verification = try await adapter.verify(receipt)
        guard verification.verified, verification.counts == receipt.counts else { throw CloudFailure.checksumMismatch }
        return receipt
    }

    /// The positions the sync core keeps in `kind_waiting_packs`; a row goes once its pack was applied.
    final class Waiting: @unchecked Sendable {
        private let lock = NSLock()
        private var seqs: Set<UInt64>
        init(_ range: ClosedRange<UInt64>) { seqs = Set(range) }
        func release(_ seq: UInt64) { lock.withLock { _ = seqs.remove(seq) } }
        /// `CloudSyncEngine.backlogWaits`, played by hand.
        func answer(_ seq: CloudSequence?) -> Bool? {
            lock.withLock {
                guard let seq else { return !seqs.isEmpty }
                guard let n = UInt64(seq.rawValue), seqs.contains(n) else { return nil }
                return seqs.contains { $0 > n }
            }
        }
    }

    @Test func oldVersionsFromTheWaitingBacklogGoToHistoryAndOnlyTheNewestIsWrittenOnce() async throws {
        let f = try F(); defer { f.close() }
        // The MacBook holds its own file (its own version, so the mini's versions arrive "kept beside", as on his Mac).
        try f.write("b/app/CLAUDE.md", "the MacBook's rules\n", at: F.past + 30_000)
        let b = try await f.mac("b", device: f.deviceB, places: [f.project("p", "b/app")])
        try await b.refresh()
        try f.write("a/app/CLAUDE.md", "v1\n", at: F.past)
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        let start = try await F.local(a)
        try await Self.apply(b, start.operations, device: f.deviceA, seq: 1)
        #expect(f.text("b/app/CLAUDE.md") == "the MacBook's rules\n")
        // The mini's mirror swapped the file back and forth: four versions, each in a pack of its own, all newer than his.
        var packs: [[CloudOperation]] = [], cursor = start.cursor
        for (n, text) in ["swap A\n", "swap B\n", "swap A\n", "swap B, the newest\n"].enumerated() {
            try f.write("a/app/CLAUDE.md", text, at: F.past + Int64(n + 1) * 60_000)
            try await a.refresh()
            let edit = try await F.local(a, after: cursor)
            packs.append(edit.operations); cursor = edit.cursor
        }
        // On the MacBook these packs waited for their kind; the catch-up releases them now, positions 2 to 5.
        let waiting = Waiting(2...5)
        await b.setBacklogWaits { seq in waiting.answer(seq) }
        for (n, pack) in packs.enumerated() {
            let seq = UInt64(n + 2)
            try await Self.apply(b, pack, device: f.deviceA, seq: seq)
            waiting.release(seq)
            if seq < 5 { #expect(f.text("b/app/CLAUDE.md") == "the MacBook's rules\n", "position \(seq): history only, his file untouched") }
        }
        // The last one: the newest of the backlog is newer than his file, so it is written, once.
        #expect(f.text("b/app/CLAUDE.md") == "swap B, the newest\n")
        let writes = try await b.changedFromOtherDevices().filter { $0.how == "newer" || $0.how == "updated" }
        #expect(writes.count == 1)
        let kept = try await b.keptVersions(place: .project, identity: "p", relative: "CLAUDE.md")
        for old in ["swap A\n", "swap B\n", "the MacBook's rules\n"] { #expect(kept.contains { $0.hash == Self.hash(old) }, "\(old) in history") }
        #expect(try await b.items().isEmpty)
        // A look afterwards changes nothing more.
        try await b.refresh()
        #expect(f.text("b/app/CLAUDE.md") == "swap B, the newest\n")
    }

    @Test func aBacklogOlderThanHisFileIsNeverWrittenAndTheLookDecidesWhatTheLastPackDidNot() async throws {
        let f = try F(); defer { f.close() }
        try f.write("b/app/CLAUDE.md", "the MacBook's newer rules\n", at: F.past + 9_000_000)
        let b = try await f.mac("b", device: f.deviceB, places: [f.project("p", "b/app")])
        try await b.refresh()
        try f.write("a/app/CLAUDE.md", "v1\n", at: F.past)
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        let start = try await F.local(a)
        try f.write("a/app/CLAUDE.md", "the mini's old rules\n", at: F.past + 60_000)
        try await a.refresh()
        let edit = try await F.local(a, after: start.cursor)
        // Both packs waited; a later waiting pack holds none of these files, so the decision comes at the next look.
        let waiting = Waiting(1...3)
        await b.setBacklogWaits { seq in waiting.answer(seq) }
        try await Self.apply(b, start.operations, device: f.deviceA, seq: 1); waiting.release(1)
        try await Self.apply(b, edit.operations, device: f.deviceA, seq: 2); waiting.release(2)
        try await b.refresh()
        #expect(f.text("b/app/CLAUDE.md") == "the MacBook's newer rules\n")
        waiting.release(3)
        try await b.refresh()
        // Decided by the one rule: his file is newer, so it stays; the mini's version is in history.
        #expect(f.text("b/app/CLAUDE.md") == "the MacBook's newer rules\n")
        #expect(try await b.changedFromOtherDevices().filter { $0.how == "newer" || $0.how == "updated" }.isEmpty)
        let kept = try await b.keptVersions(place: .project, identity: "p", relative: "CLAUDE.md")
        #expect(kept.contains { $0.hash == Self.hash("the mini's old rules\n") })
        #expect(try await b.items().isEmpty)
    }

    /// Reviewer, 14 Dec: one held file whose decision fails must not stop the others or fail the look; it stays held,
    /// and the next look decides it.
    @Test func oneHeldFileThatFailsToDecideStopsNeitherTheOthersNorTheLook() async throws {
        let f = try F(); defer { f.close() }
        try f.write("b/app/CLAUDE.md", "the MacBook's newer rules\n", at: F.past + 9_000_000)
        try f.write("b/app/AGENTS.md", "the MacBook's old agents\n", at: F.past + 10_000)
        let b = try await f.mac("b", device: f.deviceB, places: [f.project("p", "b/app")])
        try await b.refresh()
        try f.write("a/app/CLAUDE.md", "the mini's old rules\n", at: F.past)
        try f.write("a/app/AGENTS.md", "the mini's newer agents\n", at: F.past + 5_000_000)
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        let start = try await F.local(a)
        let waiting = Waiting(1...2)
        await b.setBacklogWaits { seq in waiting.answer(seq) }
        try await Self.apply(b, start.operations, device: f.deviceA, seq: 1); waiting.release(1)
        try await b.refresh()
        #expect(f.text("b/app/AGENTS.md") == "the MacBook's old agents\n", "held while position 2 waits")
        // Break CLAUDE.md's decision: the history copy of the mini's version becomes a folder, so keeping it throws.
        let old = Self.hash("the mini's old rules\n")
        let kept = try #require(FileManager.default.enumerator(at: f.url("b"), includingPropertiesForKeys: nil)?.allObjects
            .compactMap { $0 as? URL }.first { $0.lastPathComponent == old && $0.deletingLastPathComponent().lastPathComponent == BackendCloudVersionKeeper.instructionFiles })
        try FileManager.default.removeItem(at: kept)
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: kept.appendingPathComponent("blocker"))
        waiting.release(2)
        // The look does not fail; AGENTS.md is decided (the mini's is newer), CLAUDE.md stays as it is, held.
        try await b.refresh()
        #expect(f.text("b/app/AGENTS.md") == "the mini's newer agents\n")
        #expect(f.text("b/app/CLAUDE.md") == "the MacBook's newer rules\n")
        // Mended: the next look decides it too (his file is newer, so it stays) and still does not fail.
        try FileManager.default.removeItem(at: kept)
        try await b.refresh()
        #expect(f.text("b/app/CLAUDE.md") == "the MacBook's newer rules\n")
        #expect(try await b.keptVersions(place: .project, identity: "p", relative: "CLAUDE.md").contains { $0.hash == old })
    }

    @Test func aRetainedReadFailureOnArrivalRetriesBeforeTheMirrorCanBePlaced() async throws {
        let f = try F(); defer { f.close() }
        try f.write("a/app/CLAUDE.md", "arrived rules\n", at: F.past)
        try f.folder("b/app")
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        let place = f.project("p", "b/app")
        let b = try await f.mac("b", device: f.deviceB, places: [place])
        let pack = try await F.local(a).operations
        let retained = f.url("b/cloud/boot-files/engine/retained/" + Self.hash("arrived rules\n"))
        let aside = retained.appendingPathExtension("aside")
        // fix9 D03: the backlog answer is read once per pack, before the engine keeps the bytes; the copy is moved aside
        // just before the hold reads it (this test used to rely on the second read that D03 removed).
        await b.setBacklogWaits { _ in true }
        await b.setCrashPointForTests { point in
            if point == "backlog:beforeHold" { try? FileManager.default.moveItem(at: retained, to: aside) }
        }
        let prepared = try await b.validateIncoming(pack, files: [])
        await #expect(throws: (any Error).self) {
            try await b.applyPrepared(prepared, origin: .init(deviceId: f.deviceA, sequence: .init(1)))
        }
        #expect(try await b.backlogHolds(place.sourceId, "CLAUDE.md"))
        try await b.refresh()
        #expect(!f.exists("b/app/CLAUDE.md"))

        await b.setCrashPointForTests(nil)
        try FileManager.default.moveItem(at: aside, to: retained)
        await b.setBacklogWaits { _ in true }
        try await Self.apply(b, pack, device: f.deviceA, seq: 1)
        #expect(try await b.backlogHolds(place.sourceId, "CLAUDE.md"))
        #expect(!f.exists("b/app/CLAUDE.md"))
    }

    @Test(arguments: [false, true])
    func aHeldVersionUsesVerifiedHistoryWhenTheEngineReadFails(loseHistoryTemporarily: Bool) async throws {
        let f = try F(); defer { f.close() }
        let incoming = "newer remote rules\n", old = "old local rules\n"
        try f.write("b/app/CLAUDE.md", old, at: F.past)
        try f.write("a/app/CLAUDE.md", incoming, at: F.past + 60_000)
        let place = f.project("p", "b/app")
        let b = try await f.mac("b", device: f.deviceB, places: [place])
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        try await b.refresh()
        let waiting = Waiting(1...2)
        await b.setBacklogWaits { seq in waiting.answer(seq) }
        let receipt = try await Self.apply(b, F.local(a).operations, device: f.deviceA, seq: 1)
        #expect(receipt.results.map(\.status) == [.applied])
        let hash = Self.hash(incoming)
        try FileManager.default.removeItem(at: f.url("b/cloud/boot-files/engine/retained/" + hash))
        waiting.release(1); waiting.release(2)
        if loseHistoryTemporarily {
            let saved = await b.keptInstructionVersionURL(hash: hash)
            try Data("corrupt history".utf8).write(to: saved)
            try await b.refresh()
            #expect(try await b.backlogHolds(place.sourceId, "CLAUDE.md"))
            #expect(f.text("b/app/CLAUDE.md") == old)
            try Data(incoming.utf8).write(to: saved)
        }
        try await b.refresh()
        #expect(f.text("b/app/CLAUDE.md") == incoming)
        #expect(try await !b.backlogHolds(place.sourceId, "CLAUDE.md"))
    }

    @Test func acceptUsesVerifiedHistoryForTheSelectedRunnableVersion() async throws {
        let f = try F(); defer { f.close() }
        let path = ".claude/skills/review/SKILL.md", content = "---\nname: review\nallowed-tools: Bash\n---\nReview it.\n"
        try f.write("a/app/" + path, content, at: F.past)
        try f.folder("b/app")
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        let b = try await f.mac("b", device: f.deviceB, places: [f.project("p", "b/app")])
        let waiting = Waiting(1...2)
        await b.setBacklogWaits { seq in waiting.answer(seq) }
        try await Self.apply(b, F.local(a).operations, device: f.deviceA, seq: 1)
        let hash = Self.hash(content)
        try FileManager.default.removeItem(at: f.url("b/cloud/boot-files/engine/retained/" + hash))
        waiting.release(1); waiting.release(2)
        try await b.refresh()
        let chosen = try #require(try await b.items().first { $0.hash == hash && $0.canAccept })
        #expect(try await b.accept([chosen.id]) == [chosen.id])
        #expect(f.text("b/app/" + path) == content)
    }

    @Test func aBackloggedSplitFileWaitsForAssemblyBeforeHoldingItsVersion() async throws {
        let f = try F(); defer { f.close() }
        let rules = String(repeating: "rules\n", count: CloudBrainFilesFormat.partBytes / 6 + 1)
        try f.write("a/app/CLAUDE.md", rules, at: F.past)
        try f.folder("b/app")
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        let place = f.project("p", "b/app")
        let b = try await f.mac("b", device: f.deviceB, places: [place])
        let parts = try await F.local(a).operations
        try #require(parts.count == 2)
        let waiting = Waiting(1...3)
        await b.setBacklogWaits { seq in waiting.answer(seq) }

        try await Self.apply(b, [parts[0]], device: f.deviceA, seq: 1)
        waiting.release(1)
        #expect(try await !b.backlogHolds(place.sourceId, "CLAUDE.md"))
        try await Self.apply(b, [parts[1]], device: f.deviceA, seq: 2)
        waiting.release(2)
        #expect(try await b.backlogHolds(place.sourceId, "CLAUDE.md"))
        #expect(!f.exists("b/app/CLAUDE.md"))
        waiting.release(3)
        try await b.refresh()
        #expect(f.text("b/app/CLAUDE.md") == rules)
    }

    @Test(arguments: [false, true], [false, true])
    func heldVersionsUseLiveTieBreakingAndTheClockBoundInBothPackOrders(highDeviceFirst: Bool, futureStamps: Bool) async throws {
        let f = try F(); defer { f.close() }
        let lowDevice = "aaaaaaaa-0000-0000-0000-000000000000"
        let highDevice = "ffffffff-0000-0000-0000-000000000000"
        let firstHold = F.past + 300_000
        let clock = CloudOneRuleClock(firstHold)
        let lowStamp = futureStamps ? firstHold + 300_000 : F.past + 60_000
        let highStamp = futureStamps ? firstHold + 60_000 : lowStamp
        try f.write("b/app/CLAUDE.md", "local rules\n", at: F.past)
        try f.write("low/app/CLAUDE.md", "lower device rules\n", at: lowStamp)
        try f.write("high/app/CLAUDE.md", "higher device rules\n", at: highStamp)
        let place = f.project("p", "b/app")
        let b = try BackendCloudBootFiles(deviceId: f.deviceB, stateRoot: f.url("b/cloud/boot-files"), now: { clock.now })
        try await b.setPlaces([place])
        try await b.refresh()
        let low = try await f.mac("low", device: lowDevice, places: [f.project("p", "low/app")])
        let high = try await f.mac("high", device: highDevice, places: [f.project("p", "high/app")])
        let lowPack = try await F.local(low).operations, highPack = try await F.local(high).operations
        #expect(lowPack.map(\.createdAt) == [lowStamp])
        #expect(highPack.map(\.createdAt) == [highStamp])

        let waiting = Waiting(1...3)
        await b.setBacklogWaits { seq in waiting.answer(seq) }
        try await Self.apply(b, highDeviceFirst ? highPack : lowPack, device: highDeviceFirst ? highDevice : lowDevice, seq: 1)
        waiting.release(1)
        clock.set(firstHold + 10_000)
        try await Self.apply(b, highDeviceFirst ? lowPack : highPack, device: highDeviceFirst ? lowDevice : highDevice, seq: 2)
        waiting.release(2)
        #expect(f.text("b/app/CLAUDE.md") == "local rules\n")

        // Pack 3 still waits. Only the original hold is old enough for the day limit to release it now.
        clock.set(firstHold + 86_400_001)
        try await b.refresh()
        #expect(f.text("b/app/CLAUDE.md") == "higher device rules\n")
        let versions = try await b.keptVersions(place: .project, identity: "p", relative: "CLAUDE.md")
        #expect(versions.contains { $0.hash == Self.hash("lower device rules\n") })
    }

    /// A record of a Mac on an older build that still sends the AI apps' own bin copies.
    static func binRecord(_ recordId: String, device: String) -> CloudOperation {
        let id = UUID().uuidString.lowercased()
        let payload = CloudValue(.object([.init("data", .string(Data("old bin copy\n".utf8).base64EncodedString()))]))
        return .init(v: 1, opId: id, originDevice: device, domain: CloudBootFilesFormat.domain, entityId: id, revision: id, parents: [], kind: .put,
                     source: .init(sourceId: "files/I09/project", recordId: recordId), createdAt: F.past, payload: payload,
                     payloadHash: String(repeating: "0", count: 64))
    }

    @Test func aBinRecordFromAnOlderBuildIsTakenAsLeftOutAndTheFileBesideItIsWritten() async throws {
        let f = try F(); defer { f.close() }
        try f.write("a/app/CLAUDE.md", "his rules\n", at: F.past)
        try f.folder("b/app")
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        let b = try await f.mac("b", device: f.deviceB, places: [f.project("p", "b/app")])
        let his = try await F.local(a).operations
        let bin = Self.binRecord(F.prefix(project: "p") + ".claude/skills/.trash/1796139583307-a/SKILL.md", device: f.deviceA)
        let receipt = try await Self.apply(b, his + [bin], device: f.deviceA, seq: 1)
        // Taken, not refused: nothing for the sync core to park, nothing blocked, every record answered.
        #expect(Set(receipt.results.map(\.entityId)) == Set((his + [bin]).map(\.entityId)))
        #expect(receipt.counts.blocked == 0 && !receipt.results.contains { $0.status == .blocked })
        #expect(f.text("b/app/CLAUDE.md") == "his rules\n")
        #expect(!f.exists("b/app/.claude/skills/.trash"))
        #expect(try await b.items().isEmpty)
        // The core's one-by-one path (one record alone) takes it the same way.
        let alone = try await Self.apply(b, [Self.binRecord(F.prefix(project: "p") + ".codex/plugins/cache/x/a.md", device: f.deviceA)],
                                         device: f.deviceA, seq: 2)
        #expect(alone.results.map(\.status) == [.applied] && alone.counts.blocked == 0)
        // Nothing is sent back.
        try await b.refresh()
        #expect(try await F.local(b).operations.allSatisfy { !CloudBootFilesRules.appsOwnRecord($0.source.recordId) })
    }
}

private extension BackendCloudBootFiles {
    func keptInstructionVersionURL(hash: String) -> URL {
        keeper().contentURL(kind: BackendCloudVersionKeeper.instructionFiles, sha256: hash)
    }
}
