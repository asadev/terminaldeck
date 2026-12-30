import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("Remote direct socket output")
struct RemoteHostServiceOutputTests {
    /// The socket under test: takes writes, and says "done" only while it reads.
    private final class Socket: @unchecked Sendable {
        private let lock = NSLock()
        private var reading: Bool, dropped = 0, taken = 0
        init(reading: Bool) { self.reading = reading }
        func write(_ data: Data, _ done: @escaping @Sendable (Error?) -> Void) {
            if lock.withLock({ if reading { taken += 1 }; return reading }) { done(nil) }
        }
        func stopReading() { lock.withLock { reading = false } }
        func drop() { lock.withLock { dropped += 1 } }
        var state: (dropped: Int, taken: Int) { lock.withLock { (dropped, taken) } }
    }

    @Test(.timeLimit(.minutes(1))) func aPeerThatStoppedReadingIsDroppedAndHoldsNobody() async throws {
        let socket = Socket(reading: true)
        let output = BackendRemoteServeHostServiceOutput(write: { socket.write($0, $1) }, stuck: { socket.drop() })
        try await output.send(Data("one".utf8), longest: 0.3)
        // Quiet for longer than a write may take: nothing is wrong with a socket nobody writes to.
        try await Task.sleep(for: .milliseconds(500))
        try await output.send(Data("two".utf8), longest: 0.3)
        #expect(socket.state.dropped == 0)
        socket.stopReading()
        let stuck = Task { try await output.send(Data("output".utf8), longest: 0.3) }
        let ping = Task { try await output.send(Data("ping".utf8), longest: 0.3) }
        await #expect(throws: NativeRPCError.self) { try await stuck.value }
        await #expect(throws: NativeRPCError.self) { try await ping.value }
        #expect(socket.state.dropped == 1 && socket.state.taken == 2)
        await #expect(throws: NativeRPCError.self) { try await output.send(Data("late".utf8), longest: 0.3) }
        await output.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aWriteWithoutALimitMayTakeItsTime() async throws {
        let socket = Socket(reading: false)
        let output = BackendRemoteServeHostServiceOutput(write: { socket.write($0, $1) }, stuck: { socket.drop() })
        let page = Task { try await output.send(Data("a big file".utf8)) }
        try await Task.sleep(for: .milliseconds(400))
        #expect(socket.state.dropped == 0)
        await output.stop()
        await #expect(throws: NativeRPCError.self) { try await page.value }
    }
}
