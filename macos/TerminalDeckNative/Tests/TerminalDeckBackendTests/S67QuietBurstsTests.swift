import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Lane s67 (28 Dec): what was left of the load came in bursts of a full core or two, each reading everything because one
/// thing changed. Fixtures only: made-up values, scratch folders, fake services.
@Suite("s67: one change reads one thing")
@MainActor
struct S67QuietBurstsTests {
    // MARK: Private AI work

    private struct Work {
        let disk: AppCloud2PortableHomesTests.Disk
        let files: BackendCloudLooseKeyFiles
        let owner: BackendProjectSecretFilesSavedDeleteOwner
        let list: S67List
        func path(_ name: String) -> URL { disk.url("A/home/.claude/plans/" + name) }
        func write(_ name: String, _ text: String) throws { try disk.write("A/home/.claude/plans/" + name, Data(text.utf8)) }
    }
    /// `count` files and the owner that keeps the delete rule around them, as the app puts them together.
    private func work(_ count: Int) async throws -> Work {
        let disk = try AppCloud2PortableHomesTests.Disk()
        for place in disk.places("A") { try FileManager.default.createDirectory(at: place.root, withIntermediateDirectories: true) }
        let list = S67List(), now: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
        let files = BackendCloudLooseKeyFiles(stateRoot: disk.url("A/state"), paths: { try disk.paths("A") }, roots: { [] },
            sourceId: "instruction-secrets", inventoryRow: "I09", domain: .app, explicitFiles: { list.files }, requireWriter: {})
        let owner = files.deleteRuleStore(stateRoot: disk.url("A/marks"), gate: { true }, serviceClock: { now() })
        let made = Work(disk: disk, files: files, owner: owner, list: list)
        for n in 0..<count {
            try made.write("plan-\(n).md", String(repeating: "line \(n)\n", count: n == 0 ? 6_000 : 3))   // one of several parts
            list.add(made.path("plan-\(n).md").path)
        }
        await owner.use(keys: disk.keys(61))
        return made
    }
    /// The content of each record, whatever the order of its fields.
    private func contents(_ records: [CloudSecretRecord]) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: records.map { ($0.recordId, try CloudSecretsCanonical.encode($0)) })
    }

    @Test func aSecondLookWithNothingChangedReadsNoFileAndWritesNothing() async throws {
        let w = try await work(12); defer { try? FileManager.default.removeItem(at: w.disk.root) }
        let mark = try await w.owner.changeMark()
        #expect(mark == nil)                                                         // nothing kept yet: it cannot say
        let first = try await w.owner.capture()
        #expect(await w.files.filesRead == 12)
        let copies = await w.files.copiesSaved, saves = await w.owner.keeperSavesForTests()
        let second = try await w.owner.capture()
        #expect(await w.files.filesRead == 12)
        #expect(await w.files.copiesSaved == copies)
        #expect(await w.owner.keeperSavesForTests() == saves)
        #expect(try contents(second) == contents(first))
        #expect(second.map(\.recordId) == first.map(\.recordId))
    }

    @Test func aChangedANewAndARemovedFileAreSeenAtTheSameLookAndOnlyTheyAreRead() async throws {
        let w = try await work(12); defer { try? FileManager.default.removeItem(at: w.disk.root) }
        let first = try contents(await w.owner.capture())
        let read = await w.files.filesRead
        // Changed in place, to the same length, with its old date put back.
        let place = w.path("plan-3.md"), date = try #require(try FileManager.default.attributesOfItem(atPath: place.path)[.modificationDate] as? Date)
        let file = try FileHandle(forWritingTo: place)
        try file.write(contentsOf: Data("LINE".utf8)); try file.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: place.path)
        let changed = try contents(await w.owner.capture())
        #expect(await w.files.filesRead == read + 1)
        #expect(changed.filter { first[$0.key] != $0.value }.count == 2)             // its own record and its one part
        // A new one.
        try w.write("new.md", "new"); w.list.add(w.path("new.md").path)
        let more = try contents(await w.owner.capture())
        #expect(await w.files.filesRead == read + 2)
        #expect(more.count == changed.count + 2)
        // Removed by hand: gone from this look, and kept away from this Mac by the delete rule, as before.
        try FileManager.default.removeItem(at: w.path("plan-5.md")); w.list.drop(w.path("plan-5.md").path)
        let fewer = try contents(await w.owner.capture())
        #expect(await w.files.filesRead == read + 2)
        let gone = Set(more.keys).subtracting(fewer.keys).filter { !$0.contains("/part/") }
        #expect(gone.count == 1)
        #expect(try await w.owner.arrivalDisposition(try #require(gone.first)) == .notOnThisDevice)
        // Shorter than before: the part it no longer has is handed over empty, at this look and at the next one.
        try w.write("plan-0.md", "short")
        let shorter = try contents(await w.owner.capture()), again = try contents(await w.owner.capture())
        #expect(await w.files.filesRead == read + 3)
        #expect(shorter == again && shorter.count == fewer.count)
    }

    @Test func whatALookWroteItselfIsNoReasonToReadEverythingAgain() async throws {
        let w = try await work(6); defer { try? FileManager.default.removeItem(at: w.disk.root) }
        _ = try await w.owner.capture()
        let settled = try #require(try await w.owner.changeMark())
        #expect(try await w.owner.changeMark() == settled)
        try w.write("plan-2.md", "another text")
        let before = try #require(try await w.owner.changeMark())
        #expect(before != settled)
        _ = try await w.owner.capture()                                              // writes the new value down
        #expect(try await w.owner.changeMark() == before)                            // before: moved once more, everything read twice
        // Something else came into this owner's own folder: that is a move.
        let state = try #require(try FileManager.default.contentsOfDirectory(at: w.disk.url("A/state/loose-key-parts"), includingPropertiesForKeys: nil).first)
        try Data([1]).write(to: state.appendingPathComponent("fixture"))
        #expect(try await w.owner.changeMark() != before)
    }

    @Test func aFileThatArrivedOrWasTouchedHereIsReadAgain() async throws {
        let w = try await work(4); defer { try? FileManager.default.removeItem(at: w.disk.root) }
        let records = try await w.owner.capture(), read = await w.files.filesRead
        let one = try #require(records.first { $0.payload.raw["parent"].string == nil })
        _ = try await w.files.merge(one)
        _ = try await w.owner.capture()
        #expect(await w.files.filesRead == read + 1)
        _ = try await w.owner.capture()
        #expect(await w.files.filesRead == read + 1)
        // Locked and opened again: everything is read.
        await w.owner.use(keys: nil); await w.owner.use(keys: w.disk.keys(61))
        _ = try await w.owner.capture()
        #expect(await w.files.filesRead == read + 1 + 4)
    }

    // MARK: Checking and marking the records

    private struct Rig { let service: CloudSecretsService; let adapter: CloudSecretsLogicalAdapter; let outbox: S26N4Outbox }
    private func rig(_ store: any CloudSecretsLogicalStore) async throws -> Rig {
        let client = try await CloudSecretsFixtureClient(server: CloudSecretsFixtureServer())
        try await client.coordinator.setup()
        let outbox = S26N4Outbox()
        let adapter = CloudSecretsLogicalAdapter(store: store, content: client.content, policy: client.policy, deviceId: client.device.deviceId,
            keepConflicts: { try await outbox.enqueue($0, files: []) }, retainIncomingConflict: { _ in })
        let service = try CloudSecretsService(recovery: client.coordinator, policy: client.policy, content: client.content, outbox: outbox,
            adapters: [adapter], prepareSynchronization: {}, restoreLocalStores: {})
        return Rig(service: service, adapter: adapter, outbox: outbox)
    }

    @Test func aRecordThatDidNotChangeIsCheckedAndMarkedOnce() async throws {
        let w = try await work(8); defer { try? FileManager.default.removeItem(at: w.disk.root) }
        let r = try await rig(w.owner)
        _ = try await r.service.captureChanged(sourceId: "instruction-secrets")
        let checked = await r.adapter.recordsChecked, marked = await r.adapter.recordsMarked, sent = await r.outbox.queued.count
        #expect(sent > 8 && checked == sent && marked == sent)
        _ = try await r.service.captureChanged(sourceId: "instruction-secrets")
        #expect(await r.adapter.recordsChecked == checked)
        #expect(await r.adapter.recordsMarked == marked)
        #expect(await r.outbox.queued.count == sent)
        try w.write("plan-4.md", "another text")
        _ = try await r.service.captureChanged(sourceId: "instruction-secrets")
        #expect(await r.adapter.recordsChecked == checked + 2)                       // the file and its one part
        #expect(await r.adapter.recordsMarked == marked + 2)
        #expect(await r.outbox.queued.count == sent + 2)
    }

    // MARK: What this Mac holds

    @Test func theCountOfASourceThatDidNotMoveIsItsLastOne() async throws {
        let store = S26N4Store("api", .apiKey), r = try await rig(store)
        _ = try await r.service.captureChanged(sourceId: "api")
        let first = try await r.adapter.keptInventory(), read = await store.captures
        #expect(first.first?.items == 1 && first.first?.complete == true)
        for _ in 0..<5 { #expect(try await r.adapter.keptInventory() == first) }
        #expect(await store.captures == read)
        // A change is found by the source's own capture, as before; the next count is made anew, once.
        await store.set("two", "fixture-second")
        _ = try await r.service.captureChanged(sourceId: "api")
        #expect(await r.outbox.queued == ["one", "two"])
        #expect(try await r.adapter.keptInventory().first?.items == 2)
        #expect(try await r.adapter.keptInventory().first?.items == 2)
        #expect(await store.captures == read + 2)
        // Whoever must know what is there now still reads; a source that cannot be read says so at once.
        #expect(try await r.adapter.sourceInventory().first?.items == 2)
        #expect(await store.captures == read + 3)
        await store.fail(true)
        await #expect(throws: (any Error).self) { try await r.service.captureChanged(sourceId: "api") }
        await #expect(throws: (any Error).self) { try await r.adapter.keptInventory() }
    }

    // MARK: Deck Memory's tidy-up

    /// Several notes put away: the folder is looked at once at the end, and the Cloud gets exactly what it got before.
    @Test func notesPutAwayTogetherAreLookedAtOnceAndTravelTheSame() async throws {
        func run(together: Bool) async throws -> (looks: Int, files: [String], held: Bool) {
            let f = try CloudBrainMemoryFixture(); try await f.seed()
            for n in 1...4 {
                try f.write("hoot/notes/plan-\(n).md", "---\nid: n-plan-\(n)\ndate: 1970-01-01T00:16:40Z\nseat: hoot\ntype: note\n---\n# Plan \(n)\nText \(n).\n")
            }
            _ = try await f.store.reindex(); try await f.activate("I01"); try await f.activate("I06")
            // The notes are in the Cloud already, as his are when the tidy-up comes; what follows is their putting away.
            try await f.store.cloudCaptureChangedFiles(paths: ["hoot"])
            await f.store.cloudSetOneRuleSending(true)
            let before = await f.store.cloudFolderLooks
            if together { await f.store.cloudCapturesTogether(true) }
            for n in 1...4 { _ = try await f.store.archiveNote(id: "n-plan-\(n)", reason: "archived", replacedBy: nil) }
            let held = await f.store.cloudFolderLooks == before
            if together { await f.store.cloudCapturesTogether(false) }
            let looks = await f.store.cloudFolderLooks - before
            let files = try await (f.store.cloudFixtureJournalRows("I01") + f.store.cloudFixtureJournalRows("I06")).filter { $0.hasPrefix("file/") }.sorted()
            await f.close()
            return (looks, files, held)
        }
        let one = try await run(together: false), all = try await run(together: true)
        #expect(one.looks == 4 && !one.held)
        #expect(all.looks == 1 && all.held)
        #expect(all.files == one.files)
        // Each note's text, and then that it went from its old place.
        for n in 1...4 { #expect(all.files.filter { $0 == "file/hoot/notes/plan-\(n).md" }.count == 2) }
    }

    @Test func theTidyUpAlwaysEndsWhatItPutTogether() async throws {
        let f = try CloudBrainMemoryFixture(); try await f.seed(); try await f.activate("I01")
        await f.store.cloudCapturesTogether(false)                                   // an end without a start changes nothing
        await f.store.cloudCapturesTogether(true); await f.store.cloudCapturesTogether(true)
        _ = try await f.store.archiveNote(id: "n-fixture-a", reason: "archived", replacedBy: nil)
        let before = await f.store.cloudFolderLooks
        await f.store.cloudCapturesTogether(false)
        #expect(await f.store.cloudFolderLooks == before)                            // the other job is not done yet
        await f.store.cloudCapturesTogether(false)
        #expect(await f.store.cloudFolderLooks == before + 1)
        #expect(await f.store.cloudTogether == 0)
        await f.close()
    }
}

/// The files private AI work names, changed by the test.
final class S67List: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [String] = []
    var files: [String] { lock.withLock { held } }
    func add(_ path: String) { lock.withLock { held.append(path) } }
    func drop(_ path: String) { lock.withLock { held.removeAll { $0 == path } } }
}
