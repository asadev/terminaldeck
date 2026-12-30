import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// Cloud gives space back, the Mac half: versions between the one held here and the newest are missing (the service
/// cleared them). Mac "a" sends, Mac "b" was away. One test per branch; a doubt always keeps both sides.
@Suite("Project folders: versions in between are missing", .serialized)
struct ProjectFolderSpaceTests {
    typealias Two = ProjectFoldersTravelTests.Two
    static let path = "notes/plan.md"

    /// The Cloud's receipts, for the versions this Mac made itself.
    actor Receipts: CloudOutboxPort {
        private var held: Set<String> = []
        func add(_ ids: [String]) { held.formUnion(ids) }
        func cloudReceipt(operationId: String) async throws -> CloudOperationReceipt? {
            held.contains(operationId) ? .init(operationId: operationId, sequence: .init(1), committedAt: 1) : nil
        }
        func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudLocalReceipt { throw CloudFailure.unsupportedFormat }
        func register(adapter: any CloudDomainAdapter) async throws {}
        func coverage(sourceId: String) async throws -> CloudCoverage { throw CloudFailure.unsupportedFormat }
        func flush() async throws -> [CloudReceipt] { [] }
        func restoreProgress() async throws -> CloudRestoreProgress { throw CloudFailure.unsupportedFormat }
        func contextReady(projectId: String) async throws -> CloudContextReady { throw CloudFailure.unsupportedFormat }
        func bootstrap(_ snapshots: [CloudDomainSnapshot]) async throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
        func bootstrap(sources: [any CloudDomainAdapter], cut: CloudSnapshotCut) async throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
        func pull() async throws -> [CloudImportReceipt] { [] }
        func setPaused(_ paused: Bool) async throws {}
    }

    /// Everything a Mac wrote since the last call. What the test does not deliver is what the service cleared.
    struct Sender {
        let owner: BackendCloudFolder, f: CloudFolderFixture
        var cursor: String?
        mutating func new() async throws -> [CloudOperation] {
            let engine = try await owner.core()
            var operations: [CloudOperation] = []
            while let change = try await engine.localChange(after: cursor) { operations.append(change.operation); cursor = change.cursor }
            return try await owner.travelOperations(operations)
        }
        mutating func edit(_ t: Two, _ mac: String, _ text: String, path: String = ProjectFolderSpaceTests.path) async throws -> [CloudOperation] {
            f.clock.advance(60_000)
            try t.write(mac, path, Data(text.utf8))
            try await f.settle(owner)
            return try await new()
        }
        mutating func delete(_ t: Two, device: String, paths: [String] = [ProjectFolderSpaceTests.path]) async throws -> [CloudOperation] {
            f.clock.advance(60_000)
            _ = try await owner.deleteItems(paths.map { .init(id: t.key + "/" + $0, kind: CloudFileKind.projectFolders.keeperKind, name: $0, place: nil) },
                scope: .everywhere, by: .init(by: .person, mac: device, macName: "Source Mac", at: f.clock.ms, group: UUID().uuidString.lowercased()))
            return try await new()
        }
    }
    func deliver(_ operations: [CloudOperation], from device: String, to owner: BackendCloudFolder, f: CloudFolderFixture) async throws {
        try #require(!operations.isEmpty)
        _ = try await owner.applyPrepared(try await owner.validateIncoming(operations, files: []),
            origin: .init(deviceId: device, sequence: .init(UInt64(f.clock.ms))))
    }
    func setTime(_ t: Two, _ mac: String, _ at: Int64, path: String = ProjectFolderSpaceTests.path) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(at) / 1000)],
            ofItemAtPath: t.project(mac).appendingPathComponent(path).path)
    }
    func kept(_ owner: BackendCloudFolder, _ t: Two, path: String = ProjectFolderSpaceTests.path) async throws -> Set<String> {
        Set(try await owner.versions(path: t.key + "/" + path).map(\.sha256))
    }
    func sha(_ text: String) -> String { BackendCloudBrainMemoryHash.bytes(Data(text.utf8)) }

    /// b holds v1 from a; a then made v2 (cleared) and v3.
    func away(_ f: CloudFolderFixture) async throws -> (t: Two, a: Sender, b: BackendCloudFolder) {
        let t = Two(f: f)
        var a = Sender(owner: try await t.owner("a", device: f.deviceA), f: f)
        let b = try await t.owner("b", device: f.deviceB)
        try await deliver(try await a.edit(t, "a", "v1"), from: f.deviceA, to: b, f: f)
        try #require(t.data("b", Self.path) == Data("v1".utf8))
        return (t, a, b)
    }

    // Not edited: the newest version takes its place, whatever the file's time says, and nothing goes back.
    @Test(arguments: [false, true]) func aFileNotEditedTakesTheNewestVersionAcrossTheGap(touched: Bool) async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        var (t, a, b) = try await away(f)
        _ = try await a.edit(t, "a", "v2, cleared")
        let newest = try await a.edit(t, "a", "v3")
        f.clock.advance(60_000)
        if touched { try setTime(t, "b", f.clock.ms) }
        try await deliver(newest, from: f.deviceA, to: b, f: f)
        #expect(t.data("b", Self.path) == Data("v3".utf8))
        #expect(try await kept(b, t).contains(sha("v1")), "the replaced bytes stay in its versions")
        try await f.settle(b)
        #expect(t.data("b", Self.path) == Data("v3".utf8))
        #expect(try await CloudFolderFixture.journal(b).isEmpty, "nothing of the old version goes back")
        // And the next ordinary version follows as always (hours later: a file changed often waits longer).
        f.clock.advance(12 * 3_600_000)
        try await deliver(try await a.edit(t, "a", "v4"), from: f.deviceA, to: b, f: f)
        #expect(t.data("b", Self.path) == Data("v4".utf8))
    }

    // The same without anything missing: the rule of before still decides (nothing asks the new one).
    @Test func aCompleteChainStillDecidesByItself() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        var (t, a, b) = try await away(f)
        let all = try await a.edit(t, "a", "v2") + a.edit(t, "a", "v3")
        f.clock.advance(60_000)
        try setTime(t, "b", f.clock.ms)
        try await deliver(all, from: f.deviceA, to: b, f: f)
        #expect(t.data("b", Self.path) == Data("v3".utf8))
    }

    // Edited here, and changed there: both are kept, the later one in use. Never replaced as "not edited".
    @Test(arguments: [false, true], [false, true]) func bothChangedKeepsBothSides(mineIsNewer: Bool, looked: Bool) async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        var (t, a, b) = try await away(f)
        if !mineIsNewer {
            f.clock.advance(10_000)
            try t.write("b", Self.path, Data("mine".utf8))
            if looked { try await f.settle(b) }
        }
        _ = try await a.edit(t, "a", "v2, cleared")
        let newest = try await a.edit(t, "a", "v3")
        if mineIsNewer {
            f.clock.advance(60_000)
            try t.write("b", Self.path, Data("mine".utf8))
            if looked { try await f.settle(b) }
        }
        try await deliver(newest, from: f.deviceA, to: b, f: f)
        f.clock.advance(4_000)
        try await b.look()
        #expect(t.data("b", Self.path) == Data((mineIsNewer ? "mine" : "v3").utf8))
        #expect(try await kept(b, t).contains(sha(mineIsNewer ? "v3" : "mine")), "the other side is kept")
    }

    // His own version: only the Cloud's receipt for every part makes it the agreed one. Without it, both are kept.
    @Test(arguments: [0, 1, 2]) func hisOwnVersionCountsOnlyWhenAllOfItIsInTheCloud(receipts: Int) async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        let mine = String(repeating: "mine ", count: 8_000)   // two parts
        var a = Sender(owner: try await t.owner("a", device: f.deviceA), f: f)
        let b = try await t.owner("b", device: f.deviceB)
        var own = Sender(owner: b, f: f)
        let first = try await own.edit(t, "b", mine)
        try await deliver(first, from: f.deviceB, to: a.owner, f: f)
        let records = first.filter { $0.domain == CloudFileKind.projectFolders.domain }.map(\.opId)
        try #require(records.count == 2)
        let cloud = Receipts()
        await cloud.add(Array(records.prefix(receipts)))
        await b.outboxForFixture(cloud)
        _ = try await a.edit(t, "a", "v2, cleared")
        let newest = try await a.edit(t, "a", "v3")
        f.clock.advance(60_000)
        try setTime(t, "b", f.clock.ms)
        try await deliver(newest, from: f.deviceA, to: b, f: f)
        #expect(t.data("b", Self.path) == Data((receipts == 2 ? "v3" : mine).utf8))
        #expect(try await kept(b, t).contains(sha(receipts == 2 ? mine : "v3")), "the other side is kept")
    }

    // The decision itself: an older arriving version, a version with no parents, bytes never agreed: never "not edited".
    @Test func aDoubtIsNeverNotEdited() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let (t, _, b) = try await away(f)
        let engine = try await b.core(), path = t.key + "/" + Self.path
        let held = try #require(try await engine.arrivedVersion(sourceId: b.sourceIdForFixture, relative: path, rawHash: sha("v1")))
        func ask(_ parents: [String], at: Int64, bytes: String = "v1", version: String = "new") async throws -> Bool {
            try await b.unchangedAcrossGap(path, arrived: .init(version: version, parents: parents, createdAt: at, rawHash: sha("v3"), originDevice: f.deviceA),
                                           localHash: sha(bytes), engine: engine)
        }
        #expect(try await ask(["cleared"], at: held.createdAt + 1))
        #expect(try await ask(["cleared"], at: held.createdAt - 1) == false, "an older arriving version")
        #expect(try await ask([], at: held.createdAt + 1) == false, "a first version made apart")
        #expect(try await ask([held.version], at: held.createdAt + 1) == false, "nothing missing: the rule of before")
        #expect(try await ask(["cleared"], at: held.createdAt + 1, bytes: "edited") == false, "bytes never agreed")
        #expect(try await ask(["cleared"], at: held.createdAt + 1, version: held.version) == false, "the same version")
    }

    // Deleted on the other Mac after a gap. Its last content always stays in the Cloud and arrives, then the removal.
    @Test(arguments: [false, true]) func aDeleteAfterAGapFollowsAndGoesToTheBin(together: Bool) async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        var (t, a, b) = try await away(f)
        _ = try await a.edit(t, "a", "v2, cleared")
        let newest = try await a.edit(t, "a", "v3"), removal = try await a.delete(t, device: f.deviceA)
        if together { try await deliver(newest + removal, from: f.deviceA, to: b, f: f) }
        else {
            try await deliver(newest, from: f.deviceA, to: b, f: f)
            try await deliver(removal, from: f.deviceA, to: b, f: f)
        }
        f.clock.advance(4_000)
        try await b.look()
        #expect(t.data("b", Self.path) == nil)
        #expect(try await b.bin().count == 1)
        #expect(try await CloudFolderFixture.journal(b).isEmpty)
    }
    @Test func aDeleteNeverTakesAFileHeEdited() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        var (t, a, b) = try await away(f)
        _ = try await a.edit(t, "a", "v2, cleared")
        let newest = try await a.edit(t, "a", "v3"), removal = try await a.delete(t, device: f.deviceA)
        f.clock.advance(60_000)
        try t.write("b", Self.path, Data("mine".utf8))
        try await deliver(newest + removal, from: f.deviceA, to: b, f: f)
        f.clock.advance(4_000)
        try await b.look()
        #expect(t.data("b", Self.path) == Data("mine".utf8))
    }
    // The content a removal names is missing: a doubt, so the file stays.
    @Test func aDeleteOfAVersionThatNeverCameKeepsTheFile() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        var (t, a, b) = try await away(f)
        _ = try await a.edit(t, "a", "v2, cleared")
        _ = try await a.edit(t, "a", "v3, cleared")
        try await deliver(try await a.delete(t, device: f.deviceA), from: f.deviceA, to: b, f: f)
        try await f.settle(b)
        #expect(t.data("b", Self.path) == Data("v1".utf8))
    }

    // Missing here: his delete by hand stays, whether or not a look saw it first.
    @Test(arguments: [false, true]) func aFileHeRemovedHereNeverComesBack(looked: Bool) async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        var (t, a, b) = try await away(f)
        try await deliver(try await a.edit(t, "a", "stays", path: "notes/keep.md"), from: f.deviceA, to: b, f: f)
        try FileManager.default.removeItem(at: t.project("b").appendingPathComponent(Self.path))
        if looked { try await f.settle(b) }
        _ = try await a.edit(t, "a", "v2, cleared")
        try await deliver(try await a.edit(t, "a", "v3"), from: f.deviceA, to: b, f: f)
        try await f.settle(b)
        #expect(t.data("b", Self.path) == nil)
        #expect(try await CloudFolderFixture.journal(b).isEmpty)
        #expect(try await b.notHere().first?.mark == .notOnThisMac)
    }
    // Never here before: the newest version is placed although nothing before it came.
    @Test func aNewMacGetsTheNewestVersionAlone() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        var a = Sender(owner: try await t.owner("a", device: f.deviceA), f: f)
        let b = try await t.owner("b", device: f.deviceB)
        _ = try await a.edit(t, "a", "v1, cleared")
        _ = try await a.edit(t, "a", "v2, cleared")
        try await deliver(try await a.edit(t, "a", "v3"), from: f.deviceA, to: b, f: f)
        #expect(t.data("b", Self.path) == Data("v3".utf8))
    }

    // A whole folder removed: here by hand it stays away; the whole project folder gone writes nothing anywhere.
    @Test(arguments: ["notes", ""]) func aFolderRemovedHereStaysAway(folder: String) async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        var (t, a, b) = try await away(f)
        try await deliver(try await a.edit(t, "a", "stays", path: "tools/keep.md"), from: f.deviceA, to: b, f: f)
        let gone = folder.isEmpty ? t.project("b") : t.project("b").appendingPathComponent(folder)
        try FileManager.default.removeItem(at: gone)
        try await f.settle(b)
        _ = try await a.edit(t, "a", "v2, cleared")
        try await deliver(try await a.edit(t, "a", "v3"), from: f.deviceA, to: b, f: f)
        try await f.settle(b)
        #expect(!FileManager.default.fileExists(atPath: gone.path))
        #expect(try await CloudFolderFixture.journal(b).isEmpty, "nothing is taken from the Cloud either")
    }
    // The folder removed everywhere on the other Mac: what he did not edit goes to the Bin, what he edited stays.
    @Test func aFolderRemovedThereTakesOnlyWhatHeDidNotEdit() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        var (t, a, b) = try await away(f)
        let other = "notes/other.md"
        try await deliver(try await a.edit(t, "a", "o1", path: other), from: f.deviceA, to: b, f: f)
        _ = try await a.edit(t, "a", "v2, cleared")
        _ = try await a.edit(t, "a", "o2, cleared", path: other)
        let newest = try await a.edit(t, "a", "v3") + a.edit(t, "a", "o3", path: other)
        let removal = try await a.delete(t, device: f.deviceA, paths: [Self.path, other])
        f.clock.advance(60_000)
        try t.write("b", other, Data("mine".utf8))
        try await deliver(newest + removal, from: f.deviceA, to: b, f: f)
        f.clock.advance(4_000)
        try await b.look()
        #expect(t.data("b", Self.path) == nil)
        #expect(t.data("b", other) == Data("mine".utf8))
    }

    // The list for the service: every version of each file with the ids its records really have, newest first.
    @Test func theListNamesTheRecordsOfEveryVersionNewestFirst() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f), domain = CloudFileKind.projectFolders.domain
        var a = Sender(owner: try await t.owner("a", device: f.deviceA), f: f)
        let one = try await a.edit(t, "a", String(repeating: "long ", count: 8_000)).filter { $0.domain == domain }.map(\.opId)
        let two = try await a.edit(t, "a", "v2").filter { $0.domain == domain }.map(\.opId)
        let three = try await a.edit(t, "a", "v3").filter { $0.domain == domain }.map(\.opId)
        _ = try await a.edit(t, "a", "only one version", path: "notes/single.md")
        _ = try await a.edit(t, "a", "g1", path: "notes/gone.md")
        _ = try await a.edit(t, "a", "g2", path: "notes/gone.md")
        #expect(try await a.owner.replacedProjectFiles(after: nil, limit: 100).files.count == 2)
        _ = try await a.delete(t, device: f.deviceA, paths: ["notes/gone.md"])
        let page = try await a.owner.replacedProjectFiles(after: nil, limit: 100)
        #expect(page.next == nil)
        #expect(page.files == [.init(versions: [three, two, one])], "a removed file and a file with one version are never listed")
        #expect(one.count == 2)
        // One at a time gives the same, and the page after the last is empty.
        let first = try await a.owner.replacedProjectFiles(after: nil, limit: 1)
        #expect(first.files == page.files)
        #expect(try await a.owner.replacedProjectFiles(after: first.next, limit: 1).files.isEmpty)
    }
    // The Mac that received them names the same records; an arrival still on its way leaves the file out.
    @Test func theReceivingMacNamesTheSameRecordsAndLeavesOutWhatIsOnItsWay() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        var (t, a, b) = try await away(f)
        try await deliver(try await a.edit(t, "a", "v2"), from: f.deviceA, to: b, f: f)
        let there = try await a.owner.replacedProjectFiles(after: nil, limit: 10).files
        #expect(there.first?.versions.count == 2)
        #expect(try await b.replacedProjectFiles(after: nil, limit: 10).files == there)
        try await b.onItsWayForFixture(t.key + "/" + Self.path)
        #expect(try await b.replacedProjectFiles(after: nil, limit: 10).files.isEmpty)
    }
}

extension BackendCloudFolder {
    func outboxForFixture(_ port: any CloudOutboxPort) { outbox = port }
    func onItsWayForFixture(_ path: String) throws {
        try state().run("INSERT OR IGNORE INTO folder_arrived(path) VALUES (?)", [.text(path)])
    }
    var sourceIdForFixture: String { profile.sourceId }
}
