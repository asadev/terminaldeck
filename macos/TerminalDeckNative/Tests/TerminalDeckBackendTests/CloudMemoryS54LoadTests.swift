import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// s54 (26 Dec 2026, his Mac mini, 64 % of a core): every save of a memory file walked the whole ancestry of each of its
/// versions (673 for one file) to ask whether the newest is a removal. These tests count the walks.
@Suite("Cloud memory: a save does not walk a file's whole history")
struct CloudMemoryS54LoadTests {
    private static let note = "hoot/notes/a.md"
    private func changes(_ f: CloudBrainMemoryFixture) async throws -> [CloudOperation] {
        let adapter = try f.adapter("I01")
        var cursor: String?, seen = Set<String>(), result: [CloudOperation] = []
        while let next = try await adapter.localChange(after: cursor) {
            if seen.insert(next.operation.opId).inserted { result.append(next.operation) }
            cursor = next.cursor
        }
        return result
    }
    private func edit(_ f: CloudBrainMemoryFixture, _ words: String) async throws {
        try f.write(Self.note, "---\nid: n-fixture-a\ndate: 1970-01-01T00:16:40Z\nseat: hoot\ntype: note\n---\n# Note\n" + words + "\n")
        try await f.store.cloudCaptureChangedFiles(paths: [Self.note])
    }

    @Test func savesOfAFileWithManyVersionsWalkNothingAndARemovalIsStillFound() async throws {
        let a = try CloudBrainMemoryFixture(), b = try CloudBrainMemoryFixture()
        try await a.seed()
        try await b.store.start()
        for row in ["I01", "I05", "I06"] {
            try await b.activate(row)
            _ = try await b.apply(try await a.snapshot(row).operations, row: row)
        }
        await a.store.cloudSetDevice(a.deviceId); await b.store.cloudSetDevice(b.deviceId)
        try await a.store.oneRuleFixtureCaptureAll(); try await b.store.oneRuleFixtureCaptureAll()
        for n in 1...6 { try await edit(a, "Edit \(n).") }
        _ = try await b.apply(try await changes(a), row: "I01")
        let held = try await b.store.s54VersionHashes(Self.note)
        #expect(held.count >= 6, "every version of the file is held")

        let before = await b.store.cloudHeadWalks
        for n in 1...5 { try await edit(b, "Later edit \(n).") }
        #expect(await b.store.cloudHeadWalks == before, "no save walked the history")
        #expect(try await b.store.s54KnownHashes(Self.note).isSuperset(of: held), "every version is still remembered for this place")
        #expect(try await b.store.s54Removal(Self.note) == nil)

        // Once a version of the file is a removal, the whole question is asked, with the answer it always had.
        for hash in held {
            try await b.store.cloudNoteRemoval(hash: hash, path: Self.note, at: 1, movedTo: nil)
            let answer = try await b.store.s54Removal(Self.note), long = try await b.store.s54RemovalTheLongWay(Self.note)
            #expect(answer == long)
        }
        #expect(await b.store.cloudHeadWalks > before)
        await a.close(); await b.close()
    }
}

extension DeckMemoryStore {
    func s54VersionHashes(_ path: String) throws -> Set<String> {
        Set(try db.rows("SELECT content_hash FROM cloud_memory_versions WHERE resource_key=?", [.text("file/" + path)]).map { $0.text(0) })
    }
    func s54KnownHashes(_ path: String) throws -> Set<String> {
        Set(try db.rows("SELECT hash FROM \(try cloudMemoryKnownHashesTable()) WHERE path=?", [.text(path)]).map { $0.text(0) })
    }
    func s54Removal(_ path: String) throws -> String? { try cloudNewestMemoryRemoval(path)?.version }
    func s54RemovalTheLongWay(_ path: String) throws -> String? {
        guard let head = try cloudNewestMemoryHead(path), try cloudIsRemoval(hash: head.hash) else { return nil }
        return head.version
    }
}
