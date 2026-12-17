import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 15 Dec: three of the fresh-start tests failed with "diskIO" in a run where many writers started at once. The lock files
/// that every writer of a folder shares were being made for the first time, and macOS answers "no such file" to some of
/// the writers that make the same new name at the same moment. The same moment comes on his Mac after every restart.
@Suite("Cloud file writers: many writers may make the same new lock file at once")
struct CloudFileWriterLockTests {
    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [BackendArrivalB1FileAuthority.Reservation] = [], failures: [String] = []
        func keep(_ one: BackendArrivalB1FileAuthority.Reservation) { lock.withLock { held.append(one) } }
        func fail(_ error: any Error) { lock.withLock { failures.append("\(error)") } }
        func read() -> (held: Int, failures: [String]) { lock.withLock { (held.count, failures) } }
        func release() { lock.withLock { held.removeAll() } }
    }

    @Test func writersThatStartTogetherAllGetTheirLockAndAnArrivalIsStillKeptOut() throws {
        let f = try CloudBootFilesFixture(); defer { f.close() }
        let locks = BackendArrivalB1FileAuthority.Locks(directory: try f.folder("locks"))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.url("locks").path)
        for round in 0..<60 {
            // A folder nobody wrote to before: its two lock files are new, and 16 writers ask for them at once.
            let root = f.url("project-\(round)"), results = Results()
            DispatchQueue.concurrentPerform(iterations: 16) { _ in
                do { results.keep(try locks.reserve([root], arrival: false)) } catch { results.fail(error) }
            }
            let got = results.read()
            #expect(got.failures == [] && got.held == 16, "round \(round): \(got.failures)")
            // They all hold the same files: an arrival into that folder is refused until the last one is done.
            #expect(throws: ArrivalReceiveFailure.ownerBusy) { try locks.reserve([root], arrival: true) }
            results.release()
            #expect(throws: Never.self) { try locks.reserve([root], arrival: true) }
        }
    }
}
