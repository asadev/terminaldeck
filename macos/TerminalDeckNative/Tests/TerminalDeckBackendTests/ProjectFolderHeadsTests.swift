import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

@Suite("Project folders: current files first", .serialized)
struct ProjectFolderHeadsTests {
    private func heads(_ owner: BackendCloudFolder, at: Int64) async throws -> [CloudOperation] {
        var operations: [CloudOperation] = []
        for try await page in await owner.currentProjectFilePages(cut: .init(snapshotId: UUID().uuidString, at: at, watermarks: [:])) {
            operations += page.operations
        }
        return operations
    }

    /// s69: the list is made from the records alone. It names exactly the files, versions and records a whole reading finds.
    @Test func theQuickListIsTheSameAsReadingEveryFileWhole() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f)
        try t.write("a", "notes/large.bin", Data(repeating: 7, count: CloudBrainFilesFormat.partBytes * 3 + 17))
        try t.write("a", "notes/exact.bin", Data(repeating: 8, count: CloudBrainFilesFormat.partBytes * 2))
        try t.write("a", "notes/empty.md", Data())
        try t.write("a", "notes/gone.md", Data("soon removed".utf8))
        for n in 0..<5 { try t.write("a", "notes/One File \(n).md", Data("file \(n)".utf8)) }
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        f.clock.advance(60_000)
        try t.write("a", "notes/One File 1.md", Data("a newer version".utf8))
        try await f.settle(a)
        _ = try await a.deleteItems([.init(id: t.key + "/notes/gone.md", kind: CloudFileKind.projectFolders.keeperKind,
            name: "gone.md", place: nil)], scope: .everywhere,
            by: .init(by: .person, mac: f.deviceA, macName: "Fixture Mac", at: f.clock.ms, group: UUID().uuidString.lowercased()))
        var whole: [String: (part: CloudProjectFileHead.Part, records: Set<String>)] = [:]
        for operation in try await heads(a, at: f.clock.ms) {
            guard let part = try CloudProjectFileHead.part(operation) else { continue }
            whole[part.key, default: (part, [])].records.insert(operation.opId)
        }
        for limit in [1, 2, 1024] {
            var quick: [CloudCurrentProjectFile] = [], after: String?
            repeat {
                let page = try await a.currentProjectFiles(after: after, limit: limit)
                #expect(page.files.count <= limit)
                quick += page.files; after = page.next
            } while after != nil
            #expect(quick.count == whole.count, "pages of \(limit)")
            #expect(Set(quick.map(\.key)) == Set(whole.keys))
            for file in quick {
                let same = try #require(whole[file.key])
                #expect(file.version == same.part.version && file.at == same.part.at && file.deviceId == same.part.deviceId)
                #expect(Set(file.records) == same.records && file.records.count == same.records.count)
            }
        }
        #expect(whole.count >= 8)
    }

    private func place(_ operations: [CloudOperation], on owner: BackendCloudFolder,
                       signer: String) async throws {
        for (index, operation) in operations.enumerated() {
            let prepared = try await owner.validateIncoming([operation], files: [])
            let receipt = try await owner.applyCurrentProjectFiles(prepared,
                origin: .init(deviceId: signer, sequence: .init(UInt64(index + 1))))
            #expect(try await owner.verify(receipt).verified)
        }
    }

    @Test func currentPagesContainEveryPartOfNewestFilesAndCurrentDeletesOnly() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f)
        try t.write("a", "notes/large.bin", Data("old file".utf8))
        try t.write("a", "notes/gone.md", Data("old removed file".utf8))
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        let older = try await heads(a, at: f.clock.ms)
        f.clock.advance(60_000)
        let newest = Data((0..<(CloudBrainFilesFormat.partBytes * 3 + 17)).map { UInt8($0 % 251) })
        try t.write("a", "notes/large.bin", newest)
        try await f.settle(a)
        _ = try await a.deleteItems([.init(id: t.key + "/notes/gone.md", kind: CloudFileKind.projectFolders.keeperKind,
            name: "gone.md", place: nil)], scope: .everywhere,
            by: .init(by: .person, mac: f.deviceA, macName: "Fixture Mac", at: f.clock.ms, group: UUID().uuidString.lowercased()))
        let current = try await heads(a, at: f.clock.ms)
        let parts = try current.filter { $0.kind == .put }.map {
            try JSONDecoder().decode(CloudBrainMemoryPart.self, from: CloudWire.canonical($0.payload))
        }.sorted { $0.index < $1.index }
        #expect(parts.count == 4)
        #expect(Set(parts.map(\.version)).count == 1)
        #expect(parts.allSatisfy { $0.key.hasSuffix("/notes/large.bin") && $0.count == 4 })
        let bytes = try parts.reduce(into: Data()) { result, part in
            result.append(try #require(Data(base64Encoded: part.data)))
        }
        #expect(bytes == newest)
        #expect(current.filter { $0.kind == .archive }.count == 1)
        #expect(current.allSatisfy { candidate in !older.contains { $0.opId == candidate.opId } })
        var ordinary: [CloudOperation] = []
        for try await page in await a.snapshotPages(cut: .init(snapshotId: UUID().uuidString, at: f.clock.ms, watermarks: [:])) {
            ordinary += page.operations
        }
        #expect(ordinary.allSatisfy { $0.kind == .put }, "Ordinary snapshots keep their existing archive exclusion")
    }

    @Test func currentFilesPlaceBeforeHistoryFinishesAndKeepNewerLocalFiles() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f)
        try t.write("a", "notes/plan.md", Data("old cloud".utf8))
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        f.clock.advance(60_000)
        try t.write("a", "notes/plan.md", Data("current cloud".utf8))
        let large = Data(repeating: 91, count: CloudBrainFilesFormat.partBytes * 2 + 1)
        try t.write("a", "notes/new.bin", large)
        try await f.settle(a)
        let current = try await heads(a, at: f.clock.ms)
        f.clock.advance(60_000)
        try t.write("b", "notes/plan.md", Data("newer local".utf8))
        let b = try await t.owner("b", device: f.deviceB)
        await b.setProjectBacklogWaits { _ in true }
        try await place(current, on: b, signer: f.deviceA)
        #expect(t.data("b", "notes/plan.md") == Data("newer local".utf8))
        #expect(t.data("b", "notes/new.bin") == large)
        let pending = try await b.pendingCurrentFilesForFixture()
        #expect(pending.history == 0)
        #expect(pending.arrivals == 0)
    }

    @Test func anOldCurrentDeleteKeepsExistingBytesAndDoesNotCreateAMissingFile() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f)
        let oldAt = f.clock.ms
        try t.write("a", "notes/gone.md", Data("matching old bytes".utf8))
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        f.clock.advance(60_000)
        _ = try await a.deleteItems([.init(id: t.key + "/notes/gone.md", kind: CloudFileKind.projectFolders.keeperKind,
            name: "gone.md", place: nil)], scope: .everywhere,
            by: .init(by: .person, mac: f.deviceA, macName: "Fixture Mac", at: f.clock.ms, group: UUID().uuidString.lowercased()))
        let current = try await heads(a, at: f.clock.ms)
        #expect(current.count == 1 && current[0].kind == .archive)
        f.clock.advance(60_000)
        try t.write("b", "notes/gone.md", Data("matching old bytes".utf8))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(oldAt) / 1000)],
            ofItemAtPath: t.project("b").appendingPathComponent("notes/gone.md").path)
        let b = try await t.owner("b", device: f.deviceB)
        await b.setProjectBacklogWaits { _ in true }
        try await place(current, on: b, signer: f.deviceA)
        #expect(t.data("b", "notes/gone.md") == Data("matching old bytes".utf8))
        let c = try await t.owner("c", device: "55555555-5555-4555-8555-555555555555")
        await c.setProjectBacklogWaits { _ in true }
        try await place(current, on: c, signer: f.deviceA)
        #expect(t.data("c", "notes/gone.md") == nil)
    }

    @Test(arguments: [false, true])
    func aSelectedDeleteStillBlocksItsOldParentAfterReopening(localFile: Bool) async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = ProjectFoldersTravelTests.Two(f: f)
        let original = Data("old parent bytes".utf8)
        try t.write("a", "notes/gone.md", original)
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        let oldParent = try await CloudFolderFixture.journal(a)
        f.clock.advance(60_000)
        _ = try await a.deleteItems([.init(id: t.key + "/notes/gone.md", kind: CloudFileKind.projectFolders.keeperKind,
            name: "gone.md", place: nil)], scope: .everywhere,
            by: .init(by: .person, mac: f.deviceA, macName: "Fixture Mac", at: f.clock.ms, group: UUID().uuidString.lowercased()))
        let current = try await heads(a, at: f.clock.ms)
        #expect(current.count == 1 && current[0].kind == .archive)
        f.clock.advance(60_000)
        if localFile { try t.write("b", "notes/gone.md", original) }
        let first = try await t.owner("b", device: f.deviceB)
        await first.setProjectBacklogWaits { _ in true }
        try await place(current, on: first, signer: f.deviceA)

        // The selected archive's signed package can be acknowledged already.
        // Its old parent arrives on a later run without replaying that archive.
        let reopened = try await t.owner("b", device: f.deviceB)
        await reopened.setProjectBacklogWaits { _ in false }
        let prepared = try await reopened.validateIncoming(oldParent, files: [])
        let receipt = try await reopened.applyPrepared(prepared,
            origin: .init(deviceId: f.deviceA, sequence: .init(1)))
        #expect(try await reopened.verify(receipt).verified, "Older authenticated bytes remain available in history")
        #expect(t.data("b", "notes/gone.md") == (localFile ? original : nil))
        try await reopened.look()
        #expect(t.data("b", "notes/gone.md") == (localFile ? original : nil))

        // A genuine later successor still travels through the ordinary path.
        f.clock.advance(60_000)
        let successor = Data("new live version".utf8)
        try t.write("a", "notes/gone.md", successor)
        try await f.settle(a)
        let live = try await heads(a, at: f.clock.ms)
        let livePrepared = try await reopened.validateIncoming(live, files: [])
        _ = try await reopened.applyPrepared(livePrepared,
            origin: .init(deviceId: f.deviceA, sequence: .init(3)))
        #expect(t.data("b", "notes/gone.md") == successor)
    }
}

private extension BackendCloudFolder {
    func pendingCurrentFilesForFixture() throws -> (history: Int64, arrivals: Int64) {
        let db = try state()
        return (try db.first("SELECT COUNT(*) FROM folder_history")?.int(0) ?? 0,
                try db.first("SELECT COUNT(*) FROM folder_arrived")?.int(0) ?? 0)
    }
}
