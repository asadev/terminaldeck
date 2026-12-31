import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 15 Dec 2026 (MacBook, 0.23.6.10; notes/review-20261212/final2/SYNC-WRITES.md): the app wrote 4.3 GiB in half an hour while
/// it sent 10 MB. Two writers of the memory owner made most of it: a count that sorted every piece in a temporary file, and
/// one synced commit for every file that was only looked at.
@Suite("Cloud memory writes: one commit a look, a count without a sort", .serialized)
struct CloudMemoryWritesTests {
    /// SQLite adds one to this number in the file's head with every commit that changed something (rollback journal).
    private static func commits(_ f: CloudBrainMemoryFixture) throws -> Int {
        let file = try FileHandle(forReadingFrom: f.stateRoot.appendingPathComponent("memory-cloud.db"))
        defer { try? file.close() }
        let head = try file.read(upToCount: 28) ?? Data()
        return head.suffix(4).reduce(0) { $0 << 8 | Int($1) }
    }
    private static func later() async throws { try await Task.sleep(nanoseconds: 5_000_000) }

    @Test func lookingAtUnchangedFilesIsOneCommitAndEveryFileIsSeen() async throws {
        let f = try CloudBrainMemoryFixture(); try await f.seed(); try await f.activate("I01")
        let notes = (0..<40).map { "hoot/notes/many-\($0).md" }
        for path in notes { try f.write(path, "# " + path + "\n") }
        for _ in 0..<2 { try await f.store.cloudCaptureChangedFiles(paths: ["hoot"]) }
        var seen: [String: Int64] = [:]
        for path in notes { seen[path] = try await f.store.writesSeen(path) }
        #expect(seen.count == notes.count)
        try await Self.later()
        let before = try Self.commits(f)
        try await f.store.cloudCaptureChangedFiles(paths: ["hoot"])
        let spent = try Self.commits(f) - before
        #expect((1...2).contains(spent), "\(spent) commits for 40 files nobody changed")
        for path in notes {
            let now = try await f.store.writesSeen(path)
            #expect((now ?? 0) > (seen[path] ?? Int64.max), "\(path)")
        }
        let waiting = await f.store.cloudSeenWaiting.count
        #expect(waiting == 0)
        await f.close()
    }

    @Test func aChangedFileAmongUnchangedOnesIsCapturedAsBefore() async throws {
        let f = try CloudBrainMemoryFixture(); try await f.seed(); try await f.activate("I01")
        for name in ["a", "b", "c"] { try f.write("hoot/notes/one-\(name).md", "# \(name)\n") }
        try await f.store.cloudCaptureChangedFiles(paths: ["hoot"])
        let first = try await f.store.writesJournaled("hoot/notes/one-b.md"), other = try await f.store.writesJournaled("hoot/notes/one-c.md")
        try f.write("hoot/notes/one-b.md", "# b, with another sentence\n")
        try await f.store.cloudCaptureChangedFiles(paths: ["hoot"])
        #expect(try await f.store.writesJournaled("hoot/notes/one-b.md") == first + 1)
        #expect(try await f.store.writesJournaled("hoot/notes/one-c.md") == other)
        await f.close()
    }

    /// A file that stops the look: what was seen before it is written, what comes after it was not looked at.
    @Test func aLookThatStopsStillWritesWhatItSaw() async throws {
        let f = try CloudBrainMemoryFixture(); try await f.seed(); try await f.activate("I01")
        let a = "hoot/notes/stop-a.md", gone = "hoot/notes/not-there.md", b = "hoot/notes/stop-b.md"
        for path in [a, b] { try f.write(path, "# " + path + "\n") }
        try await f.store.cloudCaptureChangedFiles(paths: ["hoot"])
        let seenA = try await f.store.writesSeen(a), seenB = try await f.store.writesSeen(b)
        #expect(seenA != nil && seenB != nil)
        try await Self.later()
        var stopped = false
        do { try await f.store.cloudLookAtFiles([a, gone, b], force: false) } catch { stopped = true }
        #expect(stopped)
        let nowA = try await f.store.writesSeen(a), nowB = try await f.store.writesSeen(b), running = await f.store.cloudLooksRunning
        #expect((nowA ?? 0) > (seenA ?? Int64.max))
        #expect(nowB == seenB)
        #expect(running == 0)
        // The reconcile's saved list may name a file that is gone by now: it is passed over.
        try await f.store.cloudLookAtFiles([a, gone, b], force: false, onlyPresent: true)
        let passed = try await f.store.writesSeen(b)
        #expect((passed ?? 0) > (seenB ?? Int64.max))
        await f.close()
    }

    /// The delete rule: a file that is back is no longer "gone", and an old recorded move away from it no longer applies.
    @Test func aFileThatIsBackLosesItsGoneMarkAndItsOldMove() async throws {
        let f = try CloudBrainMemoryFixture(); try await f.seed(); try await f.activate("I01")
        let path = "hoot/notes/back.md"
        try f.write(path, "# Back\n")
        try await f.store.cloudCaptureChangedFiles(paths: ["hoot"])
        try await f.store.writesSet("deleteRule:gone:" + path, "1000")
        try await f.store.writesSet(DeckMemoryStore.moveRecordPrefix + path, "hoot/notes/elsewhere.md")
        try await f.store.cloudLookAtFiles([path], force: false)
        #expect(try await f.store.writesValue("deleteRule:gone:" + path) == nil)
        #expect(try await f.store.cloudRecordedMove(from: path) == nil)
        await f.close()
    }

    /// The same answer as the old count for every shape of version, and no sort: that sort was the temporary file.
    @Test func unfinishedVersionsAreCountedWithoutASort() async throws {
        let f = try CloudBrainMemoryFixture(); try await f.seed(); try await f.activate("I01")
        let old = "SELECT COUNT(*) FROM (SELECT store_id,resource_key,revision FROM cloud_memory_parts GROUP BY store_id,resource_key,revision HAVING COUNT(DISTINCT part)<MAX(total))"
        let start = try await f.store.writesCount(old)
        // (pieces here, the number each says there are)
        let shapes: [(parts: [Int64], totals: [Int64], unfinished: Bool)] = [
            ([0], [1], false), ([0, 1], [2, 2], false), ([1, 0, 2], [3, 3, 3], false),
            ([0], [2], true), ([0, 0], [2, 2], true), ([0, 2], [3, 3], true), ([0, 1], [1, 2], false), ([1, 1], [1, 3], true)
        ]
        for (n, shape) in shapes.enumerated() {
            for (part, total) in zip(shape.parts, shape.totals) { try await f.store.writesPart("file/shape-\(n).md", part: part, total: total) }
        }
        let now = try await f.store.writesCount(DeckMemoryStore.cloudUnfinishedVersionsQuery)
        #expect(now == start + Int64(shapes.filter(\.unfinished).count))
        #expect(try await f.store.writesCount(old) == now)
        let plan = try await f.store.writesPlan(DeckMemoryStore.cloudUnfinishedVersionsQuery)
        #expect(plan.contains { $0.contains("cloud_memory_parts_many") }, "\(plan)")
        #expect(!plan.contains { $0.contains("TEMP B-TREE") }, "\(plan)")
        // Idle load (31 Dec): the rows without a place are found by their own small index, not by reading every version.
        let unplaced = try await f.store.writesPlan("SELECT COUNT(*) FROM cloud_memory_versions v WHERE resource_key LIKE 'row/%' AND projection IS NULL AND resource_key NOT LIKE 'row/board/%'")
        #expect(unplaced.contains { $0.contains("cloud_memory_versions_unplaced") }, "\(unplaced)")
        let ready = try await f.store.cloudMemoryReadiness().verified
        #expect(!ready)
        await f.close()
    }
}

private extension DeckMemoryStore {
    func writesValue(_ key: String) throws -> String? { try db.first("SELECT value FROM cloud_memory_control WHERE key=?", [.text(key)])?.string(0) }
    func writesSet(_ key: String, _ value: String) throws { try db.run("INSERT OR REPLACE INTO cloud_memory_control(key,value) VALUES (?,?)", [.text(key), .text(value)]) }
    func writesSeen(_ path: String) throws -> Int64? { try writesValue("deleteRule:seen:" + path).flatMap(Int64.init) }
    func writesJournaled(_ path: String) throws -> Int64 {
        try db.first("SELECT COUNT(*) FROM cloud_memory_journal WHERE resource_key=?", [.text("file/" + path)])?.int(0) ?? 0
    }
    func writesCount(_ sql: String) throws -> Int64 { try db.first(sql)?.int(0) ?? -1 }
    func writesPlan(_ sql: String) throws -> [String] { try db.rows("EXPLAIN QUERY PLAN " + sql).map { $0.text(3) } }
    func writesPart(_ key: String, part: Int64, total: Int64) throws {
        try db.run("INSERT INTO cloud_memory_parts(op_id,op_hash,operation,entity_id,parents,store_id,inventory,resource_key,revision,content_hash,part,total,bytes,body) VALUES (?,'h',?,'e',?,'store','I01',?,'r','c',?,?,1,?)",
                   [.text(UUID().uuidString), .blob(Data([1])), .blob(Data([1])), .text(key), .int(part), .int(total), .blob(Data([1]))])
    }
}
