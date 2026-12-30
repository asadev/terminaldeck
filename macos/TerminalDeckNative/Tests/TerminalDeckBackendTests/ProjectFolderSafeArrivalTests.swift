import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

@Suite("Project folders: safe arrival", .serialized)
struct ProjectFolderSafeArrivalTests {
    @Test(arguments: [false, true]) func newerExistingFilesBeatOlderHistoryWithParentsAndStayInUse(backlog: Bool) async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f)
        try t.write("a", "notes/plan.md", Data("old cloud".utf8))
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        f.clock.advance(60_000)
        try t.write("a", "notes/plan.md", Data("less old cloud".utf8))
        try await f.settle(a)
        f.clock.advance(60_000)
        try t.write("b", "notes/plan.md", Data("newer copied file".utf8))
        let b = try await t.owner("b", device: f.deviceB)
        if backlog { await b.setProjectBacklogWaits { _ in false } }
        var cursor: String?
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(t.data("b", "notes/plan.md") == Data("newer copied file".utf8))
        let versions = try await b.versions(path: t.key + "/notes/plan.md")
        #expect(!versions.isEmpty, "The older arrival stays available in history")
        #expect(try FileManager.default.contentsOfDirectory(atPath: t.project("b").appendingPathComponent("notes").path) == ["plan.md"])
    }

    @Test func aNewerLocalFileIsProtectedEvenWhenItsTimeIsAheadOfTheServiceClock() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f)
        let senderID = "ffffffff-ffff-4fff-8fff-ffffffffffff", receiverID = "00000000-0000-4000-8000-000000000000"
        try t.write("a", "notes/plan.md", Data("older arrived file".utf8))
        let a = try await t.owner("a", device: senderID)
        try await f.settle(a)
        let operations = try await CloudFolderFixture.journal(a).map { op in
            CloudOperation(v: op.v, opId: op.opId, originDevice: op.originDevice, domain: op.domain,
                entityId: op.entityId, revision: op.revision, parents: op.parents, kind: op.kind,
                projectId: op.projectId, rootId: op.rootId, source: op.source, createdAt: f.clock.ms,
                payload: op.payload, payloadHash: op.payloadHash)
        }
        try t.write("b", "notes/plan.md", Data("newer local file".utf8))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(f.clock.ms + 60_000) / 1000)],
            ofItemAtPath: t.project("b").appendingPathComponent("notes/plan.md").path)
        let b = try await t.owner("b", device: receiverID)
        let prepared = try await b.validateIncoming(operations, files: [])
        _ = try await b.applyPrepared(prepared, origin: .init(deviceId: senderID, sequence: .init(1)))
        #expect(t.data("b", "notes/plan.md") == Data("newer local file".utf8))
    }

    @Test func evenAnAgreedFileWithANewerLocalTimeIsNeverReplacedByAnOlderSuccessor() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f)
        try t.write("a", "notes/plan.md", Data("original".utf8))
        let a = try await t.owner("a", device: f.deviceA), b = try await t.owner("b", device: f.deviceB)
        try await f.settle(a)
        var cursor: String?
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        f.clock.advance(20_000)
        try t.write("a", "notes/plan.md", Data("older successor".utf8))
        try await f.settle(a)
        f.clock.advance(120_000)
        try t.write("b", "notes/plan.md", Data("original".utf8))
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(t.data("b", "notes/plan.md") == Data("original".utf8))
    }

    @Test func oldDeleteNeverRemovesMatchingCopiedBytesAndBoundarySurvivesReopen() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f)
        try t.write("a", "notes/plan.md", Data("matching bytes".utf8))
        let oldTime = f.clock.ms
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        f.clock.advance(60_000)
        let item = CloudDeleteItem(id: t.key + "/notes/plan.md", kind: CloudFileKind.projectFolders.keeperKind, name: "plan.md", place: nil)
        _ = try await a.deleteItems([item], scope: .everywhere, by: .init(by: .person, mac: f.deviceA,
            macName: "Source Mac", at: f.clock.ms, group: UUID().uuidString.lowercased()))
        f.clock.advance(60_000)
        try t.write("b", "notes/plan.md", Data("matching bytes".utf8))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(oldTime) / 1000)],
            ofItemAtPath: t.project("b").appendingPathComponent("notes/plan.md").path)
        let first = try await t.owner("b", device: f.deviceB)
        _ = try await first.control("projectHistoryBoundary")
        f.clock.advance(60_000)
        let b = try await t.owner("b", device: f.deviceB)
        var cursor: String?
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(t.data("b", "notes/plan.md") == Data("matching bytes".utf8))
        #expect(try await b.notHere().first?.mark == .onlyOnThisMac)
    }

    @Test func aFreshEverywhereDeleteStillTravelsAndGoesToTheBin() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f)
        try t.write("a", "notes/plan.md", Data("matching bytes".utf8))
        let a = try await t.owner("a", device: f.deviceA), b = try await t.owner("b", device: f.deviceB)
        try await f.settle(a)
        var cursor: String?
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        f.clock.advance(60_000)
        let item = CloudDeleteItem(id: t.key + "/notes/plan.md", kind: CloudFileKind.projectFolders.keeperKind, name: "plan.md", place: nil)
        _ = try await a.deleteItems([item], scope: .everywhere, by: .init(by: .person, mac: f.deviceA,
            macName: "Source Mac", at: f.clock.ms, group: UUID().uuidString.lowercased()))
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(t.data("b", "notes/plan.md") == nil)
        #expect(try await b.bin().count == 1)
    }

    @Test(arguments: [false, true]) func aCaseConflictStaysInHistoryWithoutCreatingASiblingFile(backlog: Bool) async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f)
        try t.write("a", "notes/plan.md", Data("cloud version".utf8))
        try t.write("b", "notes/PLAN.md", Data("local version".utf8))
        let a = try await t.owner("a", device: f.deviceA), b = try await t.owner("b", device: f.deviceB)
        try await f.settle(a)
        if backlog { await b.setProjectBacklogWaits { _ in false } }
        var cursor: String?
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(t.data("b", "notes/PLAN.md") == Data("local version".utf8))
        let names = try FileManager.default.contentsOfDirectory(atPath: t.project("b").appendingPathComponent("notes").path)
        #expect(names == ["PLAN.md"])
        #expect(try await b.versions(path: t.key + "/notes/plan.md").count == 1)
    }

    @Test func delayedHistoryDeleteNeverRollsAnAlreadyArrivedSuccessorBackToItsRemovedParent() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f)
        let relative = t.key + "/notes/plan.md"
        try t.write("a", "notes/plan.md", Data("first version".utf8))
        let a = try await t.owner("a", device: f.deviceA), b = try await t.owner("b", device: f.deviceB)
        try await f.settle(a)
        let first = try await CloudFolderFixture.journal(a)
        await b.setProjectBacklogWaits { sequence in sequence?.rawValue == "1" ? true : nil }
        let initial = try await b.validateIncoming(first, files: [])
        _ = try await b.applyPrepared(initial, origin: .init(deviceId: f.deviceA, sequence: .init(1)))
        #expect(t.data("b", "notes/plan.md") == nil)
        // An unknown backlog answer is not permission to replay its intermediate files.
        await b.setProjectBacklogWaits { _ in nil }
        try await b.look()
        #expect(t.data("b", "notes/plan.md") == nil)

        f.clock.advance(60_000)
        _ = try await a.deleteItems([.init(id: relative, kind: CloudFileKind.projectFolders.keeperKind, name: "plan.md", place: nil)],
            scope: .everywhere, by: .init(by: .person, mac: f.deviceA, macName: "Source Mac", at: f.clock.ms,
                group: UUID().uuidString.lowercased()))
        let afterDelete = try await CloudFolderFixture.journal(a)
        let removal = Array(afterDelete.dropFirst(first.count))
        f.clock.advance(60_000)
        try t.write("a", "notes/plan.md", Data("new live successor".utf8))
        try await f.settle(a)
        let successor = Array(try await CloudFolderFixture.journal(a).dropFirst(afterDelete.count))
        #expect(!successor.isEmpty)
        let live = try await b.validateIncoming(successor, files: [])
        _ = try await b.applyPrepared(live, origin: .init(deviceId: f.deviceA, sequence: .init(2)))
        #expect(t.data("b", "notes/plan.md") == Data("new live successor".utf8))
        let core = try await b.core(), before = try await core.currentVersion(sourceId: "projects", relative: relative)
        await b.setProjectBacklogWaits { sequence in sequence?.rawValue == "3" ? false : nil }
        let delayed = try await b.validateIncoming(removal, files: [])
        _ = try await b.applyPrepared(delayed, origin: .init(deviceId: f.deviceA, sequence: .init(3)))
        #expect(try await core.currentVersion(sourceId: "projects", relative: relative) == before)
        #expect(try await b.notHere().isEmpty)
        #expect(t.data("b", "notes/plan.md") == Data("new live successor".utf8))
    }

    @Test func thirtyTwoThousandHistoryPackagesPlaceThirtyOneThousandFilesAcrossFourProjectsOnce() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let fileCount = 31_548, packageCount = 32_000
        let keys = (0..<4).map { CloudProjectFoldersRules.key(projectId: "project-\($0)") }
        let roots = Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($0.element, f.base.appendingPathComponent("new-mac/project-\($0.offset)")) })
        for root in roots.values { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        let oldAt = f.clock.ms - 86_400_000, storeID = UUID().uuidString.lowercased()
        func path(_ n: Int) -> String { keys[n % 4] + "/notes/group-\(n % 64)/file-\(n).txt" }
        func destination(_ n: Int) -> URL { roots[keys[n % 4]]!.appendingPathComponent("notes/group-\(n % 64)/file-\(n).txt") }
        func bytes(_ n: Int) -> Data { Data(("file \(n): " + String(repeating: "fixture ", count: 64)).utf8) }
        var versions: [Int: String] = [:]
        // Matching old bytes are preserved even when an old delete follows them. Other local files are newer.
        for n in 0..<738 {
            let url = destination(n)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (n < 226 ? bytes(n) : Data("newer local \(n)".utf8)).write(to: url)
            let at = n < 226 ? oldAt - 60_000 : f.clock.ms
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(at) / 1000)], ofItemAtPath: url.path)
        }
        let receiver = try BackendCloudFolder(deviceId: f.deviceB, folder: f.base.appendingPathComponent("unused"),
            stateRoot: f.base.appendingPathComponent("state"), kind: .projectFolders, roots: .init(many: roots),
            everyMacUnderstands: { true }, freeDisk: { 500_000_000_000 }, now: { f.clock.ms })
        try await receiver.markCloudRead()
        await receiver.setProjectBacklogWaits { sequence in
            guard let sequence else { return true }
            return (UInt64(sequence.rawValue) ?? 0) < UInt64(packageCount)
        }
        let began = Date()
        for n in 0..<packageCount {
            let archive = n >= fileCount
            let index = archive ? (n - fileCount < 226 ? n - fileCount : fileCount + n - fileCount) : n
            let relative = path(index), key = "file/projects/" + relative, version = UUID().uuidString.lowercased()
            let body = bytes(index), hash = BackendCloudBrainMemoryHash.bytes(body)
            let parents = archive ? [versions[index] ?? UUID().uuidString.lowercased()] : []
            let payload: CloudValue
            if archive {
                payload = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(CloudBrainFilesArchiveMarker(
                    storeId: storeID, inventoryRow: "I26", key: key, version: version, resourceHash: hash, parents: parents)))
            } else {
                payload = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(CloudBrainMemoryPart(
                    storeId: storeID, inventoryRow: "I26", key: key, version: version, resourceHash: hash,
                    bytes: String(body.count), index: 0, count: 1, parents: [], data: body.base64EncodedString())))
                if n < 226 { versions[n] = version }
            }
            let suffix = archive ? "\narchive" : "\n0", id = BackendCloudBrainMemoryHash.operationId(version + suffix)
            let operation = CloudOperation(v: 1, opId: id, originDevice: f.deviceA, domain: "project-folders",
                entityId: BackendCloudBrainMemoryHash.uuid(storeID + "\n" + key + suffix), revision: id,
                parents: parents.map { BackendCloudBrainMemoryHash.operationId($0 + suffix) }, kind: archive ? .archive : .put,
                source: .init(sourceId: "projects", recordId: key), createdAt: oldAt + Int64(n), payload: payload,
                payloadHash: BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(payload)))
            let prepared = try await receiver.validateIncoming([operation], files: [])
            let receipt = try await receiver.applyPrepared(prepared, origin: .init(deviceId: f.deviceA, sequence: .init(UInt64(n + 1))))
            #expect(try await receiver.verify(receipt).verified)
            if n == fileCount - 1 {
                #expect(!FileManager.default.fileExists(atPath: destination(900).path), "History must not replay intermediate working files")
            }
            if (n + 1) % 8_000 == 0 { print("folder-history clock: \(n + 1) packages, \(Date().timeIntervalSince(began)) seconds") }
        }
        let elapsed = Date().timeIntervalSince(began)
        for n in 0..<fileCount {
            let expected = (226..<738).contains(n) ? Data("newer local \(n)".utf8) : bytes(n)
            #expect(try Data(contentsOf: destination(n)) == expected)
        }
        #expect(try await receiver.counts().files == fileCount - 226, "The 226 Cloud-deleted files stay local; the others are tracked")
        let pending = try await receiver.pendingProjectHistoryForFixture()
        #expect(pending.history == 0)
        #expect(pending.arrivals == 0)
        #expect(elapsed < 600, "Real local placement should take minutes, not a day")
        print("APP-FOLDERS LIVE SHAPE: 31548 files, 4 projects, 32000 history packages, 512 newer local files, 452 old deletes; \(elapsed) seconds (\(elapsed / 60) minutes); no network")
    }
}

private extension BackendCloudFolder {
    func pendingProjectHistoryForFixture() throws -> (history: Int64, arrivals: Int64) {
        let db = try state()
        return (try db.first("SELECT COUNT(*) FROM folder_history")?.int(0) ?? 0,
                try db.first("SELECT COUNT(*) FROM folder_arrived")?.int(0) ?? 0)
    }
}
