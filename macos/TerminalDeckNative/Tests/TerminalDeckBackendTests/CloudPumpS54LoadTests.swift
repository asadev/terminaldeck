import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// s54 (26 Dec 2026, his Mac mini): handing project files to the upload queue asked macOS for the free disk space at every
/// step (15 % of a core). These tests count the questions, never how long they take.
@Suite("Project folders: the free space is asked once per round", .serialized)
struct CloudPumpS54LoadTests {
    final class Disk: @unchecked Sendable {
        private let lock = NSLock()
        private var _free: Int64? = 100 << 30, _asked = 0, _now: TimeInterval = 1_000
        var free: Int64? { get { lock.withLock { _free } } set { lock.withLock { _free = newValue } } }
        var now: TimeInterval { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
        var asked: Int { lock.withLock { _asked } }
        func read() -> Int64? { lock.withLock { _asked += 1; return _free } }
    }

    /// Forty steps of handing over ask macOS for the free space once; every piece goes, once and in order.
    @Test func theFreeSpaceIsAskedOncePerRoundNotPerStep() async throws {
        let f = try CloudBrainFilesFixture(); defer { f.close() }
        // One file of 40 pieces.
        let text = String(repeating: "0123456789abcde\n", count: 40 * CloudBrainFilesFormat.partBytes / 16)
        try f.write("a/notes/plan.md", text)
        let engine = try f.notes("a", device: f.deviceA), disk = Disk(), queue = UploadQueueCalm1225Tests.Queue(waiting: 0)
        #expect(try await engine.reconcile().journaled == 1)
        let bound = BackendCloudBrainFilesPumpBound(domain: "project-folders", freeDisk: { disk.read() }, gateOpen: { true })
        let pump = try BackendCloudBrainFilesPump(engine: engine, outbox: queue, subjectHash: String(repeating: "ab", count: 32), bound: bound, uptime: { disk.now })
        for step in 1...40 { #expect(try await pump.drainOnce(limit: 1) == 1, "step \(step)") }
        #expect(disk.asked == 1)
        #expect(await queue.operations.map(\.source.offset) == (0..<40).map { Int64($0 * CloudBrainFilesFormat.partBytes) })
        // Nothing left: the round is over, the next one asks again.
        #expect(try await pump.drainOnce(limit: 1) == 0)
        #expect(try await pump.drainOnce(limit: 1) == 0)
        #expect(disk.asked == 2)
    }

    /// The answer counts for some seconds only, and a disk that is low holds at once and is asked every time.
    @Test func aDiskThatRunsLowHoldsAndLetsGoAtOnce() async throws {
        let f = try CloudBrainFilesFixture(); defer { f.close() }
        try f.write("a/notes/plan.md", String(repeating: "0123456789abcde\n", count: 6 * CloudBrainFilesFormat.partBytes / 16))
        let engine = try f.notes("a", device: f.deviceA), disk = Disk(), queue = UploadQueueCalm1225Tests.Queue(waiting: 0)
        #expect(try await engine.reconcile().journaled == 1)
        let bound = BackendCloudBrainFilesPumpBound(domain: "project-folders", freeDisk: { disk.read() }, gateOpen: { true })
        let pump = try BackendCloudBrainFilesPump(engine: engine, outbox: queue, subjectHash: String(repeating: "ab", count: 32), bound: bound, uptime: { disk.now })
        #expect(try await pump.drainOnce(limit: 1) == 1)
        disk.free = 4 << 30; disk.now += BackendCloudBrainFilesPump.diskAnswerSeconds
        #expect(try await pump.drainOnce(limit: 1) == 0)
        #expect(await pump.holding)
        #expect(try await pump.drainOnce(limit: 1) == 0)
        #expect(disk.asked == 3)
        disk.free = 100 << 30
        #expect(try await pump.drainOnce(limit: 1) == 1, "room again: at once")
        #expect(disk.asked == 4)
    }
}
