import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 15 Dec (MacBook, 0.23.6.12 disk reports; SYNC-WRITES.md part 15): every arriving AI-file record wrote two rows, each in its own
/// disk-synced commit (17-20% of 2.1 GB). A pack's rows now go in one transaction.
@Suite("Cloud AI files: one commit per pack for its versions and senders")
struct CloudBootFilesOneCommitTests {
    typealias F = CloudBootFilesFixture
    final class Seen: @unchecked Sendable {
        private let lock = NSLock(); private var all: [String] = []
        func add(_ sql: String) { lock.withLock { all.append(sql) } }
        var statements: [String] { lock.withLock { all } }
    }

    @Test func aPackWritesItsVersionsAndSendersInOneTransaction() async throws {
        let f = try F(); defer { f.close() }
        for n in 0..<40 { try f.write("a/app/.claude/skills/s\(n)/SKILL.md", "skill \(n)\n") }
        try f.write("a/app/CLAUDE.md", "rules\n")
        try f.folder("b/app")
        let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/app")])
        let b = try await f.mac("b", device: f.deviceB, places: [f.project("p", "b/app")])
        let pack = try await F.local(a).operations
        #expect(pack.count >= 41)
        let seen = Seen()
        try await b.watchOwnCommitsForTests { seen.add($0) }
        try await CloudBootFilesBacklogTests.apply(b, pack, device: f.deviceA, seq: 1)
        let alone = seen.statements.filter { $0.contains("boot_versions") || $0.contains("boot_origin") }
        #expect(alone.isEmpty, "\(alone.count) rows were each their own commit")
        // The same rows as before: every version and its sender.
        #expect(try await b.countForTests("boot_versions") == pack.count)
        #expect(try await b.countForTests("boot_origin") == pack.count)
        #expect(f.text("b/app/.claude/skills/s7/SKILL.md") == "skill 7\n")
    }
}

extension BackendCloudBootFiles {
    func watchOwnCommitsForTests(_ seen: @escaping @Sendable (String) -> Void) throws { try state().onOwnCommitForTests = seen }
    func countForTests(_ table: String) throws -> Int { Int(try state().first("SELECT COUNT(*) FROM " + table)?.int(0) ?? -1) }
}
