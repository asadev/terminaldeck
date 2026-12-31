import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 31 Dec (sweep row 33): a record of memory never lies on this Mac a second time as a file.
@Suite("Cloud memory: no second copy of a record on the disk")
struct CloudMemoryRecordCopiesTests {
    private func incoming(_ f: CloudBrainMemoryFixture) -> Set<String> {
        let folder = f.stateRoot.appendingPathComponent("incoming").path
        guard let walk = FileManager.default.enumerator(atPath: folder) else { return [] }
        return Set(walk.compactMap { $0 as? String }.filter { $0.split(separator: "/").count == 2 })
    }
    @Test func onlyFilesArriveAsFiles() async throws {
        let a = try CloudBrainMemoryFixture(), b = try CloudBrainMemoryFixture()
        try await a.seed(); try await b.activate("I01")
        for row in CloudBrainMemoryFormat.inventoryRows { _ = try await b.apply(try await a.snapshot(row).operations, row: row) }
        let versions = try await b.store.recordCopiesFixtureVersions()
        // A copy kept while a record waited goes in the round after it is decided.
        try await b.store.recordCopiesFixtureClear()
        try await b.store.recordCopiesFixtureClear()
        let there = incoming(b), allowed = versions.files.union(try await b.store.recordCopiesFixtureUndecided())
        #expect(!there.isEmpty)
        #expect(there.isSubset(of: allowed), "\(there.subtracting(allowed).count) records were written as files")
        #expect(!versions.records.isEmpty)
        // The records themselves arrived whole.
        let texts = try await a.store.cloudFixtureDiaryTexts()
        #expect(try await b.store.cloudFixtureDiaryTexts() == texts)
        await a.close(); await b.close()
    }
    @Test func theCopiesOfEarlierBuildsGoOnceAndNothingNeededGoes() async throws {
        let a = try CloudBrainMemoryFixture(), b = try CloudBrainMemoryFixture()
        try await a.seed(); try await b.activate("I01")
        for row in CloudBrainMemoryFormat.inventoryRows { _ = try await b.apply(try await a.snapshot(row).operations, row: row) }
        let before = incoming(b).intersection(try await b.store.recordCopiesFixtureVersions().files)
        // What an earlier build left: one file per record, and one nobody knows.
        let unknown = try await b.store.recordCopiesFixturePlant()
        #expect(incoming(b).count > before.count + 1)
        try await b.store.recordCopiesFixtureClear()
        #expect(incoming(b) == before.union([unknown]).union(try await b.store.recordCopiesFixtureUndecided()))
        // Finished once: a later file is not looked at again.
        #expect(try await b.store.recordCopiesFixtureDone())
        // A version kept in the database still gives its own bytes, checked.
        #expect(try await b.store.recordCopiesFixtureBodiesReadable())
        await a.close(); await b.close()
    }
    /// 0.23.8 reads the copy of a record that still waits inside an arrival; without it nothing arrives there any more.
    @Test func aRecordThatStillWaitsKeepsItsCopyUntilItIsDecided() async throws {
        let a = try CloudBrainMemoryFixture(), b = try CloudBrainMemoryFixture()
        try await a.seed(); try await b.activate("I01")
        for row in CloudBrainMemoryFormat.inventoryRows { _ = try await b.apply(try await a.snapshot(row).operations, row: row) }
        _ = try await b.store.recordCopiesFixturePlant()
        let waiting = try await b.store.recordCopiesFixtureWait()
        #expect(waiting.count == 2)
        try await b.store.recordCopiesFixtureClear()
        #expect(incoming(b).isSuperset(of: waiting), "the clearing took the copy of a record that waits")
        // The daily round leaves them too, until both are decided.
        try await b.store.recordCopiesFixtureClear()
        #expect(incoming(b).isSuperset(of: waiting))
        try await b.store.recordCopiesFixtureDecide()
        try await b.store.recordCopiesFixtureClear()
        #expect(incoming(b).isDisjoint(with: waiting))
        await a.close(); await b.close()
    }
    @Test func anIndexEntryThatArrivesBeforeItsFileGetsItsCopy() async throws {
        let a = try CloudBrainMemoryFixture(), b = try CloudBrainMemoryFixture()
        try await a.seed(); try await b.activate("I01")
        _ = try await b.apply(try await a.snapshot("I05").operations, row: "I05")
        let waiting = try await b.store.recordCopiesFixtureUndecided()
        #expect(!waiting.isEmpty)
        #expect(incoming(b).isSuperset(of: waiting))
        await a.close(); await b.close()
    }
    /// Memory's own step only starts the clearing: it runs beside it, in portions with a rest, and still ends.
    @Test func memorysOwnStepNeverWaitsForTheClearing() async throws {
        let a = try CloudBrainMemoryFixture(), b = try CloudBrainMemoryFixture()
        try await a.seed(); try await b.activate("I01")
        for row in CloudBrainMemoryFormat.inventoryRows { _ = try await b.apply(try await a.snapshot(row).operations, row: row) }
        let before = incoming(b).intersection(try await b.store.recordCopiesFixtureVersions().files)
        let unknown = try await b.store.recordCopiesFixturePlant()
        let step = try await b.store.recordCopiesFixtureStep()
        #expect(step.started, "nothing started the clearing")
        #expect(step.removed == 0, "the step itself cleared \(step.removed) files")
        for _ in 0..<200 {
            if try await b.store.recordCopiesFixtureDone() { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(try await b.store.recordCopiesFixtureDone())
        let there = incoming(b), versions = try await b.store.recordCopiesFixtureVersions(), waiting = try await b.store.recordCopiesFixtureUndecided()
        #expect(there.isSuperset(of: before.union([unknown])))
        #expect(there.intersection(versions.records).isSubset(of: versions.files.union(waiting)))
        #expect(await b.store.recordCopiesFixtureAtRest(), "a finished clearing leaves a task behind")
        await a.close(); await b.close()
    }
    /// The time is looked at after every record: a portion whose time is over does one record, not a page of them.
    @Test func aPortionEndsWithItsTimeAndRestsFromItsEnd() async throws {
        let a = try CloudBrainMemoryFixture(), b = try CloudBrainMemoryFixture()
        try await a.seed(); try await b.activate("I01")
        for row in CloudBrainMemoryFormat.inventoryRows { _ = try await b.apply(try await a.snapshot(row).operations, row: row) }
        _ = try await b.store.recordCopiesFixturePlant()
        var left = incoming(b).count, portions = 0
        while try await b.store.cloudClearRecordCopies(until: 0) {
            let now = incoming(b).count
            #expect(left - now <= 1, "one portion took \(left - now) files")
            left = now; portions += 1
        }
        #expect(portions > 3)
        // A real portion rests afterwards; one that is asked again before that does nothing and says how long is left.
        _ = try await b.store.recordCopiesFixturePlant()
        await b.store.recordCopiesFixtureIdle()
        let first = await b.store.cloudRecordCopiesTurn(), there = incoming(b).count
        let second = try #require(await b.store.cloudRecordCopiesTurn())
        #expect(second > 0 && second <= DeckMemoryRecordCopies.rest(after: 60))
        #expect(first == nil || first! >= second)
        #expect(incoming(b).count == there)
        // About 3 % of one core, however slow the disk is.
        for work in [0.001, 0.02, 0.2, 2, 20] { #expect(work / (work + DeckMemoryRecordCopies.rest(after: work)) < 0.034) }
        #expect(DeckMemoryRecordCopies.hold <= 0.02)
        await a.close(); await b.close()
    }
    /// A stop in the middle: the next start goes on where it was, clears nothing twice and still keeps what waits.
    @Test func aStartInTheMiddleGoesOnWhereItWas() async throws {
        let a = try CloudBrainMemoryFixture(), b = try CloudBrainMemoryFixture()
        try await a.seed(); try await b.activate("I01")
        for row in CloudBrainMemoryFormat.inventoryRows { _ = try await b.apply(try await a.snapshot(row).operations, row: row) }
        let files = incoming(b).intersection(try await b.store.recordCopiesFixtureVersions().files)
        let unknown = try await b.store.recordCopiesFixturePlant(saveEvery: 1)
        let waiting = try await b.store.recordCopiesFixtureWait(), all = incoming(b)
        #expect(waiting.count == 2)
        let half = try await b.store.recordCopiesFixtureHalf()
        #expect(half.removed > 0 && half.place > 0)
        #expect(all.count - incoming(b).count == half.removed)
        #expect(try await !b.store.recordCopiesFixtureDone())
        // The app starts again: nothing of the first run is remembered but the saved place.
        await b.store.recordCopiesFixtureRestart()
        #expect(try await b.store.cloudClearRecordCopies(until: 0))
        #expect(await b.store.recordCopiesFixtureCursor() > half.place, "it began again from the first record")
        let rest = try await b.store.recordCopiesFixtureFinish()
        #expect(all.count - incoming(b).count == half.removed + rest)
        #expect(incoming(b) == files.union([unknown]).union(try await b.store.recordCopiesFixtureUndecided()))
        #expect(incoming(b).isSuperset(of: waiting))
        #expect(try await b.store.recordCopiesFixtureDone())
        // A start after the end only looks at what waited, and that goes once it is decided.
        await b.store.recordCopiesFixtureRestart()
        try await b.store.recordCopiesFixtureDecide()
        try await b.store.recordCopiesFixtureClear()
        #expect(incoming(b).isDisjoint(with: waiting))
        #expect(incoming(b).isSuperset(of: files.union([unknown])))
        await a.close(); await b.close()
    }
    /// 0.23.8.1 saved no place. Half done by it, the walk begins at the first record, finds those files gone and clears only
    /// the rest.
    @Test func whatTheInstalledVersionLeftHalfDoneIsFinished() async throws {
        let a = try CloudBrainMemoryFixture(), b = try CloudBrainMemoryFixture()
        try await a.seed(); try await b.activate("I01")
        for row in CloudBrainMemoryFormat.inventoryRows { _ = try await b.apply(try await a.snapshot(row).operations, row: row) }
        let versions = try await b.store.recordCopiesFixtureVersions()
        let files = incoming(b).intersection(versions.files)
        let unknown = try await b.store.recordCopiesFixturePlant()
        let end = files.union([unknown]).union(try await b.store.recordCopiesFixtureUndecided())
        let due = incoming(b).subtracting(end).sorted(), gone = due.prefix(due.count / 2)
        #expect(due.count > 3)
        for name in gone { try FileManager.default.removeItem(at: b.stateRoot.appendingPathComponent("incoming/" + name)) }
        #expect(try await b.store.recordCopiesFixtureFinish() == due.count - gone.count)
        #expect(incoming(b) == end)
        #expect(try await b.store.recordCopiesFixtureDone())
        await a.close(); await b.close()
    }
    /// A file that cannot be removed stays and is counted; the ones behind it still go, and it is tried again next round.
    @Test func oneFileThatCannotBeRemovedHoldsUpNoOther() async throws {
        let a = try CloudBrainMemoryFixture(), b = try CloudBrainMemoryFixture()
        try await a.seed(); try await b.activate("I01")
        for row in CloudBrainMemoryFormat.inventoryRows { _ = try await b.apply(try await a.snapshot(row).operations, row: row) }
        let versions = try await b.store.recordCopiesFixtureVersions(), keep = incoming(b).intersection(versions.files)
        _ = try await b.store.recordCopiesFixturePlant()
        let undecided = try await b.store.recordCopiesFixtureUndecided(), planted = incoming(b)
        let due = try await b.store.recordCopiesFixtureInOrder().filter { planted.contains($0) && !keep.contains($0) && !undecided.contains($0) }
        try #require(due.count >= 5)
        let five = Array(due.prefix(5)), third = b.stateRoot.appendingPathComponent("incoming/" + five[2])
        for name in due.dropFirst(5) { try FileManager.default.removeItem(at: b.stateRoot.appendingPathComponent("incoming/" + name)) }
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: third.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: third.path) }
        let line = try await b.store.recordCopiesFixtureLine()
        #expect(incoming(b).intersection(five) == [five[2]])
        #expect(line.contains(" 4 second copies of records removed"), "\(line)")
        #expect(line.contains("; 1 could not be removed"), "\(line)")
        #expect(!line.contains(five[2]))
        #expect(try await b.store.recordCopiesFixtureDone())
        // The round is over: nothing asks again until the next start or day, and then only for this one.
        #expect(try await !b.store.cloudClearRecordCopies(until: .infinity))
        await b.store.recordCopiesFixtureRestart()
        try await b.store.recordCopiesFixtureClear()
        #expect(incoming(b).contains(five[2]))
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: third.path)
        await b.store.recordCopiesFixtureRestart()
        try await b.store.recordCopiesFixtureClear()
        #expect(!incoming(b).contains(five[2]))
        await a.close(); await b.close()
    }
    /// The waiting list is asked first and each version by its whole key; no walk of all versions (31 Dec: 0.12 s a record).
    @Test func whetherARecordWaitsIsAskedFromTheShortList() async throws {
        let b = try CloudBrainMemoryFixture(); try await b.capture()
        let plan = try await b.store.recordCopiesFixturePlan()
        #expect(plan.count == 2, "\(plan)")
        #expect(plan.first?.hasPrefix("SEARCH w ") == true, "\(plan)")
        #expect(plan.last?.hasPrefix("SEARCH v ") == true && plan.last?.contains("revision=?") == true, "\(plan)")
        await b.close()
    }
    /// Every mix of store, record, bytes and place, with an empty, a short and a full waiting list: the answer is the one of
    /// the rule, worked out here without SQL, and the one of the question as 0.23.8.1 asked it.
    @Test func whetherARecordWaitsKeepsItsAnswer() async throws {
        let b = try CloudBrainMemoryFixture(); try await b.capture()
        let r = try await b.store.recordCopiesFixtureAnswers()
        #expect(r.asked == 360 && r.yes > 50 && r.yes < 310, "the cases are not mixed: \(r.yes) of \(r.asked)")
        #expect(r.wrong.isEmpty, "\(r.wrong.prefix(5))")
        await b.close()
    }
}

private extension DeckMemoryStore {
    func recordCopiesFixtureVersions() throws -> (files: Set<String>, records: Set<String>) {
        var files: Set<String> = [], records: Set<String> = []
        for r in try db.rows("SELECT store_id,content_hash,resource_key FROM cloud_memory_versions") {
            if r.text(2).hasPrefix("file/") { files.insert(r.text(0) + "/" + r.text(1)) } else { records.insert(r.text(0) + "/" + r.text(1)) }
        }
        return (files, records)
    }
    func recordCopiesFixturePlant(saveEvery: Int64 = 1_024) throws -> String {
        try db.run("DELETE FROM cloud_memory_control WHERE key IN (?,?)", [.text(DeckMemoryRecordCopies.doneKey), .text(DeckMemoryRecordCopies.placeKey)])
        cloudRecordCopies = DeckMemoryRecordCopies()
        cloudRecordCopies.root = cloudStateRoot
        cloudRecordCopies.saveEvery = saveEvery
        let folder = try cloudIncomingFolder()
        var store = ""
        for r in try db.rows("SELECT store_id,content_hash,body FROM cloud_memory_versions WHERE resource_key NOT LIKE 'file/%'") {
            guard let body = r.data(2), !body.isEmpty else { continue }
            store = r.text(0)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(store), withIntermediateDirectories: true)
            try body.write(to: folder.appendingPathComponent(store + "/" + r.text(1)))
        }
        let unknown = store + "/" + String(repeating: "a", count: 64)
        try Data("nobody knows this".utf8).write(to: folder.appendingPathComponent(unknown))
        return unknown
    }
    func recordCopiesFixtureClear() throws {
        // The round that is due, whole, then the next day's.
        for _ in 0..<2 { cloudRecordCopies.nextAt = .distantPast; while try cloudClearRecordCopies(until: .infinity) { continue } }
    }
    /// Memory's own maintenance until it has nothing to do, in one call: what it cleared itself, and whether it started it.
    func recordCopiesFixtureStep() throws -> (removed: Int, started: Bool) {
        try db.run("DELETE FROM cloud_memory_control WHERE key IN ('rowsReconcile','filesDirty','tailFirst')")
        var steps = 0
        while try cloudMaintenanceStep(limit: 1000) > 0, steps < 60 { steps += 1 }
        return (cloudRecordCopies.removed, cloudRecordCopiesTask != nil)
    }
    /// One record a portion until some are cleared and one that waits was passed; then what a stop leaves behind.
    func recordCopiesFixtureHalf() throws -> (removed: Int, place: Int64) {
        while cloudRecordCopies.removed < 2 || cloudRecordCopies.waiting < 1, try cloudClearRecordCopies(until: 0) { continue }
        let place = try db.first("SELECT value FROM cloud_memory_control WHERE key=?", [.text(DeckMemoryRecordCopies.placeKey)])?.string(0).flatMap { Int64($0) } ?? 0
        return (cloudRecordCopies.removed, place)
    }
    /// The records' copies in the order the clearing walks them, each once.
    func recordCopiesFixtureInOrder() throws -> [String] {
        var seen: Set<String> = []
        return try db.rows("SELECT store_id,content_hash FROM cloud_memory_versions WHERE resource_key NOT LIKE 'file/%' ORDER BY rowid")
            .map { $0.text(0) + "/" + $0.text(1) }.filter { seen.insert($0).inserted }
    }
    /// The clearing to its end, a record a portion; its line as it stood after the last record.
    func recordCopiesFixtureLine() throws -> String {
        var line = ""
        while try cloudClearRecordCopies(until: 0) { line = cloudRecordCopies.clearedLine }
        return line
    }
    func recordCopiesFixtureCursor() -> Int64 { cloudRecordCopies.cursor }
    func recordCopiesFixtureRestart() { cloudRecordCopies = DeckMemoryRecordCopies() }
    /// The round to its end; how many files this run cleared.
    func recordCopiesFixtureFinish() throws -> Int {
        var removed = cloudRecordCopies.removed
        while try cloudClearRecordCopies(until: 0) { removed = max(removed, cloudRecordCopies.removed) }
        return removed
    }
    func recordCopiesFixtureAtRest() -> Bool { cloudRecordCopiesTask == nil }
    func recordCopiesFixtureIdle() {
        try? db.run("DELETE FROM cloud_memory_control WHERE key IN ('rowsReconcile','filesDirty','tailFirst')")
        cloudRecordCopies.otherWork = false; cloudRecordCopies.restUntil = 0
    }
    /// The copies (`store/fingerprint`) of the records that are not decided yet.
    func recordCopiesFixtureUndecided() throws -> Set<String> {
        var found: Set<String> = []
        for r in try db.rows("SELECT store_id,content_hash,resource_key FROM cloud_memory_versions WHERE resource_key LIKE 'row/%'")
        where try cloudRecordUndecided(storeId: r.text(0), key: r.text(2), hash: r.text(1)) { found.insert(r.text(0) + "/" + r.text(1)) }
        return found
    }
    /// One decided record waits for a merge again, and one index entry for its file.
    func recordCopiesFixtureWait() throws -> Set<String> {
        let rows = try db.rows("SELECT store_id,resource_key,revision,content_hash FROM cloud_memory_versions WHERE resource_key LIKE 'row/%' AND length(projection)>0 AND projection<>'history' ORDER BY rowid LIMIT 2")
        guard rows.count == 2, let p = try cloudStoredPart(storeId: rows[0].text(0), key: rows[0].text(1), version: rows[0].text(2)) else { return [] }
        try cloudMarkPendingMerge(p)
        try db.run("UPDATE cloud_memory_versions SET projection='history' WHERE store_id=? AND resource_key=? AND revision=?", [.text(rows[1].text(0)), .text(rows[1].text(1)), .text(rows[1].text(2))])
        return Set(rows.map { $0.text(0) + "/" + $0.text(3) })
    }
    func recordCopiesFixtureDecide() throws {
        try db.run("DELETE FROM \(try cloudPendingMergeTable())")
        try db.run("UPDATE cloud_memory_versions SET projection='' WHERE projection='history'")
    }
    func recordCopiesFixturePlan() throws -> [String] {
        try db.rows("EXPLAIN QUERY PLAN " + Self.cloudWaitingMergeQuery(try cloudPendingMergeTable()), [.text("a"), .text("b")]).map { $0.text(3) }
    }
    func recordCopiesFixtureAnswers() throws -> (asked: Int, yes: Int, wrong: [String]) {
        struct Version { let store, key, revision, hash: String; let projection: String? }
        let stores = ["store-a", "store-b"], keys = ["row/diary/1", "row/diary/2", "row/files/3"], hashes = ["h0", "h1", "h2", "h3", "h4"]
        let places: [String?] = [nil, "", "history", "notes/x.md", "", "9", ""]
        var versions: [Version] = []
        for (s, store) in stores.enumerated() { for (k, key) in keys.enumerated() { for n in 0..<4 {
            versions.append(.init(store: store, key: key, revision: "r\(n)", hash: hashes[(s + 2 * k + 3 * n) % 4], projection: places[(5 * s + 3 * k + n) % places.count]))
        } } }
        for v in versions {
            try db.run("INSERT INTO cloud_memory_versions(store_id,resource_key,revision,content_hash,inventory,body,projection,projected_hash,parents) VALUES (?,?,?,?,'I02',?,?,NULL,?)",
                       [.text(v.store), .text(v.key), .text(v.revision), .text(v.hash), .blob(Data("x".utf8)), .optional(v.projection), .blob(Data("[]".utf8))])
        }
        let table = try cloudPendingMergeTable()
        let before = "SELECT 1 FROM \(table) w JOIN cloud_memory_versions v ON v.store_id=w.store_id AND v.resource_key=w.resource_key AND v.revision=w.revision WHERE w.store_id=? AND v.content_hash=? LIMIT 1"
        var asked = 0, yes = 0, wrong: [String] = []
        // No one waits; one; every third; everyone; and one whose version is not here (it decides nothing).
        let lists: [[Version]] = [[], [versions[5]], versions.enumerated().filter { $0.offset % 3 == 0 }.map(\.element), versions,
                                  [.init(store: "store-a", key: "row/diary/9", revision: "r0", hash: "h1", projection: nil)]]
        for (l, list) in lists.enumerated() {
            try db.run("DELETE FROM \(table)")
            for w in list { try db.run("INSERT INTO \(table)(store_id,resource_key,revision) VALUES (?,?,?)", [.text(w.store), .text(w.key), .text(w.revision)]) }
            for store in stores + ["store-c"] { for key in keys + ["row/diary/9"] { for hash in hashes + ["h9"] {
                let merge = versions.contains { v in v.store == store && v.hash == hash && list.contains { $0.store == v.store && $0.key == v.key && $0.revision == v.revision } }
                let place = versions.contains { $0.store == store && $0.key == key && $0.hash == hash && ($0.projection == nil || $0.projection == "history") }
                let old = try db.first(before, [.text(store), .text(hash)]) != nil
                let answer = try cloudRecordUndecided(storeId: store, key: key, hash: hash)
                asked += 1; if answer { yes += 1 }
                if answer != (merge || place) || old != merge { wrong.append("list \(l): \(store) \(key) \(hash)") }
            } } }
        }
        return (asked, yes, wrong)
    }
    func recordCopiesFixtureDone() throws -> Bool {
        try db.first("SELECT 1 FROM cloud_memory_control WHERE key=?", [.text(DeckMemoryRecordCopies.doneKey)]) != nil
    }
    func recordCopiesFixtureBodiesReadable() throws -> Bool {
        for r in try db.rows("SELECT store_id,resource_key,revision FROM cloud_memory_versions WHERE resource_key NOT LIKE 'file/%' AND length(body)>0") {
            guard let p = try cloudStoredPart(storeId: r.text(0), key: r.text(1), version: r.text(2)), try !cloudRecordBody(p).isEmpty else { return false }
        }
        return true
    }
}
