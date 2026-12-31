import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

private extension BackendCloudBrainFilesDatabase {
    func seedRewriteGuard() throws -> (file: Int64, free: Int64) {
        try exec("CREATE TABLE rewrite_guard_fixture(bytes BLOB)")
        for _ in 0..<8 { try exec("INSERT INTO rewrite_guard_fixture VALUES (zeroblob(400000))") }
        try exec("DELETE FROM rewrite_guard_fixture WHERE rowid<=6")
        return try space()
    }
}
private extension BackendCloudBrainFiles {
    func seedRewriteGuard() throws -> (file: Int64, free: Int64) { try database().seedRewriteGuard() }
    func rewriteGuardSpace() throws -> (file: Int64, free: Int64) { try database().space() }
}

/// Every database is inside a new disposable fixture, never an installed account's state.
@Suite("Cloud: maintenance rewrites fit into really free space", .serialized)
struct CloudDiskRewriteGuardTests {
    private typealias Rule = BackendCloudGiveBackRule
    private func admitted(file: Int64, empty: Int64, clearable: Int64?, reallyFree: Int64?) -> Bool {
        let needed = file + 2 * (file - empty) + CloudSyncStaging().minimumFreeBytes
        guard let clearable, clearable >= needed else { return false }
        return Rule.rewriteFits(file: file, free: empty, reallyFreeDisk: reallyFree)
    }
    @Test func hisMacStillAdmitsARollbackRewriteThatFits() {
        #expect(admitted(file: 5_759_156_224, empty: 2_879_578_112,
            clearable: 20_650_000_000, reallyFree: 16_000_000_000))
    }
    @Test func eightGBReallyFreeRefusesEvenWhenTheOldGuardAdmits() {
        let oldNeed: Int64 = 9_000_000_000 + 2 * 1_200_000_000 + CloudSyncStaging().minimumFreeBytes
        #expect(oldNeed <= 17_000_000_000)
        #expect(!admitted(file: 9_000_000_000, empty: 7_800_000_000,
            clearable: 17_000_000_000, reallyFree: 8_000_000_000))
    }
    @Test func plentyOfSpaceStillAdmits() {
        #expect(admitted(file: 9_000_000_000, empty: 7_800_000_000,
            clearable: 100_000_000_000, reallyFree: 100_000_000_000))
    }
    @Test func boundaryUsesTheExistingTemporaryNeedWithoutTheReserve() {
        let need: Int64 = 11_400_000_000
        #expect(need >= 9_000_000_000 + 1_200_000_000)
        #expect(!admitted(file: 9_000_000_000, empty: 7_800_000_000,
            clearable: 17_000_000_000, reallyFree: need - 1))
        #expect(admitted(file: 9_000_000_000, empty: 7_800_000_000,
            clearable: 17_000_000_000, reallyFree: need))
    }
    @Test func unknownReallyFreeSpaceRefuses() {
        #expect(!admitted(file: 9_000_000_000, empty: 7_800_000_000,
            clearable: 100_000_000_000, reallyFree: nil))
    }
    @Test func theOriginalCapacityCheckAndReserveStillApply() {
        let need: Int64 = 11_400_000_000 + CloudSyncStaging().minimumFreeBytes
        for clearable in [nil, need - 1] as [Int64?] {
            #expect(!admitted(file: 9_000_000_000, empty: 7_800_000_000,
                clearable: clearable, reallyFree: 100_000_000_000))
        }
        #expect(admitted(file: 9_000_000_000, empty: 7_800_000_000,
            clearable: need, reallyFree: 100_000_000_000))
    }
    @Test func eachRollbackDatabaseRefusesBelowTheNeedAndRewritesAtIt() throws {
        let f = try CloudBrainFilesFixture(); defer { f.close() }
        for path in ["project-folders/engine/state.db", "project-folders/folder.db", "boot-files/engine/state.db"] {
            let url = f.url(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let db = try BackendCloudBrainFilesDatabase(path: url.path)
            defer { db.close() }
            let before = try db.seedRewriteGuard()
            #expect(try db.first("PRAGMA journal_mode")?.text(0) == "delete")
            #expect(before.free >= 100_000 && before.free * 4 >= before.file)
            let need = before.file + 2 * (before.file - before.free)
            let oldNeed = need + CloudSyncStaging().minimumFreeBytes
            for reallyFree in [nil, need - 1] as [Int64?] {
                #expect(try db.giveBackEmptyPages(freeDisk: oldNeed, reallyFreeDisk: reallyFree, smallest: 100_000) == 0)
                #expect(try db.space().file == before.file)
            }
            #expect(try db.giveBackEmptyPages(freeDisk: oldNeed - 1, reallyFreeDisk: need, smallest: 100_000) == 0)
            #expect(try db.giveBackEmptyPages(freeDisk: oldNeed, reallyFreeDisk: need, smallest: 100_000) > 0)
            #expect(try db.first("SELECT count(*) FROM rewrite_guard_fixture")?.int(0) == 2)
        }
    }

    private final class Reading: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        func read(_ url: URL) -> Int64? { lock.withLock { urls.append(url) }; return nil }
        var seen: [URL] { lock.withLock { urls } }
    }
    @Test func projectAndInstructionEnginesReadTheirOwnDatabaseVolume() async throws {
        let f = try CloudBrainFilesFixture(); defer { f.close() }
        let project = try BackendCloudFolder(deviceId: f.deviceA, folder: f.url("home/project"),
            stateRoot: f.url("project-folders"), kind: .projectFolders, everyMacUnderstands: { true })
        let boot = try BackendCloudBootFiles(deviceId: f.deviceB, stateRoot: f.url("boot-files"))
        let projectEngine = try await project.core(), bootEngine = try await boot.core()
        for (engine, path) in [(projectEngine, "project-folders/engine/state.db"), (bootEngine, "boot-files/engine/state.db")] {
            let before = try await engine.seedRewriteGuard(), reading = Reading()
            #expect(try await engine.compactState(freeDisk: 100_000_000_000, smallest: 100_000,
                reallyFreeDisk: { reading.read($0) }) == 0)
            #expect(reading.seen == [f.url(path)])
            #expect(try await engine.rewriteGuardSpace().file == before.file)
            let need = before.file + 2 * (before.file - before.free)
            #expect(try await engine.compactState(freeDisk: 100_000_000_000, smallest: 100_000,
                reallyFreeDisk: { _ in need }) > 0)
        }
    }
}
