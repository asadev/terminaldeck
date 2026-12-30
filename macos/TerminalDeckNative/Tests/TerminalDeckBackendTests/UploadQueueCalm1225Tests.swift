import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// 25 Dec 2026, his Mac mini: 256 MB of project files waited in the upload queue for days. It was filled up again at every
/// free place (two log lines every 20 s), 72,000 files were looked at every minute meanwhile, and 671 empty files never went.
@Suite("Project folders: a full upload queue is calm", .serialized)
struct UploadQueueCalm1225Tests {
    typealias Two = ProjectFoldersTravelTests.Two
    /// Takes everything handed over and says how much waits as the test sets it.
    actor Queue: CloudOutboxPort {
        private(set) var waiting: Int64
        private(set) var operations: [CloudOperation] = []
        init(waiting: Int64) { self.waiting = waiting }
        func set(_ bytes: Int64) { waiting = bytes }
        func queuedBytes(domain: String, stopAfter: Int64) async throws -> Int64? { waiting }
        func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudLocalReceipt {
            self.operations += operations
            return .init(operationIds: operations.map(\.opId), queued: operations.count, bytes: 0, savedAt: 1)
        }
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
    static let megabyte: Int64 = 1024 * 1024

    @Test func aQueueThatWasFullTakesFilesAgainAtSevenEighthsAndNothingIsLost() async throws {
        let f = try CloudBrainFilesFixture(); defer { f.close() }
        try f.write("a/notes/plan.md", "waits behind a full queue\n")
        let engine = try f.notes("a", device: f.deviceA)
        #expect(try await engine.reconcile().journaled == 1)
        let queue = Queue(waiting: 256 * Self.megabyte)
        let bound = BackendCloudBrainFilesPumpBound(domain: "project-folders", freeDisk: { nil }, gateOpen: { true })
        #expect(bound.resumeBytes == 224 * Self.megabyte)
        let pump = try BackendCloudBrainFilesPump(engine: engine, outbox: queue, subjectHash: String(repeating: "ab", count: 32), bound: bound)
        #expect(try await pump.drainOnce() == 0)
        #expect(await pump.queueFull)
        // One pack went up: still full, nothing is handed over.
        await queue.set(255 * Self.megabyte); await pump.resumeIfHolding()
        #expect(await pump.holding)
        #expect(await pump.queueFull)
        #expect(await queue.operations.isEmpty)
        // Down to 7/8: everything that waited goes.
        await queue.set(224 * Self.megabyte - 1); await pump.resumeIfHolding()
        #expect(await pump.holding == false)
        #expect(await pump.queueFull == false)
        #expect(await queue.operations.count == 1)
        // Between the two marks a queue that was not full takes files, as before.
        await queue.set(250 * Self.megabyte)
        try f.write("a/notes/plan.md", "second version\n")
        #expect(try await engine.reconcile().journaled == 1)
        try await pump.handOverAvailable()
        #expect(await queue.operations.count == 2)
    }

    /// The disk or the gate holding the pump is not a full queue.
    @Test func lowDiskHoldsWithoutCallingTheQueueFull() async throws {
        let f = try CloudBrainFilesFixture(); defer { f.close() }
        let engine = try f.notes("a", device: f.deviceA)
        let bound = BackendCloudBrainFilesPumpBound(domain: "project-folders", freeDisk: { 1 }, gateOpen: { true })
        let pump = try BackendCloudBrainFilesPump(engine: engine, outbox: Queue(waiting: 0), subjectHash: String(repeating: "ab", count: 32), bound: bound)
        #expect(try await pump.drainOnce() == 0)
        #expect(await pump.holding)
        #expect(await pump.queueFull == false)
    }

    /// `seen` counts what a look noted: the timed look comes every five minutes behind a full queue, every minute otherwise.
    @Test(arguments: [true, false]) func aFullQueueSpacesTheLooksAndSyncNowStillLooksAtOnce(full: Bool) async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        try t.write("a", "notes/first.md", Data("first".utf8))
        let a = try await t.owner("a", device: f.deviceA)
        let queue = Queue(waiting: full ? 256 * Self.megabyte : 0)
        try await a.start(outbox: queue, subjectHash: String(repeating: "ab", count: 32), watch: false)
        try await a.pump?.handOverAvailable()
        #expect(await a.pump?.queueFull == full)
        await a.lookIfDue()
        #expect(try await a.rowsForFixture("folder_seen") == 1)
        try t.write("a", "notes/second.md", Data("second".utf8))
        await a.nudge()
        f.clock.advance(61_000); await a.lookIfDue()
        #expect(try await a.rowsForFixture("folder_seen") == (full ? 1 : 2))
        f.clock.advance(240_000); await a.lookIfDue()
        #expect(try await a.rowsForFixture("folder_seen") == 2)
        // Sync now: the third file is recorded at once.
        try t.write("a", "notes/third.md", Data("third".utf8))
        await a.sendNow()
        #expect(try await a.base(t.key + "/notes/third.md") != nil)
        await a.stop()
    }

    /// An empty file is a file: it is recorded, arrives empty, and no look stays due for it. A file he empties travels too,
    /// as the newer version; one that cannot be read is still left alone.
    @Test func anEmptyFileTravelsAndIsSettled() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        try t.write("a", "notes/run.err", Data())
        try t.write("a", "notes/plan.md", Data("text".utf8))
        let a = try await t.owner("a", device: f.deviceA), b = try await t.owner("b", device: f.deviceB)
        try await f.settle(a)
        #expect(try await a.base(t.key + "/notes/run.err")?.bytes == 0)
        var cursor: String?
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(t.data("b", "notes/run.err") == Data())
        #expect(t.data("b", "notes/plan.md") == Data("text".utf8))
        f.clock.advance(60_000)
        try t.write("a", "notes/plan.md", Data())
        try await f.settle(a)
        _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(t.data("b", "notes/plan.md") == Data())
        // Nothing goes back, and nothing is sent twice.
        try await f.settle(b)
        #expect(try await CloudFolderFixture.journal(b).isEmpty)
        #expect(try await CloudFolderFixture.journal(a).count == 3)
        let link = t.project("a").appendingPathComponent("notes/link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "run.err")
        #expect(CloudFolderDisk.read(t.project("a"), "notes/link") == .blocked)
    }
}
