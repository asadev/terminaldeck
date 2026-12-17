import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 14 Dec (Asad: "i go with your recommendation yes, for ai instruction files"): AI instruction files go NEWEST WINS.
/// A file of this Mac that is newer than the account's version becomes the account's version and reaches his other
/// Macs, even as a first saved copy; an older one never wins, whatever history it has; the older version is kept 30
/// days. Rule J stays for every other kind. Fixture-only folders under the agreed scratch root; no network.
@Suite("Cloud AI instruction files: the newest file wins on every Mac, first copy or not; an older one never does")
struct CloudBootFilesNewestWinsTests {
    typealias F = CloudBootFilesFixture
    typealias Rules = CloudBootFilesRules
    static let a = "aaaaaaaa-0000-0000-0000-000000000000", b = "bbbbbbbb-0000-0000-0000-000000000000"
    static func hash(_ text: String) -> String { BackendCloudBrainMemoryHash.bytes(Data(text.utf8)) }

    // MARK: The rule

    @Test func theLaterTimeWinsWhetherOrNotEitherSideHasHistory() {
        let now = F.past + 86_400_000
        // A newer first copy beats an older version with history, on either side.
        #expect(Rules.newestInstructionFile(local: .init(at: F.past + 5_000, device: Self.b, firstCopy: true),
                                            arrived: .init(at: F.past + 1_000, device: Self.a), now: now) == .local)
        #expect(Rules.newestInstructionFile(local: .init(at: F.past + 1_000, device: Self.a),
                                            arrived: .init(at: F.past + 5_000, device: Self.b, firstCopy: true), now: now) == .arrived)
        // An older first copy never wins, and history never makes an older version win either.
        #expect(Rules.newestInstructionFile(local: .init(at: F.past + 1_000, device: Self.b, firstCopy: true),
                                            arrived: .init(at: F.past + 5_000, device: Self.a), now: now) == .arrived)
        #expect(Rules.newestInstructionFile(local: .init(at: F.past + 5_000, device: Self.b, firstCopy: true),
                                            arrived: .init(at: F.past + 1_000, device: Self.a, firstCopy: false), now: now) == .local)
        // A tie: the same device order on both Macs, as before.
        #expect(Rules.newestInstructionFile(local: .init(at: F.past, device: Self.a, firstCopy: true),
                                            arrived: .init(at: F.past, device: Self.b), now: now) == .arrived)
    }

    @Test func ruleJStaysForEveryOtherKind() {
        let now = F.past + 86_400_000
        #expect(Rules.newest(local: .init(at: F.past + 5_000, device: Self.b, firstCopy: true),
                             arrived: .init(at: F.past + 1_000, device: Self.a), now: now) == .arrived)
    }

    // MARK: Two Macs: the Mac mini holds an older version with history, the MacBook a newer first copy

    /// Mac A (the mini) recorded CLAUDE.md long ago and edited it at `theirEditAt` (a version with history). Mac B (the
    /// MacBook) holds its own file of `macBookAt`, recorded as a first copy (no fresh start needed).
    private func twoMacs(theirEditAt: Int64, macBookAt: Int64) async throws
        -> (F, BackendCloudBootFiles, BackendCloudBootFiles, [CloudOperation], [CloudOperation]) {
        let f = try F()
        try f.write("a/app/CLAUDE.md", "v1\n", at: F.past)
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        let start = try await F.local(a)
        try f.write("a/app/CLAUDE.md", "the mini's rules\n", at: theirEditAt)
        try await a.refresh()
        let edit = try await F.local(a, after: start.cursor)
        try f.write("b/app/CLAUDE.md", "the MacBook's rules\n", at: macBookAt)
        let b = try await f.mac("b", device: f.deviceB, places: [f.project("p", "b/app")])
        try await b.refresh()
        let fromB = try await F.local(b)
        return (f, a, b, start.operations + edit.operations, fromB.operations)
    }

    @Test func aNewerFileOfTheMacBookReachesTheOtherMacOverItsOlderVersionWithHistory() async throws {
        let (f, a, _, _, fromB) = try await twoMacs(theirEditAt: F.past + 1_000, macBookAt: F.past + 5_000_000)
        defer { f.close() }
        #expect(!fromB.isEmpty)
        try await F.apply(a, fromB, device: f.deviceB)
        #expect(f.text("a/app/CLAUDE.md") == "the MacBook's rules\n")
        // The mini's own version is kept 30 days there, and one line says what changed.
        let kept = try await a.keptVersions(place: .project, identity: "p", relative: "CLAUDE.md")
        #expect(kept.contains { $0.hash == Self.hash("the mini's rules\n") })
        let changes = try await a.changedFromOtherDevices()
        #expect(changes.contains { $0.how == "newer" && $0.originDevice == f.deviceB })
    }

    @Test func onTheMacBookItsNewerFileStaysWhenTheOlderVersionArrives() async throws {
        let (f, _, b, fromA, _) = try await twoMacs(theirEditAt: F.past + 1_000, macBookAt: F.past + 5_000_000)
        defer { f.close() }
        for operation in fromA { try await F.apply(b, [operation], device: f.deviceA) }
        try await b.refresh()
        #expect(f.text("b/app/CLAUDE.md") == "the MacBook's rules\n")
        let changes = try await b.changedFromOtherDevices()
        #expect(!changes.contains { $0.how == "newer" || $0.how == "updated" })
    }

    @Test func anOlderFileOfTheMacBookNeverReplacesTheNewerVersionAnywhere() async throws {
        let (f, a, b, fromA, fromB) = try await twoMacs(theirEditAt: F.past + 9_000_000, macBookAt: F.past + 5_000_000)
        defer { f.close() }
        // On the mini: the MacBook's older first copy is kept beside, never written.
        try await F.apply(a, fromB, device: f.deviceB)
        #expect(f.text("a/app/CLAUDE.md") == "the mini's rules\n")
        // On the MacBook: the mini's newer version is used, the MacBook's own kept 30 days.
        for operation in fromA { try await F.apply(b, [operation], device: f.deviceA) }
        try await b.refresh()
        #expect(f.text("b/app/CLAUDE.md") == "the mini's rules\n")
        let kept = try await b.keptVersions(place: .project, identity: "p", relative: "CLAUDE.md")
        #expect(kept.contains { $0.hash == Self.hash("the MacBook's rules\n") })
    }
}
