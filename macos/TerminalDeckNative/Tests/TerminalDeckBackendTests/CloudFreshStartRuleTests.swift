import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// A freshly initialized store keeps newer local instruction files. The swap guard counts both
/// next-version updates and writes accepted because their timestamps are newer.
@Suite("Cloud fresh start: an older version from another Mac never replaces his file; the swap guard counts every write")
struct CloudFreshStartRuleTests {
    typealias F = CloudBootFilesFixture
    typealias Rules = CloudBootFilesRules
    static let a = "aaaaaaaa-0000-0000-0000-000000000000", b = "bbbbbbbb-0000-0000-0000-000000000000"
    static func hash(_ text: String) -> String { BackendCloudBrainMemoryHash.bytes(Data(text.utf8)) }

    // MARK: 2a. The rule

    @Test func afterAFreshStartNeitherSideCountsAsAFirstCopy() {
        // On a Mac that started fresh: no version is a first copy, this Mac's or another Mac's (review M1).
        #expect(Rules.firstCopy(parentless: true, startedFresh: true) == false)
        // A Mac that never started fresh: rule J as before.
        #expect(Rules.firstCopy(parentless: true, startedFresh: false) == true)
        // A version with history is never a first copy.
        #expect(Rules.firstCopy(parentless: false, startedFresh: true) == false)
        #expect(Rules.firstCopy(parentless: false, startedFresh: false) == false)
    }

    @Test func afterAFreshStartTheLaterTimeDecidesEitherWay() {
        let now = F.past + 86_400_000
        let fresh = Rules.firstCopy(parentless: true, startedFresh: true)
        // His 12 Dec file (later) against the mini's 20 Nov version with history (earlier): his stays.
        #expect(Rules.newest(local: .init(at: F.past + 5_000_000, device: Self.b, firstCopy: fresh),
                             arrived: .init(at: F.past + 1_000, device: Self.a), now: now) == .local)
        // A really newer version from the other Mac still wins: the one rule is unchanged.
        #expect(Rules.newest(local: .init(at: F.past + 5_000_000, device: Self.b, firstCopy: fresh),
                             arrived: .init(at: F.past + 9_000_000, device: Self.a), now: now) == .arrived)
        // M1: another Mac's NEWER first copy wins over his older file; his history does not hold it back.
        #expect(Rules.newest(local: .init(at: F.past + 1_000, device: Self.b, firstCopy: fresh),
                             arrived: .init(at: F.past + 9_000_000, device: Self.a, firstCopy: fresh), now: now) == .arrived)
        // Without a fresh start, rule J: the first copy loses whatever its time (unchanged).
        #expect(Rules.newest(local: .init(at: F.past + 5_000_000, device: Self.b, firstCopy: true),
                             arrived: .init(at: F.past + 1_000, device: Self.a), now: now) == .arrived)
    }

    @Test func aSetAsideStateIsKnownByTheFolderBesideIt() throws {
        let f = try F(); defer { f.close() }
        let state = try f.folder("m/cloud/boot-files")
        #expect(BackendCloudStateAside.wasSetAside(state) == false)
        // Another kind's set-aside folder, or a look-alike name, does not count.
        try f.folder("m/cloud/project-folders.damaged-20261214-010019")
        try f.folder("m/cloud/boot-files-old")
        #expect(BackendCloudStateAside.wasSetAside(state) == false)
        try f.folder("m/cloud/boot-files.damaged-20261214-003521")
        #expect(BackendCloudStateAside.wasSetAside(state) == true)
        #expect(BackendCloudStateAside.wasSetAside(f.url("m/cloud/project-folders")) == true)
    }

    // MARK: 2a. Instruction files, two Macs (the MacBook's case)

    /// The Mac mini recorded CLAUDE.md long ago and edited it (a version with history). The MacBook's newer file is
    /// recorded again without history (its state set aside, or not), then the mini's old records are handed to it.
    private func handOldRecords(setAside: Bool, theirEditAt: Int64) async throws -> (F, BackendCloudBootFiles) {
        let f = try F()
        try f.write("a/app/CLAUDE.md", "v1\n", at: F.past)
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        let start = try await F.local(a)
        try f.write("a/app/CLAUDE.md", "the mini's rules\n", at: theirEditAt)
        try await a.refresh()
        let edit = try await F.local(a, after: start.cursor)
        #expect(edit.operations.count == 1)
        if setAside { try f.folder("b/cloud/boot-files.damaged-20261214-003521") }
        try f.write("b/app/CLAUDE.md", "his 12 Dec rules\n", at: F.past + 5_000_000)
        let b = try await f.mac("b", device: f.deviceB, places: [f.project("p", "b/app")])
        try await b.refresh()
        try await F.apply(b, start.operations, device: f.deviceA)
        try await F.apply(b, edit.operations, device: f.deviceA)
        try await b.refresh()
        return (f, b)
    }

    @Test func afterAFreshStartAnOlderVersionWithHistoryNeverReplacesHisFile() async throws {
        let (f, b) = try await handOldRecords(setAside: true, theirEditAt: F.past + 1_000)
        defer { f.close() }
        #expect(f.text("b/app/CLAUDE.md") == "his 12 Dec rules\n")
        let changes = try await b.changedFromOtherDevices()
        #expect(!changes.contains { $0.how == "newer" || $0.how == "updated" })
    }

    @Test func afterAFreshStartANewerVersionFromTheOtherMacStillWins() async throws {
        let (f, b) = try await handOldRecords(setAside: true, theirEditAt: F.past + 9_000_000)
        defer { f.close() }
        #expect(f.text("b/app/CLAUDE.md") == "the mini's rules\n")
        // His file is kept 30 days and one line says so.
        let kept = try await b.keptVersions(place: .project, identity: "p", relative: "CLAUDE.md")
        #expect(kept.contains { $0.hash == Self.hash("his 12 Dec rules\n") })
    }

    // Without a fresh start AI instruction files go newest wins too (Asad, 14 Dec): CloudBootFilesNewestWinsTests.

    // MARK: 2a. Project folders (the same rule; its gate opens when the mini comes back)

    @Test func theProjectFoldersOwnerKnowsItStartedFresh() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let folder = f.folder("a"), state = f.base.appendingPathComponent("a/state/project-folders", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let plain = try BackendCloudFolder(deviceId: f.deviceA, folder: folder, stateRoot: state,
                                           everyMacUnderstands: { true }, freeDisk: { 500_000_000_000 }, now: { f.clock.ms })
        #expect(await plain.startedFreshHere() == false)
        // The damaged state of 0.23.6.7 stays beside the fresh one: an owner made after it (the next app run) knows.
        try FileManager.default.createDirectory(at: f.base.appendingPathComponent("a/state/project-folders.damaged-20261214-010019"),
                                                withIntermediateDirectories: true)
        let fresh = try BackendCloudFolder(deviceId: f.deviceA, folder: folder, stateRoot: state,
                                           everyMacUnderstands: { true }, freeDisk: { 500_000_000_000 }, now: { f.clock.ms })
        #expect(await fresh.startedFreshHere() == true)
    }

    /// Review M1: on a Mac whose project-folder state was set aside, another Mac's NEWER first copy wins over his older
    /// file (his kept as a version), and another Mac's OLDER first copy never replaces his newer one.
    @Test func afterAFreshStartTheNewerFileWinsInProjectFoldersWhicheverMacHasIt() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        try FileManager.default.createDirectory(at: f.base.appendingPathComponent("b/data/cloud-folder.damaged-20261214-010019"),
                                                withIntermediateDirectories: true)
        let a = try await f.mac("a", device: f.deviceA), b = try await f.mac("b", device: f.deviceB)
        #expect(await b.startedFreshHere() == true)
        let t = f.clock.ms
        try f.write("b", "notes.txt", "older on B", modified: t - 60_000)
        try f.write("a", "notes.txt", "newer first copy on A", modified: t - 30_000)
        try f.write("b", "plan.md", "newer on B", modified: t - 30_000)
        try f.write("a", "plan.md", "older first copy on A", modified: t - 60_000)
        try await f.settle(a); try await f.settle(b)
        var fromA: String?
        try await f.send(a, device: f.deviceA, to: b, cursor: &fromA)
        try await f.settle(b)
        #expect(f.text("b", "notes.txt") == "newer first copy on A")
        let kept = try await b.versions(path: "notes.txt")
        #expect(!kept.isEmpty)
        #expect(f.text("b", "plan.md") == "newer on B")
    }

    // MARK: 2b. The swap-loop guard counts "updated" writes too

    private func twoMacsAtV1() async throws -> (F, BackendCloudBootFiles, BackendCloudBootFiles, String?) {
        let f = try F()
        try f.write("a/app/CLAUDE.md", "v1\n", at: F.past)
        try f.folder("b/app")
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        let b = try await f.mac("b", device: f.deviceB, places: [f.project("p", "b/app")])
        let start = try await F.local(a)
        try await F.apply(b, start.operations, device: f.deviceA)
        #expect(f.text("b/app/CLAUDE.md") == "v1\n")
        return (f, a, b, start.cursor)
    }
    private static let sourceId = BackendCloudBootFiles.sourceId(kind: .project, identity: "p")

    @Test func aNextVersionBringingBackBytesReplacedWithinTheHourIsHeldAfterTwoWrites() async throws {
        let (f, a, b, cursor) = try await twoMacsAtV1()
        defer { f.close() }
        // The writes so far: v2 replaced v1, then v1 replaced v2, both "updated", within the hour.
        try await b.applied(Self.sourceId, "CLAUDE.md", hash: Self.hash("v2\n"), origin: f.deviceA, how: "updated", replaced: Self.hash("v1\n"))
        try await b.applied(Self.sourceId, "CLAUDE.md", hash: Self.hash("v1\n"), origin: f.deviceA, how: "updated", replaced: Self.hash("v2\n"))
        try f.write("a/app/CLAUDE.md", "v2\n", at: F.past + 10_000)
        try await a.refresh()
        try await F.apply(b, try await F.local(a, after: cursor).operations, device: f.deviceA)
        #expect(f.text("b/app/CLAUDE.md") == "v1\n")
        let lines = try await b.items()
        #expect(lines.count == 1 && (lines.first?.kind == .keptVersion || lines.first?.kind == .otherVersion))
        #expect(lines.first?.hash == Self.hash("v2\n"))
    }

    @Test func threeRealEditsFromTheOtherMacWithinTheHourStillArrive() async throws {
        let (f, a, b, cursor) = try await twoMacsAtV1()
        defer { f.close() }
        // Two earlier edits within the hour, neither brought back: not a swap.
        let one = String(repeating: "1", count: 64), two = String(repeating: "2", count: 64), three = String(repeating: "3", count: 64)
        try await b.applied(Self.sourceId, "CLAUDE.md", hash: two, origin: f.deviceA, how: "updated", replaced: one)
        try await b.applied(Self.sourceId, "CLAUDE.md", hash: three, origin: f.deviceA, how: "updated", replaced: two)
        try f.write("a/app/CLAUDE.md", "v2\n", at: F.past + 10_000)
        try await a.refresh()
        try await F.apply(b, try await F.local(a, after: cursor).operations, device: f.deviceA)
        #expect(f.text("b/app/CLAUDE.md") == "v2\n")
        let lines = try await b.items()
        #expect(lines.isEmpty)
    }

    @Test func aClashAfterTwoUpdatedWritesWithinTheHourIsHeldBack() async throws {
        let (f, a, b, cursor) = try await twoMacsAtV1()
        defer { f.close() }
        let startB = try await F.local(b)
        for _ in 0..<2 {
            try await b.applied(Self.sourceId, "CLAUDE.md", hash: String(repeating: "0", count: 64), origin: f.deviceA, how: "updated", replaced: nil)
        }
        try f.write("b/app/CLAUDE.md", "mine\n", at: F.past + 10_000)
        try await b.refresh()
        _ = try await F.local(b, after: startB.cursor)
        try f.write("a/app/CLAUDE.md", "theirs, newer\n", at: F.past + 20_000)
        try await a.refresh()
        try await F.apply(b, try await F.local(a, after: cursor).operations, device: f.deviceA)
        #expect(f.text("b/app/CLAUDE.md") == "mine\n")
        let lines = try await b.items()
        #expect(lines.count == 1 && lines.first?.kind == .otherVersion)
    }
}
