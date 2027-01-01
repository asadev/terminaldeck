import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Lane s65 (28 Dec): the app used 65 % of a core all night with nothing of his happening. Fixtures only: made-up values,
/// fake services, scratch folders.
@Suite("s65: a round that finds nothing changed costs almost nothing")
@MainActor
struct S65QuietRoundsTests {
    // MARK: The list for the phones

    /// One record of a source, with a value of `bytes` letters.
    nonisolated static func key(_ source: String, _ n: Int, _ value: String) -> CloudSecretRecord {
        CloudSecretRecord(sourceId: source, recordId: "fixture-" + String(n), domain: CloudSecretsDomain.apiKey.rawValue,
                          payload: .init(CloudSecretsEverywhereTests.apiValue("Fixture " + source + String(n), key: value)))
    }
    private static func sealer() throws -> CloudSecretsShelfSealer {
        try .make(root: Data(repeating: 3, count: 32), sub: CloudSecretsFixtureServer.sub, epoch: 1)
    }
    private struct Rig { let round: BackendCloudShelfSealedRound; let feed: Marked; let notes: SealedNotes; let clock: SealedClock }
    private func rig(_ send: @escaping BackendCloudShelfSealedPutter.Send, pace: SealedClock? = nil) throws -> Rig {
        let sealer = try Self.sealer(), feed = Marked(), notes = SealedNotes(), clock = SealedClock()
        let putter = pace.map { pace in
            BackendCloudShelfSealedPutter(send: send, file: nil, elapsed: { pace.now }, rest: { _ in pace.now += 3_700 }, note: { _ in })
        } ?? BackendCloudShelfSealedPutter(send: send, file: nil, rest: { _ in }, note: { _ in })
        let round = BackendCloudShelfSealedRound(putter: putter, marked: { held, kinds in feed.material(held, kinds, sealer) },
                                                 note: { notes.add($0) }, clock: { clock.now })
        return Rig(round: round, feed: feed, notes: notes, clock: clock)
    }

    @Test func aRoundWithNothingChangedReadsNoSourceAndSendsNothing() async throws {
        let service = S26N4Shelf(room: 100), r = try rig({ try await service.handle($0, $1, $2) })
        r.feed.set("api", (0..<3).map { Self.key("api", $0, "a" + String($0)) }); r.feed.set("signing", [Self.key("signing", 9, "b")])
        _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: true, signal: ["1"])
        #expect(await service.named.count == 4)
        let read = r.feed.reads, sent = await service.offered
        for turn in 2..<8 {
            r.clock.now += 600_000
            _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: false, signal: [String(turn)])
        }
        #expect(r.feed.reads == read)
        #expect(await service.offered == sent)
        #expect(r.notes.lines.last?.contains("saved passwords: unchanged") == true)

        // One source moved: only that one is read, once, although its list settles for half a minute.
        r.feed.set("signing", [Self.key("signing", 9, "changed")])
        for _ in 0..<3 {
            _ = await r.round.run(throughSeq: "2", from: nil, atLaunch: false, signal: ["b"])
            r.clock.now += BackendCloudShelf.settleMs
        }
        #expect(r.feed.reads == read + 1)
        #expect(await service.offered == sent + 1)
        #expect(await service.named.count == 4)
        // Once a day everything is read and put again, as before.
        r.clock.now += BackendCloudShelf.dayMs
        _ = await r.round.run(throughSeq: "3", from: nil, atLaunch: false, signal: ["c"])
        #expect(r.feed.reads == read + 3)
    }

    /// 1 Jan 2027: the plain list for the phones is left alone when nothing moved, and the sealed one had its ten minutes from
    /// it. A changed password whose store could not be read twice must still go up with the next ten minutes.
    @Test func aStoreThatCouldNotBeReadTwiceGoesUpWithTheSealedListsOwnTenMinutes() async throws {
        let service = S26N4Shelf(room: 100), r = try rig({ try await service.handle($0, $1, $2) })
        let old = [Self.key("api", 0, "old")], new = [Self.key("api", 0, "new")]
        r.feed.set("api", old)
        _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: true, signal: ["1"])
        let sent = await service.offered
        // The shelf's own tick with nothing moved: only what the sealed round itself says is due.
        func tick() async -> Bool {
            r.clock.now += 30_000
            var due = await r.round.settling
            if !due { due = await r.round.retryDue() }
            if !due { due = await r.round.rhythmDue() }
            return due ? await r.round.run(throughSeq: "1", from: nil, atLaunch: false, signal: ["1"]) : false
        }
        r.feed.set("api", new); r.feed.fail("api", "locked")
        var tries = 0
        for _ in 0..<22 { if await tick() { tries += 1 } }
        #expect(tries == 2, "the look after ten minutes and its one retry")
        #expect(await service.offered == sent)
        r.feed.set("api", new)   // readable again; that moves nothing anywhere
        for _ in 0..<22 { _ = await tick() }
        #expect(await service.offered == sent + 1, "with the next ten minutes, not with the hour")
    }

    /// 31 Dec, SV3: the installed app put the whole list of 862 again at nearly every look, because the AIs kept writing steps
    /// into the record of releases, which no phone can read there.
    @Test func aStepWrittenIntoTheRecordOfReleasesPutsNoListAgain() async throws {
        let service = S26N4Shelf(room: 100), r = try rig({ try await service.handle($0, $1, $2) })
        r.feed.set("api", (0..<3).map { Self.key("api", $0, "a" + String($0)) })
        r.feed.set("deployment-history", [Self.key("deployment-history", 0, "step 0")])
        _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: true, signal: ["0"])
        let sent = await service.offered
        #expect(await service.named.count == 3)
        for step in 1..<4 {
            r.feed.set("deployment-history", [Self.key("deployment-history", 0, "step " + String(step))])
            for _ in 0..<2 {
                r.clock.now += 600_000
                _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: false, signal: [String(step)])
            }
        }
        #expect(await service.offered == sent)
        #expect(r.notes.lines.filter { $0.contains("saved passwords: put") }.count == 1)
        #expect(!r.notes.lines.contains { $0.contains("settling") })
        // A real password still goes up.
        r.feed.set("api", (0..<4).map { Self.key("api", $0, "a" + String($0)) })
        for _ in 0..<2 {
            r.clock.now += BackendCloudShelf.settleMs
            _ = await r.round.run(throughSeq: "2", from: nil, atLaunch: false, signal: ["new"])
        }
        #expect(await service.named.count == 4)
    }

    @Test func aLongListGoesOnFromTheSamePiecesWithoutReadingAgain() async throws {
        let service = S26N4Shelf(room: 4_000), r = try rig({ try await service.handle($0, $1, $2) }, pace: SealedClock())
        r.feed.set("api", (0..<900).map { Self.key("api", $0, "a" + String($0)) }); r.feed.set("ai-settings", [Self.key("ai-settings", 1, "s")])
        _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: true, signal: ["1"])
        let read = r.feed.reads
        // A source fails while the list is on its way: what went up is not thrown away.
        r.feed.fail("ai-settings", "could not be read")
        for _ in 0..<4 {
            r.clock.now += BackendCloudShelf.settleMs
            _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: false, signal: ["1"])
        }
        #expect(await service.named.count == 901)
        #expect(await service.offered == 901)
        #expect(r.feed.reads == read)
    }

    @Test func aSourceThatCannotBeReadKeepsItsEntriesAndTheOthersAreNotReadForIt() async throws {
        let service = S26N4Shelf(room: 100), r = try rig({ try await service.handle($0, $1, $2) })
        r.feed.set("api", [Self.key("api", 1, "a")]); r.feed.set("ai-settings", [Self.key("ai-settings", 1, "s")])
        _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: true, signal: ["1"])
        let read = r.feed.reads, sent = await service.offered
        r.feed.fail("ai-settings", "could not be read")
        r.clock.now += 600_000
        _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: false, signal: ["2"])
        #expect(r.notes.lines.last?.contains("last entries carried for") == true)
        #expect(r.notes.lines.last?.contains("saved passwords: unchanged") == true)
        r.feed.set("ai-settings", [Self.key("ai-settings", 1, "s")])                          // it reads again, and holds the same
        r.clock.now += 600_000
        _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: false, signal: ["3"])
        #expect(r.feed.reads == read + 1)
        #expect(await service.offered == sent)
        #expect(await service.named.count == 2)
    }

    /// 31 Dec (idle load, his Mac mini): the Cloud gave no answer for the list, and for hours it was asked again at every look
    /// of 30 s, 60 s each time. The waits get longer up to the normal rhythm; the list goes up when the Cloud answers.
    @Test func aCloudThatGivesNoAnswerIsAskedLessAndLessOften() async throws {
        let service = S26N4Shelf(room: 100), silent = SealedClock(); silent.now = 0
        let asked = SealedClock(); asked.now = 0
        let r = try rig({ method, path, body in
            asked.now += 1
            if silent.now == 1 { throw URLError(.timedOut) }
            return try await service.handle(method, path, body)
        })
        r.feed.set("api", [Self.key("api", 1, "a")])
        _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: true, signal: ["1"])
        #expect(await service.named.count == 1)
        r.feed.set("api", [Self.key("api", 1, "changed")]); silent.now = 1
        var before = asked.now, tries: [Int64] = []
        let started = r.clock.now
        for _ in 0..<120 {   // one hour of looks, one every 30 s, as the app does
            r.clock.now += 30_000
            let due = await r.round.retryDue(), settling = await r.round.settling
            guard due || settling || tries.isEmpty else { continue }
            _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: false, signal: ["1"])
            if asked.now > before { tries.append((r.clock.now - started) / 1000); before = asked.now }
        }
        #expect(tries.count >= 6 && tries.count <= 12, "\(tries)")
        let read = r.feed.reads
        silent.now = 0
        r.clock.now += 600_000
        #expect(await r.round.retryDue())
        _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: false, signal: ["1"])
        #expect(await r.round.settling == false)
        #expect(r.notes.lines.last?.contains("saved passwords: put 1") == true)
        #expect(r.feed.reads <= read + 1)
    }

    /// The clock was set back a day while the list waited for an answer: it is tried again at the next look, not in a day.
    @Test func aClockSetBackDoesNotHoldTheList() async throws {
        let service = S26N4Shelf(room: 100), silent = SealedClock(); silent.now = 0
        let r = try rig({ method, path, body in
            if silent.now == 1 { throw URLError(.timedOut) }
            return try await service.handle(method, path, body)
        })
        r.feed.set("api", [Self.key("api", 1, "a")])
        _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: true, signal: ["1"])
        r.feed.set("api", [Self.key("api", 1, "changed")]); silent.now = 1
        for _ in 0..<3 { r.clock.now += 40_000; _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: false, signal: ["2"]) }
        #expect(r.notes.lines.last?.contains("saved passwords: refused, tried again shortly") == true, "\(r.notes.lines)")
        #expect(await r.round.settling == false, "it waits for the Cloud")
        silent.now = 0
        r.clock.now -= BackendCloudShelf.dayMs
        #expect(await r.round.settling)
        _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: false, signal: ["2"])
        #expect(r.notes.lines.last?.contains("saved passwords: put 1") == true)
    }

    /// The service's own sum (the service `decoded`, `commit`) over the pieces as they are stored there.
    @Test func aListNeverNamesMoreThanTheServiceTakes() throws {
        let big = String(repeating: "x", count: 200_000)
        var records = (0..<70).map { Self.key("signing", $0, big + String($0)) }
        records += (100..<140).map { Self.key("api", $0, "small " + String($0)) }
        let items = try #require(BackendCloudShelfSealed.items(records, projectNames: [:])[.savedPasswords])
        let made = try BackendCloudShelfSealed.pieces(.savedPasswords, items: items, sealer: Self.sealer(),
                                                      putId: UUID().uuidString.lowercased(), madeAt: 1, madeBy: "Studio Mac")
        #expect(made.leftOff > 0 && made.count + made.leftOff == 110)
        #expect(made.bySource["api"]?.passwords.count == 40)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let weight = try (made.values + made.index).reduce(0) { try $0 + encoder.encode($1).count * 3 / 4 }
        #expect(weight <= BackendCloudShelfSealed.largestList)
        #expect(weight > BackendCloudShelfSealed.largestList - 800_000, "the room is used")
        // The same list again leaves off the same ones.
        let again = try BackendCloudShelfSealed.pieces(.savedPasswords, items: items, sealer: Self.sealer(),
                                                       putId: UUID().uuidString.lowercased(), madeAt: 2, madeBy: "Studio Mac")
        #expect(again.fingerprint == made.fingerprint)
    }

    @Test func aListTheServiceHasNoRoomForWaitsLongerEachTimeAndNothingIsReadMeanwhile() async throws {
        let service = S26N4Shelf(room: 100)
        let r = try rig({ method, path, body in
            if path == "/shelf/sealed/index", (try NativeRPCValue.parseJSON(body))["kind"].string == "savedPasswords" {
                return (413, Data(#"{"error":{"code":"shelf_full"}}"#.utf8))
            }
            return try await service.handle(method, path, body)
        })
        r.feed.set("api", [Self.key("api", 1, "a")])
        _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: true, signal: ["1"])
        #expect(r.notes.lines.last?.contains("refused, tried again in 10 minutes (status 413 shelf_full)") == true)
        // Ten hours of looks every half minute: a handful of tries, not twelve hundred.
        for turn in 0..<1_200 {
            r.clock.now += 30_000
            _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: false, signal: [String(turn)])
        }
        #expect(r.feed.reads <= 7)
        #expect(await service.offered == 1)
        // He keeps the list off his phones and allows it again: it is tried at once, not after the rest.
        let read = r.feed.reads
        r.feed.keepOff(true)
        _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: false, signal: ["off"])
        r.feed.keepOff(false)
        _ = await r.round.run(throughSeq: "1", from: nil, atLaunch: false, signal: ["on"])
        #expect(r.feed.reads == read + 1)
    }

    /// The path rule reads only the path, so what travelled at the last look is not asked again; the answer is the same.
    @Test func aSecondWalkFindsExactlyWhatTheFirstOneFound() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("td-s65-" + UUID().uuidString.lowercased())
        defer { try? FileManager.default.removeItem(at: root) }
        let key = CloudProjectFoldersRules.key(projectId: "project-deck")
        for path in ["a.md", "notes/b c.md", "notes/caf\u{E9}.md", "node_modules/x/y.js", ".claude/z.md", "deep/er/file.txt", "deep/.DS_Store"] {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(path.utf8).write(to: file)
        }
        let roots = CloudFolderRoots(many: [key: root])
        let first = CloudFolderWalk.run(roots, kind: .projectFolders)
        let second = CloudFolderWalk.run(roots, kind: .projectFolders, travelling: first.files)
        #expect(first.files[key + "/a.md"] != nil && first.files[key + "/deep/er/file.txt"] != nil)
        #expect(second.files == first.files && second.excludedPaths == first.excludedPaths && second.skipped == first.skipped)
        #expect(second.reliable == first.reliable && second.bytes == first.bytes)
    }

    @Test func anExpensiveLookAtTheProjectsComesLessOftenButNeverLaterThanFiveMinutes() {
        #expect(BackendCloudFolder.manyRootsGap(queueFull: false, took: 40) == 60_000)
        #expect(BackendCloudFolder.manyRootsGap(queueFull: false, took: 10_000) == 120_000)
        #expect(BackendCloudFolder.manyRootsGap(queueFull: false, took: 90_000) == 300_000)
        #expect(BackendCloudFolder.manyRootsGap(queueFull: true, took: 40) == 300_000)
    }

    /// "Seen at" decides who removed a file: it is right for a file that goes, without writing every file at every look.
    @Test func aLookWritesOnlyTheFilesThatWentAwayWithTheTimeTheyWereLastSeen() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f)
        let a = try await t.owner("a", device: f.deviceA)
        for n in 0..<20 { try Self.write(t.project("a"), "notes/n\(n).md") }
        try await a.look()
        #expect(await a.presenceRowsWritten == 20)
        f.clock.advance(60_000); try await a.look()
        let last = f.clock.ms
        #expect(await a.presenceRowsWritten == 20)
        try FileManager.default.removeItem(at: t.project("a").appendingPathComponent("notes/n3.md"))
        f.clock.advance(60_000); try await a.look()
        #expect(await a.presenceRowsWritten == 21)
        #expect(try await a.seenAtForFixture(t.key + "/notes/n3.md") == last)
        // Changed in place: the new time at once, although the file is not still yet.
        try Data("changed by an AI".utf8).write(to: t.project("a").appendingPathComponent("notes/n4.md"))
        f.clock.advance(60_000); try await a.look()
        #expect(await a.presenceRowsWritten == 22)
        #expect(try await a.seenAtForFixture(t.key + "/notes/n4.md") == f.clock.ms)
        f.clock.advance(600_000); try await a.look()
        #expect(await a.presenceRowsWritten == 22 + 19)                               // everything, every ten minutes
    }
    private static func write(_ root: URL, _ path: String) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(path.utf8).write(to: file)
    }

    // MARK: Private AI work

    @Test func aWorkFileThatWentAwayWhileItWasReadLeavesTheOthersInCloud() async throws {
        let disk = try AppCloud2PortableHomesTests.Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        for place in disk.places("A") { try FileManager.default.createDirectory(at: place.root, withIntermediateDirectories: true) }
        try disk.write("A/home/.claude/plans/stays.md", Data("stays".utf8))
        let here = disk.url("A/home/.claude/plans/stays.md").path, gone = disk.url("A/home/.claude/plans/gone.md").path
        func store(_ source: String) -> BackendCloudLooseKeyFiles {
            BackendCloudLooseKeyFiles(stateRoot: disk.url("A/state-" + source), paths: { try disk.paths("A") }, roots: { [] },
                sourceId: source, inventoryRow: "I09", domain: .app, explicitFiles: { [gone, here] }, requireWriter: {})
        }
        let work = store("instruction-secrets")
        await work.use(keys: disk.keys(61))
        #expect(try await work.capture().count == 2)                                 // the file and its one part
        // Key files keep their rule: a passing failure stops the capture, and it is tried again.
        let files = store(BackendCloudLooseKeyFiles.looseSourceId)
        await files.use(keys: disk.keys(61))
        await #expect(throws: (any Error).self) { try await files.capture() }
    }

    // MARK: A session's controls

    @Test func theSameScreenReadTwiceGivesTheSameLines() {
        let screen = "\u{1b}[1mone\u{1b}[0m\r\n\n  two  \n"
        #expect(BackendCompositionDeckToolsAgentControls.lines(screen) == ["one", "two"])
        #expect(BackendCompositionDeckToolsAgentControls.lines(screen) == ["one", "two"])
        for n in 0..<6 { #expect(BackendCompositionDeckToolsAgentControls.lines("screen \(n)") == ["screen \(n)"]) }
        #expect(BackendCompositionDeckToolsAgentControls.lines(screen) == ["one", "two"])
    }
}

extension BackendCloudFolder {
    func seenAtForFixture(_ path: String) throws -> Int64? {
        try state().first("SELECT at FROM folder_presence WHERE path=?", [.text(path)])?.int(0)
    }
}

/// The saved-passwords owner as `shelfMaterial` answers: a source whose mark is the given one comes back unread.
final class Marked: @unchecked Sendable {
    private let lock = NSLock()
    private var sources: [String: [CloudSecretRecord]] = [:], marks: [String: Int] = [:], failed: [String: String] = [:], read = 0, off = false
    var reads: Int { lock.withLock { read } }
    func set(_ source: String, _ records: [CloudSecretRecord]) {
        lock.withLock {
            failed[source] = nil
            if sources[source] != records { sources[source] = records; marks[source, default: 0] += 1 }
        }
    }
    func keepOff(_ on: Bool) { lock.withLock { off = on } }
    func fail(_ source: String, _ why: String) { lock.withLock { failed[source] = why } }
    func material(_ held: [String: String], _ kinds: Set<CloudSecretsShelfSeal.Kind>, _ sealer: CloudSecretsShelfSealer) -> BackendCloudSecretsGraph.ShelfMaterial {
        lock.withLock {
            if off { return .init(sealed: .keptOff) }
            var records: [CloudSecretRecord] = [], now: [String: String] = [:], same: Set<String> = [], lost: [String: String] = [:]
            for (source, list) in sources where kinds.contains(BackendCloudShelfSealed.kind(ofSource: source)) {
                if let why = failed[source] { lost[source] = why; continue }
                let mark = String(marks[source] ?? 0)
                now[source] = mark
                if held[source] == mark { same.insert(source); continue }
                read += 1; records += list
            }
            return .init(sealed: .ready(sealer: sealer, records: records, projectNames: [:], failed: lost), marks: now, unchanged: same)
        }
    }
}
